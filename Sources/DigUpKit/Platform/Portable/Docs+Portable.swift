// Word-processor files without the Cocoa text system (Linux, Windows): docx and odt from the XML inside their zip
// (miniz, Vendor/miniz), rtf stripped of its control words. Legacy .doc isn't read here.
#if !canImport(AppKit)
import CMiniz
import Foundation

extension DocExtractor {
    static func richText(of url: URL, type ext: String) throws -> String {
        switch ext {
        case "docx":
            let zip = try ZipArchive(url)
            let main = try OfficeText.mainPart(zip, default: "word/document.xml")
            var text = docxText(try zip.required(main))
            // Also read footnotes, endnotes, comments, headers and footers linked from the main document part.
            if text.utf8.count < OfficeText.maxCharacters, let links = try? OfficeText.relationships(of: main, in: zip) {
                let extraSuffixes = ["/footnotes", "/endnotes", "/comments", "/header", "/footer"]
                let extras = links.values
                    .filter { link in extraSuffixes.contains(where: link.type.hasSuffix) }
                    .map(\.target)
                    .sorted()
                var seen = Set<String>([main])
                for part in extras where seen.insert(part).inserted && text.utf8.count < OfficeText.maxCharacters {
                    if let xml = try? zip.data(part) {
                        let extra = docxText(xml)
                        if !extra.isEmpty {
                            text += text.isEmpty ? extra : "\n\n" + extra
                        }
                    }
                }
            }
            return text
        case "odt":
            let zip = try ZipArchive(url)
            if try OfficeText.isEncryptedOpenDocument(zip) { throw ExtractError.locked }
            return odtText(try zip.required("content.xml"))
        case "rtf":
            return RTF.text(try readText(url))
        default:
            throw ExtractError.unreadable("legacy Word (.doc) files aren't read on this system")
        }
    }

