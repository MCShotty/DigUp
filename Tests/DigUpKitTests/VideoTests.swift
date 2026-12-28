import Foundation
import Testing
@testable import DigUpKit

/// Videos/shots.ts: an MPEG-TS of three 4-second shots on black, red on the left half, green on the top half, blue on
/// the top left quarter (flat colors would all have one average hash), with a keyframe only where each starts. A
/// transport stream has no index, so a seek into one lands between keyframes. Made with
/// `ffmpeg -f lavfi -i "color=black:s=320x192:r=5:d=4,drawbox=w=160:h=192:color=0xFF0000:t=fill"
/// -f lavfi -i "color=black:s=320x192:r=5:d=4,drawbox=w=320:h=96:color=0x00FF00:t=fill"
/// -f lavfi -i "color=black:s=320x192:r=5:d=4,drawbox=w=160:h=96:color=0x0000FF:t=fill"
/// -filter_complex "[0][1][2]concat=n=3:v=1:a=0,format=yuv420p" -c:v libx264 -preset veryslow
/// -x264-params keyint=20:min-keyint=20:scenecut=0:bframes=0 -f mpegts -pat_period 4 -sdt_period 4 shots.ts`.
@Suite final class VideoTests {
    static let shots = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Videos/shots.ts")
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A frame's time is when it's shown: each shot once, in order, each at a time inside its shot.
    @Test func framesAreTimedWhenShown() async throws {
        let frames = try await VideoExtractor.keyframes(of: Self.shots, every: 3, maxPixel: 320, to: folder).frames
        let colors = try frames.map { try ImageTests.decode($0.path).quadrants[0] }
        #expect(colors == ["R", "G", "B"])
        for (frame, color) in zip(frames, colors) {
            guard let shot = ["R", "G", "B"].firstIndex(of: color) else { continue }
            #expect(Double(shot) * 4 <= frame.start && frame.start < Double(shot + 1) * 4, "\(color) at \(frame.start) s")
        }
    }

    @Test(arguments: [(1.0, "R"), (5.0, "G"), (6.5, "G"), (9.0, "B"), (11.5, "B")])
    func previewShowsTheMoment(_ seconds: Double, _ color: String) async throws {
        let out = folder.appendingPathComponent("\(seconds).jpg")
        try await VideoExtractor.frame(at: seconds, of: Self.shots, pixels: 320, to: out)
        #expect(try ImageTests.decode(out.path).quadrants[0] == color)
    }

    @Test func audioRmsAndInvalidWindowHopGuards() async throws {
        let empty: [Int16] = []
        let silence: [Int16] = [0, 0, 0, 0]
        let halfScale: [Int16] = [16384, -16384, 16384, -16384]
        #expect(AudioExtractor.rms(empty[...]) == 0)
        #expect(AudioExtractor.rms(silence[...]) == 0)
        #expect(abs(AudioExtractor.rms(halfScale[...]) - 0.5) < 1e-6)

        let badParams: [(Double, Double)] = [(0.0, 5.0), (5.0, 0.0), (-1.0, 5.0), (.nan, 5.0)]
        for (window, hop) in badParams {
            let result = try await AudioExtractor.windows(of: Self.shots, window: window, hop: hop, to: folder)
            #expect(result.pieces.isEmpty && result.duration == 0)
        }
    }

    #if !canImport(AVFoundation)
    @Test func keyframesDoNotUpscaleSmallVideos() async throws {
        let frames = try await VideoExtractor.keyframes(of: Self.shots, every: 3, maxPixel: 1024, to: folder).frames
        #expect(!frames.isEmpty)
        for frame in frames {
            let decoded = try ImageTests.decode(frame.path)
            #expect(decoded.width == 320 && decoded.height == 192)
        }
    }

