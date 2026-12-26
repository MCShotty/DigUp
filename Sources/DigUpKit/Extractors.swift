import Foundation

enum ExtractError: Error, CustomStringConvertible {
    case unreadable(String)
    case tooSmall(Int, Int)
    case locked
    case empty(String)
    /// Not for the index after all, once read (code that a program made, or that holds a private key).
    case leftOut(String)

    var description: String {
        switch self {
        case .unreadable(let why): "unreadable: \(why)"
        case .tooSmall(let width, let height): "small image \(width)×\(height)"
        case .locked: "password-protected"
        case .empty(let why): why
        case .leftOut(let why): why
        }
    }
}

/// Pictures for the model: a downscaled copy of each image (`prepare`) and the camera's date. ImageIO on macOS (HEIC,
/// RAW, WebP and friends); stb_image elsewhere (Platform/).
enum ImageExtractor {
    struct Prepared: Sendable {
        let path: String
        let width: Int
        let height: Int
        let taken: String?   // EXIF DateTimeOriginal, as written by the camera
    }
}

/// Text recognition in screenshots, for keyword search only: Apple Vision on macOS, nothing elsewhere yet.
enum OCR {}

/// PDF pages as text, or as pictures when they have little text (scans, slides): PDFKit on macOS, PDFium elsewhere.
enum PDFExtractor {
    struct Page: Sendable {
        let number: Int        // 1-based
        let text: String       // may be empty for scans
        let imagePath: String? // set when the page had too little text and was rendered for the vision encoder
        var ocr = false        // the text came from OCR: the text layer was garbled (`PageTextProblem.lostLetters`)
        /// Text read in glyph order (`PageTextProblem.glyphOrder`): too garbled to show or match words against, but
        /// enough of its words survive for a meaning vector beside the page's picture.
        var garbled: String?
    }
}

