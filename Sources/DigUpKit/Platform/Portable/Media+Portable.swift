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
        #if os(Windows)
        let chosen = environment.first { $0.key.uppercased() == "DIGUP_FFMPEG" && !$0.value.isEmpty }?.value
        #else
        let chosen = environment["DIGUP_FFMPEG"]
        #endif
        if var folder = chosen?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty {
            if folder.hasPrefix("\"") { folder.removeFirst() }
            if folder.hasSuffix("\"") { folder.removeLast() }
            while folder.count > 1, folder.hasSuffix("/") || folder.hasSuffix("\\") {
                if folder.count == 3, folder.dropFirst().hasPrefix(":\\") || folder.dropFirst().hasPrefix(":/") { break }
                folder.removeLast()
            }
            if !folder.isEmpty { folders.append(folder) }
        }
        if let executable = Bundle.main.executableURL { folders.append(executable.deletingLastPathComponent().path) }
        let binary = FileSystem.program(name)
        for folder in folders {
            let joiner = folder.hasSuffix("/") || folder.hasSuffix("\\") ? "" : "/"
            let candidate = "\(folder)\(joiner)\(binary)"
            if FileSystem.isExecutableRegularFile(atPath: candidate) { return candidate }
        }
        return FileSystem.executable(name)
    }

    private final class ActiveProcess: @unchecked Sendable {
        let process: Process
        let pid: Int32
        #if os(Windows)
        private let job: IntelNPU.ProcessJob
        private let jobLock = NSLock()
        private var exited = false
        #endif
        var reaped = false
        init(_ process: Process) {
            self.process = process
            self.pid = process.processIdentifier
            #if os(Windows)
            self.job = IntelNPU.ProcessJob(pid: process.processIdentifier)
            #endif
        }

        #if os(Windows)
        func terminateJob() {
            jobLock.withLock {
                guard !exited else { return }
                job.terminate()
            }
        }

        func finishJob() {
            jobLock.withLock {
                exited = true
                job.close()
            }
        }
        #endif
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
        for entry in running {
            entry.terminateJob()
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
        entry.terminateJob()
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
                #if !os(Windows)
                if !aborted {
                    let exited = DispatchSemaphore(value: 0)
                    DispatchQueue.global(qos: .utility).async {
                        entry.process.waitUntilExit()
                        exited.signal()
                    }
                    if exited.wait(timeout: .now() + .milliseconds(200)) == .timedOut {
                        stopChild(entry, force: true)
                        exited.wait()
                    }
                } else {
                    process.waitUntilExit()
                }
                #else
                process.waitUntilExit()
                #endif
            }
            #if os(Windows)
            entry.finishJob()
            #endif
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
        #if os(Windows)
        entry.finishJob()
        #endif
        activeLock.withLock {
            entry.reaped = true
            activeProcesses.removeAll { $0 === entry }
        }
        guard process.terminationStatus == 0 else {
            throw ExtractError.unreadable("\((tool as NSString).lastPathComponent) failed (\(process.terminationStatus))")
        }
    }

    static let maxOutputBytes = 4 << 20

    /// The whole standard output, as text, capped at 4 MB.
    static func output(_ tool: String?, _ arguments: [String]) throws -> String {
        var data = Data()
        try run(tool, arguments) { chunk in
            if data.count + chunk.count > maxOutputBytes {
                let name = ((tool ?? "ffmpeg") as NSString).lastPathComponent
                throw ExtractError.unreadable("\(name) output too large")
            }
            data.append(chunk)
        }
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

    /// Parses a Matroska/WebM `HH:MM:SS.fffffffff` tag duration into seconds.
    private static func parseTagDuration(_ value: Substring) -> Double? {
        let parts = value.split(separator: ":")
        guard parts.count == 3,
              let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]),
              h.isFinite, m.isFinite, s.isFinite else { return nil }
        let total = h * 3600 + m * 60 + s
        return total.isFinite && total > 0 ? total : nil
    }

    /// Fetches duration and stream kinds in one `ffprobe` call, ignoring attached-pic album art and falling back to
    /// stream durations when container format duration is `N/A` (common in WebM/MKV/OBS recordings).
    static func probe(of url: URL) -> Probe {
        let fileInfo = FileSystem.info(of: url.path)
        if let info = fileInfo, let cached = probeCache.lookup(url.path, size: info.size, mtime: info.mtime) {
            return cached
        }
        guard let text = try? FFmpeg.output(
            FFmpeg.ffprobe,
            ["-v", "error", "-show_entries",
             "format=duration:stream=codec_type,duration:stream_disposition=attached_pic:stream_tags=DURATION",
             "-of", "default=noprint_wrappers=0", url.path]
        ) else {
            return Probe(duration: nil, audio: false, video: false)
        }
        let result = parseProbeOutput(text)
        if let info = fileInfo { probeCache.store(url.path, size: info.size, mtime: info.mtime, probe: result) }
        return result
    }

    static func parseProbeOutput(_ text: String) -> Probe {
        var formatDuration: Double?
        var maxStreamDuration: Double?
        var audio = false
        var video = false
        var inProgram = false
        var inStream = false
        var inFormat = false
        var streamType: String?
        var streamDuration: Double?
        var attachedPic = false
        func finishStream() {
            if !attachedPic {
                if streamType == "audio" { audio = true }
                else if streamType == "video" { video = true }
                if let d = streamDuration {
                    maxStreamDuration = max(maxStreamDuration ?? 0, d)
                }
            }
            streamType = nil
            streamDuration = nil
            attachedPic = false
        }
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            switch line {
            case "[PROGRAM]": inProgram = true
            case "[/PROGRAM]": inProgram = false
            case "[STREAM]":
                if !inProgram {
                    inStream = true
                    streamType = nil
                    streamDuration = nil
                    attachedPic = false
                }
            case "[/STREAM]":
                if !inProgram, inStream {
                    finishStream()
                    inStream = false
                }
            case "[FORMAT]": inFormat = true
            case "[/FORMAT]": inFormat = false
            default:
                if inStream, !inProgram {
                    if line == "codec_type=audio" {
                        streamType = "audio"
                    } else if line == "codec_type=video" {
                        streamType = "video"
                    } else if line == "DISPOSITION:attached_pic=1" {
                        attachedPic = true
                    } else if line.hasPrefix("duration=") {
                        if let seconds = Double(line.dropFirst(9)), seconds.isFinite, seconds > 0 {
                            streamDuration = max(streamDuration ?? 0, seconds)
                        }
                    } else if line.hasPrefix("TAG:DURATION="), streamDuration == nil {
                        if let seconds = parseTagDuration(line.dropFirst(13)) {
                            streamDuration = seconds
                        }
                    }
                } else if inFormat {
                    if line.hasPrefix("duration="), formatDuration == nil {
                        if let seconds = Double(line.dropFirst(9)), seconds.isFinite, seconds > 0 {
                            formatDuration = seconds
                        }
                    }
                }
            }
        }
        return Probe(duration: formatDuration ?? maxStreamDuration, audio: audio, video: video)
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
        guard window.isFinite, window > 0, hop.isFinite, hop > 0 else { return ([], 0) }
        guard FFmpeg.ffmpeg != nil, FFmpeg.ffprobe != nil else {
            throw ExtractError.unreadable("ffmpeg isn't installed (audio and video need it)")
        }
        let probed = MediaInfo.probe(of: url)
        guard probed.audio else { return ([], 0) }
        let duration = probed.duration ?? 0
        let windowSamples = max(1, Int(window * sampleRate)), hopSamples = max(1, Int(hop * sampleRate))
        let minSamples = minimum.isFinite && minimum > 0 ? Int(minimum * sampleRate) : 0
        var buffer: [Int16] = []
        var offset = 0   // sample index of buffer[0] in the file
        var skipSamples = 0
        var pieces: [MediaPiece] = []
        func emit(_ count: Int) throws {
            let slice = buffer[0..<count]
            guard hasAudibleEnergy(slice) else { return }   // silence or DC bias isn't worth a vector
            let out = folder.appendingPathComponent(UUID().uuidString + ".wav")
            try writeWAV(slice, to: out)
            pieces.append(MediaPiece(path: out.path, start: Double(offset) / sampleRate,
                                     end: Double(offset + count) / sampleRate))
        }
        var odd: UInt8?   // a byte left over when a read ends mid-sample
        try FFmpeg.run(FFmpeg.ffmpeg, ["-v", "error", "-nostdin", "-i", url.path, "-vn", "-ac", "1", "-ar",
                                       "\(Int(sampleRate))", "-f", "s16le", "-"]) { data in
            guard !data.isEmpty else { return }
            data.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                let totalBytes = raw.count
                var pos = 0
                if let first = odd {
                    odd = nil
                    let sample = Int16(bitPattern: UInt16(first) | UInt16(base[0]) << 8)
                    if skipSamples > 0 {
                        skipSamples -= 1
                    } else {
                        buffer.append(sample)
                    }
                    pos = 1
                }
                let remainingBytes = totalBytes - pos
                let fullSamples = remainingBytes / 2
                if remainingBytes % 2 == 1 { odd = base[totalBytes - 1] }
                if fullSamples > 0 {
                    if skipSamples >= fullSamples {
                        skipSamples -= fullSamples
                    } else {
                        let startSample = skipSamples
                        skipSamples = 0
                        let take = fullSamples - startSample
                        let oldCount = buffer.count
                        #if _endian(little)
                        buffer.append(contentsOf: repeatElement(Int16(0), count: take))
                        buffer.withUnsafeMutableBytes { dst in
                            if let dstBase = dst.baseAddress {
                                dstBase.advanced(by: oldCount * 2).copyMemory(
                                    from: base.advanced(by: pos + startSample * 2),
                                    byteCount: take * 2
                                )
                            }
                        }
                        #else
                        buffer.reserveCapacity(oldCount + take)
                        var b = pos + startSample * 2
                        for _ in 0..<take {
                            buffer.append(Int16(bitPattern: UInt16(base[b]) | UInt16(base[b + 1]) << 8))
                            b += 2
                        }
                        #endif
                    }
                }
            }
            while buffer.count >= windowSamples {
                try emit(windowSamples)
                offset += hopSamples
                if hopSamples <= buffer.count {
                    buffer.removeFirst(hopSamples)
                } else {
                    skipSamples = hopSamples - buffer.count
                    buffer.removeAll(keepingCapacity: true)
                }
            }
        }
        // The tail: new audio beyond the previous window's overlap, or the whole file if it was shorter than a window.
        let alreadyCovered = offset == 0 ? 0 : max(0, windowSamples - hopSamples)
        if buffer.count - alreadyCovered >= minSamples { try emit(buffer.count) }
        let decodedSamples = max(0, offset - skipSamples + buffer.count)
        return (pieces, duration > 0 ? duration : Double(decodedSamples) / sampleRate)
    }
}