    @Test func frameRemovesStaleOutputAndRejectsInvalidInput() async throws {
        let out = folder.appendingPathComponent("stale.jpg")
        try Data("stale".utf8).write(to: out)
        try await VideoExtractor.frame(at: 5.0, of: Self.shots, pixels: 320, to: out)
        #expect(try ImageTests.decode(out.path).quadrants[0] == "G")

        let corrupt = folder.appendingPathComponent("corrupt.mp4")
        try Data("not a video".utf8).write(to: corrupt)
        let staleOut = folder.appendingPathComponent("stale-fail.jpg")
        try Data("stale".utf8).write(to: staleOut)
        await #expect(throws: ExtractError.self) {
            try await VideoExtractor.frame(at: 1.0, of: corrupt, pixels: 320, to: staleOut)
        }
        #expect(!FileManager.default.fileExists(atPath: staleOut.path))
    }

    @Test func frameClampsPastEofAndKeyframesHandlesPercentTempdir() async throws {
        let eofOut = folder.appendingPathComponent("eof.jpg")
        try await VideoExtractor.frame(at: 999.0, of: Self.shots, pixels: 320, to: eofOut)
        #expect(try ImageTests.decode(eofOut.path).quadrants[0] == "B")

        let pctDir = folder.appendingPathComponent("dir%20with%02d")
        try FileManager.default.createDirectory(at: pctDir, withIntermediateDirectories: true)
        let frames = try await VideoExtractor.keyframes(of: Self.shots, every: 3, maxPixel: 320, maxFrames: 2,
                                                        to: pctDir).frames
        #expect(!frames.isEmpty && frames.count <= 2)

        let pctFrame = pctDir.appendingPathComponent("frame%20test.jpg")
        try await VideoExtractor.frame(at: 5.0, of: Self.shots, pixels: 320, to: pctFrame)
        #expect(try ImageTests.decode(pctFrame.path).quadrants[0] == "G")
    }

    @Test func probeParserHandlesStreamFallbackAndAttachedPic() {
        let webm = """
            [STREAM]
            codec_type=video
            duration=N/A
            DISPOSITION:attached_pic=0
            TAG:DURATION=00:01:30.500000000
            [/STREAM]
            [FORMAT]
            duration=N/A
            [/FORMAT]
            """
        let webmProbe = MediaInfo.parseProbeOutput(webm)
        #expect(webmProbe.video && !webmProbe.audio)
        #expect(abs((webmProbe.duration ?? 0) - 90.5) < 1e-6)

        let mp3WithCover = """
            [STREAM]
            codec_type=audio
            duration=180.25
            DISPOSITION:attached_pic=0
            [/STREAM]
            [STREAM]
            codec_type=video
            duration=N/A
            DISPOSITION:attached_pic=1
            [/STREAM]
            [FORMAT]
            duration=180.25
            [/FORMAT]
            """
        let mp3Probe = MediaInfo.parseProbeOutput(mp3WithCover)
        #expect(mp3Probe.audio && !mp3Probe.video)
        #expect(abs((mp3Probe.duration ?? 0) - 180.25) < 1e-6)
    }

    @Test(.enabled(if: FFmpeg.ffmpeg != nil)) func ffmpegRunTerminatesChildWhenReadThrows() throws {
        struct StopRead: Error {}
        func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        // Build a 1 s 16 kHz mono 16-bit PCM WAV using only enabled demuxer/decoder/muxer components
        // (stripped bundled ffmpeg omits `lavfi` / `anullsrc`).
        let sampleRate: UInt32 = 16_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        let dataSize: UInt32 = byteRate
        var wavData = Data(capacity: 44 + Int(dataSize))
        wavData.append(contentsOf: Array("RIFF".utf8))
        appendLE(UInt32(36) + dataSize, to: &wavData)
        wavData.append(contentsOf: Array("WAVEfmt ".utf8))
        appendLE(UInt32(16), to: &wavData)
        appendLE(UInt16(1), to: &wavData)
        appendLE(channels, to: &wavData)
        appendLE(sampleRate, to: &wavData)
        appendLE(byteRate, to: &wavData)
        appendLE(blockAlign, to: &wavData)
        appendLE(bitsPerSample, to: &wavData)
        wavData.append(contentsOf: Array("data".utf8))
        appendLE(dataSize, to: &wavData)
        wavData.append(Data(count: Int(dataSize)))

        let wav = folder.appendingPathComponent("silence-\(UUID().uuidString).wav")
        try wavData.write(to: wav)
        defer { try? FileManager.default.removeItem(at: wav) }

        let start = Date()
        #expect(throws: StopRead.self) {
            try FFmpeg.run(FFmpeg.ffmpeg, ["-v", "error", "-nostdin", "-re", "-stream_loop", "-1",
                                           "-i", wav.path, "-t", "30", "-f", "s16le", "-"]) { _ in
                throw StopRead()
            }
        }
        #expect(Date().timeIntervalSince(start) < 5)
    }
    #endif
}
