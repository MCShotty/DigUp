// The two EXIF facts the indexer wants where ImageIO isn't there (Linux, Windows): the way the camera held the picture
// (orientation) and when it took it (DateTimeOriginal, as written). Found in a JPEG's APP1 segment, a TIFF's own tags,
// a WebP's EXIF chunk or a HEIF/AVIF file's Exif item; each holds a TIFF header → IFD0 → Exif IFD.
#if !canImport(ImageIO)
import Foundation

struct EXIF {
    var orientation = 1
    var dateTimeOriginal: String?
    /// The file is a TIFF that keeps its pixels in tiles (TileWidth in IFD0), which ffmpeg decodes as black.
    var tiled = false

    /// Reads the file's headers, not the file. Nil when it has no EXIF block this reader knows.
    static func read(_ url: URL) -> EXIF? {
        guard let file = FileBytes(url), let start = file.bytes(0, 12) else { return nil }
        if start[0] == 0xFF, start[1] == 0xD8 { return jpeg(file) }
        let tiffHeaders: [[UInt8]] = [[0x49, 0x49, 0x2A, 0x00], [0x4D, 0x4D, 0x00, 0x2A]]
        if tiffHeaders.contains(where: { start[0..<4].elementsEqual($0) }) {
            return parse(file, tiff: 0, end: file.size)
        }
        if start[0..<4].elementsEqual("RIFF".utf8), start[8..<12].elementsEqual("WEBP".utf8) { return webp(file) }
        if start[4..<8].elementsEqual("ftyp".utf8) { return heif(file) }
        return nil
    }

    /// Fast header-only pixel dimensions for TIFF and WebP so `ImageExtractor.prepare` avoids spawning `ffprobe`.
    static func dimensions(_ url: URL) -> (width: Int, height: Int)? {
        guard let file = FileBytes(url), let start = file.bytes(0, 12) else { return nil }
        let tiffHeaders: [[UInt8]] = [[0x49, 0x49, 0x2A, 0x00], [0x4D, 0x4D, 0x00, 0x2A]]
        if tiffHeaders.contains(where: { start[0..<4].elementsEqual($0) }) {
            return tiffDimensions(file)
        }
        if start[0..<4].elementsEqual("RIFF".utf8), start[8..<12].elementsEqual("WEBP".utf8) {
            return webpDimensions(file)
        }
        return nil
    }

    private static func tiffDimensions(_ file: FileBytes) -> (width: Int, height: Int)? {
        guard let order = file.bytes(0, 2) else { return nil }
        let little: Bool
        if order == [0x49, 0x49] { little = true }
        else if order == [0x4D, 0x4D] { little = false }
        else { return nil }
        guard file.u16(2, little: little) == 42, let ifd0 = file.u32(4, little: little),
              let count = file.u16(ifd0, little: little) else { return nil }
        var width: Int?, height: Int?
        for n in 0..<min(count, 500) {
            guard let entry = file.offset(ifd0, by: 2 + n * 12),
                  let tag = file.u16(entry, little: little),
                  let type = file.u16(entry + 2, little: little) else { break }
            if tag == 0x0100 || tag == 0x0101 {
                let value: Int? = if type == 3 { file.u16(entry + 8, little: little) }
                else if type == 4 { file.u32(entry + 8, little: little) }
                else { nil }
                if let value, value > 0 {
                    if tag == 0x0100 { width = value } else { height = value }
                }
            }
            if let w = width, let h = height { return (w, h) }
        }
        return nil
    }

