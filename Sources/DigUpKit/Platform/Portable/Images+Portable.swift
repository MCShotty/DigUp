// Pictures without ImageIO (Linux, Windows): stb_image decodes, stb_image_resize2 scales, stb_image_write encodes
// (Vendor/stb, scripts/fetch-vendor.sh); what stb can't read goes through ffmpeg.
#if !canImport(ImageIO)
@preconcurrency import CStb
import Foundation

extension ImageExtractor {
    /// No SVG here yet: stb and ffmpeg don't draw vector pictures.
    static let drawsVectorPictures = false
    /// Cap decoded images at 250 MP (~750 MB RGB) so crafted/enormous files cannot OOM the helper.
    static let maxPixels: Int64 = 250_000_000

    /// Writes a downscaled copy for the model: scaled so the long side is `maxPixel`, turned the way the camera held
    /// it. stb reads JPEG, PNG, BMP, GIF, PSD, TGA and PNM here; HEIC, WebP, TIFF and AVIF go through ffmpeg
    /// (`decodeWithFFmpeg`). RAW isn't read yet, and says so.
    static func prepare(_ url: URL, maxPixel: Int, minSide: Int, to folder: URL, png: Bool) throws -> Prepared {
        let exif = EXIF.read(url)
        var image: RGBImage
        let width: Int, height: Int
        if let reader = try? FileReader(url) {
            let stream = StbStream(reader)
            var storedWidth: Int32 = 0, storedHeight: Int32 = 0, channels: Int32 = 0
            if stream.info(&storedWidth, &storedHeight, &channels) {
                (width, height) = (Int(storedWidth), Int(storedHeight))
                guard width > 0, height > 0 else { throw ExtractError.unreadable("can't decode image") }
                guard Int64(width) * Int64(height) <= Self.maxPixels else {
                    throw ExtractError.unreadable("image too large (\(width)×\(height))")
                }
                guard max(width, height) >= minSide else { throw ExtractError.tooSmall(width, height) }
                // Resize directly from stb's C buffer before orienting so 12–48 MP photos halve peak RAM, and
                // composite transparent images over white so transparent diagrams stay legible.
                let decoded = try RGBImage.loadFromStream(stream, channelsHint: channels, maxPixel: maxPixel)
                image = decoded.oriented(exif?.orientation ?? 1)
                let out = folder.appendingPathComponent(UUID().uuidString + (png ? ".png" : ".jpg"))
                try image.write(to: out, png: png)
                return Prepared(path: out.path, width: width, height: height, taken: exif?.dateTimeOriginal)
            }
        }
        let ext = url.pathExtension.lowercased()
        if let note = notReadYet(ext) { throw ExtractError.unreadable(note) }
        if exif?.tiled == true {
            throw ExtractError.unreadable("tiled TIFF pictures aren't read on this system yet")
        }
        let probed = EXIF.dimensions(url) ?? probeDimensions(url)
        if let (pw, ph) = probed {
            guard Int64(pw) * Int64(ph) <= Self.maxPixels else {
                throw ExtractError.unreadable("image too large (\(pw)×\(ph))")
            }
            guard max(pw, ph) >= minSide else { throw ExtractError.tooSmall(pw, ph) }
        }
        let scaleLimit: Int? = maxPixel > 0 ? (probed != nil ? maxPixel : max(maxPixel, minSide)) : nil
        image = try decodeWithFFmpeg(url, maxPixel: scaleLimit)
        // Original size when probed, else decoded size as shown.
        (width, height) = probed ?? (image.width, image.height)
        guard max(width, height) >= minSide else { throw ExtractError.tooSmall(width, height) }
        let longest = max(image.width, image.height)
        if maxPixel > 0, longest > maxPixel {
            let scale = Double(maxPixel) / Double(longest)
            image = try image.resized(width: max(1, Int((Double(image.width) * scale).rounded())),
                                      height: max(1, Int((Double(image.height) * scale).rounded())))
        }
        // WebP/TIFF are decoded with `-noautorotate` so FFmpeg 6, 7 and 8 all orient identically via EXIF in Swift.
        if Self.isImage2Format(ext) {
            image = image.oriented(exif?.orientation ?? 1)
        }
        let out = folder.appendingPathComponent(UUID().uuidString + (png ? ".png" : ".jpg"))
        try image.write(to: out, png: png)
        return Prepared(path: out.path, width: width, height: height, taken: exif?.dateTimeOriginal)
    }

