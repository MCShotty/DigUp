import Foundation
import Testing
@testable import DigUpKit
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// Pictures in the formats stb doesn't read, and a JPEG (Pictures/, from scripts/testbed/make_test_pictures.swift): a
/// 400×240 pattern of four colored quadrants (red, green above blue, yellow) with a DateTimeOriginal, stored turned
/// (orientation 6) except the AVIF. ImageIO reads them on macOS, stb or ffmpeg elsewhere: each must hand the model the
/// picture as it's shown, and the date.
@Suite struct ImageTests {
    static let pictures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Pictures")
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    @Test(arguments: ["pattern-o6.jpg", "pattern-o6.heic", "pattern-o6.webp", "pattern-o6.tiff", "pattern.avif"])
    func preparedAsShown(_ name: String) throws {
        let prepared = try ImageExtractor.prepare(Self.pictures.appendingPathComponent(name), maxPixel: 1024,
                                                  minSide: 256, to: folder, png: true)
        #expect(Set([prepared.width, prepared.height]) == [400, 240])
        #expect(prepared.taken == "2024:05:17 10:30:00")
        let shown = try Self.decode(prepared.path)
        if name.contains("-o6") {   // turned 90° clockwise: blue and red on top, yellow and green below
            #expect(shown.width == 240 && shown.height == 400)
            #expect(shown.quadrants == ["B", "R", "Y", "G"])
        } else {
            #expect(shown.width == 400 && shown.height == 240)
            #expect(shown.quadrants == ["R", "G", "B", "Y"])
        }
    }