    private static func webpDimensions(_ file: FileBytes) -> (width: Int, height: Int)? {
        guard let name = file.bytes(12, 4), let size = file.u32(16, little: true),
              let end = file.offset(20, by: size) else { return nil }
        if name.elementsEqual("VP8X".utf8), size >= 10, let b = file.bytes(24, 6) {
            let w = 1 + (Int(b[0]) | (Int(b[1]) << 8) | (Int(b[2]) << 16))
            let h = 1 + (Int(b[3]) | (Int(b[4]) << 8) | (Int(b[5]) << 16))
            return w > 0 && h > 0 ? (w, h) : nil
        }
        if name.elementsEqual("VP8L".utf8), size >= 5, file.byte(20) == 0x2F,
           let bits = file.u32(21, little: true) {
            let w = (bits & 0x3FFF) + 1
            let h = ((bits >> 14) & 0x3FFF) + 1
            return w > 0 && h > 0 ? (w, h) : nil
        }
        if name.elementsEqual("VP8 ".utf8), size >= 10, end <= file.size,
           let frameTag = file.byte(20), (frameTag & 1) == 0,
           file.bytes(23, 3) == [0x9D, 0x01, 0x2A],
           let rawW = file.u16(26, little: true), let rawH = file.u16(28, little: true) {
            let w = rawW & 0x3FFF
            let h = rawH & 0x3FFF
            return w > 0 && h > 0 ? (w, h) : nil
        }
        return nil
    }