    private static func isImage2Format(_ ext: String) -> Bool {
        ext == "webp" || ext == "tif" || ext == "tiff"
    }

    private static func probeDimensions(_ url: URL) -> (width: Int, height: Int)? {
        guard let ffprobe = FFmpeg.ffprobe,
              let text = try? FFmpeg.output(ffprobe, ["-v", "error", "-select_streams", "v",
                                                      "-show_entries", "stream=width,height",
                                                      "-of", "default=noprint_wrappers=1", url.path])
        else { return nil }
        var best: (width: Int, height: Int)?
        var currentW: Int?, currentH: Int?
        func flush() {
            if let w = currentW, let h = currentH, w > 0, h > 0 {
                if let existing = best {
                    if Int64(w) * Int64(h) > Int64(existing.width) * Int64(existing.height) { best = (w, h) }
                } else {
                    best = (w, h)
                }
            }
            currentW = nil
            currentH = nil
        }
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("width=") {
                if currentW != nil { flush() }
                currentW = Int(line.dropFirst(6))
            } else if line.hasPrefix("height=") {
                currentH = Int(line.dropFirst(7))
                if currentW != nil { flush() }
            }
        }
        flush()
        return best
    }

    /// Decodes a picture through ffmpeg as 8-bit RGBA (PAM down a pipe) and composites transparent pixels over white,
    /// downscaling inside ffmpeg when `maxPixel` is given and capping piped bytes so huge/malformed inputs cannot OOM.
    static func decodeWithFFmpeg(_ url: URL, maxPixel: Int? = nil) throws -> RGBImage {
        guard FFmpeg.ffmpeg != nil else {
            throw ExtractError.unreadable("ffmpeg isn't installed (HEIC, WebP and TIFF pictures need it)")
        }
        let ext = url.pathExtension.lowercased()
        var args = ["-v", "error", "-nostdin"]
        if isImage2Format(ext) {
            // `-pattern_type none` avoids sequence expansion on `%` filenames; `-noautorotate` makes WebP/TIFF
            // orientation consistent across FFmpeg 6/7/8 before Swift applies `oriented()`.
            args += ["-f", "image2", "-pattern_type", "none", "-noautorotate"]
        }
        args += ["-i", url.path, "-frames:v", "1"]
        let maxBytes: Int
        if let limit = maxPixel, limit > 0 {
            args += ["-vf", "scale='min(iw,\(limit))':'min(ih,\(limit))':force_original_aspect_ratio=decrease"]
            let side = min(Int64(limit), 10_000) + 2
            let expected = side * side * 4 + 65_536
            maxBytes = Int(min(Int64(192 << 20), max(Int64(4 << 20), expected)))
        } else {
            maxBytes = 160 << 20
        }
        args += ["-pix_fmt", "rgba", "-f", "image2pipe", "-c:v", "pam", "-"]
        var data = Data()
        do {
            try FFmpeg.run(FFmpeg.ffmpeg, args) { chunk in
                if data.count + chunk.count > maxBytes {
                    throw ExtractError.unreadable("image output too large")
                }
                data.append(chunk)
            }
        } catch let error as ExtractError {
            if case .unreadable(let why) = error, why == "image output too large" { throw error }
            if ext == "heic" || ext == "heif" { throw ExtractError.unreadable("this ffmpeg can't read HEIC (8.1 can)") }
            throw ExtractError.unreadable("can't decode image")
        } catch {
            if ext == "heic" || ext == "heif" { throw ExtractError.unreadable("this ffmpeg can't read HEIC (8.1 can)") }
            throw ExtractError.unreadable("can't decode image")
        }
        guard let image = RGBImage.loadPAM(data) else { throw ExtractError.unreadable("can't decode image") }
        return image
    }

    /// Why a picture of a kind neither stb nor ffmpeg decodes isn't readable, for the file's note.
    static func notReadYet(_ ext: String) -> String? {
        let raw: Set<String> = ["cr2", "nef", "arw", "dng", "raf", "orf", "rw2"]
        return raw.contains(ext) ? "RAW pictures (\(ext.uppercased())) aren't read on this system yet" : nil
    }
}

