// Audio and video without AVFoundation (Linux, Windows): ffmpeg decodes, ffprobe measures. They're looked for beside
// the helper, in $DIGUP_FFMPEG, then on PATH.
#if !canImport(AVFoundation)
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

enum FFmpeg {
    static let ffmpeg = find("ffmpeg")
    static let ffprobe = find("ffprobe")

    static func find(_ name: String) -> String? {
        let environment = ProcessInfo.processInfo.environment
        var folders: [String] = []
        if let chosen = environment["DIGUP_FFMPEG"], !chosen.isEmpty { folders.append(chosen) }
        if let executable = Bundle.main.executableURL { folders.append(executable.deletingLastPathComponent().path) }
        for folder in folders {
            let candidate = folder + "/" + FileSystem.program(name)
            if FileSystem.isExecutableRegularFile(atPath: candidate) { return candidate }
        }
        return FileSystem.executable(name)
    }

    private final class ActiveProcess: @unchecked Sendable {
        let process: Process
        let pid: Int32
        var reaped = false
        init(_ process: Process) {
            self.process = process
            self.pid = process.processIdentifier
        }
    }

    private static let activeLock = NSLock()
    nonisolated(unsafe) private static var activeProcesses: [ActiveProcess] = []
    nonisolated(unsafe) private static var terminationGeneration: UInt64 = 0

