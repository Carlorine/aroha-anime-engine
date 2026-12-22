// Run from aroha-v2 on a VideoToolbox-capable Mac with ffmpeg and ffprobe on PATH:
// swiftc -O Sources/ArohaPlugins/Video/PreInterpWorker.swift Tools/PreInterpRegression.swift -o /tmp/check-preinterp
// /tmp/check-preinterp
import Foundation
import CoreVideo
import CoreMedia

@main
struct PreInterpRegression {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func run(_ args: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure(description: "Failed: \(args)") }
        return data
    }

    // Decode against the container clock, including any leading delay.
    static func toneEdges(_ url: URL) throws -> [Int] {
        let samples = try run(["ffmpeg", "-v", "error", "-i", url.path, "-map", "0:a:0",
                               "-af", "aresample=48000:first_pts=0", "-f", "u8", "-"])
        let audible = { (s: UInt8) in abs(Int(s) - 128) > 8 }
        guard let first = samples.firstIndex(where: audible), let last = samples.lastIndex(where: audible) else {
            throw Failure(description: "Missing audio tones")
        }
        return [first, last]
    }

    // Sparse samples miss these changes completely, including the last partial block.
    static func checkDrawings() throws {
        func drawing(_ plane: Int = 0, _ delta: Int = 0, y: Int32 = 128, uv: Int32 = 128) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(nil, 130, 98, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                      nil, &buffer) == kCVReturnSuccess, let buffer,
                  CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
                throw Failure(description: "Cannot make NV12 test drawing")
            }
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            for p in 0...1 {
                let bytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, p)
                let rows = CVPixelBufferGetHeightOfPlane(buffer, p)
                let base = CVPixelBufferGetBaseAddressOfPlane(buffer, p)!
                memset(base, p == 0 ? y : uv, bytes * rows)
                if p == plane, delta != 0 {
                    base.storeBytes(of: UInt8(128 + delta), toByteOffset: (rows - 1) * bytes + 129, as: UInt8.self)
                }
            }
            return buffer
        }
        let still = try drawing()
        for (plane, delta, expectMotion) in [(0, 0, false), (0, 1, false), (0, 60, true), (1, 60, true)] {
            let other = try drawing(plane, delta)
            if PreInterpWorker.shouldInterpolate(still, other) != expectMotion {
                throw Failure(description: "Incorrect motion decision: plane \(plane), delta \(delta)")
            }
        }

        let black = try drawing(y: 16)
        let tinted = try drawing(uv: 200)
        let bright = try drawing(y: 190)
        guard PreInterpWorker.plausibleGroup([still, bright], still, bright),
              PreInterpWorker.plausibleGroup([black], black, black),
              !PreInterpWorker.plausibleGroup([still, black], still, bright),
              !PreInterpWorker.plausibleGroup([tinted, still], still, bright) else {
            throw Failure(description: "Incorrect decision on a real black scene or a corrupt FRC group")
        }

        // A weak cut normally passes the single-pair check. Hold only when
        // isolated, with two continuous pairs on either side.
        func center(_ levels: [Int32], gap: Bool = false, reject: Bool = false) throws -> Bool? {
            var frames = try levels.enumerated().map { index, value in
                let buffer = try drawing(y: value)
                let format = try CMVideoFormatDescription(imageBuffer: buffer)
                let tick = Int64(index + (gap && index >= 4 ? 5 : 0))
                let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 24),
                                                presentationTimeStamp: CMTime(value: tick, timescale: 24),
                                                decodeTimeStamp: .invalid)
                return try CMSampleBuffer(imageBuffer: buffer, formatDescription: format, sampleTiming: timing)
            }
            var window = PreInterpWorker.TemporalWindow()
            var decisions: [Bool?] = []
            while let (_, motion) = window.next({ frames.isEmpty ? nil : frames.removeFirst() }) {
                if reject, decisions.count == 2 { window.rejectCurrent() }
                decisions.append(motion)
            }
            guard decisions.count == levels.count else { throw Failure(description: "Window lost tail frames") }
            return decisions[3]
        }
        let cut: [Int32] = [24, 24, 24, 36, 36, 36]
        guard try center(cut) == false, try center([24, 24, 24, 36, 40, 44]) == true,
              try center(Array(cut.dropLast())) == true, try center(cut, gap: true) == true,
              try center(cut, reject: true) == nil else {
            throw Failure(description: "Incorrect temporal decision across motion, gap, rejected sample or EOF")
        }
        print("PASS: local luma/chroma, FRC group guard, dark cut, motion, gap, rejected sample, EOF")
    }

    static func checkTiming(in dir: URL) async throws {
        func render(_ name: String, rate: Int, filter: String, target: Int) async throws -> URL {
            let src = dir.appendingPathComponent("\(name).mp4")
            _ = try run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
                         "testsrc2=size=1280x720:rate=\(rate):duration=1", "-vf", filter,
                         "-enc_time_base:v", "1/24000", "-fps_mode", "passthrough",
                         "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", src.path])
            return try await PreInterpWorker.process(
                sourceURL: src, headers: [:], targetFps: target, workDir: dir.appendingPathComponent("work"),
                outputDir: dir, fileStem: "\(name)-out", onProgress: { _, _ in })
        }

        // Adjacent source times jitter by ±1 ms. Both sides of a pair used to skip the same output slot.
        let jitter = try await render("jitter", rate: 24,
            filter: #"settb=1/24000,setpts=PTS+24*eq(N\,5)-24*eq(N\,6)"#, target: 48)
        let times = try run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                             "frame=pts_time", "-of", "default=nw=1:nk=1", jitter.path])
        let pts = String(decoding: times, as: UTF8.self).split(separator: "\n").compactMap { Double($0) }
        let maxGap = zip(pts, pts.dropFirst()).map { $1 - $0 }.max() ?? 0
        guard pts.count == 48, maxGap < 0.025 else {
            throw Failure(description: "Uneven 48 fps output: \(pts.count) frames, max gap \(maxGap)s")
        }

        // Extend the penultimate frame from 40 to 200 ms. The final frame must still last only 40 ms.
        let vfr = try await render("vfr", rate: 25, filter: #"setpts=PTS+4*gte(N\,24)"#, target: 60)
        let duration = try run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                                "stream=duration", "-of", "default=nw=1:nk=1", vfr.path])
        let seconds = Double(String(decoding: duration, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        guard let seconds, abs(seconds - 1.16) <= 1.0 / 60 else {
            throw Failure(description: "Wrong VFR video duration: \(seconds ?? -1)s, expected 1.16s ± one frame")
        }
        print("PASS: 48 frames, max gap \(maxGap)s, VFR duration \(seconds)s")
    }

    static func check() async throws {
        try checkDrawings()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("source.mp4")
        // Leave the right quarter moving on both sides of each cut. Only the last source frame is gray.
        let video = "testsrc2=size=1280x720:rate=24000/1001:duration=1.001,"
            + "drawbox=w=960:h=ih:c=black:t=fill,"
            + "drawbox=w=960:h=ih:c=white:t=fill:enable='between(n,6,11)+gte(n,18)',"
            + "drawbox=w=960:h=ih:c=gray:t=fill:enable='eq(n,23)'"
        let audio = "sine=frequency=880:sample_rate=48000:duration=1.001,"
            + "volume='between(t,0.1,0.2)+between(t,0.8,0.9)':eval=frame"
        _ = try run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", video, "-f", "lavfi", "-i", audio,
                     "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", src.path])
        let out = try await PreInterpWorker.process(
            sourceURL: src, headers: [:], targetFps: 60, workDir: dir.appendingPathComponent("work"),
            outputDir: dir, fileStem: "result", onProgress: { _, _ in })

        let times = try run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                             "frame=pts_time", "-of", "default=nw=1:nk=1", out.path])
        let pts = String(decoding: times, as: UTF8.self).split(separator: "\n").compactMap { Double($0) }
        let levels = try run(["ffmpeg", "-v", "error", "-i", out.path, "-vf", "crop=512:400:128:120,scale=1:1",
                              "-fps_mode", "passthrough", "-pix_fmt", "gray", "-f", "rawvideo", "-"])
        guard pts.count == levels.count else { throw Failure(description: "Frame/PTS count mismatch") }
        var failures: [String] = []
        for (i, t) in pts.enumerated() {
            if abs(t - Double(i) / 60) >= 0.001 { failures.append("Bad PTS at \(i): \(t)") }
            // A cut may move by up to half a frame when rounded onto the 60 Hz grid.
            let n = Int((t + 0.5 / 60) * 24000 / 1001)
            let expected = n >= 23 ? 128 : (n / 6).isMultiple(of: 2) ? 0 : 255
            if abs(Int(levels[i]) - expected) > 12 {
                failures.append("Cut artifact at \(t)s: expected gray level \(expected), got \(levels[i])")
            }
        }
        if !(0.98..<1.002).contains(pts.last ?? -1) {
            failures.append("Missing final gray frame or bad end PTS: \(pts.last ?? -1)")
        }
        let shifts = try zip(toneEdges(out), toneEdges(src)).map { $0 - $1 }
        if shifts.contains(where: { abs($0) > 240 }) {
            failures.append("Audio drift exceeds 5 ms: \(shifts) samples")
        }
        guard failures.isEmpty else { throw Failure(description: failures.joined(separator: "\n")) }
        print("PASS: \(pts.count) frames, 4 clean cuts, final gray frame, audio shifts \(shifts) samples at 48 kHz")
        try await checkTiming(in: dir)
    }

    static func main() async {
        do { try await check() }
        catch { print("FAIL: \(error)"); exit(1) }
    }
}
