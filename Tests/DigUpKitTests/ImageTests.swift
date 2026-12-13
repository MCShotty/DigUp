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