extension OCR {
    static let isAvailable = false

    /// No text recognition here yet: screenshots have their picture vector and their name.
    static func text(ofImageAt url: URL) -> String { "" }
}

/// Buffered `FileReader` adapter for `stb_image` callbacks so Windows long/leading-slash/Unicode paths open cleanly.
private final class StbStream {
    private let reader: FileReader
    private var chunk = [UInt8](repeating: 0, count: 65_536)
    private var chunkStart: UInt64 = 0
    private var chunkLength = 0
    private var position: UInt64 = 0
    private var atEOF = false

    init(_ reader: FileReader) { self.reader = reader }

    func reset() {
        position = 0
        atEOF = false
    }

    private func readBytes(into dst: UnsafeMutablePointer<CChar>, count: Int) -> Int32 {
        guard count > 0 else { return 0 }
        guard position < reader.size else {
            atEOF = true
            return 0
        }
        var copied = 0
        while copied < count, position < reader.size {
            if position < chunkStart || position >= chunkStart + UInt64(chunkLength) {
                let got = chunk.withUnsafeMutableBytes { buf -> Int in
                    guard let base = buf.baseAddress else { return 0 }
                    return reader.read(at: position, into: base, count: buf.count)
                }
                chunkStart = position
                chunkLength = got
                if got == 0 {
                    atEOF = true
                    break
                }
            }
            let offsetInChunk = Int(position - chunkStart)
            let take = min(count - copied, chunkLength - offsetInChunk)
            chunk.withUnsafeBytes { src in
                if let base = src.baseAddress {
                    UnsafeMutableRawPointer(dst).advanced(by: copied)
                        .copyMemory(from: base.advanced(by: offsetInChunk), byteCount: take)
                }
            }
            position += UInt64(take)
            copied += take
        }
        if copied < count { atEOF = true }
        return Int32(copied)
    }

    private func skipBytes(_ n: Int32) {
        if n >= 0 {
            let step = UInt64(n)
            let remaining = reader.size - min(position, reader.size)
            if step >= remaining {
                position = reader.size
                atEOF = true
            } else {
                position += step
                atEOF = false
            }
        } else {
            let back = UInt64(clamping: -Int64(n))
            position = back >= position ? 0 : position - back
            atEOF = position >= reader.size
        }
    }

    private static var callbacks: stbi_io_callbacks {
        stbi_io_callbacks(
            read: { user, data, size in
                guard let user, let data else { return 0 }
                return Unmanaged<StbStream>.fromOpaque(user).takeUnretainedValue().readBytes(into: data, count: Int(size))
            },
            skip: { user, n in
                guard let user else { return }
                Unmanaged<StbStream>.fromOpaque(user).takeUnretainedValue().skipBytes(n)
            },
            eof: { user in
                guard let user else { return 1 }
                let stream = Unmanaged<StbStream>.fromOpaque(user).takeUnretainedValue()
                return (stream.atEOF || stream.position >= stream.reader.size) ? 1 : 0
            }
        )
    }