extension VideoExtractor {
    /// Samples a frame every `interval` seconds through ffmpeg and keeps one per shot: a frame that looks like the
    /// previous kept one (8×8 average hash within 4 bits) only extends it.
    static func keyframes(of url: URL, every interval: Double, maxPixel: Int, maxFrames: Int = 1200, to folder: URL)
        async throws -> (frames: [MediaPiece], duration: Double, hasAudio: Bool) {
        guard interval.isFinite, interval > 0, maxFrames > 0, maxPixel > 0 else { return ([], 0, false) }
        guard FFmpeg.ffmpeg != nil, FFmpeg.ffprobe != nil else {
            throw ExtractError.unreadable("ffmpeg isn't installed (audio and video need it)")
        }
        let probed = MediaInfo.probe(of: url)
        let duration = probed.duration ?? 0
        guard duration > 0, probed.video else { return ([], duration, probed.audio) }
        let step = max(interval, duration / Double(maxFrames))
        let first = min(0.5, duration / 2)
        let prefix = "frame-\(UUID().uuidString)-"
        let filter = "fps=fps=\(1 / step):start_time=\(first):round=up:eof_action=pass,"
            + "scale='min(iw,\(maxPixel))':'min(ih,\(maxPixel))':force_original_aspect_ratio=decrease"
        // Escape `%` in tempdir paths so ffmpeg's image2 muxer doesn't misinterpret them as printf format specs.
        let escapedFolder = folder.path.replacingOccurrences(of: "%", with: "%%")
        let sep = escapedFolder.hasSuffix("/") || escapedFolder.hasSuffix("\\") ? "" : "/"
        let outputPattern = escapedFolder + sep + prefix + "%06d.jpg"
        func extract(keyframesOnly: Bool) throws -> [String] {
            for existing in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                where existing.hasPrefix(prefix) {
                try? FileManager.default.removeItem(atPath: folder.appendingPathComponent(existing).path)
            }
            var args = ["-v", "error", "-nostdin"]
            if keyframesOnly { args += ["-discard", "nokey"] }
            args += ["-i", url.path, "-an", "-sn", "-dn", "-vf", filter,
                     "-frames:v", "\(maxFrames + 1)", "-q:v", "3", "-f", "image2", outputPattern]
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
        for index in frames.indices.dropLast() {
            frames[index].end = max(frames[index].start, frames[index + 1].start)
        }
        return (frames, duration, probed.audio)
    }

    /// The frame shown at `seconds`, its long side at most `pixels`, as a JPEG for a preview.
    static func frame(at seconds: Double, of url: URL, pixels: Int, to out: URL) async throws {
        guard FFmpeg.ffmpeg != nil else {
            throw ExtractError.unreadable("ffmpeg isn't installed (audio and video need it)")
        }
        let duration = MediaInfo.probe(of: url).duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let requested = seconds.isFinite ? max(0, seconds) : 0
        let at = duration.map { min(requested, max(0, $0 - 0.1)) } ?? requested
        let side = max(1, pixels)
        let rest = ["-an", "-sn", "-dn", "-frames:v", "1", "-vf",
                    "scale='min(iw,\(side))':'min(ih,\(side))':force_original_aspect_ratio=decrease",
                    "-q:v", "3", "-f", "image2", "-update", "1", "-y", out.path]
        let isTS = Rules.isMPEGTransportStream(url)
        func hasOutput() -> Bool {
            FileSystem.info(of: out.path).map { $0.isRegular && $0.size > 0 } ?? false
        }
        // Seeking before reading starts at the keyframe before the moment and decodes on to it: quick at any length. An
        // MPEG-TS has no index, so its seek lands on the moment itself, and nothing decodes until the next keyframe (a
        // later frame is written, or none): seek to a while before and read on. ffmpeg may then exit with an error for
        // the frames it couldn't decode on the way, though the frame it wrote is the right one.
        func fastSeek(_ target: Double) {
            try? FileManager.default.removeItem(at: out)
            let lead = isTS ? min(target, 12) : 0   // x264 keeps up to 250 frames between keyframes
            try? FFmpeg.run(FFmpeg.ffmpeg, ["-v", "error", "-nostdin", "-ss", String(target - lead), "-i", url.path]
                                           + (lead > 0 ? ["-ss", String(lead)] : []) + rest) { _ in }
        }
        fastSeek(at)
        // Low-fps videos (e.g. 1–5 fps) often have their final frame PTS before `duration - 0.1`; when seeking near
        // EOF, step back via fast seeks before falling back to a full-file scan from the start.
        if !hasOutput(), let dur = duration, at > max(0, dur - 1.0) {
            for backoff in [1.0, 5.0, dur] {
                let candidate = max(0, dur - backoff)
                if candidate < at {
                    fastSeek(candidate)
                    if hasOutput() { break }
                }
            }
        }
        if !hasOutput() {
            try? FileManager.default.removeItem(at: out)
            // Nothing written: read from the start to the moment.
            let fallbackAt = duration.map { min(at, max(0, $0 - 1.0)) } ?? at
            try FFmpeg.run(FFmpeg.ffmpeg, ["-v", "error", "-nostdin", "-i", url.path, "-ss", String(fallbackAt)] + rest) { _ in }
        }
        guard hasOutput() else {
            try? FileManager.default.removeItem(at: out)
            throw ExtractError.unreadable("no frame at \(seconds) s")
        }
    }
}
#endif