    /// The APP1 segment that starts with "Exif\0\0", among the headers before the image data.
    private static func jpeg(_ file: FileBytes) -> EXIF? {
        var i = 2
        while i < 1 << 20, file.byte(i) == 0xFF {
            while i < 1 << 20, file.byte(i + 1) == 0xFF { i += 1 }
            guard let marker = file.byte(i + 1), marker != 0x00 else { return nil }
            if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) {   // markers without a length
                i += 2
                continue
            }
            if marker == 0xDA || marker == 0xD9 { break }   // the image data: no more headers
            guard let length = file.u16(i + 2, little: false), length >= 2 else { return nil }
            if marker == 0xE1, file.bytes(i + 4, 6)?.elementsEqual("Exif\0\0".utf8) == true {
                return parse(file, tiff: i + 10, end: min(file.size, i + 2 + length))
            }
            i += 2 + length
        }
        return nil
    }

    /// The RIFF chunk "EXIF" (after the image data, as WebP files order them); some writers start it with "Exif\0\0".
    private static func webp(_ file: FileBytes) -> EXIF? {
        var i = 12
        while let name = file.bytes(i, 4), let size = file.u32(i + 4, little: true) {
            guard let start = file.offset(i, by: 8), let end = file.offset(start, by: size),
                  let next = file.offset(end, by: size & 1) else { return nil }
            if name.elementsEqual("EXIF".utf8) {
                let tiff = file.bytes(start, 6)?.elementsEqual("Exif\0\0".utf8) == true
                    ? file.offset(start, by: 6) : start
                guard let tiff, tiff <= end else { return nil }
                return parse(file, tiff: tiff, end: end)
            }
            i = next
        }
        return nil
    }

    /// HEIF and AVIF: the meta box lists the file's items (iinf) and where their bytes are (iloc). The Exif item's
    /// bytes start with the offset of the TIFF header after them (ISO/IEC 23008-12, annex A).
    private static func heif(_ file: FileBytes) -> EXIF? {
        guard let meta = box("meta", in: 0..<file.size, file),
              let firstChild = file.offset(meta.lowerBound, by: 4), firstChild <= meta.upperBound
        else { return nil }
        let children = firstChild..<meta.upperBound   // meta is a full box: version and flags first
        let idat = box("idat", in: children, file)
        guard let iinf = box("iinf", in: children, file), let iloc = box("iloc", in: children, file),
              let exifItem = item(ofType: "Exif", in: iinf, file),
              let bytes = extent(ofItem: exifItem, in: iloc, idat: idat, file), bytes.length >= 4,
              let afterOffset = file.offset(bytes.start, by: 4),
              let skip = file.u32(bytes.start, little: false),
              let tiff = file.offset(afterOffset, by: skip),
              let end = file.offset(bytes.start, by: bytes.length), tiff <= end
        else { return nil }
        return parse(file, tiff: tiff, end: end)
    }

    /// The body (after size and type) of the first box named `type` among the boxes filling `range`.
    private static func box(_ type: String, in range: Range<Int>, _ file: FileBytes) -> Range<Int>? {
        var i = range.lowerBound
        while let body = file.offset(i, by: 8), body <= range.upperBound,
              let declared = file.u32(i, little: false), let name = file.bytes(i + 4, 4) {
            var header = 8, size = declared
            if declared == 1 {   // a 64-bit size follows
                guard let large = file.uint(body, 8) else { return nil }
                (header, size) = (16, large)
            } else if declared == 0 {   // to the end
                size = range.upperBound - i
            }
            guard size >= header, let end = file.offset(i, by: size), end <= range.upperBound else { return nil }
            if name.elementsEqual(type.utf8) { return (i + header)..<end }
            i = end
        }
        return nil
    }

    /// The id of the first item of `type` in an iinf box (its infe entries, version 2 or 3).
    private static func item(ofType type: String, in iinf: Range<Int>, _ file: FileBytes) -> Int? {
        guard let version = file.byte(iinf.lowerBound) else { return nil }
        guard let start = file.offset(iinf.lowerBound, by: version == 0 ? 6 : 8),
              start <= iinf.upperBound else { return nil }
        var i = start
        while let body = file.offset(i, by: 8), body <= iinf.upperBound,
              let size = file.u32(i, little: false), size >= 8 {
            guard let end = file.offset(i, by: size), end <= iinf.upperBound else { return nil }
            if file.bytes(i + 4, 4)?.elementsEqual("infe".utf8) == true,
               body < end, let infeVersion = file.byte(body), infeVersion >= 2 {
                let idSize = infeVersion == 2 ? 2 : 4
                if let typeOffset = file.offset(body, by: 4 + idSize + 2),
                   let typeEnd = file.offset(typeOffset, by: 4), typeEnd <= end,
                   file.bytes(typeOffset, 4)?.elementsEqual(type.utf8) == true {
                    return file.uint(body + 4, idSize)
                }
            }
            i = end
        }
        return nil
    }

    /// Where an item's bytes start in the file, and how many there are (its first extent), from an iloc box. Supports
    /// file-offset (method 0) and `idat`-relative (method 1) extents.
    private static func extent(ofItem wanted: Int, in iloc: Range<Int>, idat: Range<Int>?, _ file: FileBytes)
        -> (start: Int, length: Int)? {
        guard iloc.upperBound - iloc.lowerBound >= 8,
              let version = file.byte(iloc.lowerBound), version <= 2,
              let sizes = file.byte(iloc.lowerBound + 4),
              let more = file.byte(iloc.lowerBound + 5) else { return nil }
        let offsetSize = Int(sizes >> 4), lengthSize = Int(sizes & 15), baseSize = Int(more >> 4)
        let indexSize = version == 1 || version == 2 ? Int(more & 15) : 0
        func validSize(_ s: Int) -> Bool { s == 0 || s == 4 || s == 8 }
        guard validSize(offsetSize), validSize(lengthSize), validSize(baseSize), validSize(indexSize) else {
            return nil
        }
        let idWidth = version < 2 ? 2 : 4
        var i = iloc.lowerBound + 6
        guard idWidth <= iloc.upperBound - i, let count = file.uint(i, idWidth) else { return nil }
        i += idWidth
        let extentStride = indexSize + offsetSize + lengthSize
        let itemHeaderSize = idWidth + (version == 1 || version == 2 ? 2 : 0) + 2 + baseSize + 2
        let maxTotalExtents = 100_000
        var totalExtents = 0
        for _ in 0..<min(count, 100_000) {
            guard itemHeaderSize <= iloc.upperBound - i else { return nil }
            guard let id = file.uint(i, idWidth) else { return nil }
            i += idWidth
            var method = 0
            if version == 1 || version == 2 {
                guard let value = file.uint(i, 2) else { return nil }
                method = value & 15
                i += 2
            }
            i += 2   // data_reference_index
            guard let base = file.uint(i, baseSize), let extents = file.uint(i + baseSize, 2) else { return nil }
            i += baseSize + 2
            if extents > 1, extentStride == 0 { return nil }
            totalExtents += extents
            guard totalExtents <= maxTotalExtents else { return nil }
            if extentStride > 0 {
                guard extents <= (iloc.upperBound - i) / extentStride else { return nil }
            }
            var first: (start: Int, length: Int)?
            if id == wanted {
                for _ in 0..<extents {
                    guard extentStride <= iloc.upperBound - i else { return nil }
                    i += indexSize
                    guard let offset = file.uint(i, offsetSize), let length = file.uint(i + offsetSize, lengthSize)
                    else { return nil }
                    i += offsetSize + lengthSize
                    if first == nil {
                        if method == 0 {
                            guard let start = file.offset(base, by: offset), file.offset(start, by: length) != nil
                            else { return nil }
                            first = (start, length)
                        } else if method == 1, let idat {
                            guard let rel = file.offset(base, by: offset),
                                  let start = file.offset(idat.lowerBound, by: rel),
                                  let end = file.offset(start, by: length), end <= idat.upperBound
                            else { return nil }
                            first = (start, length)
                        }
                    }
                }
                return (method == 0 || method == 1) ? first : nil
            }
            i += extents * extentStride
            guard i <= iloc.upperBound else { return nil }
            if i == iloc.upperBound { break }
        }
        return nil
    }

    /// Validates an EXIF `YYYY:MM:DD HH:MM:SS` timestamp, rejecting NUL runs and zeroed dates (`0000:00:00 00:00:00`).
    static func isValidDate(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 19,
              bytes[4] == 0x3A, bytes[7] == 0x3A, bytes[10] == 0x20,
              bytes[13] == 0x3A, bytes[16] == 0x3A else { return false }
        func digits(_ start: Int, _ count: Int) -> Int? {
            var value = 0
            for index in start..<(start + count) {
                let b = bytes[index]
                guard b >= 0x30, b <= 0x39 else { return nil }
                value = value * 10 + Int(b - 0x30)
            }
            return value
        }
        guard let year = digits(0, 4), (1900...2199).contains(year),
              let month = digits(5, 2), (1...12).contains(month),
              let day = digits(8, 2), (1...31).contains(day),
              let hour = digits(11, 2), (0...23).contains(hour),
              let minute = digits(14, 2), (0...59).contains(minute),
              let second = digits(17, 2), (0...59).contains(second) else { return false }
        return true
    }

    /// A TIFF header at `tiff` and the IFDs it points to, within `end`.
    private static func parse(_ file: FileBytes, tiff: Int, end: Int) -> EXIF? {
        guard let headerEnd = file.offset(tiff, by: 8), headerEnd <= end,
              let order = file.bytes(tiff, 2) else { return nil }
        let little: Bool
        if order == [0x49, 0x49] { little = true }
        else if order == [0x4D, 0x4D] { little = false }
        else { return nil }
        func u16(_ at: Int) -> Int? {
            guard at >= tiff, let after = file.offset(at, by: 2), after <= end else { return nil }
            return file.u16(at, little: little)
        }
        func u32(_ at: Int) -> Int? {
            guard at >= tiff, let after = file.offset(at, by: 4), after <= end else { return nil }
            return file.u32(at, little: little)
        }
        guard u16(tiff + 2) == 42 else { return nil }
        /// Calls `visit(tag, type, count, valueAt)` for each entry of the IFD at `at`.
        func scan(_ at: Int, _ visit: (Int, Int, Int, Int) -> Void) {
            guard let count = u16(at) else { return }
            for n in 0..<min(count, 500) {
                guard let entry = file.offset(at, by: 2 + n * 12) else { return }
                guard let tag = u16(entry), let type = u16(entry + 2), let number = u32(entry + 4) else { return }
                visit(tag, type, number, entry + 8)
            }
        }
        var exif = EXIF()
        var exifIFD: Int?
        guard let ifd0 = u32(tiff + 4) else { return nil }
        guard let ifd0Start = file.offset(tiff, by: ifd0), ifd0Start <= end else { return nil }
        scan(ifd0Start) { tag, type, _, at in
            if tag == 0x0112, type == 3, let value = u16(at) { exif.orientation = value }
            if tag == 0x8769, (type == 4 || type == 13), let offset = u32(at),
               let start = file.offset(tiff, by: offset), start <= end { exifIFD = start }
            if tag == 0x0142, tiff == 0 { exif.tiled = true }
        }
        if let exifIFD {
            scan(exifIFD) { tag, type, count, at in
                guard tag == 0x9003, type == 2, count >= 19, let offset = u32(at),
                      let start = file.offset(tiff, by: offset),
                      let after = file.offset(start, by: 19), after <= end,
                      let text = file.bytes(start, 19), isValidDate(text) else { return }
                exif.dateTimeOriginal = String(decoding: text, as: UTF8.self)
            }
        }
        return exif
    }
}

