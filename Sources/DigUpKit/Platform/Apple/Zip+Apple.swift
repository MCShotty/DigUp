// Zip files on macOS, for the spreadsheets and presentations the Cocoa text system doesn't read (`OfficeText`): the
// central directory read here, deflated entries inflated by the Compression framework. Platform/Portable has the same
// name over miniz.
#if canImport(AppKit)
import Compression
import Foundation

final class ZipArchive {
    private struct Entry {
        let method: Int
        let compressedSize: Int
        let size: Int
        let headerOffset: Int
        let encrypted: Bool
    }

    private let file: Data
    private var entries: [String: Entry] = [:]
    private var lowerEntries: [String: Entry] = [:]

    init(_ url: URL) throws {
        file = try Data(contentsOf: url, options: .mappedIfSafe)
        guard file.count >= 22 else { throw ExtractError.unreadable("not a zip file") }
        // The end of the central directory: the last 22 bytes, unless a comment (up to 64 KB) follows it.
        let minEnd = max(0, file.count - 22 - 0xFFFF)
        var end = file.count - 22
        var foundEnd: Int?
        while end >= minEnd {
            if (try? number(end, 4)) == 0x0605_4B50,
               let commentLength = try? number(end + 20, 2),
               end + 22 + commentLength == file.count {
                foundEnd = end
                break
            }
            end -= 1
        }
        guard let eocd = foundEnd else { throw ExtractError.unreadable("not a zip file") }
        let count = try number(eocd + 10, 2)
        let directorySize = try number(eocd + 12, 4)
        var offset = try number(eocd + 16, 4)
        guard count != 0xFFFF, directorySize != 0xFFFF_FFFF, offset != 0xFFFF_FFFF else {
            throw ExtractError.unreadable("zip64 files aren't read")
        }
        for _ in 0..<count {
            guard try number(offset, 4) == 0x0201_4B50 else { throw ExtractError.unreadable("damaged zip file") }
            let flags = try number(offset + 8, 2)
            let method = try number(offset + 10, 2)
            let compressedSize = try number(offset + 20, 4)
            let size = try number(offset + 24, 4)
            let nameLength = try number(offset + 28, 2)
            let skip = try number(offset + 30, 2) + number(offset + 32, 2)   // extra field, comment
            let headerOffset = try number(offset + 42, 4)
            guard compressedSize != 0xFFFF_FFFF, size != 0xFFFF_FFFF, headerOffset != 0xFFFF_FFFF else {
                throw ExtractError.unreadable("zip64 files aren't read")
            }
            guard offset <= file.count - 46, nameLength <= file.count - offset - 46,
                  skip <= file.count - offset - 46 - nameLength else {
                throw ExtractError.unreadable("damaged zip file")
            }
            let name = String(decoding: file[(offset + 46)..<(offset + 46 + nameLength)], as: UTF8.self)
            let entry = Entry(method: method, compressedSize: compressedSize, size: size, headerOffset: headerOffset,
                              encrypted: (flags & 1) != 0)
            entries[name] = entry
            let lower = name.lowercased()
            if lowerEntries[lower] == nil { lowerEntries[lower] = entry }
            offset += 46 + nameLength + skip
        }
    }

    /// The entry's bytes, or nil when the zip has no such entry.
    func data(_ name: String) throws -> [UInt8]? {
        guard let entry = entries[name] ?? lowerEntries[name.lowercased()] else { return nil }
        if entry.encrypted { throw ExtractError.locked }
        guard entry.size >= 0, entry.compressedSize >= 0, entry.size <= Self.maxEntrySize,
              entry.compressedSize <= Self.maxEntrySize else {
            throw ExtractError.unreadable("\(name) is \(max(entry.size, entry.compressedSize) >> 20) MB, more than is read")
        }
        let header = entry.headerOffset
        guard try number(header, 4) == 0x0403_4B50 else { throw ExtractError.unreadable("damaged zip file") }
        let start = header + 30 + (try number(header + 26, 2)) + (try number(header + 28, 2))
        guard start >= 0, start <= file.count, entry.compressedSize <= file.count - start else {
            throw ExtractError.unreadable("damaged zip file")
        }
        let stored = file[start..<(start + entry.compressedSize)]
        switch entry.method {
        case 0:
            guard entry.compressedSize == entry.size else { throw ExtractError.unreadable("damaged zip file") }
            return Array(stored)
        case 8:
            guard entry.size > 0 else { return [] }
            guard entry.compressedSize > 0 else { throw ExtractError.unreadable("can't inflate \(name)") }
            var out = [UInt8](repeating: 0, count: entry.size)
            // COMPRESSION_ZLIB is raw deflate, as zip stores it.
            let written = stored.withUnsafeBytes { source -> Int in
                guard let srcBase = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return out.withUnsafeMutableBytes { target -> Int in
                    guard let dstBase = target.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(dstBase, entry.size, srcBase, entry.compressedSize, nil,
                                                     COMPRESSION_ZLIB)
                }
            }
            guard written == entry.size else { throw ExtractError.unreadable("can't inflate \(name)") }
            return out
        default:
            throw ExtractError.unreadable("unknown compression in \(name)")
        }
    }

    /// A little-endian number of `size` bytes at `offset`.
    private func number(_ offset: Int, _ size: Int) throws -> Int {
        guard offset >= 0, size >= 0, offset <= file.count, size <= file.count - offset else {
            throw ExtractError.unreadable("damaged zip file")
        }
        var value = 0
        for index in (offset..<(offset + size)).reversed() { value = value << 8 | Int(file[file.startIndex + index]) }
        return value
    }
}
#endif
