@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox

// MARK: - Offline Pre-Interpolation Pipeline Worker
// Port of v1 `PreInterpWorker` (ArohaBangumi.swift): download the original file, decode → VTFrameProcessor
// (VTLowLatencyFrameInterpolation for 48 fps ≤1080p, VTFrameRateConversion otherwise) → HEVC hardware encode,
// then remux original audio/subtitles with ffmpeg when available.

enum PreInterpWorker {
    private static let ffmpegPaths = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
    private static let ffprobePaths = ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"]

    enum PipelineError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            if case .message(let m) = self { return m }
            return nil
        }
    }

    private final class ProgressThrottle: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: (time: CFAbsoluteTime(0), progress: -1.0, stage: ""))
        private let handler: @Sendable (Double, String) -> Void

        init(_ handler: @escaping @Sendable (Double, String) -> Void) {
            self.handler = handler
        }

        func report(_ progress: Double, _ stage: String, force: Bool = false) {
            let now = CFAbsoluteTimeGetCurrent()
            let shouldSend = lock.withLock { st -> Bool in
                if !force && stage == st.stage && abs(progress - st.progress) < 0.01 && (now - st.time) < 0.2 {
                    return false
                }
                st = (now, progress, stage)
                return true
            }
            if shouldSend { handler(progress, stage) }
        }
    }

    static func process(
        sourceURL: URL,
        headers: [String: String],
        targetFps: Int,
        workDir: URL,
        outputDir: URL,
        fileStem: String,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let throttle = ProgressThrottle(onProgress)
        throttle.report(0.01, "下载片源", force: true)

        // 1. Download the original file (0.0 – 0.25); local files are read in place.
        let (downloadedURL, extHint) = try await fetchSource(
            url: sourceURL,
            headers: headers,
            workDir: workDir
        ) { frac in
            throttle.report(frac * 0.25, "下载片源")
        }
        try Task.checkCancellation()
        throttle.report(0.25, "检查封装格式", force: true)

        let ffmpeg = ffmpegPaths.first { fm.isExecutableFile(atPath: $0) }
        let ffprobe = ffprobePaths.first { fm.isExecutableFile(atPath: $0) }
        let hasSubtitles = ffmpeg != nil && detectSubtitles(src: downloadedURL, ffprobe: ffprobe, ffmpeg: ffmpeg)
        let isMP4 = isMP4Container(url: downloadedURL, extHint: extHint)

        let readerSourceURL: URL
        var remuxAudioFromSrc = false
        if !isMP4 {
            guard let ffmpeg else {
                throw PipelineError.message("片源为非 MP4 封装，且未找到 /opt/homebrew/bin/ffmpeg 进行无损转封装")
            }
            throttle.report(0.25, "转封装为临时 MP4", force: true)
            let tmpMP4 = workDir.appendingPathComponent("input.mp4")
            // AVAssetReader rejects hev1-tagged HEVC in MP4 (-11833 / -12906); require hvc1.
            let hevcTag = detectVideoCodec(src: downloadedURL, ffprobe: ffprobe, ffmpeg: ffmpeg) == "hevc"
                ? ["-tag:v", "hvc1"] : []
            do {
                try await runProcess(
                    executable: ffmpeg,
                    arguments: ["-y", "-i", downloadedURL.path, "-map", "0:v:0", "-map", "0:a:0?", "-c", "copy"] + hevcTag + [tmpMP4.path]
                )
            } catch {
                try Task.checkCancellation()
                // Fallback when audio stream codec cannot be muxed into MP4 container (e.g. FLAC/PCM); remux audio from original in Stage D.
                try? fm.removeItem(at: tmpMP4)
                try await runProcess(
                    executable: ffmpeg,
                    arguments: ["-y", "-i", downloadedURL.path, "-map", "0:v:0", "-an", "-c:v", "copy"] + hevcTag + [tmpMP4.path]
                )
                remuxAudioFromSrc = true
            }
            readerSourceURL = tmpMP4
        } else {
            readerSourceURL = downloadedURL
        }

        try Task.checkCancellation()

        // 2. Decode -> VTFrameProcessor -> HEVC Encode (0.25 – 0.92)
        let stageMP4 = workDir.appendingPathComponent("interp.mp4")
        let audioExcludedInStageC = try await interpolateAndEncode(
            sourceURL: readerSourceURL,
            outputURL: stageMP4,
            targetFps: targetFps
        ) { frac in
            throttle.report(0.25 + frac * 0.67, "VideoToolbox 补帧编码")
        }
        if audioExcludedInStageC { remuxAudioFromSrc = true }

        try Task.checkCancellation()

        // 3. Final remux with original subtitles/audio if ffmpeg is available (0.92 – 1.0)
        let finalURL: URL
        if let ffmpeg, hasSubtitles || remuxAudioFromSrc {
            throttle.report(0.92, "封装字幕与音轨", force: true)
            let destMKV = outputDir.appendingPathComponent("\(fileStem).mkv")
            let tmpMKV = workDir.appendingPathComponent("final.mkv")
            var args = ["-y", "-i", stageMP4.path, "-i", downloadedURL.path, "-map", "0:v:0"]
            if remuxAudioFromSrc {
                args += ["-map", "1:a?"]
            } else {
                args += ["-map", "0:a?"]
            }
            if hasSubtitles {
                args += ["-map", "1:s?"]
            }
            args += ["-c", "copy", tmpMKV.path]
            try await runProcess(executable: ffmpeg, arguments: args)
            try? fm.removeItem(at: destMKV)
            try fm.moveItem(at: tmpMKV, to: destMKV)
            finalURL = destMKV
        } else {
            throttle.report(0.96, "写入缓存", force: true)
            let destMP4 = outputDir.appendingPathComponent("\(fileStem).mp4")
            try? fm.removeItem(at: destMP4)
            try fm.moveItem(at: stageMP4, to: destMP4)
            finalURL = destMP4
        }

        throttle.report(1.0, "完成", force: true)
        return finalURL
    }

    // MARK: Step 1 — Download

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let destURL: URL
        let onProgress: @Sendable (Double) -> Void
        private let lock = NSLock()
        private var continuation: CheckedContinuation<(URL, String?), Error>?
        private var finished = false

        init(destURL: URL, onProgress: @escaping @Sendable (Double) -> Void, continuation: CheckedContinuation<(URL, String?), Error>) {
            self.destURL = destURL
            self.onProgress = onProgress
            self.continuation = continuation
        }

        private func finish(_ result: Result<(URL, String?), Error>) {
            lock.lock()
            guard !finished, let cont = continuation else { lock.unlock(); return }
            finished = true
            continuation = nil
            lock.unlock()
            cont.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            if totalBytesExpectedToWrite > 0 {
                onProgress(min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))))
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                finish(.failure(PipelineError.message("下载失败（HTTP \(status)）")))
                return
            }
            do {
                try? FileManager.default.removeItem(at: destURL)
                try FileManager.default.moveItem(at: location, to: destURL)
                let hint = downloadTask.response?.suggestedFilename
                    ?? (downloadTask.response as? HTTPURLResponse)?.mimeType
                finish(.success((destURL, hint)))
            } catch {
                finish(.failure(error))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            session.finishTasksAndInvalidate()
            if let error {
                finish(.failure(error))
            }
        }
    }

    private static func fetchSource(
        url: URL,
        headers: [String: String],
        workDir: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (URL, String?) {
        if url.isFileURL { return (url, url.lastPathComponent) }
        let destURL = workDir.appendingPathComponent("source.bin")
        try Task.checkCancellation()
        return try await downloadOnce(url: url, headers: headers, destURL: destURL, onProgress: onProgress)
    }

    private static func downloadOnce(
        url: URL,
        headers: [String: String],
        destURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (URL, String?) {
        var req = URLRequest(url: url)
        req.timeoutInterval = 60
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        let state = OSAllocatedUnfairLock<(session: URLSession?, task: URLSessionDownloadTask?, cancelled: Bool)>(
            initialState: (nil, nil, false)
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(URL, String?), Error>) in
                let delegate = DownloadDelegate(destURL: destURL, onProgress: onProgress, continuation: cont)
                let cfg = URLSessionConfiguration.default
                cfg.timeoutIntervalForRequest = 60
                cfg.timeoutIntervalForResource = 60 * 60 * 6
                let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
                let task = session.downloadTask(with: req)
                let alreadyCancelled = state.withLock { st -> Bool in
                    if st.cancelled { return true }
                    st.session = session
                    st.task = task
                    return false
                }
                if alreadyCancelled {
                    task.cancel()
                    session.invalidateAndCancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            let (task, session) = state.withLock { st -> (URLSessionDownloadTask?, URLSession?) in
                st.cancelled = true
                return (st.task, st.session)
            }
            task?.cancel()
            session?.invalidateAndCancel()
        }
    }

    private static func isMP4Container(url: URL, extHint: String?) -> Bool {
        if let hint = extHint?.lowercased() {
            if hint.contains("matroska") || hint.hasSuffix(".mkv") || hint.hasSuffix(".webm") { return false }
            if hint.hasSuffix(".mp4") || hint.hasSuffix(".m4v") || hint.hasSuffix(".mov") || hint.contains("video/mp4") {
                return true
            }
        }
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let header = (try? fh.read(upToCount: 16)) ?? Data()
        if header.count >= 4 && header[0] == 0x1A && header[1] == 0x45 && header[2] == 0xDF && header[3] == 0xA3 {
            return false // EBML / MKV
        }
        if header.count >= 8, String(data: header.subdata(in: 4..<8), encoding: .ascii) == "ftyp" {
            return true
        }
        return false
    }

    private static func detectVideoCodec(src: URL, ffprobe: String?, ffmpeg: String?) -> String? {
        if let ffprobe {
            let out = runSyncOutput(executable: ffprobe, arguments: [
                "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=codec_name", "-of", "csv=p=0", src.path
            ])
            let codec = out.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return codec.isEmpty ? nil : codec
        }
        if let ffmpeg {
            let out = runSyncOutput(executable: ffmpeg, arguments: ["-i", src.path])
            if out.contains(": Video: hevc") { return "hevc" }
        }
        return nil
    }

    private static func detectSubtitles(src: URL, ffprobe: String?, ffmpeg: String?) -> Bool {
        if let ffprobe {
            let out = runSyncOutput(executable: ffprobe, arguments: [
                "-v", "error", "-select_streams", "s", "-show_entries", "stream=index", "-of", "csv=p=0", src.path
            ])
            return !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let ffmpeg {
            let out = runSyncOutput(executable: ffmpeg, arguments: ["-i", src.path])
            return out.contains(": Subtitle:")
        }
        return false
    }

    private static func runSyncOutput(executable: String, arguments: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        p.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
            // Drain the pipe before waitUntilExit() to avoid >64 KB pipe-buffer deadlocks.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }

    private static func runProcess(executable: String, arguments: [String]) async throws {
        final class ProcBox: @unchecked Sendable {
            let lock = NSLock()
            var process: Process?
            var cancelled = false
            var errTail = Data()
        }
        let box = ProcBox()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = arguments
                let errPipe = Pipe()
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = errPipe

                box.lock.lock()
                if box.cancelled {
                    box.lock.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                box.process = proc
                box.lock.unlock()

                // Continuously drain stderr so long ffmpeg remuxes never block on a full 64 KB pipe.
                let errHandle = errPipe.fileHandleForReading
                errHandle.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    guard !chunk.isEmpty else { handle.readabilityHandler = nil; return }
                    box.lock.lock()
                    box.errTail.append(chunk)
                    if box.errTail.count > 16_384 {
                        box.errTail.removeFirst(box.errTail.count - 16_384)
                    }
                    box.lock.unlock()
                }

                proc.terminationHandler = { finishedProc in
                    errHandle.readabilityHandler = nil
                    let rem = errHandle.readDataToEndOfFile()
                    box.lock.lock()
                    if !rem.isEmpty {
                        box.errTail.append(rem)
                        if box.errTail.count > 16_384 {
                            box.errTail.removeFirst(box.errTail.count - 16_384)
                        }
                    }
                    let errData = box.errTail
                    let wasCancelled = box.cancelled
                    box.process = nil
                    box.lock.unlock()
                    if wasCancelled {
                        cont.resume(throwing: CancellationError())
                    } else if finishedProc.terminationStatus == 0 {
                        cont.resume()
                    } else {
                        let tail = (String(data: errData, encoding: .utf8) ?? "")
                            .split(separator: "\n").suffix(4).joined(separator: " ")
                        cont.resume(throwing: PipelineError.message("ffmpeg 处理失败：\(tail)"))
                    }
                }

                do {
                    try proc.run()
                } catch {
                    errHandle.readabilityHandler = nil
                    box.lock.lock()
                    box.process = nil
                    box.lock.unlock()
                    cont.resume(throwing: error)
                }
            }
        } onCancel: {
            box.lock.lock()
            box.cancelled = true
            let proc = box.process
            box.lock.unlock()
            proc?.terminate()
        }
    }

    // MARK: Step 2 — AVAssetReader + VTFrameProcessor + AVAssetWriter

    private static func interpolateAndEncode(
        sourceURL: URL,
        outputURL: URL,
        targetFps: Int,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Bool {
        guard #available(macOS 26.0, *) else {
            throw PipelineError.message("VideoToolbox 离线补帧需要 macOS 26 或更新系统")
        }

        let asset = AVURLAsset(url: sourceURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw PipelineError.message("未在视频文件中找到有效视频轨道")
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration)
        let videoEnd = try await videoTrack.load(.timeRange).end.seconds
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let nominalFrameRate = try await videoTrack.load(.nominalFrameRate)
        let audioFormatHints: [CMFormatDescription] = if let audioTrack = audioTracks.first {
            try await audioTrack.load(.formatDescriptions)
        } else {
            []
        }

        let width = Int(naturalSize.width.rounded())
        let height = Int(naturalSize.height.rounded())
        guard width > 0, height > 0 else {
            throw PipelineError.message("视频分辨率无效（\(width)×\(height)）")
        }

        let durationSeconds = CMTimeGetSeconds(duration)
        let cancelFlag = OSAllocatedUnfairLock(initialState: false)
        let audioTrack = audioTracks.first
        let audioHint = audioFormatHints.first
        let assetBox = UncheckedBox(asset)
        let videoTrackBox = UncheckedBox(videoTrack)
        let audioTrackBox = UncheckedBox(audioTrack)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Bool, Error>) in
                DispatchQueue(label: "com.aroha.preinterp.vt", qos: .utility).async {
                    do {
                        let excludedAudio = try runSyncInterpolation(
                            asset: assetBox.value,
                            videoTrack: videoTrackBox.value,
                            audioTrack: audioTrackBox.value,
                            audioHint: audioHint,
                            width: width,
                            height: height,
                            transform: preferredTransform,
                            sourceFps: Double(nominalFrameRate),
                            videoEnd: videoEnd,
                            durationSeconds: durationSeconds.isFinite ? max(0.1, durationSeconds) : 0,
                            outputURL: outputURL,
                            targetFps: targetFps,
                            isCancelled: { cancelFlag.withLock { $0 } },
                            onProgress: onProgress
                        )
                        cont.resume(returning: excludedAudio)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.withLock { $0 = true }
        }
    }

    private struct UncheckedBox<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    @available(macOS 26.0, *)
    private static func runSyncInterpolation(
        asset: AVAsset,
        videoTrack: AVAssetTrack,
        audioTrack: AVAssetTrack?,
        audioHint: CMFormatDescription?,
        width: Int,
        height: Int,
        transform: CGAffineTransform,
        sourceFps: Double,
        videoEnd: Double,
        durationSeconds: Double,
        outputURL: URL,
        targetFps: Int,
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) throws -> Bool {
        let reader = try AVAssetReader(asset: asset)
        let readerSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let videoOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: readerSettings)
        videoOut.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOut) else {
            throw PipelineError.message("无法初始化 AVAssetReader 视频输出")
        }
        reader.add(videoOut)

        try? FileManager.default.removeItem(at: outputURL)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 16_000_000,
                AVVideoExpectedSourceFrameRateKey: targetFps
            ]
        ]
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoIn.expectsMediaDataInRealTime = false
        videoIn.transform = transform
        guard writer.canAdd(videoIn) else {
            throw PipelineError.message("无法初始化 HEVC 硬件编码器")
        }
        writer.add(videoIn)

        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: adaptorAttrs)

        // Optional audio passthrough
        var audioOut: AVAssetReaderTrackOutput?
        var audioIn: AVAssetWriterInput?
        var audioExcluded = false
        if let audioTrack {
            let aOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            aOut.alwaysCopiesSampleData = false
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioHint)
            aIn.expectsMediaDataInRealTime = false
            if reader.canAdd(aOut) && writer.canAdd(aIn) {
                reader.add(aOut)
                writer.add(aIn)
                audioOut = aOut
                audioIn = aIn
            } else {
                audioExcluded = true
            }
        }

        // Configure VTFrameProcessor: use low-latency 2x only when source is ~0.5x targetFps (e.g. 23.976/24 -> 48).
        let isNear2x = sourceFps > 1.0 && abs(sourceFps * 2.0 - Double(targetFps)) / Double(targetFps) < 0.01
        let useLowLatency = (targetFps == 48)
            && isNear2x
            && VTLowLatencyFrameInterpolationConfiguration.isSupported
            && width <= 1920 && height <= 1080
        let processor = VTFrameProcessor()
        let srcFormats: [OSType]
        let srcPool: CVPixelBufferPool?
        let dstPool: CVPixelBufferPool
        let out420vPool: CVPixelBufferPool
        var dstIs420v = false

        if useLowLatency {
            guard let cfg = VTLowLatencyFrameInterpolationConfiguration(
                frameWidth: width,
                frameHeight: height,
                numberOfInterpolatedFrames: 1
            ) else {
                throw PipelineError.message("无法初始化 VTLowLatencyFrameInterpolationConfiguration")
            }
            try processor.startSession(configuration: cfg)
            srcFormats = cfg.supportedPixelFormats
            srcPool = try makePool(from: cfg.sourcePixelBufferAttributes, width: width, height: height)
            dstPool = try makePool(from: cfg.destinationPixelBufferAttributes, width: width, height: height)
            dstIs420v = firstPixelFormat(cfg.destinationPixelBufferAttributes) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        } else {
            guard VTFrameRateConversionConfiguration.isSupported,
                  let cfg = VTFrameRateConversionConfiguration(
                      frameWidth: width,
                      frameHeight: height,
                      usePrecomputedFlow: false,
                      qualityPrioritization: .normal,
                      revision: VTFrameRateConversionConfiguration.defaultRevision
                  ) else {
                throw PipelineError.message("当前硬件不支持 VTFrameRateConversionConfiguration")
            }
            try processor.startSession(configuration: cfg)
            srcFormats = cfg.supportedPixelFormats
            srcPool = try makePool(from: cfg.sourcePixelBufferAttributes, width: width, height: height)
            dstPool = try makePool(from: cfg.destinationPixelBufferAttributes, width: width, height: height)
            dstIs420v = firstPixelFormat(cfg.destinationPixelBufferAttributes) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        defer { processor.endSession() }

        out420vPool = try makePool(
            from: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)],
            width: width,
            height: height
        )

        var xferSession: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &xferSession)
        defer {
            if let xferSession { VTPixelTransferSessionInvalidate(xferSession) }
        }

        guard reader.startReading() else {
            throw reader.error ?? PipelineError.message("AVAssetReader 启动失败")
        }
        guard writer.startWriting() else {
            throw writer.error ?? PipelineError.message("AVAssetWriter 启动失败")
        }
        writer.startSession(atSourceTime: .zero)

        // Pump audio concurrently if present
        let audioGroup = DispatchGroup()
        if let aOut = audioOut, let aIn = audioIn {
            audioGroup.enter()
            let audioQueue = DispatchQueue(label: "com.aroha.preinterp.audio", qos: .utility)
            let outBox = UncheckedBox(aOut)
            let inBox = UncheckedBox(aIn)
            let finishedBox = OSAllocatedUnfairLock(initialState: false)
            aIn.requestMediaDataWhenReady(on: audioQueue) {
                let aOut = outBox.value
                let aIn = inBox.value
                while aIn.isReadyForMoreMediaData {
                    if finishedBox.withLock({ $0 }) { return }
                    if isCancelled() {
                        if finishedBox.withLock({ let was = $0; $0 = true; return !was }) {
                            aIn.markAsFinished()
                            audioGroup.leave()
                        }
                        return
                    }
                    if let sample = aOut.copyNextSampleBuffer() {
                        aIn.append(sample)
                    } else {
                        if finishedBox.withLock({ let was = $0; $0 = true; return !was }) {
                            aIn.markAsFinished()
                            audioGroup.leave()
                        }
                        return
                    }
                }
            }
        }

        // Video interpolation loop
        var prevBuffer: CVPixelBuffer?
        var prevPTS: Double = 0
        var prevDuration: Double = .nan
        var lastDt: Double = 1.0 / 23.976
        var anchorPTS: Double = 0
        var nextGridIndex: Int64 = 0
        var lastWrittenPTS = CMTime(value: -1, timescale: 90000)
        // Lock exact 2x cadence for 23.976 -> 47.952 low-latency so phase never drifts off 0.5.
        let effectiveFps = useLowLatency ? (sourceFps * 2.0) : Double(targetFps)
        let frameInterval = 1.0 / effectiveFps
        // Hold one prepared B only until the immediately following pair so FRC .sequential
        // cache reuse never crosses a cut, still hold, or discontinuity.
        var prepared: (buffer: CVPixelBuffer, pts: Double)?
        var window = TemporalWindow()

        func writeFrame(_ buffer: CVPixelBuffer, ptsSeconds: Double) throws {
            while !videoIn.isReadyForMoreMediaData {
                if isCancelled() { throw CancellationError() }
                if writer.status == .failed {
                    throw writer.error ?? PipelineError.message("HEVC 编码写入失败")
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
            var pts = CMTimeMakeWithSeconds(max(0.0, ptsSeconds), preferredTimescale: 90000)
            if CMTimeCompare(pts, lastWrittenPTS) <= 0 {
                pts = CMTimeAdd(lastWrittenPTS, CMTime(value: 1, timescale: 90000))
            }
            guard adaptor.append(buffer, withPresentationTime: pts) else {
                throw writer.error ?? PipelineError.message("HEVC 帧追加失败")
            }
            lastWrittenPTS = pts
        }

        func convertIfNeeded(_ src: CVPixelBuffer, acceptedFormats: [OSType], fallbackPool: CVPixelBufferPool?) -> CVPixelBuffer? {
            let fmt = CVPixelBufferGetPixelFormatType(src)
            if acceptedFormats.contains(fmt) { return src }
            guard let fallbackPool, let xferSession else { return nil }
            var conv: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, fallbackPool, &conv) == kCVReturnSuccess, let conv else { return nil }
            CVBufferPropagateAttachments(src, conv)
            guard VTPixelTransferSessionTransferImage(xferSession, from: src, to: conv) == noErr else { return nil }
            return conv
        }

        func synthesizePair(a: CVPixelBuffer, b: CVPixelBuffer, ta: Double, tb: Double, phases: [Float]) -> [CVPixelBuffer]? {
            if useLowLatency && phases.count != 1 {
                prepared = nil
                return nil
            }
            let continuous = prepared?.pts == ta
            let saOpt = continuous ? prepared?.buffer : convertIfNeeded(a, acceptedFormats: srcFormats, fallbackPool: srcPool)
            prepared = nil
            guard let sa = saOpt,
                  let sb = convertIfNeeded(b, acceptedFormats: srcFormats, fallbackPool: srcPool) else { return nil }
            guard let fa = VTFrameProcessorFrame(buffer: sa, presentationTimeStamp: CMTimeMakeWithSeconds(ta, preferredTimescale: 90000)),
                  let fb = VTFrameProcessorFrame(buffer: sb, presentationTimeStamp: CMTimeMakeWithSeconds(tb, preferredTimescale: 90000)) else {
                return nil
            }

            var rawDstBuffers: [CVPixelBuffer] = []
            var dstFrames: [VTFrameProcessorFrame] = []
            for ph in phases {
                var dstPB: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, dstPool, &dstPB) == kCVReturnSuccess, let dstPB else { return nil }
                let t = CMTimeMakeWithSeconds(ta + Double(ph) * (tb - ta), preferredTimescale: 90000)
                guard let df = VTFrameProcessorFrame(buffer: dstPB, presentationTimeStamp: t) else { return nil }
                rawDstBuffers.append(dstPB)
                dstFrames.append(df)
            }

            let params: any VTFrameProcessorParameters
            if useLowLatency {
                guard let p = VTLowLatencyFrameInterpolationParameters(
                    sourceFrame: fb,
                    previousFrame: fa,
                    interpolationPhase: phases,
                    destinationFrames: dstFrames
                ) else { return nil }
                params = p
            } else {
                guard let p = VTFrameRateConversionParameters(
                    sourceFrame: fa,
                    nextFrame: fb,
                    opticalFlow: nil,
                    interpolationPhase: phases,
                    submissionMode: continuous ? .sequential : .random,
                    destinationFrames: dstFrames
                ) else { return nil }
                params = p
            }

            let sem = DispatchSemaphore(value: 0)
            final class ErrBox: @unchecked Sendable { var error: Error? }
            let errBox = ErrBox()
            processor.process(parameters: params) { _, err in
                errBox.error = err
                sem.signal()
            }
            sem.wait()
            if errBox.error != nil { return nil }

            var results: [CVPixelBuffer] = []
            for pb in rawDstBuffers {
                CVBufferPropagateAttachments(a, pb)
                if dstIs420v {
                    results.append(pb)
                } else if let xferSession {
                    var back: CVPixelBuffer?
                    if CVPixelBufferPoolCreatePixelBuffer(nil, out420vPool, &back) == kCVReturnSuccess,
                       let back,
                       VTPixelTransferSessionTransferImage(xferSession, from: pb, to: back) == noErr {
                        CVBufferPropagateAttachments(a, back)
                        results.append(back)
                    } else {
                        return nil
                    }
                } else {
                    return nil
                }
            }
            guard plausibleGroup(results, a, b) else { return nil }
            prepared = (sb, tb)
            return results
        }

        while let (sample, motion) = window.next({ videoOut.copyNextSampleBuffer() }) {
            if isCancelled() {
                reader.cancelReading()
                writer.cancelWriting()
                audioGroup.wait()
                throw CancellationError()
            }
            guard let curBuffer = CMSampleBufferGetImageBuffer(sample) else {
                window.rejectCurrent()
                continue
            }
            let curPTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
            guard curPTS.isFinite else {
                window.rejectCurrent()
                continue
            }
            // Keep the duration of the last accepted sample, even on the first frame or after a gap.
            prevDuration = CMTimeGetSeconds(CMSampleBufferGetDuration(sample))

            guard let prev = prevBuffer else {
                prevBuffer = curBuffer
                prevPTS = curPTS
                anchorPTS = curPTS
                nextGridIndex = 0
                prepared = nil
                continue
            }

            let dt = curPTS - prevPTS
            if !(dt > 0) || dt > 0.5 {
                if anchorPTS + Double(nextGridIndex) * frameInterval <= prevPTS + 1e-6 {
                    try writeFrame(prev, ptsSeconds: prevPTS)
                }
                prevBuffer = curBuffer
                prevPTS = curPTS
                anchorPTS = curPTS
                nextGridIndex = 0
                prepared = nil
                continue
            }
            lastDt = dt

            let ratio = dt / frameInterval
            if ratio < 1.01 {
                if anchorPTS + Double(nextGridIndex) * frameInterval <= prevPTS + 1e-6 {
                    try writeFrame(prev, ptsSeconds: prevPTS)
                }
                prevBuffer = curBuffer
                prevPTS = curPTS
                anchorPTS = curPTS
                nextGridIndex = 0
                prepared = nil
                continue
            }

            let allowSynth = motion ?? shouldInterpolate(prev, curBuffer)
            var slotTimes: [Double] = []
            var slotSource: [CVPixelBuffer?] = []
            var synthPhases: [Float] = []

            // Hand off each grid slot exactly once. MKV timestamps round to milliseconds:
            // testing the same boundary against two different source deltas can drop a slot.
            // For 2x, align the source frame to the nearest slot and synthesize its midpoint.
            let tolerance = useLowLatency ? frameInterval * 0.5 : dt * 0.02
            while true {
                let t = anchorPTS + Double(nextGridIndex) * frameInterval
                if t >= curPTS - tolerance { break }
                nextGridIndex += 1
                if !allowSynth || t <= prevPTS + tolerance {
                    // On cuts and still holds, strictly hold `prev` across [prevPTS, curPTS).
                    slotTimes.append(t)
                    slotSource.append(prev)
                    continue
                }
                slotTimes.append(t)
                slotSource.append(nil)
                synthPhases.append(useLowLatency ? 0.5 : Float((t - prevPTS) / dt))
            }

            if synthPhases.isEmpty { prepared = nil }
            let synthBuffers: [CVPixelBuffer]? = synthPhases.isEmpty ? [] : synthesizePair(
                a: prev,
                b: curBuffer,
                ta: prevPTS,
                tb: curPTS,
                phases: synthPhases
            )

            var synthIdx = 0
            for i in 0..<slotTimes.count {
                if let direct = slotSource[i] {
                    try writeFrame(direct, ptsSeconds: slotTimes[i])
                } else if let synthBuffers, synthIdx < synthBuffers.count {
                    try writeFrame(synthBuffers[synthIdx], ptsSeconds: slotTimes[i])
                    synthIdx += 1
                } else {
                    try writeFrame(prev, ptsSeconds: slotTimes[i])
                    synthIdx += 1
                }
            }

            prevBuffer = curBuffer
            prevPTS = curPTS
            if durationSeconds > 0 {
                onProgress(min(1.0, max(0.0, curPTS / durationSeconds)))
            }
        }

        if let last = prevBuffer {
            // Decoded samples can omit their duration. Prefer the video track end (audio may
            // run longer), then the sample duration, and only then the preceding PTS delta.
            let fallback = prevDuration.isFinite && prevDuration > 0 ? prevDuration : lastDt
            let tailEnd = videoEnd.isFinite && videoEnd > prevPTS ? videoEnd : prevPTS + fallback
            var emitted = 0
            while emitted < 16 {
                let t = anchorPTS + Double(nextGridIndex) * frameInterval
                if t >= tailEnd - frameInterval * 0.02 { break }
                nextGridIndex += 1
                if t < prevPTS - frameInterval * 0.5 { continue }
                try writeFrame(last, ptsSeconds: t)
                emitted += 1
            }
            if emitted == 0 && anchorPTS + Double(nextGridIndex) * frameInterval <= prevPTS + 1e-6 {
                try writeFrame(last, ptsSeconds: prevPTS)
            }
        }

        if reader.status == .failed {
            throw reader.error ?? PipelineError.message("视频解码失败")
        }

        videoIn.markAsFinished()
        audioGroup.wait()
        if isCancelled() {
            writer.cancelWriting()
            throw CancellationError()
        }

        let finishSem = DispatchSemaphore(value: 0)
        writer.finishWriting { finishSem.signal() }
        finishSem.wait()
        if writer.status != .completed {
            throw writer.error ?? PipelineError.message("封装输出文件失败")
        }
        return audioExcluded
    }

    private static func firstPixelFormat(_ attrs: [String: Any]) -> OSType? {
        let v = attrs[kCVPixelBufferPixelFormatTypeKey as String]
        if let arr = v as? [NSNumber], let first = arr.first { return OSType(first.uint32Value) }
        if let num = v as? NSNumber { return OSType(num.uint32Value) }
        return nil
    }

    private static func makePool(from attrs: [String: Any], width: Int, height: Int) throws -> CVPixelBufferPool {
        var dict = attrs
        dict[kCVPixelBufferWidthKey as String] = width
        dict[kCVPixelBufferHeightKey as String] = height
        if dict[kCVPixelBufferIOSurfacePropertiesKey as String] == nil {
            dict[kCVPixelBufferIOSurfacePropertiesKey as String] = [:] as [String: Any]
        }
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, nil, dict as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else {
            throw PipelineError.message("无法创建 CVPixelBufferPool（\(status)）")
        }
        return pool
    }

    // MARK: Motion, Scene-Cut & Output Guards (Pure Swift SIMD)

    private struct PairMetrics {
        let yDiff: Double
        let cDiff: Double
        let histDiff: Double
    }

    private static func pairMetrics(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> PairMetrics? {
        guard CVPixelBufferLockBaseAddress(a, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }

        guard let ya = CVPixelBufferGetBaseAddressOfPlane(a, 0)?.assumingMemoryBound(to: UInt8.self),
              let yb = CVPixelBufferGetBaseAddressOfPlane(b, 0)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let sa = CVPixelBufferGetBytesPerRowOfPlane(a, 0)
        let sb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        let w = min(CVPixelBufferGetWidthOfPlane(a, 0), CVPixelBufferGetWidthOfPlane(b, 0))
        let h = min(CVPixelBufferGetHeightOfPlane(a, 0), CVPixelBufferGetHeightOfPlane(b, 0))

        var ySum = 0
        var yCount = 0
        var bins = [Int](repeating: 0, count: 32)
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                let va = Int(ya[y * sa + x])
                let vb = Int(yb[y * sb + x])
                ySum += abs(va - vb)
                bins[va >> 3] += 1
                bins[vb >> 3] -= 1
                yCount += 1
                x += 16
            }
            y += 16
        }
        let meanY = yCount > 0 ? Double(ySum) / Double(yCount) : 0
        var histSum = 0
        for count in bins { histSum += abs(count) }
        let histDiff = yCount > 0 ? Double(histSum) / Double(yCount) : 0

        var meanC = 0.0
        if CVPixelBufferGetPlaneCount(a) >= 2, CVPixelBufferGetPlaneCount(b) >= 2,
           let ca = CVPixelBufferGetBaseAddressOfPlane(a, 1)?.assumingMemoryBound(to: UInt8.self),
           let cb = CVPixelBufferGetBaseAddressOfPlane(b, 1)?.assumingMemoryBound(to: UInt8.self) {
            let csa = CVPixelBufferGetBytesPerRowOfPlane(a, 1)
            let csb = CVPixelBufferGetBytesPerRowOfPlane(b, 1)
            let cw = min(CVPixelBufferGetWidthOfPlane(a, 1), CVPixelBufferGetWidthOfPlane(b, 1))
            let ch = min(CVPixelBufferGetHeightOfPlane(a, 1), CVPixelBufferGetHeightOfPlane(b, 1))
            var cSum = 0
            var cCount = 0
            var cy = 0
            while cy < ch {
                var cx = 0
                while cx < cw {
                    let offA = cy * csa + cx * 2
                    let offB = cy * csb + cx * 2
                    cSum += abs(Int(ca[offA]) - Int(cb[offB]))
                    cSum += abs(Int(ca[offA + 1]) - Int(cb[offB + 1]))
                    cCount += 2
                    cx += 8
                }
                cy += 8
            }
            if cCount > 0 { meanC = Double(cSum) / Double(cCount) }
        }
        return PairMetrics(yDiff: meanY, cDiff: meanC, histDiff: histDiff)
    }

    @inline(__always)
    private static func load16(_ base: UnsafePointer<UInt8>, _ offset: Int) -> SIMD16<UInt8> {
        var v = SIMD16<UInt8>()
        withUnsafeMutableBytes(of: &v) { dst in
            dst.copyMemory(from: UnsafeRawBufferPointer(start: base.advanced(by: offset), count: 16))
        }
        return v
    }

    /// Full-plane 16x16 luma / 16x8 chroma check via SIMD16 so localized mouth/eyelid motion is never skipped.
    private static func quietPlane(_ a: CVPixelBuffer, _ b: CVPixelBuffer, plane: Int) -> Bool {
        guard CVPixelBufferGetPlaneCount(a) > plane, CVPixelBufferGetPlaneCount(b) > plane,
              let pa = CVPixelBufferGetBaseAddressOfPlane(a, plane)?.assumingMemoryBound(to: UInt8.self),
              let pb = CVPixelBufferGetBaseAddressOfPlane(b, plane)?.assumingMemoryBound(to: UInt8.self) else {
            return false
        }
        let wa = CVPixelBufferGetWidthOfPlane(a, plane) * (plane == 0 ? 1 : 2)
        let wb = CVPixelBufferGetWidthOfPlane(b, plane) * (plane == 0 ? 1 : 2)
        let ha = CVPixelBufferGetHeightOfPlane(a, plane)
        let hb = CVPixelBufferGetHeightOfPlane(b, plane)
        guard wa == wb, ha == hb, wa >= 16, ha > 0 else { return false }

        let sa = CVPixelBufferGetBytesPerRowOfPlane(a, plane)
        let sb = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
        let block = plane == 0 ? 16 : 8

        var y = 0
        while y < ha {
            let rows = min(block, ha - y)
            let sumLimit = rows * 32
            var left = 0
            while left < wa {
                let x = min(left, wa - 16)
                var peak = SIMD16<UInt8>(repeating: 0)
                var sum = SIMD16<UInt16>(repeating: 0)
                var r = y
                let endR = y + rows
                while r < endR {
                    let u = load16(pa, r * sa + x)
                    let v = load16(pb, r * sb + x)
                    let hi = pointwiseMax(u, v)
                    let lo = pointwiseMin(u, v)
                    let d = hi &- lo
                    peak = pointwiseMax(peak, d)
                    sum &+= SIMD16<UInt16>(truncatingIfNeeded: d)
                    r += 1
                }
                if peak.max() > 24 || Int(sum.wrappedSum()) > sumLimit { return false }
                left += 16
            }
            y += block
        }
        return true
    }

    /// Returns true when the pair has real motion worth interpolating; false on scene cuts or verified static holds.
    static func shouldInterpolate(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        guard let m = pairMetrics(a, b) else { return true }
        if m.yDiff > 36.0 || m.cDiff > 20.0 || (m.yDiff + m.cDiff > 18.0 && m.histDiff > 0.4) {
            return false
        }
        if m.yDiff < 0.9 && m.cDiff < 0.7 {
            guard CVPixelBufferLockBaseAddress(a, .readOnly) == kCVReturnSuccess else { return true }
            defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
            guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return true }
            defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
            if quietPlane(a, b, plane: 0) && quietPlane(a, b, plane: 1) {
                return false
            }
        }
        return true
    }

    private static func planeAverages(_ buffer: CVPixelBuffer) -> (y: Double, cb: Double, cr: Double)? {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let py = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let sy = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        var ySum = 0, yCount = 0
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                ySum += Int(py[y * sy + x])
                yCount += 1
                x += 16
            }
            y += 16
        }
        let meanY = yCount > 0 ? Double(ySum) / Double(yCount) : 0
        var meanCb = 128.0, meanCr = 128.0
        if CVPixelBufferGetPlaneCount(buffer) >= 2,
           let pc = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self) {
            let sc = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let cw = CVPixelBufferGetWidthOfPlane(buffer, 1)
            let ch = CVPixelBufferGetHeightOfPlane(buffer, 1)
            var cbSum = 0, crSum = 0, cCount = 0
            var cy = 0
            while cy < ch {
                var cx = 0
                while cx < cw {
                    let off = cy * sc + cx * 2
                    cbSum += Int(pc[off])
                    crSum += Int(pc[off + 1])
                    cCount += 1
                    cx += 8
                }
                cy += 8
            }
            if cCount > 0 {
                meanCb = Double(cbSum) / Double(cCount)
                meanCr = Double(crSum) / Double(cCount)
            }
        }
        return (meanY, meanCb, meanCr)
    }

    /// Rejects corrupt black or chroma-shifted FRC groups while allowing genuinely dark scenes.
    static func plausibleGroup(_ outputs: [CVPixelBuffer], _ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        guard let ma = planeAverages(a), let mb = planeAverages(b) else { return true }
        let yLo = min(ma.y, mb.y) - 24.0, yHi = max(ma.y, mb.y) + 24.0
        let cbLo = min(ma.cb, mb.cb) - 18.0, cbHi = max(ma.cb, mb.cb) + 18.0
        let crLo = min(ma.cr, mb.cr) - 18.0, crHi = max(ma.cr, mb.cr) + 18.0
        for out in outputs {
            guard let mo = planeAverages(out) else { return false }
            if mo.y < yLo || mo.y > yHi || mo.cb < cbLo || mo.cb > cbHi || mo.cr < crLo || mo.cr > crHi {
                return false
            }
        }
        return true
    }

    /// 5-pair sliding lookahead window that holds isolated weak/dark cuts surrounded by two continuous pairs on each side.
    struct TemporalWindow {
        private struct Entry {
            let sample: CMSampleBuffer
            let pts: Double
            var rejected = false
        }

        private var buffer: [Entry] = []
        private var current = -1
        private var eof = false

        init() {}

        mutating func rejectCurrent() {
            guard current >= 0, current < buffer.count else { return }
            buffer[current].rejected = true
        }

        mutating func next(_ read: () -> CMSampleBuffer?) -> (CMSampleBuffer, Bool?)? {
            current += 1
            while !eof && buffer.count < current + 3 {
                if let sample = read() {
                    let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                    buffer.append(Entry(sample: sample, pts: pts))
                } else {
                    eof = true
                }
            }
            guard current < buffer.count else { return nil }
            let cur = buffer[current]
            let motion: Bool?
            if current == 0 || buffer[current - 1].rejected {
                motion = nil
            } else if let prevPB = CMSampleBufferGetImageBuffer(buffer[current - 1].sample),
                      let curPB = CMSampleBufferGetImageBuffer(cur.sample) {
                motion = evaluate(at: current, prevPB: prevPB, curPB: curPB)
            } else {
                motion = nil
            }
            if current > 3 {
                let drop = current - 3
                buffer.removeFirst(drop)
                current -= drop
            }
            return (cur.sample, motion)
        }

        private func evaluate(at idx: Int, prevPB: CVPixelBuffer, curPB: CVPixelBuffer) -> Bool {
            guard PreInterpWorker.shouldInterpolate(prevPB, curPB) else { return false }
            guard idx >= 3, idx + 2 < buffer.count else { return true }
            for k in (idx - 3)...(idx + 2) where buffer[k].rejected { return true }
            let dt = buffer[idx].pts - buffer[idx - 1].pts
            guard dt.isFinite, dt > 0, dt <= 0.5 else { return true }
            for k in [idx - 2, idx - 1, idx + 1, idx + 2] {
                let step = buffer[k].pts - buffer[k - 1].pts
                guard step.isFinite, step > 0, step <= 0.5, step <= dt * 1.5, dt <= step * 1.5 else { return true }
            }
            guard let cand = PreInterpWorker.pairMetrics(prevPB, curPB) else { return true }
            let candDiff = cand.yDiff + cand.cDiff
            guard cand.yDiff >= 8.0 || candDiff >= 8.0 else { return true }
            let quietThreshold = max(2.5, candDiff * 0.25)
            for k in [idx - 2, idx - 1, idx + 1, idx + 2] {
                guard let a = CMSampleBufferGetImageBuffer(buffer[k - 1].sample),
                      let b = CMSampleBufferGetImageBuffer(buffer[k].sample),
                      let m = PreInterpWorker.pairMetrics(a, b) else { return true }
                if m.yDiff + m.cDiff > quietThreshold { return true }
            }
            return false
        }
    }
}