    func info(_ width: inout Int32, _ height: inout Int32, _ channels: inout Int32) -> Bool {
        reset()
        var cb = Self.callbacks
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        return withExtendedLifetime(self) {
            stbi_info_from_callbacks(&cb, opaque, &width, &height, &channels) != 0
        }
    }

    func load(_ width: inout Int32, _ height: inout Int32, _ channels: inout Int32, desiredChannels: Int32)
        -> UnsafeMutablePointer<stbi_uc>? {
        reset()
        var cb = Self.callbacks
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        return withExtendedLifetime(self) {
            stbi_load_from_callbacks(&cb, opaque, &width, &height, &channels, desiredChannels)
        }
    }
}

private final class StbWriteBuffer {
    var data = Data()
}

/// Packed 8-bit RGB in memory: what stb decodes to and encodes from.
struct RGBImage {
    var width: Int
    var height: Int
    var pixels: [UInt8]

    /// Fast scratch PNG settings (compression level 1, no row filter search): 5–15× faster than stb's default level 8.
    /// Initialized once via thread-safe `static let`.
    private static let configureFastPNG: Void = {
        stbi_write_png_compression_level = 1
        stbi_write_force_png_filter = 0
    }()

    /// Alpha-composites packed 8-bit RGBA pixels over opaque white into packed 8-bit RGB.
    static func compositeOverWhite(rgba: UnsafePointer<UInt8>, pixelCount: Int) -> [UInt8] {
        guard pixelCount > 0 else { return [] }
        var rgb = [UInt8](repeating: 0, count: pixelCount * 3)
        rgb.withUnsafeMutableBufferPointer { dstBuf in
            guard let dst = dstBuf.baseAddress else { return }
            var s = 0, d = 0
            for _ in 0..<pixelCount {
                let a = Int(rgba[s + 3])
                if a == 255 {
                    dst[d] = rgba[s]
                    dst[d + 1] = rgba[s + 1]
                    dst[d + 2] = rgba[s + 2]
                } else if a == 0 {
                    dst[d] = 255
                    dst[d + 1] = 255
                    dst[d + 2] = 255
                } else {
                    let inv = 255 - a
                    dst[d] = UInt8((Int(rgba[s]) * a + 255 * inv + 127) / 255)
                    dst[d + 1] = UInt8((Int(rgba[s + 1]) * a + 255 * inv + 127) / 255)
                    dst[d + 2] = UInt8((Int(rgba[s + 2]) * a + 255 * inv + 127) / 255)
                }
                s += 4
                d += 3
            }
        }
        return rgb
    }

