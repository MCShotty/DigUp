import Foundation

private final class ResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

/// Runs async AVFoundation work from the synchronous indexer (one thread on purpose: simple and easy to reason about).
func runBlocking<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        do { box.result = .success(try await operation()) } catch { box.result = .failure(error) }
        done.signal()
    }
    done.wait()
    return try box.result!.get()
}

/// A stretch of audio written to a temporary WAV for the model, or a video frame written to a JPEG.
struct MediaPiece: Sendable {
    let path: String
    let start: Double
    var end: Double
}

/// Audio for the model: 30 s windows of 16 kHz mono (`windows`: AVFoundation on macOS, ffmpeg elsewhere), written as WAV.
enum AudioExtractor {
    static let sampleRate = 16_000.0

    static func rms(_ samples: ArraySlice<Int16>) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sum = 0.0
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for i in 0..<buffer.count {
                let value = Double(base[i])
                sum += value * value
            }
        }
        return (sum / (Double(samples.count) * (32768.0 * 32768.0))).squareRoot()
    }

    /// True when the audio slice has audible AC energy: DC-removed AC RMS > 0.003 across the whole window, OR any
    /// 1-second sub-frame has DC-removed AC RMS > 0.008. Rejects silent DC-biased microphones while preserving brief
    /// 1–2 second utterances inside otherwise quiet 30-second windows.
    static func hasAudibleEnergy(_ samples: ArraySlice<Int16>) -> Bool {
        guard !samples.isEmpty else { return false }
        if acRMS(samples) > 0.003 { return true }
        let frameSamples = Int(sampleRate)
        guard samples.count > frameSamples else { return false }
        let step = max(1, frameSamples / 2)
        var offset = samples.startIndex
        while offset < samples.endIndex {
            let end = min(samples.endIndex, offset + frameSamples)
            // Require at least 0.1 s for a trailing partial frame to avoid single-sample clicks.
            if end - offset >= frameSamples / 10, acRMS(samples[offset..<end]) > 0.008 {
                return true
            }
            if end == samples.endIndex { break }
            offset += step
        }
        return false
    }

    private static func acRMS(_ samples: ArraySlice<Int16>) -> Double {
        guard !samples.isEmpty else { return 0 }
        let count = Double(samples.count)
        return samples.withUnsafeBufferPointer { buffer -> Double in
            guard let base = buffer.baseAddress else { return 0 }
            var sum = 0.0
            for i in 0..<buffer.count {
                sum += Double(base[i])
            }
            let mean = sum / count
            var sqSum = 0.0
            for i in 0..<buffer.count {
                let delta = Double(base[i]) - mean
                sqSum += delta * delta
            }
            return (sqSum / (count * (32768.0 * 32768.0))).squareRoot()
        }
    }

    static func writeWAV(_ samples: ArraySlice<Int16>, to url: URL) throws {
        var data = Data(capacity: 44 + samples.count * 2)
        func append(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let rate = UInt32(sampleRate)
        append("RIFF"); append32(UInt32(36 + samples.count * 2)); append("WAVE")
        append("fmt "); append32(16); append16(1); append16(1); append32(rate); append32(rate * 2); append16(2); append16(16)
        append("data"); append32(UInt32(samples.count * 2))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }   // Int16 is little-endian on Apple silicon
        try data.write(to: url)
    }
}

/// Video for the model: a keyframe per shot (`keyframes`: AVFoundation on macOS, ffmpeg elsewhere); the soundtrack goes
/// through `AudioExtractor`.
enum VideoExtractor {}

/// Durations from the files themselves (`duration`), for when the file system's metadata hasn't got them.
enum MediaInfo {}

/// Diagnostic & lifecycle control over external media tools (ffmpeg/ffprobe on Linux and Windows).
public enum MediaExtractorControl {
    /// Terminates any in-flight ffmpeg/ffprobe child process (called by `Watchdog` before exiting on a runaway file).
    public static func terminateActive() {
        #if !canImport(AVFoundation)
        FFmpeg.terminateActive()
        #endif
    }

    /// Resolved path to `ffmpeg`, or `nil` when unavailable (or not used on macOS).
    public static var ffmpegPath: String? {
        #if !canImport(AVFoundation)
        FFmpeg.ffmpeg
        #else
        nil
        #endif
    }

    /// Resolved path to `ffprobe`, or `nil` when unavailable (or not used on macOS).
    public static var ffprobePath: String? {
        #if !canImport(AVFoundation)
        FFmpeg.ffprobe
        #else
        nil
        #endif
    }
}
