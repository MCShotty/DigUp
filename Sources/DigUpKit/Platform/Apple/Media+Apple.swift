// Audio and video on macOS: AVFoundation decodes, CoreGraphics hashes frames. Platform/Portable does the same with
// ffmpeg for Linux and Windows.
#if canImport(AVFoundation)
@preconcurrency import AVFoundation
import CoreGraphics
import Foundation

extension AudioExtractor {
    /// Decodes audio (a file, or a video's soundtrack) to 16 kHz mono and writes `window`-second WAV pieces `hop`
    /// seconds apart, skipping silent ones. One model input ignores anything past 30 s, so windows stay ≤ 30 s.
    /// Streams: memory stays at one window, even for a 3-hour podcast.
    static func windows(of url: URL, window: Double, hop: Double, minimum: Double = 2, to folder: URL) async throws
        -> (pieces: [MediaPiece], duration: Double) {
        guard window.isFinite, window > 0, hop.isFinite, hop > 0 else { return ([], 0) }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return ([], 0) }
        let duration = try await asset.load(.duration).seconds
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? ExtractError.unreadable("can't read audio") }
        defer { if reader.status == .reading { reader.cancelReading() } }

        let windowSamples = max(1, Int(window * sampleRate)), hopSamples = max(1, Int(hop * sampleRate))
        let minSamples = minimum.isFinite && minimum > 0 ? Int(minimum * sampleRate) : 0
        var buffer: [Int16] = []
        var offset = 0   // sample index of buffer[0] in the file
        var skipSamples = 0
        var pieces: [MediaPiece] = []
        func emit(_ count: Int) throws {
            let slice = buffer[0..<count]
            guard hasAudibleEnergy(slice) else { return }   // rejects DC-biased silence; keeps brief utterances
            let out = folder.appendingPathComponent(UUID().uuidString + ".wav")
            try writeWAV(slice, to: out)
            pieces.append(MediaPiece(path: out.path, start: Double(offset) / sampleRate,
                                     end: Double(offset + count) / sampleRate))
        }
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            let sampleCount = length / 2
            guard sampleCount > 0 else { continue }   // an empty buffer has no base address to copy into
            let copyBytes = sampleCount * 2
            var chunk = [Int16](repeating: 0, count: sampleCount)
            var status: OSStatus = -1
            chunk.withUnsafeMutableBytes { dst in
                if let base = dst.baseAddress {
                    status = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: copyBytes, destination: base)
                }
            }
            guard status == kCMBlockBufferNoErr else { continue }
            if skipSamples >= chunk.count {
                skipSamples -= chunk.count
                continue
            }
            if skipSamples > 0 {
                buffer.append(contentsOf: chunk[skipSamples...])
                skipSamples = 0
            } else {
                buffer.append(contentsOf: chunk)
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
        if reader.status == .failed { throw reader.error ?? ExtractError.unreadable("audio decoding failed") }
        // The tail: new audio beyond the previous window's overlap, or the whole file if it was shorter than a window.
        let alreadyCovered = offset == 0 ? 0 : max(0, windowSamples - hopSamples)
        if buffer.count - alreadyCovered >= minSamples { try emit(buffer.count) }
        let decodedSamples = max(0, offset - skipSamples + buffer.count)
        return (pieces, duration.isFinite && duration > 0 ? duration : Double(decodedSamples) / sampleRate)
    }
}

extension VideoExtractor {
    /// Samples a frame every `interval` seconds and keeps one per shot: a frame that looks like the previous kept one
    /// (8×8 average hash within 4 bits) only extends it. Screen recordings and lectures shrink a lot.
    /// Google's Video Moments Finder also matches queries against per-frame vectors.
    static func keyframes(of url: URL, every interval: Double, maxPixel: Int, maxFrames: Int = 1200, to folder: URL)
        async throws -> (frames: [MediaPiece], duration: Double, hasAudio: Bool) {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let hasAudio = !(try await asset.loadTracks(withMediaType: .audio)).isEmpty
        guard interval.isFinite, interval > 0, maxFrames > 0, maxPixel > 0,
              duration.isFinite, duration > 0, !(try await asset.loadTracks(withMediaType: .video)).isEmpty
        else { return ([], duration.isFinite && duration > 0 ? duration : 0, hasAudio) }

        let step = max(interval, duration / Double(maxFrames))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        let tolerance = CMTime(seconds: step / 2, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let times = stride(from: min(0.5, duration / 2), to: duration, by: step).map {
            CMTime(seconds: $0, preferredTimescale: 600)
        }

        var frames: [MediaPiece] = []
        var lastHash: UInt64?
        for await result in generator.images(for: times) {
            guard case let .success(requestedTime, image, actualTime) = result else { continue }
            let rawTime: Double
            if actualTime.isNumeric, actualTime.seconds.isFinite {
                rawTime = actualTime.seconds
            } else if requestedTime.isNumeric, requestedTime.seconds.isFinite {
                rawTime = requestedTime.seconds
            } else {
                rawTime = 0
            }
            let start = min(duration, max(0, rawTime))
            let written: MediaPiece? = try autoreleasepool {
                let hash = averageHash(image)
                if let lastHash, (hash ^ lastHash).nonzeroBitCount <= 4 { return nil }
                lastHash = hash
                let out = folder.appendingPathComponent(UUID().uuidString + ".jpg")
                try ImageExtractor.write(image, to: out, png: false)
                return MediaPiece(path: out.path, start: start, end: duration)
            }
            if let written { frames.append(written) }
        }
        // Each kept frame stands for the stretch until the next kept frame.
        for index in frames.indices.dropLast() {
            frames[index].end = max(frames[index].start, frames[index + 1].start)
        }
        return (frames, duration, hasAudio)
    }

    /// The frame shown at `seconds`, its long side at most `pixels`, as a JPEG for a preview.
    static func frame(at seconds: Double, of url: URL, pixels: Int, to out: URL) async throws {
        let at = seconds.isFinite ? max(0, seconds) : 0
        let side = max(1, pixels)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: side, height: side)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let target = CMTime(seconds: at, preferredTimescale: 600)
        let image: CGImage
        do {
            image = try await generator.image(at: target).image
        } catch {
            generator.requestedTimeToleranceBefore = .positiveInfinity
            generator.requestedTimeToleranceAfter = .positiveInfinity
            image = try await generator.image(at: target).image
        }
        try ImageExtractor.write(image, to: out, png: false)
    }

    static func averageHash(_ image: CGImage) -> UInt64 {
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return 0 }
        let mean = pixels.reduce(0) { $0 + Int($1) } / pixels.count
        var hash: UInt64 = 0
        for (index, pixel) in pixels.enumerated() where Int(pixel) > mean { hash |= 1 << UInt64(index) }
        return hash
    }
}

extension MediaInfo {
    /// Duration from the file itself, for when Spotlight hasn't indexed it yet.
    static func duration(of url: URL) -> Double? {
        let seconds = try? runBlocking { try await AVURLAsset(url: url).load(.duration).seconds }
        return seconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }
}
#endif