/// A file read where asked, 64 KB at a time: a TIFF's tags often sit after its pixels, and the file can be big.
private final class FileBytes {
    static let blockSize = 1 << 16
    let size: Int
    private let handle: FileHandle
    private var blocks: [Int: [UInt8]] = [:]

    init?(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url), let end = try? handle.seekToEnd(),
              end <= UInt64(Int.max) else { return nil }
        self.handle = handle
        size = Int(end)
    }

    deinit { try? handle.close() }

    func byte(_ at: Int) -> UInt8? {
        guard at >= 0, at < size else { return nil }
        let index = at / Self.blockSize
        if blocks[index] == nil {
            guard blocks.count < 32 else { return nil }   // 2 MB of headers: not a picture this reader knows
            try? handle.seek(toOffset: UInt64(index * Self.blockSize))
            blocks[index] = (try? handle.read(upToCount: Self.blockSize)).map { [UInt8]($0) } ?? []
        }
        let block = blocks[index]!, offset = at - index * Self.blockSize
        return offset < block.count ? block[offset] : nil
    }

    func bytes(_ at: Int, _ count: Int) -> [UInt8]? {
        guard offset(at, by: count) != nil else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(count)
        for i in at..<(at + count) {
            guard let value = byte(i) else { return nil }
            out.append(value)
        }
        return out
    }

    /// Add a file-derived position and length only when the resulting position is inside the file.
    func offset(_ at: Int, by count: Int) -> Int? {
        guard at >= 0, at <= size, count >= 0, count <= size - at else { return nil }
        return at + count
    }

    /// An unsigned big-endian number of `width` bytes (0, 1, 2, 4 or 8; 0 reads as 0, as iloc means it).
    func uint(_ at: Int, _ width: Int) -> Int? {
        guard width >= 0 else { return nil }
        guard width > 0 else { return at >= 0 && at <= size ? 0 : nil }
        guard width <= 8, let raw = bytes(at, width) else { return nil }
        let value = raw.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return value <= UInt64(Int.max) ? Int(value) : nil
    }

    func u16(_ at: Int, little: Bool) -> Int? {
        guard let b = bytes(at, 2) else { return nil }
        return little ? Int(b[0]) | Int(b[1]) << 8 : Int(b[0]) << 8 | Int(b[1])
    }

    func u32(_ at: Int, little: Bool) -> Int? {
        guard let b = bytes(at, 4) else { return nil }
        return little ? Int(b[0]) | Int(b[1]) << 8 | Int(b[2]) << 16 | Int(b[3]) << 24
                      : Int(b[0]) << 24 | Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
    }
}
#endif