enum DocExtractor {
    /// Plain text from txt/md directly, HTML by stripping tags, rtf/docx/doc/odt through `richText` (the Cocoa text
    /// system on macOS, the files' own XML elsewhere), and spreadsheets and presentations from their XML everywhere
    /// (`OfficeText`).
    static func text(of url: URL) throws -> String {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "docx":
            // Password-protected OOXML is an OLE container, not the zip the reader expects.
            if OfficeText.isCompoundFile(url) { throw ExtractError.locked }
            return try richText(of: url, type: ext)
        case "doc", "odt", "rtf": return try richText(of: url, type: ext)
        case "xlsx", "pptx", "ods", "odp": return try OfficeText.text(of: url, type: ext)
        case "html", "htm": return plainText(fromHTML: try readText(url))
        default: return try readText(url)
        }
    }

    /// Maximum bytes read from a plain-text, Markdown, HTML or RTF file: well above `IndexOptions.maxChunks` (5,000
    /// chunks ≈ 9 MB), preventing OOM on huge log/data dumps or crafted files.
    static let maxTextBytes = 32 << 20

    static func readText(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxTextBytes) ?? Data()
        if data.isEmpty { return "" }
        if data.count >= 2 {
            let b0 = data[data.startIndex], b1 = data[data.index(after: data.startIndex)]
            if b0 == 0xFF, b1 == 0xFE {
                let even = data.count & ~1
                if let text = String(data: data.prefix(even), encoding: .utf16LittleEndian) {
                    return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
                }
            } else if b0 == 0xFE, b1 == 0xFF {
                let even = data.count & ~1
                if let text = String(data: data.prefix(even), encoding: .utf16BigEndian) {
                    return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
                }
            }
        }
        var utf8Slice = data[...]
        if data.count == maxTextBytes {
            // Avoid falling back to Latin-1 if the 32 MB cap landed mid-UTF-8 scalar.
            var end = utf8Slice.endIndex
            var dropped = 0
            while end > utf8Slice.startIndex, dropped < 4 {
                let prev = utf8Slice.index(before: end)
                let byte = utf8Slice[prev]
                if byte & 0x80 == 0 { break }
                end = prev
                dropped += 1
                if byte & 0xC0 != 0x80 {
                    let expected = byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
                    if dropped == expected { end = utf8Slice.endIndex }
                    break
                }
            }
            utf8Slice = utf8Slice[..<end]
        }
        if let text = String(data: utf8Slice, encoding: .utf8) {
            return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    private static let htmlBlockTags: Set<String> = [
        "br", "p", "div", "li", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "section", "article", "header", "footer",
        "nav", "aside", "main", "blockquote", "pre", "hr", "dt", "dd", "ul", "ol", "table", "caption", "figcaption",
        "figure", "address", "details", "summary", "option", "title",
    ]
    private static let htmlSpaceTags: Set<String> = ["td", "th", "input", "button", "img", "textarea", "select"]

    /// Good enough for search: drops scripts, styles, head and comments, turns block tags into line breaks, strips
    /// inline tags without splitting words, and decodes entities in a single linear pass.
    static func plainText(fromHTML html: String) -> String {
        let bytes = Array(html.utf8)
        let count = bytes.count
        var raw = ""
        raw.reserveCapacity(min(count, 1 << 20))
        var i = 0
        func lowerASCII(_ b: UInt8) -> UInt8 { (b >= 0x41 && b <= 0x5A) ? b + 32 : b }
        func isASCIILetter(_ b: UInt8) -> Bool { (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) }
        func isTagNameByte(_ b: UInt8) -> Bool {
            isASCIILetter(b) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x3A
        }
        func isSpace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }
        func matchesASCII(_ prefix: [UInt8], at pos: Int) -> Bool {
            guard pos + prefix.count <= count else { return false }
            for k in 0..<prefix.count where bytes[pos + k] != prefix[k] { return false }
            return true
        }
        func findClosingTag(_ tag: [UInt8], from start: Int, stopBeforeBody: Bool) -> Int {
            var pos = start
            let body: [UInt8] = [0x62, 0x6F, 0x64, 0x79]   // "body"
            while pos < count {
                if bytes[pos] == 0x3C {   // '<'
                    if pos + 2 + tag.count <= count, bytes[pos + 1] == 0x2F {   // "</"
                        var match = true
                        for k in 0..<tag.count where lowerASCII(bytes[pos + 2 + k]) != tag[k] {
                            match = false
                            break
                        }
                        if match {
                            var j = pos + 2 + tag.count
                            while j < count, isSpace(bytes[j]) { j += 1 }
                            if j < count, bytes[j] == 0x3E { return j + 1 }
                        }
                    } else if stopBeforeBody, pos + 1 + body.count < count {
                        var match = true
                        for k in 0..<body.count where lowerASCII(bytes[pos + 1 + k]) != body[k] {
                            match = false
                            break
                        }
                        if match, !isTagNameByte(bytes[pos + 1 + body.count]) { return pos }
                    }
                }
                pos += 1
            }
            return count
        }

        let commentOpen: [UInt8] = [0x3C, 0x21, 0x2D, 0x2D]                   // <!--
        let commentClose: [UInt8] = [0x2D, 0x2D, 0x3E]                         // -->
        let cdataOpen: [UInt8] = [0x3C, 0x21, 0x5B, 0x43, 0x44, 0x41, 0x54, 0x41, 0x5B]   // <![CDATA[
        let cdataClose: [UInt8] = [0x5D, 0x5D, 0x3E]                           // ]]>

        while i < count {
            if bytes[i] == 0x3C {   // '<'
                if matchesASCII(commentOpen, at: i) {
                    var j = i + 4
                    while j + 3 <= count, !matchesASCII(commentClose, at: j) { j += 1 }
                    i = j + 3 <= count ? j + 3 : count
                    continue
                }
                if matchesASCII(cdataOpen, at: i) {
                    let bodyStart = i + 9
                    var j = bodyStart
                    while j + 3 <= count, !matchesASCII(cdataClose, at: j) { j += 1 }
                    let bodyEnd = j + 3 <= count ? j : count
                    raw += String(decoding: bytes[bodyStart..<bodyEnd], as: UTF8.self)
                    i = j + 3 <= count ? j + 3 : count
                    continue
                }
                if i + 1 < count, bytes[i + 1] == 0x21 || bytes[i + 1] == 0x3F {   // <! or <?
                    var j = i + 2
                    while j < count, bytes[j] != 0x3E { j += 1 }
                    i = j < count ? j + 1 : count
                    continue
                }
                let closing = i + 1 < count && bytes[i + 1] == 0x2F
                let nameStart = i + (closing ? 2 : 1)
                guard nameStart < count, isASCIILetter(bytes[nameStart]) else {
                    raw.append("<")
                    i += 1
                    continue
                }
                var nameEnd = nameStart
                var tagBytes: [UInt8] = []
                tagBytes.reserveCapacity(16)
                while nameEnd < count, isTagNameByte(bytes[nameEnd]) {
                    if tagBytes.count < 32 { tagBytes.append(lowerASCII(bytes[nameEnd])) }
                    nameEnd += 1
                }
                var end = nameEnd
                var firstGT: Int?
                var quote: UInt8 = 0
                while end < count {
                    let b = bytes[end]
                    if quote != 0 {
                        if b == quote { quote = 0 }
                        else if b == 0x3E, firstGT == nil { firstGT = end }
                    } else if b == 0x22 || b == 0x27 {
                        quote = b
                    } else if b == 0x3E {
                        break
                    }
                    end += 1
                }
                if end == count {
                    if let gt = firstGT {
                        end = gt
                    } else {
                        break
                    }
                }
                let selfClosing = end > nameEnd && bytes[end - 1] == 0x2F
                i = end + 1
                let tagName = String(decoding: tagBytes, as: UTF8.self)
                if !closing, !selfClosing, (tagName == "script" || tagName == "style" || tagName == "head") {
                    i = findClosingTag(tagBytes, from: i, stopBeforeBody: tagName == "head")
                    raw.append(" ")
                    continue
                }
                if htmlBlockTags.contains(tagName) {
                    raw.append("\n")
                } else if htmlSpaceTags.contains(tagName) {
                    raw.append(" ")
                }
                continue
            }
            let textStart = i
            while i < count, bytes[i] != 0x3C { i += 1 }
            let slice = bytes[textStart..<i]
            let decoded = String(decoding: slice, as: UTF8.self)
            raw += slice.contains(0x26) ? decodeHTMLEntities(decoded) : decoded
        }
        return normalizeHTMLWhitespace(raw)
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var rest = text[...]
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            guard let semicolon = rest[amp...].prefix(16).firstIndex(of: ";") else {
                out += "&"
                rest = rest[rest.index(after: amp)...]
                continue
            }
            let entity = rest[rest.index(after: amp)..<semicolon]
            let decoded: String? = switch entity {
            case "nbsp": " "
            case "amp": "&"
            case "lt": "<"
            case "gt": ">"
            case "quot": "\""
            case "apos": "'"
            case "mdash": "—"
            case "ndash": "–"
            case "hellip": "…"
            default:
                if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                    UInt32(entity.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                } else if entity.hasPrefix("#") {
                    UInt32(entity.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                } else {
                    nil
                }
            }
            if let decoded {
                out += decoded
                rest = rest[rest.index(after: semicolon)...]
            } else {
                out += "&"
                rest = rest[rest.index(after: amp)...]
            }
        }
        return out + rest
    }

    private static func normalizeHTMLWhitespace(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        var pendingSpace = false
        var pendingNewline = false
        var hasOutput = false
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\r" {
                if hasOutput { pendingNewline = true }
                pendingSpace = false
            } else if scalar == " " || scalar == "\t" || scalar.properties.isWhitespace {
                if hasOutput, !pendingNewline { pendingSpace = true }
            } else {
                if pendingNewline {
                    out.append("\n")
                    pendingNewline = false
                    pendingSpace = false
                } else if pendingSpace {
                    out.append(" ")
                    pendingSpace = false
                }
                out.append(scalar)
                hasOutput = true
            }
        }
        return String(out)
    }

    /// Splits text into ~`size`-character pieces (~450 tokens) that overlap a little, breaking at whitespace.
    static func chunks(_ text: String, size: Int = 1800, overlap: Int = 200, limit: Int) -> [String] {
        let clean = text
            // A plain string, so Swift puts the real tab and no-break space in the class: ICU doesn't read \u{…}, and
            // an invalid pattern leaves the text as it is on macOS but empties it on Linux (found by the port).
            .replacingOccurrences(of: "[ \t\u{00A0}]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\n\s*\n\s*\n+"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var chunks: [String] = []
        var start = clean.startIndex
        while start < clean.endIndex, chunks.count < limit {
            var end = clean.index(start, offsetBy: size, limitedBy: clean.endIndex) ?? clean.endIndex
            if end < clean.endIndex, let space = clean[start..<end].lastIndex(where: \.isWhitespace),
               clean.distance(from: start, to: space) > size / 2 {
                end = space
            }
            let chunk = clean[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty { chunks.append(chunk) }
            guard end < clean.endIndex else { break }
            var next = clean.index(end, offsetBy: -overlap, limitedBy: start) ?? end
            if next <= start { next = end }
            // Start the next chunk on a word boundary.
            while next < end, !clean[next].isWhitespace { next = clean.index(after: next) }
            start = next < end ? next : end
        }
        return chunks
    }
}

/// One line, at most `limit` characters: for result lists.
func excerpt(_ text: String, limit: Int = 240) -> String {
    // Only the start is shown, so only the start is cleaned up (a page or a chunk can be thousands of characters).
    let start = text.prefix(limit * 8)
    var out = String.UnicodeScalarView()
    out.reserveCapacity(min(start.unicodeScalars.count, limit + 16))
    var pendingSpace = false
    var hasOutput = false
    for scalar in start.unicodeScalars {
        if scalar.properties.isWhitespace {
            if hasOutput { pendingSpace = true }
        } else {
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.append(scalar)
            hasOutput = true
        }
    }
    let line = String(out)
    return line.count > limit || start.endIndex < text.endIndex ? String(line.prefix(limit)) + "…" : line
}