    @Test(arguments: ["pattern-o6.jpg", "pattern-o6.heic", "pattern-o6.webp"])
    func smallPicturesAreSkipped(_ name: String) {
        #expect(throws: ExtractError.self) {
            try ImageExtractor.prepare(Self.pictures.appendingPathComponent(name), maxPixel: 1024, minSide: 401,
                                       to: folder, png: true)
        }
    }

    #if !canImport(ImageIO)
    @Test func malformedHeifExtentsAreIgnored() throws {
        func bigEndian(_ value: UInt64, width: Int) -> [UInt8] {
            (0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        }
        func box(_ type: String, _ body: [UInt8]) -> [UInt8] {
            bigEndian(UInt64(body.count + 8), width: 4) + Array(type.utf8) + body
        }
        let infe = box("infe", [2, 0, 0, 0] + bigEndian(1, width: 2) + [0, 0] + Array("Exif".utf8) + [0])
        let iinf = box("iinf", [0, 0, 0, 0] + bigEndian(1, width: 2) + infe)
        let ftyp = box("ftyp", Array("heic".utf8) + [0, 0, 0, 0])

        let extents: [(UInt64, UInt64, UInt64)] = [(UInt64(Int.max), 1, 4), (12, 0, UInt64(Int.max))]
        for (base, offset, length) in extents {
            let iloc = box("iloc", [0, 0, 0, 0, 0x88, 0x80] + bigEndian(1, width: 2)
                + bigEndian(1, width: 2) + [0, 0] + bigEndian(base, width: 8)
                + bigEndian(1, width: 2) + bigEndian(offset, width: 8) + bigEndian(length, width: 8))
            let file = folder.appendingPathComponent("bad-extent-\(base).heic")
            try Data(ftyp + box("meta", [0, 0, 0, 0] + iinf + iloc)).write(to: file)
            #expect(EXIF.read(file)?.orientation == nil)
        }

        // Zero-byte extent fields with 65,535 extents per item previously spun for billions of iterations.
        var zeroStrideBody: [UInt8] = [0, 0, 0, 0, 0x00, 0x00] + bigEndian(1000, width: 2)
        for itemID in 1...1000 {
            zeroStrideBody += bigEndian(UInt64(itemID), width: 2) + [0, 0] + bigEndian(65_535, width: 2)
        }
        let dosFile = folder.appendingPathComponent("zero-stride-iloc.heic")
        try Data(ftyp + box("meta", [0, 0, 0, 0] + iinf + box("iloc", zeroStrideBody))).write(to: dosFile)
        #expect(EXIF.read(dosFile) == nil)

        // Invalid iloc size nibbles (not in {0, 4, 8}) must be rejected.
        let badSizes = box("iloc", [0, 0, 0, 0, 0x11, 0x00] + bigEndian(1, width: 2)
            + bigEndian(1, width: 2) + [0, 0] + bigEndian(1, width: 2) + [0, 0])
        let badSizeFile = folder.appendingPathComponent("bad-size-iloc.heic")
        try Data(ftyp + box("meta", [0, 0, 0, 0] + iinf + badSizes)).write(to: badSizeFile)
        #expect(EXIF.read(badSizeFile) == nil)
    }

    @Test func jpegFillBytesBeforeApp1AreParsed() throws {
        // Minimal little-endian TIFF with Orientation=6 and ExifIFD DateTimeOriginal="2025:01:02 03:04:05".
        var tiff: [UInt8] = [0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00]
        // IFD0 at offset 8: 2 entries
        tiff += [0x02, 0x00]
        tiff += [0x12, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00]
        tiff += [0x69, 0x87, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x26, 0x00, 0x00, 0x00]
        tiff += [0x00, 0x00, 0x00, 0x00]
        // Exif IFD at offset 38: 1 entry pointing to offset 56
        tiff += [0x01, 0x00]
        tiff += [0x03, 0x90, 0x02, 0x00, 0x14, 0x00, 0x00, 0x00, 0x38, 0x00, 0x00, 0x00]
        tiff += [0x00, 0x00, 0x00, 0x00]
        tiff += Array("2025:01:02 03:04:05\0".utf8)

        let app1Length = UInt16(2 + 6 + tiff.count)
        var jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xFF, 0xFF, 0xE1, UInt8(app1Length >> 8), UInt8(app1Length & 0xFF)]
        jpeg += Array("Exif\0\0".utf8) + tiff + [0xFF, 0xD9]

        let file = folder.appendingPathComponent("fill-bytes.jpg")
        try Data(jpeg).write(to: file)
        let exif = try #require(EXIF.read(file))
        #expect(exif.orientation == 6)
        #expect(exif.dateTimeOriginal == "2025:01:02 03:04:05")
    }

    @Test func resizeBeforeOrientAndOversizedImageCap() throws {
        // Resizing before EXIF orientation must keep identical final dimensions and rotated quadrants.
        let prepared = try ImageExtractor.prepare(Self.pictures.appendingPathComponent("pattern-o6.jpg"),
                                                  maxPixel: 200, minSide: 64, to: folder, png: true)
        #expect(prepared.width == 400 && prepared.height == 240)
        let shown = try Self.decode(prepared.path)
        #expect(shown.width == 120 && shown.height == 200)
        #expect(shown.quadrants == ["B", "R", "Y", "G"])

        // A PPM declaring 400 MP (> 250 MP cap) must be rejected before decoding pixels.
        let huge = folder.appendingPathComponent("huge.ppm")
        try Data("P6\n20000 20000\n255\n".utf8).write(to: huge)
        #expect(RGBImage.load(huge.path) == nil)
        #expect(throws: ExtractError.self) {
            try ImageExtractor.prepare(huge, maxPixel: 1024, minSide: 64, to: folder, png: true)
        }
    }

    /// Minimal uncompressed-deflate RGBA PNG writer (no external tools required) for testing alpha compositing.
    private static func makeRGBAPNG(width: Int, height: Int, rgba: [UInt8]) -> Data {
        func be32(_ v: UInt32) -> [UInt8] {
            [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        func chunk(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            let tag = Array(type.utf8)
            let crc = OfficeFiles.crc32(tag + payload)
            return be32(UInt32(payload.count)) + tag + payload + be32(crc)
        }
        var raw: [UInt8] = []
        raw.reserveCapacity(height * (1 + width * 4))
        for y in 0..<height {
            raw.append(0)   // filter type None
            let start = y * width * 4
            raw.append(contentsOf: rgba[start..<(start + width * 4)])
        }
        // Zlib header (0x78, 0x01) + single stored DEFLATE block (len <= 65535) + Adler-32.
        var zlib: [UInt8] = [0x78, 0x01, 0x01]
        let len = UInt16(raw.count)
        let nlen = ~len
        zlib += [UInt8(len & 0xFF), UInt8(len >> 8), UInt8(nlen & 0xFF), UInt8(nlen >> 8)]
        zlib += raw
        var s1: UInt32 = 1, s2: UInt32 = 0
        for b in raw { s1 = (s1 + UInt32(b)) % 65521; s2 = (s2 + s1) % 65521 }
        zlib += be32((s2 << 16) | s1)
        let ihdr = be32(UInt32(width)) + be32(UInt32(height)) + [8, 6, 0, 0, 0]   // 8-bit RGBA
        return Data([137, 80, 78, 71, 13, 10, 26, 10] + chunk("IHDR", ihdr) + chunk("IDAT", zlib) + chunk("IEND", []))
    }

    @Test func transparentPngCompositesOverWhite() throws {
        // 4×4 RGBA: (0,0) fully transparent black -> white; (1,0) opaque red -> red; (2,0) 50% black -> mid-gray.
        var rgba = [UInt8](repeating: 0, count: 4 * 4 * 4)
        rgba[4] = 255; rgba[5] = 0; rgba[6] = 0; rgba[7] = 255
        rgba[8] = 0; rgba[9] = 0; rgba[10] = 0; rgba[11] = 128
        let pngURL = folder.appendingPathComponent("transparent.png")
        try Self.makeRGBAPNG(width: 4, height: 4, rgba: rgba).write(to: pngURL)

        let prepared = try ImageExtractor.prepare(pngURL, maxPixel: 1024, minSide: 0, to: folder, png: true)
        let (w, h, rgb) = try Self.pixels(prepared.path)
        #expect(w == 4 && h == 4)
        #expect(Array(rgb[0..<3]) == [255, 255, 255])
        #expect(Array(rgb[3..<6]) == [255, 0, 0])
        #expect(Array(rgb[6..<9]) == [127, 127, 127])
    }

    @Test func webpAndTiffWithPercentFilenameAndFastDimensions() throws {
        for name in ["pattern-o6.webp", "pattern-o6.tiff"] {
            let src = Self.pictures.appendingPathComponent(name)
            let dims = try #require(EXIF.dimensions(src))
            #expect(dims.width == 400 && dims.height == 240)

            let dst = folder.appendingPathComponent("shot%02d-\(name)")
            try FileManager.default.copyItem(at: src, to: dst)
            let prepared = try ImageExtractor.prepare(dst, maxPixel: 1024, minSide: 256, to: folder, png: true)
            let shown = try Self.decode(prepared.path)
            #expect(shown.width == 240 && shown.height == 400)
            #expect(shown.quadrants == ["B", "R", "Y", "G"])
        }
    }

    @Test func exifValidatesMagicType13DatesAndTruncatedInfe() throws {
        // BigTIFF magic (0x002B) must be rejected.
        let bigTiff = folder.appendingPathComponent("bigtiff.tif")
        try Data([0x49, 0x49, 0x2B, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00]).write(to: bigTiff)
        #expect(EXIF.read(bigTiff) == nil)

        // ExifIFD with TIFF type 13 (IFD) and valid date parses cleanly.
        var tiffType13: [UInt8] = [0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00]
        tiffType13 += [0x01, 0x00]
        tiffType13 += [0x69, 0x87, 0x0D, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1A, 0x00, 0x00, 0x00]
        tiffType13 += [0x00, 0x00, 0x00, 0x00]
        // Exif IFD at offset 26
        tiffType13 += [0x01, 0x00]
        tiffType13 += [0x03, 0x90, 0x02, 0x00, 0x14, 0x00, 0x00, 0x00, 0x2C, 0x00, 0x00, 0x00]
        tiffType13 += [0x00, 0x00, 0x00, 0x00]
        tiffType13 += Array("2025:06:15 12:34:56\0".utf8)
        let type13File = folder.appendingPathComponent("type13.tif")
        try Data(tiffType13).write(to: type13File)
        #expect(EXIF.read(type13File)?.dateTimeOriginal == "2025:06:15 12:34:56")

        // Zeroed date ("0000:00:00 00:00:00") must be rejected as nil.
        var zeroDate = tiffType13
        let dateOffset = zeroDate.count - 20
        zeroDate.replaceSubrange(dateOffset..<(dateOffset + 19), with: Array("0000:00:00 00:00:00".utf8))
        let zeroDateFile = folder.appendingPathComponent("zero-date.tif")
        try Data(zeroDate).write(to: zeroDateFile)
        #expect(EXIF.read(zeroDateFile)?.dateTimeOriginal == nil)
        #expect(!EXIF.isValidDate([UInt8](repeating: 0, count: 19)))

        // Truncated infe box shorter than header + item_type must not read past box end into adjacent boxes.
        func be4(_ v: Int) -> [UInt8] {
            [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        func box(_ type: String, _ body: [UInt8]) -> [UInt8] { be4(body.count + 8) + Array(type.utf8) + body }
        let shortInfe = box("infe", [2, 0, 0, 0, 0, 1])   // only 6 bytes of body (too short for item_type)
        let trailingExif = Array("Exif".utf8)
        let iinf = box("iinf", [0, 0, 0, 0, 0, 1] + shortInfe + trailingExif)
        let ftyp = box("ftyp", Array("heic".utf8) + [0, 0, 0, 0])
        let truncInfeFile = folder.appendingPathComponent("trunc-infe.heic")
        try Data(ftyp + box("meta", [0, 0, 0, 0] + iinf)).write(to: truncInfeFile)
        #expect(EXIF.read(truncInfeFile) == nil)
    }

    @Test func rgbImageBoundsGuardsAndPreviewClamping() throws {
        let empty = RGBImage(width: 0, height: 0, pixels: [])
        #expect(empty.averageHash() == 0)
        #expect(throws: ExtractError.self) { _ = try empty.resized(width: 10, height: 10) }
        let badOut = folder.appendingPathComponent("bad-write.png")
        #expect(throws: ExtractError.self) { try empty.write(to: badOut, png: true) }
        #expect(!FileManager.default.fileExists(atPath: badOut.path))

        // PreviewImages must clamp huge pixel requests cleanly.
        let preview = try PreviewImages.make(.image, of: Self.pictures.appendingPathComponent("pattern-o6.jpg").path,
                                             at: nil, pixels: 100_000, in: folder)
        #expect(FileManager.default.fileExists(atPath: preview))
    }
    #endif

    #if canImport(AppKit)
    @Test func vectorPicturesAreDrawn() throws {
        // An SVG, which ImageIO doesn't open: red on the left, blue on the right, 800×400 points.
        let chart = folder.appendingPathComponent("chart.svg")
        try ##"<svg xmlns="http://www.w3.org/2000/svg" width="800" height="400"><rect width="400" height="400" fill="#f00"/><rect x="400" width="400" height="400" fill="#00f"/></svg>"##
            .write(to: chart, atomically: true, encoding: .utf8)
        let prepared = try ImageExtractor.prepare(chart, maxPixel: 1024, minSide: 256, to: folder, png: true)
        #expect(prepared.width == 800 && prepared.height == 400)
        let shown = try Self.decode(prepared.path)
        #expect(shown.width == 1024 && shown.height == 512)
        #expect(shown.quadrants == ["R", "B", "R", "B"])
        // An icon is still too small to say much.
        let icon = folder.appendingPathComponent("icon.svg")
        try ##"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24"><rect width="24" height="24" fill="#0f0"/></svg>"##
            .write(to: icon, atomically: true, encoding: .utf8)
        do {
            _ = try ImageExtractor.prepare(icon, maxPixel: 1024, minSide: 256, to: folder, png: true)
            Issue.record("a 24-point icon was read")
        } catch {
            #expect("\(error)" == "small image 24×24")
        }
    }
    #endif

    /// A picture's size and the color in the middle of each quadrant (top left, top right, bottom left, bottom right),
    /// as R, G, B or Y.
    static func decode(_ path: String) throws -> (width: Int, height: Int, quadrants: [String]) {
        let (width, height, rgb) = try pixels(path)
        let quadrants = [(1, 1), (3, 1), (1, 3), (3, 3)].map { (qx, qy) -> String in
            let i = ((qy * height / 4) * width + qx * width / 4) * 3
            let high = (rgb[i] > 128, rgb[i + 1] > 128, rgb[i + 2] > 128)
            switch high {
            case (true, false, false): return "R"
            case (false, true, false): return "G"
            case (false, false, true): return "B"
            case (true, true, false): return "Y"
            default: return "(\(rgb[i]),\(rgb[i + 1]),\(rgb[i + 2]))"
            }
        }
        return (width, height, quadrants)
    }

    /// Packed 8-bit RGB, decoded by the system's own reader.
    static func pixels(_ path: String) throws -> (Int, Int, [UInt8]) {
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ExtractError.unreadable(path) }
        let (width, height) = (image.width, image.height)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &rgba, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw ExtractError.unreadable(path) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var rgb = [UInt8]()
        rgb.reserveCapacity(width * height * 3)
        for i in stride(from: 0, to: rgba.count, by: 4) { rgb += rgba[i..<(i + 3)] }
        return (width, height, rgb)
        #else
        guard let image = RGBImage.load(path) else { throw ExtractError.unreadable(path) }
        return (image.width, image.height, image.pixels)
        #endif
    }
}