    /// WordprocessingML (`word/document.xml`): concatenates `<w:t>` runs without inserting spaces at inline tags,
    /// skips field codes (`w:instrText`), tracked deletions (`w:del`/`w:delText`/`w:moveFrom`) and duplicate
    /// `mc:Fallback` shapes, and caps output at `OfficeText.maxCharacters`.
    static func docxText(_ xml: [UInt8]) -> String {
        var scan = XMLScanner(xml)
        var out = ""
        var stack: [String] = []
        var bufferedBytes = 0
        var inText = 0
        var skipped = 0
        func appendText(_ chunk: String) {
            guard !chunk.isEmpty else { return }
            if stack.isEmpty {
                out += chunk
            } else {
                stack[stack.count - 1] += chunk
                bufferedBytes += chunk.utf8.count
            }
        }
        func emitParagraph(_ raw: String) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return }
            out += line
            out += "\n"
        }
        while out.utf8.count + bufferedBytes < OfficeText.maxCharacters, let event = scan.next() {
            switch event {
            case .open(let name, _, let empty):
                if scan.localEquals(name, "p") {
                    if !empty { stack.append("") }
                } else if scan.localEquals(name, "t") {
                    if !empty { inText += 1 }
                } else if scan.localEquals(name, "br") || scan.localEquals(name, "cr") {
                    if skipped == 0 { appendText("\n") }
                } else if scan.localEquals(name, "tab") {
                    if skipped == 0 { appendText(" ") }
                } else if scan.localEquals(name, "noBreakHyphen") {
                    if skipped == 0 { appendText("-") }
                } else if scan.localEquals(name, "instrText") || scan.localEquals(name, "delText")
                            || scan.localEquals(name, "del") || scan.localEquals(name, "moveFrom")
                            || scan.localEquals(name, "Fallback") {
                    if !empty { skipped += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "p") {
                    if let finished = stack.popLast() {
                        bufferedBytes = max(0, bufferedBytes - finished.utf8.count)
                        emitParagraph(finished)
                    }
                } else if scan.localEquals(name, "t") {
                    inText = max(0, inText - 1)
                } else if scan.localEquals(name, "instrText") || scan.localEquals(name, "delText")
                            || scan.localEquals(name, "del") || scan.localEquals(name, "moveFrom")
                            || scan.localEquals(name, "Fallback") {
                    skipped = max(0, skipped - 1)
                }
            case .text(let range, let raw):
                if inText > 0, skipped == 0 {
                    appendText(scan.string(range, raw: raw))
                }
            }
        }
        while let remaining = stack.popLast() { emitParagraph(remaining) }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// OpenDocument Text (`content.xml`): concatenates inline spans inside `<text:p>`/`<text:h>` without splitting
    /// words, turns `<text:s>`/`<text:tab>` into spaces and `<text:line-break>` into line breaks, skips tracked
    /// deletions and comment metadata, and caps output at `OfficeText.maxCharacters`.
    static func odtText(_ xml: [UInt8]) -> String {
        var scan = XMLScanner(xml)
        var out = ""
        var stack: [String] = []
        var bufferedBytes = 0
        var skipped = 0
        func appendText(_ chunk: String) {
            guard !chunk.isEmpty, !stack.isEmpty else { return }
            stack[stack.count - 1] += chunk
            bufferedBytes += chunk.utf8.count
        }
        func emitParagraph(_ raw: String) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return }
            out += line
            out += "\n"
        }
        while out.utf8.count + bufferedBytes < OfficeText.maxCharacters, let event = scan.next() {
            switch event {
            case .open(let name, _, let empty):
                if scan.localEquals(name, "p") || scan.localEquals(name, "h") {
                    if !empty { stack.append("") }
                } else if scan.localEquals(name, "s") || scan.localEquals(name, "tab") {
                    if !stack.isEmpty, skipped == 0 { appendText(" ") }
                } else if scan.localEquals(name, "line-break") {
                    if !stack.isEmpty, skipped == 0 { appendText("\n") }
                } else if scan.localEquals(name, "tracked-changes") || scan.localEquals(name, "deletion")
                            || scan.localEquals(name, "creator") || scan.localEquals(name, "date")
                            || scan.localEquals(name, "binary-data") {
                    if !empty { skipped += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "p") || scan.localEquals(name, "h") {
                    if let finished = stack.popLast() {
                        bufferedBytes = max(0, bufferedBytes - finished.utf8.count)
                        emitParagraph(finished)
                    }
                } else if scan.localEquals(name, "tracked-changes") || scan.localEquals(name, "deletion")
                            || scan.localEquals(name, "creator") || scan.localEquals(name, "date")
                            || scan.localEquals(name, "binary-data") {
                    skipped = max(0, skipped - 1)
                }
            case .text(let range, let raw):
                if !stack.isEmpty, skipped == 0 {
                    appendText(scan.string(range, raw: raw))
                }
            }
        }
        while let remaining = stack.popLast() { emitParagraph(remaining) }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One entry of a zip file, as text.
enum Zip {
    /// The most an entry may declare (`ZipArchive.maxEntrySize`). The indexer keeps at most 5,000 chunks of a document
    /// (about 9 M characters), so 64 MB of XML is already far more than it can use.
    static let maxEntryBytes = UInt64(ZipArchive.maxEntrySize)

    static func entry(_ name: String, in url: URL) throws -> String {
        String(decoding: try ZipArchive(url).required(name), as: UTF8.self)
    }
}

/// A zip file's entries, through miniz (reading through `FileReader`, so any file name opens). Platform/Apple has the
/// same name.
final class ZipArchive {
    private let reader: FileReader
    private let zip: UnsafeMutablePointer<mz_zip_archive>
    private var open = false

    init(_ url: URL) throws {
        reader = try FileReader(url)
        // miniz reads a bad central directory from a broken or truncated file (a .docx that is really an OLE2
        // compound document — magic D0 CF 11 E0 —, or a zip cut short by a half-synced cloud file) and can crash
        // rather than fail. Reject anything that isn't a well-formed zip before miniz sees it: the local header and,
        // crucially, the end-of-central-directory record ("PK\x05\x06" in the last 64 KiB + 22 bytes; a zip without
        // one is truncated, and that's exactly what trips miniz's reader).
        var header = [UInt8](repeating: 0, count: 4)
        guard reader.size >= 22, reader.read(at: 0, into: &header, count: 4) == 4,
              header[0] == 0x50, header[1] == 0x4B else {
            throw ExtractError.unreadable("not a zip file")
        }
        let maxTail: UInt64 = 65_557   // 22-byte EOCD header + max 65,535-byte archive comment
        let eocdStart = reader.size > maxTail ? reader.size - maxTail : 0
        var tail = [UInt8](repeating: 0, count: Int(reader.size - eocdStart))
        let tailRead = reader.read(at: eocdStart, into: &tail, count: tail.count)
        guard tailRead == tail.count, zipHasEndOfCentralDirectory(tail) else {
            throw ExtractError.unreadable("not a zip file (truncated)")
        }
        zip = UnsafeMutablePointer<mz_zip_archive>.allocate(capacity: 1)
        zip.initialize(to: mz_zip_archive())
        zip.pointee.m_pIO_opaque = reader.opaque
        zip.pointee.m_pRead = { opaque, offset, buffer, count in
            guard let buffer else { return 0 }
            return FileReader.from(opaque).read(at: offset, into: buffer, count: count)
        }
        guard mz_zip_reader_init(zip, reader.size, 0) != 0 else { throw ExtractError.unreadable("not a zip file") }
        open = true
    }

    deinit {
        if open { mz_zip_reader_end(zip) }   // miniz reads through `reader` until here
        zip.deinitialize(count: 1)
        zip.deallocate()
    }

    /// The entry's bytes, or nil when the zip has no such entry. Its declared size is checked first, before anything is
    /// allocated for it: a zip of a few KB can declare gigabytes, and extracting allocates the declared size whole.
    func data(_ name: String) throws -> [UInt8]? {
        let index = mz_zip_reader_locate_file(zip, name, nil, 0)
        guard index >= 0 else { return nil }
        var stat = mz_zip_archive_file_stat()
        guard mz_zip_reader_file_stat(zip, mz_uint(index), &stat) != 0 else {
            throw ExtractError.unreadable("can't read \(name)")
        }
        if stat.m_is_encrypted != 0 { throw ExtractError.locked }
        guard stat.m_uncomp_size <= UInt64(Self.maxEntrySize) else {
            throw ExtractError.unreadable("\(name) is \(stat.m_uncomp_size >> 20) MB, more than is read")
        }
        let count = Int(stat.m_uncomp_size)
        if count == 0 {
            guard mz_zip_reader_extract_to_mem(zip, mz_uint(index), nil, 0, 0) != 0 else {
                throw ExtractError.unreadable("can't read \(name)")
            }
            return []
        }
        var out = [UInt8](repeating: 0, count: count)
        let ok = out.withUnsafeMutableBytes { buffer in
            mz_zip_reader_extract_to_mem(zip, mz_uint(index), buffer.baseAddress, buffer.count, 0)
        }
        guard ok != 0 else { throw ExtractError.unreadable("can't read \(name)") }
        return out
    }
}

/// A zip always ends with its end-of-central-directory record, "PK\x05\x06", whose 2-byte comment length matches the
/// remaining bytes in the file. Without a valid EOCD the file is cut short and miniz can crash.
private func zipHasEndOfCentralDirectory(_ tail: [UInt8]) -> Bool {
    guard tail.count >= 22 else { return false }
    for i in stride(from: tail.count - 22, through: 0, by: -1) {
        if tail[i] == 0x50, tail[i + 1] == 0x4B, tail[i + 2] == 0x05, tail[i + 3] == 0x06 {
            let commentLen = Int(tail[i + 20]) | (Int(tail[i + 21]) << 8)
            if i + 22 + commentLen == tail.count { return true }
        }
    }
    return false
}

/// Rich Text Format, read for its words: control words dropped (paragraphs and lines kept as line breaks), escapes
/// decoded, `\binN` binary runs skipped cleanly, destination groups skipped, output capped at `OfficeText.maxCharacters`.
enum RTF {
    private static let skippedGroups: Set<String> = [
        "fonttbl", "colortbl", "stylesheet", "info", "pict", "header", "footer", "headerl", "headerr", "footerl",
        "footerr", "listtable", "listoverridetable", "rsidtbl", "generator", "themedata", "colorschememapping",
        "datastore", "xmlnstbl", "latentstyles", "pgdsctbl", "filetbl", "revtbl", "mmathPr", "fldinst", "object",
    ]

    private static let windows1252Specials: [UInt8: UInt32] = [
        0x80: 0x20AC, 0x82: 0x201A, 0x83: 0x0192, 0x84: 0x201E, 0x85: 0x2026, 0x86: 0x2020, 0x87: 0x2021,
        0x88: 0x02C6, 0x89: 0x2030, 0x8A: 0x0160, 0x8B: 0x2039, 0x8C: 0x0152, 0x8E: 0x017D, 0x91: 0x2018,
        0x92: 0x2019, 0x93: 0x201C, 0x94: 0x201D, 0x95: 0x2022, 0x96: 0x2013, 0x97: 0x2014, 0x98: 0x02DC,
        0x99: 0x2122, 0x9A: 0x0161, 0x9B: 0x203A, 0x9C: 0x0153, 0x9E: 0x017E, 0x9F: 0x0178,
    ]

    static func text(_ rtf: String) -> String {
        var copy = rtf
        copy.makeContiguousUTF8()
        return copy.utf8.withContiguousStorageIfAvailable { bytes in
            parse(bytes)
        } ?? ""
    }

    private static func parse(_ bytes: UnsafeBufferPointer<UInt8>) -> String {
        let count = bytes.count
        var out = ""
        out.reserveCapacity(min(count, 1 << 20))
        var i = 0
        var skipDepth = 0              // inside a skipped group: its nesting depth
        var unicodeSkip = 1            // \ucN: characters after \uN to skip
        var unicodeSkipStack: [Int] = []
        var pendingSkip = 0
        var pendingSurrogate: UInt16?  // UTF-16 high surrogate awaiting its low surrogate

        func isLetter(_ b: UInt8) -> Bool { (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) }
        func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
        func hexValue(_ b: UInt8) -> UInt8? {
            if b >= 0x30 && b <= 0x39 { return b - 0x30 }
            if b >= 0x61 && b <= 0x66 { return b - 0x61 + 10 }
            if b >= 0x41 && b <= 0x46 { return b - 0x41 + 10 }
            return nil
        }
        /// Parses an optional signed integer parameter after a control word, advancing `j` past digits and optional space.
        func parseNumber(from start: Int, into j: inout Int) -> (value: Int?, positiveOverflow: Bool) {
            var pos = start
            var negative = false
            if pos < count, bytes[pos] == 0x2D { negative = true; pos += 1 }
            let digitStart = pos
            var value: Int64 = 0
            var overflowed = false
            while pos < count, isDigit(bytes[pos]) {
                let d = Int64(bytes[pos] - 0x30)
                if !overflowed {
                    if value > (Int64.max - d) / 10 { overflowed = true } else { value = value * 10 + d }
                }
                pos += 1
            }
            let hasDigits = pos > digitStart
            if pos < count, bytes[pos] == 0x20 { pos += 1 }   // space delimiting a control word is consumed
            j = pos
            if hasDigits, overflowed { return (nil, !negative) }
            guard hasDigits else { return (nil, false) }
            let signed = negative ? -value : value
            return (Int(exactly: signed), false)
        }
        func wordEquals(_ start: Int, _ end: Int, _ target: StaticString) -> Bool {
            let n = target.utf8CodeUnitCount
            guard end - start == n else { return false }
            return target.withUTF8Buffer { buf in
                for k in 0..<n where bytes[start + k] != buf[k] { return false }
                return true
            }
        }
        /// Skips a `\binN` control word starting after `\` at `pos`; returns the new index if matched, else nil.
        func skipBinControlWord(afterBackslash pos: Int) -> Int? {
            guard pos + 3 <= count, bytes[pos] == 0x62, bytes[pos + 1] == 0x69, bytes[pos + 2] == 0x6E else {
                return nil   // "bin"
            }
            let afterWord = pos + 3
            if afterWord < count, isLetter(bytes[afterWord]) { return nil }   // e.g. \binary
            var j = afterWord
            let (parsed, positiveOverflow) = parseNumber(from: afterWord, into: &j)
            if positiveOverflow { return count }
            let skipCount = max(0, parsed ?? 0)
            return min(count, j + min(skipCount, count - j))
        }

        while i < count, out.utf8.count < OfficeText.maxCharacters {
            let b = bytes[i]
            if skipDepth > 0 {
                if b == 0x7B {   // '{'
                    skipDepth += 1
                    i += 1
                } else if b == 0x7D {   // '}'
                    skipDepth -= 1
                    i += 1
                } else if b == 0x5C {   // '\\'
                    if let afterBin = skipBinControlWord(afterBackslash: i + 1) {
                        i = afterBin
                    } else {
                        i = min(count, i + 2)
                    }
                } else {
                    i += 1
                }
                continue
            }
            switch b {
            case 0x7B:   // '{'
                var j = i + 1
                while j < count, bytes[j] == 0x20 || bytes[j] == 0x09 || bytes[j] == 0x0D || bytes[j] == 0x0A {
                    j += 1
                }
                if j < count, bytes[j] == 0x5C {   // '\\'
                    j += 1
                    if j < count, bytes[j] == 0x2A {   // {\* …}: a destination readers may ignore
                        skipDepth = 1
                        i = j + 1
                        continue
                    }
                    let wordStart = j
                    while j < count, isLetter(bytes[j]), j - wordStart < 32 { j += 1 }
                    let wordEnd = j
                    while j < count, isLetter(bytes[j]) { j += 1 }
                    if wordEnd > wordStart, wordEnd - wordStart < 32 {
                        let word = String(decoding: bytes[wordStart..<wordEnd], as: UTF8.self)
                        if skippedGroups.contains(word) {
                            skipDepth = 1
                            i = j
                            continue
                        }
                    }
                }
                unicodeSkipStack.append(unicodeSkip)
                i += 1
            case 0x7D:   // '}'
                if let saved = unicodeSkipStack.popLast() { unicodeSkip = saved }
                pendingSkip = 0
                pendingSurrogate = nil
                i += 1
            case 0x5C:   // '\\'
                i += 1
                guard i < count else { break }
                let next = bytes[i]
                if next == 0x27 {   // \'hh: a byte in the document's code page (Windows-1252 here)
                    if i + 2 < count, let hi = hexValue(bytes[i + 1]), let lo = hexValue(bytes[i + 2]) {
                        let byte = (hi << 4) | lo
                        if pendingSkip > 0 {
                            pendingSkip -= 1
                        } else {
                            pendingSurrogate = nil
                            out.unicodeScalars.append(windows1252(byte))
                        }
                        i += 3
                    } else {
                        i += 1
                    }
                } else if isLetter(next) {
                    let wordStart = i
                    var j = i
                    while j < count, isLetter(bytes[j]) { j += 1 }
                    let wordEnd = j
                    let paramStart = j
                    let (parsedNumber, positiveOverflow) = parseNumber(from: paramStart, into: &j)
                    let wordLen = wordEnd - wordStart
                    if wordLen <= 32 {
                        if wordEquals(wordStart, wordEnd, "bin") {
                            if positiveOverflow {
                                j = count
                            } else {
                                let skipCount = max(0, parsedNumber ?? 0)
                                j = min(count, j + min(skipCount, count - j))
                            }
                        } else if wordEquals(wordStart, wordEnd, "par") || wordEquals(wordStart, wordEnd, "line")
                                    || wordEquals(wordStart, wordEnd, "sect") || wordEquals(wordStart, wordEnd, "page")
                                    || wordEquals(wordStart, wordEnd, "row") {
                            pendingSurrogate = nil
                            out.append("\n")
                        } else if wordEquals(wordStart, wordEnd, "tab") || wordEquals(wordStart, wordEnd, "cell") {
                            pendingSurrogate = nil
                            out.append("\t")
                        } else if wordEquals(wordStart, wordEnd, "emdash") {
                            pendingSurrogate = nil
                            out.append("—")
                        } else if wordEquals(wordStart, wordEnd, "endash") {
                            pendingSurrogate = nil
                            out.append("–")
                        } else if wordEquals(wordStart, wordEnd, "lquote") {
                            pendingSurrogate = nil
                            out.append("‘")
                        } else if wordEquals(wordStart, wordEnd, "rquote") {
                            pendingSurrogate = nil
                            out.append("’")
                        } else if wordEquals(wordStart, wordEnd, "ldblquote") {
                            pendingSurrogate = nil
                            out.append("“")
                        } else if wordEquals(wordStart, wordEnd, "rdblquote") {
                            pendingSurrogate = nil
                            out.append("”")
                        } else if wordEquals(wordStart, wordEnd, "bullet") {
                            pendingSurrogate = nil
                            out.append("•")
                        } else if wordEquals(wordStart, wordEnd, "uc") {
                            unicodeSkip = max(0, parsedNumber ?? 1)
                        } else if wordEquals(wordStart, wordEnd, "u") {
                            // \uN is a signed 16-bit UTF-16 code unit (negative values wrap); surrogate pairs combine
                            // into one scalar. Out-of-range values from broken files are ignored rather than trapping.
                            if let value = parsedNumber, (-65536..<65536).contains(value) {
                                let codeUnit = UInt16(value < 0 ? value + 65536 : value)
                                if (0xD800...0xDBFF).contains(codeUnit) {
                                    pendingSurrogate = codeUnit
                                } else if (0xDC00...0xDFFF).contains(codeUnit) {
                                    if let high = pendingSurrogate {
                                        let combined = 0x10000 + ((UInt32(high - 0xD800) << 10) | UInt32(codeUnit - 0xDC00))
                                        if let scalar = Unicode.Scalar(combined) { out.unicodeScalars.append(scalar) }
                                    }
                                    pendingSurrogate = nil
                                } else {
                                    pendingSurrogate = nil
                                    if let scalar = Unicode.Scalar(UInt32(codeUnit)) { out.unicodeScalars.append(scalar) }
                                }
                            } else {
                                pendingSurrogate = nil
                            }
                            pendingSkip = unicodeSkip
                        }
                    }
                    i = j
                } else {
                    switch next {
                    case 0x5C:   // '\\'
                        pendingSurrogate = nil
                        out.append("\\")
                    case 0x7B:   // '{'
                        pendingSurrogate = nil
                        out.append("{")
                    case 0x7D:   // '}'
                        pendingSurrogate = nil
                        out.append("}")
                    case 0x7E:   // '~'
                        pendingSurrogate = nil
                        out.append(" ")
                    case 0x5F:   // '_' (non-breaking hyphen)
                        pendingSurrogate = nil
                        out.append("-")
                    case 0x0A, 0x0D:
                        pendingSurrogate = nil
                        out.append("\n")
                    default: break   // \-, \:, \| and other symbols
                    }
                    i += 1
                }
            case 0x0D, 0x0A:
                i += 1
            default:
                // Advance one UTF-8 scalar if pendingSkip > 0, else bulk-copy a run of plain text bytes.
                if pendingSkip > 0 {
                    pendingSkip -= 1
                    i += 1
                    while i < count, (bytes[i] & 0xC0) == 0x80 { i += 1 }
                } else {
                    pendingSurrogate = nil
                    let textStart = i
                    i += 1
                    let maxEnd = min(count, textStart + max(1, OfficeText.maxCharacters - out.utf8.count))
                    while i < maxEnd {
                        let nb = bytes[i]
                        if nb == 0x7B || nb == 0x7D || nb == 0x5C || nb == 0x0D || nb == 0x0A { break }
                        i += 1
                    }
                    while i < count, (bytes[i] & 0xC0) == 0x80 { i += 1 }
                    out += String(decoding: bytes[textStart..<i], as: UTF8.self)
                }
            }
        }
        return out
    }

    /// Windows-1252's upper half; the rest is Latin-1.
    private static func windows1252(_ byte: UInt8) -> Unicode.Scalar {
        Unicode.Scalar(windows1252Specials[byte] ?? UInt32(byte)) ?? " "
    }
}
#endif