    /// Decodes from `stream`, resizing directly from stb's C buffer when `maxPixel > 0` to cut peak RAM in half,
    /// and compositing transparent images over white.
    fileprivate static func loadFromStream(_ stream: StbStream, channelsHint: Int32, maxPixel: Int) throws -> RGBImage {
        let hasAlpha = channelsHint == 2 || channelsHint == 4
        let desired: Int32 = hasAlpha ? 4 : 3
        var decW: Int32 = 0, decH: Int32 = 0, decCh: Int32 = 0
        guard let raw = stream.load(&decW, &decH, &decCh, desiredChannels: desired) else {
            throw ExtractError.unreadable("can't decode image")
        }
        defer { stbi_image_free(raw) }
        guard decW > 0, decH > 0, Int64(decW) * Int64(decH) <= ImageExtractor.maxPixels else {
            throw ExtractError.unreadable("can't decode image")
        }
        let srcW = Int(decW), srcH = Int(decH)
        let longest = max(srcW, srcH)
        let targetW: Int, targetH: Int
        if maxPixel > 0, longest > maxPixel {
            let scale = Double(maxPixel) / Double(longest)
            targetW = max(1, Int((Double(srcW) * scale).rounded()))
            targetH = max(1, Int((Double(srcH) * scale).rounded()))
        } else {
            targetW = srcW
            targetH = srcH
        }
        if targetW != srcW || targetH != srcH {
            guard Int64(targetW) * Int64(targetH) <= ImageExtractor.maxPixels else {
                throw ExtractError.unreadable("can't resize image")
            }
            if hasAlpha {
                var scaledRGBA = [UInt8](repeating: 0, count: targetW * targetH * 4)
                let ok = scaledRGBA.withUnsafeMutableBufferPointer { out in
                    stbir_resize_uint8_srgb(raw, decW, decH, 0, out.baseAddress, Int32(targetW), Int32(targetH), 0,
                                            STBIR_RGBA) != nil
                }
                guard ok else { throw ExtractError.unreadable("can't resize image") }
                let rgb = scaledRGBA.withUnsafeBufferPointer { buf -> [UInt8] in
                    guard let base = buf.baseAddress else { return [] }
                    return compositeOverWhite(rgba: base, pixelCount: targetW * targetH)
                }
                return RGBImage(width: targetW, height: targetH, pixels: rgb)
            } else {
                var scaledRGB = [UInt8](repeating: 0, count: targetW * targetH * 3)
                let ok = scaledRGB.withUnsafeMutableBufferPointer { out in
                    stbir_resize_uint8_srgb(raw, decW, decH, 0, out.baseAddress, Int32(targetW), Int32(targetH), 0,
                                            STBIR_RGB) != nil
                }
                guard ok else { throw ExtractError.unreadable("can't resize image") }
                return RGBImage(width: targetW, height: targetH, pixels: scaledRGB)
            }
        }
        if hasAlpha {
            return RGBImage(width: srcW, height: srcH, pixels: compositeOverWhite(rgba: raw, pixelCount: srcW * srcH))
        }
        return RGBImage(width: srcW, height: srcH,
                        pixels: Array(UnsafeBufferPointer(start: raw, count: srcW * srcH * 3)))
    }

    /// Parses a binary `P7` PAM frame (`DEPTH 3` RGB or `DEPTH 4` RGBA, `MAXVAL 255`) straight from ffmpeg's pipe.
    static func loadPAM(_ data: Data) -> RGBImage? {
        guard data.count > 16 else { return nil }
        return data.withUnsafeBytes { raw -> RGBImage? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let count = raw.count
            guard base[0] == 0x50, base[1] == 0x37, base[2] == 0x0A else { return nil }   // "P7\n"
            let headerLimit = min(count, 512)
            var width = 0, height = 0, depth = 0, maxval = 0
            var pos = 3
            var payloadStart: Int?
            while pos < headerLimit {
                var lineEnd = pos
                while lineEnd < headerLimit, base[lineEnd] != 0x0A { lineEnd += 1 }
                guard lineEnd < headerLimit else { break }
                let line = String(decoding: UnsafeBufferPointer(start: base + pos, count: lineEnd - pos), as: UTF8.self)
                pos = lineEnd + 1
                if line == "ENDHDR" {
                    payloadStart = pos
                    break
                }
                if line.hasPrefix("WIDTH ") { width = Int(line.dropFirst(6)) ?? 0 }
                else if line.hasPrefix("HEIGHT ") { height = Int(line.dropFirst(7)) ?? 0 }
                else if line.hasPrefix("DEPTH ") { depth = Int(line.dropFirst(6)) ?? 0 }
                else if line.hasPrefix("MAXVAL ") { maxval = Int(line.dropFirst(7)) ?? 0 }
            }
            guard let start = payloadStart, width > 0, height > 0, maxval == 255, depth == 3 || depth == 4,
                  Int64(width) * Int64(height) <= ImageExtractor.maxPixels else { return nil }
            let expectedBytes = Int64(width) * Int64(height) * Int64(depth)
            guard expectedBytes <= Int64(count - start) else { return nil }
            let payload = base.advanced(by: start)
            if depth == 4 {
                return RGBImage(width: width, height: height,
                                pixels: compositeOverWhite(rgba: payload, pixelCount: width * height))
            }
            return RGBImage(width: width, height: height,
                            pixels: Array(UnsafeBufferPointer(start: payload, count: Int(expectedBytes))))
        }
    }

