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
            do {
                try await runProcess(
                    executable: ffmpeg,
                    arguments: ["-y", "-i", downloadedURL.path, "-map", "0:v:0", "-map", "0:a:0?", "-c", "copy", tmpMP4.path]
                )
            } catch {
                try Task.checkCancellation()
                // Fallback when audio stream codec cannot be muxed into MP4 container (e.g. FLAC/PCM); remux audio from original in Stage D.
                try? fm.removeItem(at: tmpMP4)
                try await runProcess(
                    executable: ffmpeg,
                    arguments: ["-y", "-i", downloadedURL.path, "-map", "0:v:0", "-an", "-c:v", "copy", tmpMP4.path]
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

        final class Box: @unchecked Sendable {
            var session: URLSession?
            var task: URLSessionDownloadTask?
        }
        let box = Box()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(URL, String?), Error>) in
                let delegate = DownloadDelegate(destURL: destURL, onProgress: onProgress, continuation: cont)
                let cfg = URLSessionConfiguration.default
                cfg.timeoutIntervalForRequest = 60
                cfg.timeoutIntervalForResource = 60 * 60 * 6
                let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
                let task = session.downloadTask(with: req)
                box.session = session
                box.task = task
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
            box.session?.invalidateAndCancel()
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
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
            p.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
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
        }
        let box = ProcBox()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = arguments
                let errPipe = Pipe()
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

                proc.terminationHandler = { finishedProc in
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    box.lock.lock()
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
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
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

        // Configure VTFrameProcessor
        let useLowLatency = (targetFps == 48)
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
        var anchorPTS: Double = 0
        var nextGridIndex: Int64 = 0
        var lastWrittenPTS = CMTime(value: -1, timescale: 90000)
        let frameInterval = 1.0 / Double(targetFps)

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
            guard let sa = convertIfNeeded(a, acceptedFormats: srcFormats, fallbackPool: srcPool),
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
                    submissionMode: .sequential,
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
            return results
        }

        while let sample = videoOut.copyNextSampleBuffer() {
            if isCancelled() {
                reader.cancelReading()
                writer.cancelWriting()
                audioGroup.wait()
                throw CancellationError()
            }
            guard let curBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let curPTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
            guard curPTS.isFinite else { continue }

            guard let prev = prevBuffer else {
                prevBuffer = curBuffer
                prevPTS = curPTS
                anchorPTS = curPTS
                nextGridIndex = 0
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
                continue
            }

            let ratio = dt / frameInterval
            if ratio < 1.01 {
                if anchorPTS + Double(nextGridIndex) * frameInterval <= prevPTS + 1e-6 {
                    try writeFrame(prev, ptsSeconds: prevPTS)
                }
                prevBuffer = curBuffer
                prevPTS = curPTS
                anchorPTS = curPTS
                nextGridIndex = 0
                continue
            }

            var slotTimes: [Double] = []
            var slotSource: [CVPixelBuffer?] = []
            var synthPhases: [Float] = []
            var sceneChecked = false
            var isCut = false

            while slotTimes.count < 16 {
                let t = anchorPTS + Double(nextGridIndex) * frameInterval
                let ph = (t - prevPTS) / dt
                if ph >= 0.98 { break }
                nextGridIndex += 1
                if ph < -0.02 { continue }
                if ph <= 0.02 {
                    slotTimes.append(t)
                    slotSource.append(prev)
                    continue
                }
                if !sceneChecked {
                    isCut = detectSceneCut(prev, curBuffer)
                    sceneChecked = true
                }
                if isCut {
                    slotTimes.append(t)
                    slotSource.append(ph < 0.5 ? prev : curBuffer)
                } else {
                    slotTimes.append(t)
                    slotSource.append(nil)
                    synthPhases.append(Float(ph))
                }
            }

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
                    let ph = synthIdx < synthPhases.count ? synthPhases[synthIdx] : 0.5
                    try writeFrame(ph < 0.5 ? prev : curBuffer, ptsSeconds: slotTimes[i])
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
            if anchorPTS + Double(nextGridIndex) * frameInterval <= prevPTS + 1e-6 {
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

    /// Sparse-grid Y + CbCr scene-cut detection on 420YpCbCr8BiPlanarVideoRange buffers.
    private static func detectSceneCut(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(a, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }

        guard let ya = CVPixelBufferGetBaseAddressOfPlane(a, 0)?.assumingMemoryBound(to: UInt8.self),
              let yb = CVPixelBufferGetBaseAddressOfPlane(b, 0)?.assumingMemoryBound(to: UInt8.self) else {
            return false
        }
        let sa = CVPixelBufferGetBytesPerRowOfPlane(a, 0)
        let sb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        let w = CVPixelBufferGetWidthOfPlane(a, 0)
        let h = CVPixelBufferGetHeightOfPlane(a, 0)

        var ySum = 0
        var yCount = 0
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                ySum += abs(Int(ya[y * sa + x]) - Int(yb[y * sb + x]))
                yCount += 1
                x += 16
            }
            y += 16
        }
        let meanY = yCount > 0 ? Double(ySum) / Double(yCount) : 0
        if meanY > 36.0 { return true }

        guard CVPixelBufferGetPlaneCount(a) >= 2, CVPixelBufferGetPlaneCount(b) >= 2,
              let ca = CVPixelBufferGetBaseAddressOfPlane(a, 1)?.assumingMemoryBound(to: UInt8.self),
              let cb = CVPixelBufferGetBaseAddressOfPlane(b, 1)?.assumingMemoryBound(to: UInt8.self) else {
            return false
        }
        let csa = CVPixelBufferGetBytesPerRowOfPlane(a, 1)
        let csb = CVPixelBufferGetBytesPerRowOfPlane(b, 1)
        let cw = CVPixelBufferGetWidthOfPlane(a, 1)
        let ch = CVPixelBufferGetHeightOfPlane(a, 1)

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
        let meanC = cCount > 0 ? Double(cSum) / Double(cCount) : 0
        return meanC > 20.0
    }
}