    /// Terminates any in-flight ffmpeg/ffprobe child process (e.g. when Watchdog stops a runaway video).
    static func terminateActive() {
        #if os(Windows)
        let running: [ActiveProcess] = activeLock.withLock {
            terminationGeneration &+= 1
            return activeProcesses.filter { !$0.reaped }
        }
        for entry in running where entry.process.isRunning {
            entry.process.terminate()
        }
        #else
        let pids: [pid_t] = activeLock.withLock {
            terminationGeneration &+= 1
            let live = activeProcesses.compactMap { entry -> pid_t? in
                guard !entry.reaped, entry.pid > 0 else { return nil }
                return pid_t(entry.pid)
            }
            for pid in live { _ = kill(pid, SIGTERM) }
            return live
        }
        guard !pids.isEmpty else { return }
        // Brief grace period before SIGKILL so Watchdog._exit never leaves a hung ffmpeg alive.
        let deadline = Date().addingTimeInterval(0.2)
        while Date() < deadline {
            let anyAlive = activeLock.withLock {
                activeProcesses.contains { !$0.reaped && pids.contains(pid_t($0.pid)) }
            }
            if !anyAlive { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
        activeLock.withLock {
            for entry in activeProcesses where !entry.reaped && entry.pid > 0 && pids.contains(pid_t(entry.pid)) {
                _ = kill(pid_t(entry.pid), SIGKILL)
            }
        }
        #endif
    }

    private static func stopChild(_ entry: ActiveProcess, force: Bool) {
        #if os(Windows)
        if entry.process.isRunning { entry.process.terminate() }
        #else
        if entry.pid > 0 {
            _ = kill(pid_t(entry.pid), force ? SIGKILL : SIGTERM)
        }
        #endif
    }

    /// Runs a tool and hands its standard output to `read` as it comes (a long decode never sits in memory whole).
    /// Throws when the tool is missing or fails.
    static func run(_ tool: String?, _ arguments: [String], read: (Data) throws -> Void) throws {
        guard let tool else { throw ExtractError.unreadable("ffmpeg isn't installed (audio and video need it)") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        #if os(Linux)
        var env = ProcessInfo.processInfo.environment
        if let appDir = env["APPDIR"], !appDir.isEmpty, !tool.hasPrefix(appDir) {
            if let ld = env["LD_LIBRARY_PATH"] {
                let kept = ld.split(separator: ":").filter { !$0.hasPrefix(appDir) }
                if kept.isEmpty { env.removeValue(forKey: "LD_LIBRARY_PATH") }
                else { env["LD_LIBRARY_PATH"] = kept.joined(separator: ":") }
            }
            process.environment = env
        }
        #endif
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let generation = activeLock.withLock { terminationGeneration }
        try process.run()
        let entry = ActiveProcess(process)
        let aborted: Bool = activeLock.withLock {
            if terminationGeneration != generation { return true }
            activeProcesses.append(entry)
            return false
        }
        let reader = output.fileHandleForReading
        var reaped = false
        defer {
            try? reader.close()
            if !reaped {
                stopChild(entry, force: aborted)
                process.waitUntilExit()
            }
            activeLock.withLock {
                entry.reaped = true
                activeProcesses.removeAll { $0 === entry }
            }
        }
        if aborted {
            throw ExtractError.unreadable("\((tool as NSString).lastPathComponent) terminated")
        }
        while true {
            guard let data = try reader.read(upToCount: 1 << 16), !data.isEmpty else { break }
            try read(data)
        }
        try? reader.close()
        process.waitUntilExit()
        reaped = true
        activeLock.withLock {
            entry.reaped = true
            activeProcesses.removeAll { $0 === entry }
        }
        guard process.terminationStatus == 0 else {
            throw ExtractError.unreadable("\((tool as NSString).lastPathComponent) failed (\(process.terminationStatus))")
        }
    }

    /// The whole standard output, as text.
    static func output(_ tool: String?, _ arguments: [String]) throws -> String {
        var data = Data()
        try run(tool, arguments) { data.append($0) }
        return String(decoding: data, as: UTF8.self)
    }
}

extension MediaInfo {
    struct Probe: Sendable {
        let duration: Double?
        let audio: Bool
        let video: Bool
    }

    private final class ProbeCache: @unchecked Sendable {
        private struct Cached {
            let path: String
            let size: Int64
            let mtime: Double
            let probe: Probe
        }
        private let lock = NSLock()
        private var last: Cached?

        func lookup(_ path: String, size: Int64, mtime: Double) -> Probe? {
            lock.withLock {
                guard let last, last.path == path, last.size == size, last.mtime == mtime else { return nil }
                return last.probe
            }
        }

        func store(_ path: String, size: Int64, mtime: Double, probe: Probe) {
            lock.withLock { last = Cached(path: path, size: size, mtime: mtime, probe: probe) }
        }
    }

    private static let probeCache = ProbeCache()

    /// Fetches duration and stream kinds in one `ffprobe` call, caching the most recent file so `VideoExtractor` and
    /// `AudioExtractor` don't probe the same video twice back-to-back.
    static func probe(of url: URL) -> Probe {
        let fileInfo = FileSystem.info(of: url.path)
        if let info = fileInfo, let cached = probeCache.lookup(url.path, size: info.size, mtime: info.mtime) {
            return cached
        }
        guard let text = try? FFmpeg.output(FFmpeg.ffprobe, ["-v", "error", "-show_entries",
                                                             "format=duration:stream=codec_type", "-of",
                                                             "default=noprint_wrappers=1", url.path])
        else { return Probe(duration: nil, audio: false, video: false) }
        var duration: Double?
        var audio = false
        var video = false
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "codec_type=audio" {
                audio = true
            } else if line == "codec_type=video" {
                video = true
            } else if line.hasPrefix("duration="), duration == nil {
                if let seconds = Double(line.dropFirst(9)), seconds.isFinite, seconds > 0 {
                    duration = seconds
                }
            }
        }
        let result = Probe(duration: duration, audio: audio, video: video)
        if let info = fileInfo { probeCache.store(url.path, size: info.size, mtime: info.mtime, probe: result) }
        return result
    }

    static func duration(of url: URL) -> Double? {
        probe(of: url).duration
    }

    /// Which kinds of streams the file has.
    static func streams(of url: URL) -> (audio: Bool, video: Bool) {
        let result = probe(of: url)
        return (result.audio, result.video)
    }
}

extension Estimator {
    static func duration(of path: String) -> Double {
        MediaInfo.duration(of: URL(fileURLWithPath: path)) ?? 0
    }
}

extension AudioExtractor {
    /// Decodes audio (a file, or a video's soundtrack) to 16 kHz mono through ffmpeg and writes `window`-second WAV
    /// pieces `hop` seconds apart, skipping silent ones; one model input ignores anything past 30 s, so windows stay
    /// ≤ 30 s. Streams: memory stays at one window, even for a 3-hour podcast.
    static func windows(of url: URL, window: Double, hop: Double, minimum: Double = 2, to folder: URL) async throws
        -> (pieces: [MediaPiece], duration: Double) {
        let probed = MediaInfo.probe(of: url)
        guard probed.audio else { return ([], 0) }
        let duration = probed.duration ?? 0
        let windowSamples = Int(window * sampleRate), hopSamples = Int(hop * sampleRate)
        var buffer: [Int16] = []
        var offset = 0   // sample index of buffer[0] in the file
        var pieces: [MediaPiece] = []
        func emit(_ count: Int) throws {
            let slice = buffer[0..<count]
            guard rms(slice) > 0.003 else { return }   // ≈ −50 dBFS: silence isn't worth a vector
            let out = folder.appendingPathComponent(UUID().uuidString + ".wav")
            try writeWAV(slice, to: out)
            pieces.append(MediaPiece(path: out.path, start: Double(offset) / sampleRate,
                                     end: Double(offset + count) / sampleRate))
        }
        var odd: UInt8?   // a byte left over when a read ends mid-sample
        try FFmpeg.run(FFmpeg.ffmpeg, ["-v", "error", "-nostdin", "-i", url.path, "-vn", "-ac", "1", "-ar",
                                       "\(Int(sampleRate))", "-f", "s16le", "-"]) { data in
            var bytes: [UInt8] = []
            bytes.reserveCapacity(data.count + 1)
            if let first = odd { bytes.append(first); odd = nil }
            bytes.append(contentsOf: data)
            if bytes.count % 2 == 1 { odd = bytes.removeLast() }
            buffer.reserveCapacity(buffer.count + bytes.count / 2)
            var i = 0
            while i + 1 < bytes.count {
                buffer.append(Int16(bitPattern: UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8))
                i += 2
            }
            while buffer.count >= windowSamples {
                try emit(windowSamples)
                buffer.removeFirst(hopSamples)
                offset += hopSamples
            }
        }
        // The tail: new audio beyond the previous window's overlap, or the whole file if it was shorter than a window.
        let alreadyCovered = offset == 0 ? 0 : windowSamples - hopSamples
        if buffer.count - alreadyCovered >= Int(minimum * sampleRate) { try emit(buffer.count) }
        return (pieces, duration > 0 ? duration : Double(offset + buffer.count) / sampleRate)
    }
}

extension VideoExtractor {
    /// Samples a frame every `interval` seconds through ffmpeg and keeps one per shot: a frame that looks like the
    /// previous kept one (8×8 average hash within 4 bits) only extends it.
    static func keyframes(of url: URL, every interval: Double, maxPixel: Int, maxFrames: Int = 1200, to folder: URL)
        async throws -> (frames: [MediaPiece], duration: Double, hasAudio: Bool) {
        let probed = MediaInfo.probe(of: url)
        let duration = probed.duration ?? 0
        guard duration > 0, probed.video else { return ([], duration, probed.audio) }
        let step = max(interval, duration / Double(maxFrames))
        let first = min(0.5, duration / 2)
        let prefix = "frame-\(UUID().uuidString)-"
        let filter = "fps=fps=\(1 / step):start_time=\(first):round=up:eof_action=pass,"
            + "scale='min(iw,\(maxPixel))':'min(ih,\(maxPixel))':force_original_aspect_ratio=decrease"
        let outputPattern = folder.appendingPathComponent(prefix + "%06d.jpg").path
        func extract(keyframesOnly: Bool) throws -> [String] {
            for existing in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                where existing.hasPrefix(prefix) {
                try? FileManager.default.removeItem(atPath: folder.appendingPathComponent(existing).path)
            }
            var args = ["-v", "error", "-nostdin"]
            if keyframesOnly { args += ["-discard", "nokey"] }
            args += ["-i", url.path, "-an", "-vf", filter, "-q:v", "3", "-f", "image2", outputPattern]
            try FFmpeg.run(FFmpeg.ffmpeg, args) { _ in }
            return try FileManager.default.contentsOfDirectory(atPath: folder.path)
                .filter { $0.hasPrefix(prefix) }.sorted()
        }
        // Decoding only demuxer-flagged keyframes skips P/B-frame software decoding (10–25× faster on 1080p/4K60
        // recordings, matching AVAssetImageGenerator's keyframe tolerance on macOS). Fall back to full decode if a
        // container/codec lacks keyframe flags or has sparse keyframes whose last keyframe stops well before duration.
        let fastNames = try? extract(keyframesOnly: true)
        let coverageMargin = min(max(step * 2, 10), duration * 0.4)
        let names: [String]
        if let fastNames, !fastNames.isEmpty,
           !(duration >= step * 3 && fastNames.count <= 1),
           first + Double(fastNames.count) * step >= duration - coverageMargin {
            names = fastNames
        } else {
            names = try extract(keyframesOnly: false)
        }
        var frames: [MediaPiece] = []
        var lastHash: UInt64?
        for (index, name) in names.enumerated() {
            let path = folder.appendingPathComponent(name).path
            let start = first + Double(index) * step
            guard start < duration else {   // fps can fill a slot past the end
                try? FileManager.default.removeItem(atPath: path)
                continue
            }
            if let image = RGBImage.load(path) {
                let hash = image.averageHash()
                if let lastHash, (hash ^ lastHash).nonzeroBitCount <= 4 {
                    try? FileManager.default.removeItem(atPath: path)
                    continue
                }
                lastHash = hash
            }
            frames.append(MediaPiece(path: path, start: start, end: duration))
        }
        // Each kept frame stands for the stretch until the next kept frame.
        for index in frames.indices.dropLast() { frames[index].end = frames[index + 1].start }
        return (frames, duration, probed.audio)
    }

    /// The frame shown at `seconds`, its long side at most `pixels`, as a JPEG for a preview.
    static func frame(at seconds: Double, of url: URL, pixels: Int, to out: URL) async throws {
        let at = seconds.isFinite ? max(0, seconds) : 0
        let side = max(1, pixels)
        let rest = ["-frames:v", "1", "-vf",
                    "scale='min(iw,\(side))':'min(ih,\(side))':force_original_aspect_ratio=decrease",
                    "-q:v", "3", "-y", out.path]
        try? FileManager.default.removeItem(at: out)
        func hasOutput() -> Bool {
            FileSystem.info(of: out.path).map { $0.isRegular && $0.size > 0 } ?? false
        }
        // Seeking before reading starts at the keyframe before the moment and decodes on to it: quick at any length. An
        // MPEG-TS has no index, so its seek lands on the moment itself, and nothing decodes until the next keyframe (a
        // later frame is written, or none): seek to a while before and read on. ffmpeg may then exit with an error for
        // the frames it couldn't decode on the way, though the frame it wrote is the right one.
        let lead = Rules.isMPEGTransportStream(url) ? min(at, 12) : 0   // x264 keeps up to 250 frames between keyframes
        try? FFmpeg.run(FFmpeg.ffmpeg, ["-v", "error", "-nostdin", "-ss", String(at - lead), "-i", url.path]
                                       + (lead > 0 ? ["-ss", String(lead)] : []) + rest) { _ in }
        if !hasOutput() {
            try? FileManager.default.removeItem(at: out)
            // Nothing written: read from the start to the moment.
            try FFmpeg.run(FFmpeg.ffmpeg, ["-v", "error", "-nostdin", "-i", url.path, "-ss", String(at)] + rest) { _ in }
        }
        guard hasOutput() else {
            try? FileManager.default.removeItem(at: out)
            throw ExtractError.unreadable("no frame at \(seconds) s")
        }
    }
}
#endif