    /// Decoded from a file via `FileReader` callbacks (nil when stb can't read it or it exceeds the pixel cap).
    static func load(_ path: String) -> RGBImage? {
        guard let reader = try? FileReader(URL(fileURLWithPath: path)) else { return nil }
        let stream = StbStream(reader)
        var width: Int32 = 0, height: Int32 = 0, channels: Int32 = 0
        guard stream.info(&width, &height, &channels),
              width > 0, height > 0, Int64(width) * Int64(height) <= ImageExtractor.maxPixels else { return nil }
        return try? loadFromStream(stream, channelsHint: channels, maxPixel: 0)
    }

    /// Decoded from a file's bytes in memory (nil when stb can't read them or they exceed the pixel cap).
    static func load(_ data: Data) -> RGBImage? {
        guard !data.isEmpty, data.count <= Int(Int32.max) else { return nil }
        return data.withUnsafeBytes { bytes -> RGBImage? in
            guard let ptr = bytes.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var width: Int32 = 0, height: Int32 = 0, channels: Int32 = 0
            guard stbi_info_from_memory(ptr, Int32(bytes.count), &width, &height, &channels) != 0,
                  width > 0, height > 0, Int64(width) * Int64(height) <= ImageExtractor.maxPixels else { return nil }
            let hasAlpha = channels == 2 || channels == 4
            let desired: Int32 = hasAlpha ? 4 : 3
            guard let pixels = stbi_load_from_memory(ptr, Int32(bytes.count), &width, &height, &channels, desired) else {
                return nil
            }
            defer { stbi_image_free(pixels) }
            guard width > 0, height > 0, Int64(width) * Int64(height) <= ImageExtractor.maxPixels else { return nil }
            let w = Int(width), h = Int(height)
            if hasAlpha {
                return RGBImage(width: w, height: h, pixels: compositeOverWhite(rgba: pixels, pixelCount: w * h))
            }
            return RGBImage(width: w, height: h,
                            pixels: Array(UnsafeBufferPointer(start: pixels, count: w * h * 3)))
        }
    }

    /// Turned the way the camera held it (EXIF orientation 1–8), as ImageIO's thumbnails are.
    func oriented(_ orientation: Int) -> RGBImage {
        guard (2...8).contains(orientation), width > 0, height > 0, pixels.count >= width * height * 3 else {
            return self
        }
        let swaps = orientation >= 5
        let (w, h) = swaps ? (height, width) : (width, height)
        var out = [UInt8](repeating: 0, count: w * h * 3)
        pixels.withUnsafeBufferPointer { srcBuf in
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                for y in 0..<h {
                    for x in 0..<w {
                        let sx: Int, sy: Int   // the source pixel that lands at (x, y)
                        switch orientation {
                        case 2: (sx, sy) = (width - 1 - x, y)                  // mirrored
                        case 3: (sx, sy) = (width - 1 - x, height - 1 - y)     // upside down
                        case 4: (sx, sy) = (x, height - 1 - y)                 // flipped
                        case 5: (sx, sy) = (y, x)                              // transposed
                        case 6: (sx, sy) = (y, height - 1 - x)                 // 90° clockwise
                        case 7: (sx, sy) = (width - 1 - y, height - 1 - x)     // transverse
                        default: (sx, sy) = (width - 1 - y, x)                 // 8: 90° counterclockwise
                        }
                        let s = (sy * width + sx) * 3, d = (y * w + x) * 3
                        dst[d] = src[s]
                        dst[d + 1] = src[s + 1]
                        dst[d + 2] = src[s + 2]
                    }
                }
            }
        }
        return RGBImage(width: w, height: h, pixels: out)
    }

    func resized(width newWidth: Int, height newHeight: Int) throws -> RGBImage {
        guard width > 0, height > 0, Int64(width) * Int64(height) <= ImageExtractor.maxPixels,
              pixels.count >= width * height * 3,
              newWidth > 0, newHeight > 0, Int64(newWidth) * Int64(newHeight) <= ImageExtractor.maxPixels else {
            throw ExtractError.unreadable("can't resize image")
        }
        var out = [UInt8](repeating: 0, count: newWidth * newHeight * 3)
        let done = pixels.withUnsafeBufferPointer { src -> Bool in
            guard let srcBase = src.baseAddress else { return false }
            return out.withUnsafeMutableBufferPointer { dst -> Bool in
                guard let dstBase = dst.baseAddress else { return false }
                return stbir_resize_uint8_srgb(srcBase, Int32(width), Int32(height), 0, dstBase, Int32(newWidth),
                                               Int32(newHeight), 0, STBIR_RGB) != nil
            }
        }
        guard done else { throw ExtractError.unreadable("can't resize image") }
        return RGBImage(width: newWidth, height: newHeight, pixels: out)
    }

    func write(to url: URL, png: Bool) throws {
        guard width > 0, height > 0, Int64(width) * Int64(height) <= ImageExtractor.maxPixels,
              pixels.count >= width * height * 3 else {
            try? FileManager.default.removeItem(at: url)
            throw ExtractError.unreadable("can't write \(url.lastPathComponent)")
        }
        _ = Self.configureFastPNG
        let buffer = StbWriteBuffer()
        buffer.data.reserveCapacity(min(width * height * (png ? 2 : 1), 16 << 20))
        let context = Unmanaged.passUnretained(buffer).toOpaque()
        let callback: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32) -> Void = { ctx, data, size in
            guard let ctx, let data, size > 0 else { return }
            let target = Unmanaged<StbWriteBuffer>.fromOpaque(ctx).takeUnretainedValue()
            target.data.append(data.assumingMemoryBound(to: UInt8.self), count: Int(size))
        }
        let written: Int32 = withExtendedLifetime(buffer) {
            pixels.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return 0 }
                if png {
                    return stbi_write_png_to_func(callback, context, Int32(width), Int32(height), 3, base,
                                                  Int32(width * 3))
                } else {
                    return stbi_write_jpg_to_func(callback, context, Int32(width), Int32(height), 3, base, 90)
                }
            }
        }
        guard written != 0, !buffer.data.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            throw ExtractError.unreadable("can't write \(url.lastPathComponent)")
        }
        do {
            try buffer.data.write(to: url, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw ExtractError.unreadable("can't write \(url.lastPathComponent)")
        }
    }

    /// 8×8 average hash, as `VideoExtractor.averageHash` on macOS: gray cells brighter than the mean are 1.
    func averageHash() -> UInt64 {
        guard width > 0, height > 0, pixels.count >= width * height * 3 else { return 0 }
        let side = 8
        var cells = [Int](repeating: 0, count: side * side)
        pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for cy in 0..<side {
                let y0 = cy * height / side, y1 = min(height, max(y0 + 1, (cy + 1) * height / side))
                for cx in 0..<side {
                    let x0 = cx * width / side, x1 = min(width, max(x0 + 1, (cx + 1) * width / side))
                    var sum = 0, n = 0
                    for y in y0..<y1 {
                        var p = (y * width + x0) * 3
                        for _ in x0..<x1 {
                            sum += Int(base[p]) * 299 + Int(base[p + 1]) * 587 + Int(base[p + 2]) * 114
                            p += 3
                            n += 1
                        }
                    }
                    cells[cy * side + cx] = n > 0 ? sum / (n * 1000) : 0
                }
            }
        }
        let mean = cells.reduce(0, +) / cells.count
        var hash: UInt64 = 0
        for (index, cell) in cells.enumerated() where cell > mean { hash |= 1 << UInt64(index) }
        return hash
    }
}
#endif
