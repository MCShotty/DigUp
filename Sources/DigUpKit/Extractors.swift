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
    /// Plain text from txt/md directly, HTML by stripping tags, EPUB in spine order, rtf/docx/doc/odt through
    /// `richText` (the Cocoa text system on macOS, the files' own XML elsewhere), and spreadsheets and presentations
    /// from their XML everywhere (`OfficeText`).
    static func text(of url: URL) throws -> String {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "docx":
            // Password-protected OOXML is an OLE container, not the zip the reader expects.
            if OfficeText.isCompoundFile(url) { throw ExtractError.locked }
            return try richText(of: url, type: ext)
        case "odt":
            if try OfficeText.isEncryptedOpenDocument(try ZipArchive(url)) { throw ExtractError.locked }
            return try richText(of: url, type: ext)
        case "doc", "rtf": return try richText(of: url, type: ext)
        case "xlsx", "pptx", "ods", "odp": return try OfficeText.text(of: url, type: ext)
        case "epub": return try epubText(of: url)
        case "html", "htm": return plainText(fromHTML: try readText(url), includeTitle: true)
        default: return try readText(url)
        }
    }

    /// Structured document extraction preserving document titles, headings, code blocks, tables, lists, and sheet /
    /// slide / chapter section breaks for `TextChunker.chunk(_:)`.
    static func extract(of url: URL) throws -> ExtractedDocument {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "md", "markdown":
            return parseMarkdown(try readText(url))
        case "typ":
            return parseTypst(try readText(url))
        case "html", "htm":
            return extractHTML(try readText(url))
        case "epub":
            return try extractEPUB(of: url)
        case "xlsx", "pptx", "ods", "odp":
            return try OfficeText.extract(of: url, type: ext)
        case "docx":
            if OfficeText.isCompoundFile(url) { throw ExtractError.locked }
            return try extractDOCX(of: url)
        case "odt":
            let zip = try ZipArchive(url)
            if try OfficeText.isEncryptedOpenDocument(zip) { throw ExtractError.locked }
            return try extractODT(zip)
        case "doc", "rtf":
            return TextChunker.plainDocument(from: try richText(of: url, type: ext))
        default:
            return TextChunker.plainDocument(from: try readText(url))
        }
    }

    /// Standard EPUB font obfuscation URIs (not DRM).
    private static let epubFontObfuscationAlgorithms: Set<String> = [
        "http://www.idpf.org/2008/embedding",
        "http://ns.adobe.com/pdf/enc#RC",
    ]

    /// True when `META-INF/encryption.xml` marks non-font-obfuscated (DRM-encrypted) content.
    static func isEncryptedEPUB(_ zip: ZipArchive) throws -> Bool {
        guard let xml = try zip.data("META-INF/encryption.xml") else { return false }
        var scan = XMLScanner(xml)
        var inEncryptedData = false
        var currentAlgorithm: String?
        while let event = scan.next() {
            switch event {
            case .open(let name, let attributes, let empty):
                if scan.localEquals(name, "EncryptedData") {
                    if empty { return true }
                    inEncryptedData = true
                    currentAlgorithm = nil
                } else if inEncryptedData, scan.localEquals(name, "EncryptionMethod") {
                    currentAlgorithm = scan.attribute("Algorithm", in: attributes)
                }
            case .close(let name):
                if scan.localEquals(name, "EncryptedData") {
                    inEncryptedData = false
                    guard let algo = currentAlgorithm, epubFontObfuscationAlgorithms.contains(algo) else {
                        return true
                    }
                }
            case .text:
                break
            }
        }
        if inEncryptedData {
            guard let algo = currentAlgorithm, epubFontObfuscationAlgorithms.contains(algo) else { return true }
        }
        return false
    }

    /// EPUB 2/3 text extraction: verifies DRM via `META-INF/encryption.xml`, locates the OPF via
    /// `META-INF/container.xml`, extracts `<dc:title>` and spine XHTML chapters in reading order up to
    /// `OfficeText.maxCharacters`.
    static func epubText(of url: URL) throws -> String {
        let zip = try ZipArchive(url)
        if try isEncryptedEPUB(zip) { throw ExtractError.locked }
        let containerXML = try zip.required("META-INF/container.xml")
        var containerScan = XMLScanner(containerXML)
        var opfPath: String?
        while let event = containerScan.next() {
            if case .open(let name, let attributes, _) = event, containerScan.localEquals(name, "rootfile"),
               let fullPath = containerScan.attribute("full-path", in: attributes), !fullPath.isEmpty {
                opfPath = OfficeText.resolve(fullPath, from: "")
                break
            }
        }
        guard let opfPath, !opfPath.isEmpty else {
            throw ExtractError.unreadable("no rootfile in EPUB container.xml")
        }
        let opfXML = try zip.required(opfPath)
        let opfFolder = opfPath.split(separator: "/").dropLast().joined(separator: "/")
        var opfScan = XMLScanner(opfXML)
        var bookTitle = ""
        var inMetadata = false, inTitle = false, inManifest = false, inSpine = false
        var manifest: [String: (href: String, mediaType: String?)] = [:]
        var spine: [String] = []
        while let event = opfScan.next() {
            switch event {
            case .open(let name, let attributes, let empty):
                if opfScan.localEquals(name, "metadata") {
                    inMetadata = !empty
                } else if inMetadata, opfScan.localEquals(name, "title"), bookTitle.isEmpty {
                    inTitle = !empty
                } else if opfScan.localEquals(name, "manifest") {
                    inManifest = !empty
                } else if inManifest, opfScan.localEquals(name, "item") {
                    if let id = opfScan.attribute("id", in: attributes),
                       let rawHref = opfScan.attribute("href", in: attributes) {
                        let cleanHref = String(rawHref.split(separator: "#", maxSplits: 1).first ?? "")
                        let resolved = OfficeText.resolve(cleanHref, from: opfFolder)
                        let mediaType = opfScan.attribute("media-type", in: attributes)?.lowercased()
                        manifest[id] = (resolved, mediaType)
                    }
                } else if opfScan.localEquals(name, "spine") {
                    inSpine = !empty
                } else if inSpine, opfScan.localEquals(name, "itemref") {
                    if let idref = opfScan.attribute("idref", in: attributes) {
                        spine.append(idref)
                    }
                }
            case .close(let name):
                if opfScan.localEquals(name, "metadata") { inMetadata = false; inTitle = false }
                else if opfScan.localEquals(name, "title") { inTitle = false }
                else if opfScan.localEquals(name, "manifest") { inManifest = false }
                else if opfScan.localEquals(name, "spine") { inSpine = false }
            case .text(let range, let raw):
                if inTitle { bookTitle += opfScan.string(range, raw: raw) }
            }
        }
        var out = ""
        let trimmedTitle = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            out += trimmedTitle
            out += "\n\n"
        }
        var seen: Set<String> = []
        for idref in spine {
            guard out.utf8.count < OfficeText.maxCharacters else { break }
            guard let item = manifest[idref], !item.href.isEmpty, seen.insert(item.href).inserted else { continue }
            if let media = item.mediaType, !media.contains("html"), !media.contains("xml") { continue }
            guard let chapterBytes = try zip.data(item.href) else { continue }
            let chapterHTML = decodeText(Data(chapterBytes))
            let chapterText = plainText(fromHTML: chapterHTML, includeTitle: false)
            guard !chapterText.isEmpty else { continue }
            if !out.isEmpty, !out.hasSuffix("\n\n") { out += "\n\n" }
            out += chapterText
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Maximum bytes read from a plain-text, Markdown, HTML or RTF file: well above `IndexOptions.maxChunks` (5,000
    /// chunks ≈ 9 MB), preventing OOM on huge log/data dumps or crafted files.
    static let maxTextBytes = 32 << 20

    static func readText(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxTextBytes) ?? Data()
        return decodeText(data, truncated: data.count == maxTextBytes)
    }

    /// Decodes text bytes, checking 4-byte UTF-32 BOMs before 2-byte UTF-16 BOMs, guarding against split UTF-16
    /// surrogate pairs or UTF-8 scalars at `maxTextBytes`, and falling back to Windows-1252 then Latin-1.
    static func decodeText(_ data: Data, truncated: Bool = false) -> String {
        if data.isEmpty { return "" }
        if data.count >= 4 {
            let b0 = data[data.startIndex]
            let b1 = data[data.index(data.startIndex, offsetBy: 1)]
            let b2 = data[data.index(data.startIndex, offsetBy: 2)]
            let b3 = data[data.index(data.startIndex, offsetBy: 3)]
            if b0 == 0xFF, b1 == 0xFE, b2 == 0x00, b3 == 0x00 {
                let aligned = data.count & ~3
                if let text = String(data: data.prefix(aligned), encoding: .utf32LittleEndian) {
                    return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
                }
            } else if b0 == 0x00, b1 == 0x00, b2 == 0xFE, b3 == 0xFF {
                let aligned = data.count & ~3
                if let text = String(data: data.prefix(aligned), encoding: .utf32BigEndian) {
                    return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
                }
            }
        }
        if data.count >= 2 {
            let b0 = data[data.startIndex], b1 = data[data.index(after: data.startIndex)]
            if b0 == 0xFF, b1 == 0xFE {
                var even = data.count & ~1
                if truncated, even >= 4 {
                    let lo = data[data.index(data.startIndex, offsetBy: even - 2)]
                    let hi = data[data.index(data.startIndex, offsetBy: even - 1)]
                    let lastUnit = UInt16(lo) | (UInt16(hi) << 8)
                    if (0xD800...0xDBFF).contains(lastUnit) { even -= 2 }
                }
                if let text = String(data: data.prefix(even), encoding: .utf16LittleEndian) {
                    return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
                }
            } else if b0 == 0xFE, b1 == 0xFF {
                var even = data.count & ~1
                if truncated, even >= 4 {
                    let hi = data[data.index(data.startIndex, offsetBy: even - 2)]
                    let lo = data[data.index(data.startIndex, offsetBy: even - 1)]
                    let lastUnit = (UInt16(hi) << 8) | UInt16(lo)
                    if (0xD800...0xDBFF).contains(lastUnit) { even -= 2 }
                }
                if let text = String(data: data.prefix(even), encoding: .utf16BigEndian) {
                    return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
                }
            }
        }
        var utf8Slice = data[...]
        if truncated {
            // Avoid falling back to CP1252/Latin-1 if the 32 MB cap landed mid-UTF-8 scalar.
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
        return String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    /// Good enough for search: drops scripts, styles, comments (and `<head>` unless `includeTitle` is true), turns
    /// block tags into line breaks, strips inline tags without splitting words, caps unclosed tag attribute scans,
    /// decodes entities, and normalizes whitespace in a single linear pass.
    static func plainText(fromHTML html: String, includeTitle: Bool = false) -> String {
        var copy = html
        copy.makeContiguousUTF8()
        return copy.utf8.withContiguousStorageIfAvailable { bytes in
            stripHTML(bytes, includeTitle: includeTitle)
        } ?? ""
    }

    private static func stripHTML(_ bytes: UnsafeBufferPointer<UInt8>, includeTitle: Bool) -> String {
        let count = bytes.count
        guard count > 0 else { return "" }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(min(count, 1 << 20))
        var pendingSpace = false
        var pendingNewline = false
        var hasOutput = false

        func appendNewline() {
            if hasOutput { pendingNewline = true }
            pendingSpace = false
        }
        func appendSpace() {
            if hasOutput, !pendingNewline { pendingSpace = true }
        }
        func appendScalar(_ scalar: Unicode.Scalar) {
            if scalar == "\n" || scalar == "\r" {
                appendNewline()
            } else if scalar == " " || scalar == "\t" || scalar.properties.isWhitespace {
                appendSpace()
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
        func appendText(_ text: String) {
            for scalar in text.unicodeScalars { appendScalar(scalar) }
        }

        func lowerASCII(_ b: UInt8) -> UInt8 { (b >= 0x41 && b <= 0x5A) ? b + 32 : b }
        func isASCIILetter(_ b: UInt8) -> Bool { (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) }
        func isTagNameByte(_ b: UInt8) -> Bool {
            isASCIILetter(b) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x3A
        }
        func isSpace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }
        func matchesASCII(_ prefix: StaticString, at pos: Int) -> Bool {
            let n = prefix.utf8CodeUnitCount
            guard pos + n <= count else { return false }
            return prefix.withUTF8Buffer { buf in
                for k in 0..<n where bytes[pos + k] != buf[k] { return false }
                return true
            }
        }
        func tagEquals(_ start: Int, _ end: Int, _ target: StaticString) -> Bool {
            let n = target.utf8CodeUnitCount
            guard end - start == n else { return false }
            return target.withUTF8Buffer { buf in
                for k in 0..<n where lowerASCII(bytes[start + k]) != buf[k] { return false }
                return true
            }
        }
        func isBlockTag(_ start: Int, _ end: Int) -> Bool {
            switch end - start {
            case 1: return tagEquals(start, end, "p")
            case 2:
                return tagEquals(start, end, "br") || tagEquals(start, end, "li") || tagEquals(start, end, "h1")
                    || tagEquals(start, end, "h2") || tagEquals(start, end, "h3") || tagEquals(start, end, "h4")
                    || tagEquals(start, end, "h5") || tagEquals(start, end, "h6") || tagEquals(start, end, "tr")
                    || tagEquals(start, end, "hr") || tagEquals(start, end, "dt") || tagEquals(start, end, "dd")
                    || tagEquals(start, end, "ul") || tagEquals(start, end, "ol")
            case 3:
                return tagEquals(start, end, "div") || tagEquals(start, end, "pre") || tagEquals(start, end, "nav")
            case 4:
                return tagEquals(start, end, "main")
            case 5:
                return tagEquals(start, end, "aside") || tagEquals(start, end, "table")
                    || tagEquals(start, end, "title")
            case 6:
                return tagEquals(start, end, "header") || tagEquals(start, end, "footer")
                    || tagEquals(start, end, "figure") || tagEquals(start, end, "option")
            case 7:
                return tagEquals(start, end, "section") || tagEquals(start, end, "article")
                    || tagEquals(start, end, "caption") || tagEquals(start, end, "address")
                    || tagEquals(start, end, "details") || tagEquals(start, end, "summary")
            case 10:
                return tagEquals(start, end, "blockquote") || tagEquals(start, end, "figcaption")
            default:
                return false
            }
        }
        func isSpaceTag(_ start: Int, _ end: Int) -> Bool {
            switch end - start {
            case 2: return tagEquals(start, end, "td") || tagEquals(start, end, "th")
            case 3: return tagEquals(start, end, "img")
            case 5: return tagEquals(start, end, "input")
            case 6: return tagEquals(start, end, "button") || tagEquals(start, end, "select")
            case 8: return tagEquals(start, end, "textarea")
            default: return false
            }
        }
        func findClosingTag(_ tagStart: Int, _ tagEnd: Int, from start: Int, stopBeforeBody: Bool) -> Int {
            let tagLen = tagEnd - tagStart
            var pos = start
            while pos < count {
                if bytes[pos] == 0x3C {   // '<'
                    if pos + 2 + tagLen <= count, bytes[pos + 1] == 0x2F {   // "</"
                        var match = true
                        for k in 0..<tagLen where lowerASCII(bytes[pos + 2 + k]) != lowerASCII(bytes[tagStart + k]) {
                            match = false
                            break
                        }
                        if match {
                            var j = pos + 2 + tagLen
                            while j < count, isSpace(bytes[j]) { j += 1 }
                            if j < count, bytes[j] == 0x3E { return j + 1 }
                        }
                    } else if stopBeforeBody, pos + 5 < count,
                              tagEquals(pos + 1, pos + 5, "body"), !isTagNameByte(bytes[pos + 5]) {
                        return pos
                    }
                }
                pos += 1
            }
            return count
        }

        var i = 0
        while i < count {
            if bytes[i] == 0x3C {   // '<'
                if matchesASCII("<!--", at: i) {
                    var j = i + 4
                    while j + 3 <= count, !matchesASCII("-->", at: j) { j += 1 }
                    i = j + 3 <= count ? j + 3 : count
                    continue
                }
                if matchesASCII("<![CDATA[", at: i) {
                    let bodyStart = i + 9
                    var j = bodyStart
                    while j + 3 <= count, !matchesASCII("]]>", at: j) { j += 1 }
                    let bodyEnd = j + 3 <= count ? j : count
                    appendText(String(decoding: bytes[bodyStart..<bodyEnd], as: UTF8.self))
                    i = j + 3 <= count ? j + 3 : count
                    continue
                }
                if i + 1 < count, bytes[i + 1] == 0x21 || bytes[i + 1] == 0x3F {   // <! or <?
                    let isDecl = bytes[i + 1] == 0x21
                    var j = i + 2
                    var bracketDepth = 0
                    while j < count {
                        let b = bytes[j]
                        if isDecl, b == 0x5B { bracketDepth += 1 }
                        else if isDecl, b == 0x5D { bracketDepth = max(0, bracketDepth - 1) }
                        else if b == 0x3E, bracketDepth == 0 { break }
                        j += 1
                    }
                    i = j < count ? j + 1 : count
                    continue
                }
                let closing = i + 1 < count && bytes[i + 1] == 0x2F
                let nameStart = i + (closing ? 2 : 1)
                guard nameStart < count, isASCIILetter(bytes[nameStart]) else {
                    appendScalar("<")
                    i += 1
                    continue
                }
                var nameEnd = nameStart
                while nameEnd < count, isTagNameByte(bytes[nameEnd]) { nameEnd += 1 }
                var end = nameEnd
                var firstGT: Int?
                var quote: UInt8 = 0
                let maxTagScan = min(count, nameEnd + 8192)
                while end < maxTagScan {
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
                if end == maxTagScan || end == count {
                    if let gt = firstGT {
                        end = gt
                    } else if end < count {
                        // Malformed tag without closing `>` within 8 KB: emit `<` and continue scanning.
                        appendScalar("<")
                        i += 1
                        continue
                    } else {
                        break
                    }
                }
                let selfClosing = end > nameEnd && bytes[end - 1] == 0x2F
                i = end + 1
                if !closing, !selfClosing {
                    let isHead = !includeTitle && tagEquals(nameStart, nameEnd, "head")
                    if isHead || tagEquals(nameStart, nameEnd, "script") || tagEquals(nameStart, nameEnd, "style")
                        || tagEquals(nameStart, nameEnd, "noscript") || tagEquals(nameStart, nameEnd, "template") {
                        i = findClosingTag(nameStart, nameEnd, from: i, stopBeforeBody: isHead)
                        appendSpace()
                        continue
                    }
                }
                if isBlockTag(nameStart, nameEnd) {
                    appendNewline()
                } else if isSpaceTag(nameStart, nameEnd) {
                    appendSpace()
                }
                continue
            }
            let textStart = i
            var hasAmp = false
            while i < count, bytes[i] != 0x3C {
                if bytes[i] == 0x26 { hasAmp = true }
                i += 1
            }
            let decoded = String(decoding: bytes[textStart..<i], as: UTF8.self)
            appendText(hasAmp ? decodeHTMLEntities(decoded) : decoded)
        }
        return String(out)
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
                    UInt32(entity.dropFirst(2), radix: 16)
                        .flatMap { $0 == 0 ? Unicode.Scalar(0xFFFD) : Unicode.Scalar($0) }
                        .map { String(Character($0)) }
                } else if entity.hasPrefix("#") {
                    UInt32(entity.dropFirst())
                        .flatMap { $0 == 0 ? Unicode.Scalar(0xFFFD) : Unicode.Scalar($0) }
                        .map { String(Character($0)) }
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

    /// Splits text into ~`size`-character pieces (~220 tokens at default size) with semantic overlap and sentence/word
    /// boundaries, delegating to `TextChunker`.
    static func chunks(_ text: String, size: Int = TextChunker.defaultSize, overlap: Int = TextChunker.defaultOverlap,
                       limit: Int) -> [String] {
        guard limit > 0, size > 0 else { return [] }
        return TextChunker.chunk(text, size: size, overlap: overlap, limit: limit).map(\.text)
    }

    // MARK: Structured Markdown & Typst extraction

    /// Parses Markdown into structured blocks: YAML frontmatter `title:`, ATX (`#`–`######`) and Setext (`===`/`---`)
    /// headings, fenced code blocks (ignoring `#` inside fences), GFM pipe tables, lists, and paragraphs.
    static func parseMarkdown(_ text: String) -> ExtractedDocument {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let count = lines.count
        var index = 0
        var frontmatterTitle: String? = nil

        // 1. Optional YAML frontmatter at top of document.
        if count >= 3, lines[0].trimmingCharacters(in: .whitespaces) == "---" {
            let searchEnd = min(count, 100)
            var closeIdx: Int? = nil
            for j in 1..<searchEnd {
                let trimmed = lines[j].trimmingCharacters(in: .whitespaces)
                if trimmed == "---" || trimmed == "..." {
                    closeIdx = j
                    break
                }
            }
            if let closeIdx {
                for j in 1..<closeIdx {
                    let line = lines[j].trimmingCharacters(in: .whitespaces)
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        if key == "title" {
                            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                            if (value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2)
                                || (value.hasPrefix("'") && value.hasSuffix("'") && value.count >= 2) {
                                value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                            }
                            if !value.isEmpty { frontmatterTitle = value }
                        }
                    }
                }
                index = closeIdx + 1
            }
        }

        var blocks: [DocBlock] = []
        var paraLines: [String] = []

        func flushParagraph() {
            guard !paraLines.isEmpty else { return }
            let joined = paraLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { blocks.append(.paragraph(joined)) }
            paraLines.removeAll(keepingCapacity: true)
        }

        while index < count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Blank line ends paragraph.
            if trimmed.isEmpty {
                flushParagraph()
                index += 1
                continue
            }

            // Fenced code block (``` or ~~~ with up to 3 leading spaces).
            if let fence = parseMarkdownFenceOpen(line) {
                flushParagraph()
                var codeLines: [String] = []
                index += 1
                while index < count {
                    if isMarkdownFenceClose(lines[index], char: fence.char, minLength: fence.length) {
                        index += 1
                        break
                    }
                    codeLines.append(lines[index])
                    index += 1
                }
                blocks.append(.codeBlock(language: fence.language, text: codeLines.joined(separator: "\n")))
                continue
            }

            // ATX heading (# to ######).
            if let heading = parseATXHeading(line) {
                flushParagraph()
                blocks.append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }

            // Horizontal rule (---, ***, ___), only when not immediately forming a Setext underline.
            if paraLines.isEmpty, isHorizontalRule(trimmed) {
                index += 1
                continue
            }

            // GFM pipe table: header row + delimiter row (`| --- | --- |`).
            if index + 1 < count,
               isGFMTableDelimiterRow(lines[index + 1]),
               let headers = parseGFMTableRow(line), !headers.isEmpty {
                flushParagraph()
                index += 2
                var rows: [[String]] = []
                while index < count {
                    let rowLine = lines[index]
                    let rowTrimmed = rowLine.trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || parseATXHeading(rowLine) != nil || parseMarkdownFenceOpen(rowLine) != nil {
                        break
                    }
                    guard rowTrimmed.contains("|"), let cells = parseGFMTableRow(rowLine), !cells.isEmpty else { break }
                    rows.append(cells)
                    index += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            // List item (-, *, +, or 1. / 1)).
            if isMarkdownListItem(line) {
                flushParagraph()
                var itemLines = [line]
                index += 1
                while index < count {
                    let next = lines[index]
                    let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.isEmpty { break }
                    if isMarkdownListItem(next) || parseATXHeading(next) != nil || parseMarkdownFenceOpen(next) != nil {
                        break
                    }
                    // Indented continuation line belongs to this list item.
                    if next.hasPrefix("  ") || next.hasPrefix("\t") {
                        itemLines.append(next)
                        index += 1
                    } else {
                        break
                    }
                }
                blocks.append(.listItem(itemLines.joined(separator: "\n")))
                continue
            }

            // Setext heading (single paragraph line followed by === or ---).
            if paraLines.isEmpty, index + 1 < count, let setextLevel = parseSetextUnderline(lines[index + 1]) {
                blocks.append(.heading(level: setextLevel, text: trimmed))
                index += 2
                continue
            }

            paraLines.append(line)
            index += 1
        }
        flushParagraph()

        let title: String?
        if let frontmatterTitle {
            title = frontmatterTitle
        } else {
            let h1s = blocks.compactMap { block -> String? in
                if case .heading(let level, let text) = block, level == 1 { return text }
                return nil
            }
            title = h1s.count == 1 ? h1s[0] : nil
        }
        return ExtractedDocument(title: title, blocks: blocks)
    }

    private static func parseMarkdownFenceOpen(_ line: String) -> (char: Character, length: Int, language: String?)? {
        var i = line.startIndex
        var leadingSpaces = 0
        while i < line.endIndex, line[i] == " ", leadingSpaces < 4 {
            leadingSpaces += 1
            i = line.index(after: i)
        }
        guard leadingSpaces <= 3, i < line.endIndex else { return nil }
        let fenceChar = line[i]
        guard fenceChar == "`" || fenceChar == "~" else { return nil }
        var len = 0
        while i < line.endIndex, line[i] == fenceChar {
            len += 1
            i = line.index(after: i)
        }
        guard len >= 3 else { return nil }
        let rest = String(line[i...]).trimmingCharacters(in: .whitespaces)
        // CommonMark: backtick info strings cannot contain backticks.
        if fenceChar == "`", rest.contains("`") { return nil }
        let lang = rest.split(whereSeparator: \.isWhitespace).first.map(String.init)
        return (fenceChar, len, lang?.isEmpty == false ? lang : nil)
    }

    private static func isMarkdownFenceClose(_ line: String, char: Character, minLength: Int) -> Bool {
        var i = line.startIndex
        var leadingSpaces = 0
        while i < line.endIndex, line[i] == " ", leadingSpaces < 4 {
            leadingSpaces += 1
            i = line.index(after: i)
        }
        guard leadingSpaces <= 3 else { return false }
        var len = 0
        while i < line.endIndex, line[i] == char {
            len += 1
            i = line.index(after: i)
        }
        guard len >= minLength else { return false }
        return line[i...].allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func parseATXHeading(_ line: String) -> (level: Int, text: String)? {
        var i = line.startIndex
        var leadingSpaces = 0
        while i < line.endIndex, line[i] == " ", leadingSpaces < 4 {
            leadingSpaces += 1
            i = line.index(after: i)
        }
        guard leadingSpaces <= 3, i < line.endIndex, line[i] == "#" else { return nil }
        var level = 0
        while i < line.endIndex, line[i] == "#", level < 7 {
            level += 1
            i = line.index(after: i)
        }
        guard level >= 1 && level <= 6 else { return nil }
        guard i == line.endIndex || line[i] == " " || line[i] == "\t" else { return nil }
        var body = String(line[i...]).trimmingCharacters(in: .whitespaces)
        // Strip optional closing `###` sequence preceded by whitespace.
        if body.hasSuffix("#") {
            var end = body.endIndex
            while end > body.startIndex, body[body.index(before: end)] == "#" {
                end = body.index(before: end)
            }
            if end == body.startIndex {
                body = ""
            } else if body[body.index(before: end)] == " " || body[body.index(before: end)] == "\t" {
                body = String(body[..<end]).trimmingCharacters(in: .whitespaces)
            }
        }
        guard !body.isEmpty else { return nil }
        return (level, body)
    }

    private static func parseSetextUnderline(_ line: String) -> Int? {
        var i = line.startIndex
        var leadingSpaces = 0
        while i < line.endIndex, line[i] == " ", leadingSpaces < 4 {
            leadingSpaces += 1
            i = line.index(after: i)
        }
        guard leadingSpaces <= 3 else { return nil }
        let trimmed = String(line[i...]).trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else { return nil }
        if trimmed.allSatisfy({ $0 == "=" }) { return 1 }
        if trimmed.count >= 3, trimmed.allSatisfy({ $0 == "-" }) { return 2 }
        return nil
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let stripped = trimmed.filter { $0 != " " && $0 != "\t" }
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private static func isMarkdownListItem(_ line: String) -> Bool {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        guard let first = trimmed.first else { return false }
        if (first == "-" || first == "*" || first == "+") {
            let after = trimmed.dropFirst()
            return after.first == " " || after.first == "\t"
        }
        if first.isASCII && first.isNumber {
            let digits = trimmed.prefix { $0.isASCII && $0.isNumber }
            guard digits.count <= 6 else { return false }
            let rest = trimmed.dropFirst(digits.count)
            guard let delim = rest.first, delim == "." || delim == ")" else { return false }
            let after = rest.dropFirst()
            return after.first == " " || after.first == "\t"
        }
        return false
    }

    private static func isGFMTableDelimiterRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") && trimmed.contains("-") else { return false }
        guard let cells = parseGFMTableRow(trimmed), !cells.isEmpty else { return false }
        for cell in cells {
            var s = cell[...]
            if s.hasPrefix(":") { s = s.dropFirst() }
            if s.hasSuffix(":") { s = s.dropLast() }
            guard !s.isEmpty, s.allSatisfy({ $0 == "-" }) else { return false }
        }
        return true
    }

    private static func parseGFMTableRow(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in trimmed {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        if trimmed.hasPrefix("|"), !cells.isEmpty { cells.removeFirst() }
        if trimmed.hasSuffix("|"), !cells.isEmpty { cells.removeLast() }
        return cells.isEmpty ? nil : cells
    }

    /// Parses Typst documents: `#set document(title: "...")`, `=`–`======` headings, fenced code blocks, and lists.
    static func parseTypst(_ text: String) -> ExtractedDocument {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var docTitle: String? = nil
        var blocks: [DocBlock] = []
        var paraLines: [String] = []
        var i = 0

        func flushParagraph() {
            guard !paraLines.isEmpty else { return }
            let joined = paraLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { blocks.append(.paragraph(joined)) }
            paraLines.removeAll(keepingCapacity: true)
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }
            if docTitle == nil, trimmed.hasPrefix("#set document("),
               let titleRange = trimmed.range(of: "title:") {
                let after = trimmed[titleRange.upperBound...].drop { $0 == " " || $0 == "\t" }
                if after.first == "\"", let close = after.dropFirst().firstIndex(of: "\"") {
                    let extracted = String(after[after.index(after: after.startIndex)..<close])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !extracted.isEmpty { docTitle = extracted }
                }
            }
            if let fence = parseMarkdownFenceOpen(line) {
                flushParagraph()
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if isMarkdownFenceClose(lines[i], char: fence.char, minLength: fence.length) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.codeBlock(language: fence.language, text: codeLines.joined(separator: "\n")))
                continue
            }
            if trimmed.hasPrefix("=") {
                var level = 0
                var idx = trimmed.startIndex
                while idx < trimmed.endIndex, trimmed[idx] == "=", level < 7 {
                    level += 1
                    idx = trimmed.index(after: idx)
                }
                if level >= 1 && level <= 6, idx < trimmed.endIndex, trimmed[idx] == " " || trimmed[idx] == "\t" {
                    let headingText = String(trimmed[idx...]).trimmingCharacters(in: .whitespaces)
                    if !headingText.isEmpty {
                        flushParagraph()
                        blocks.append(.heading(level: level, text: headingText))
                        i += 1
                        continue
                    }
                }
            }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("+ ") {
                flushParagraph()
                blocks.append(.listItem(line))
                i += 1
                continue
            }
            paraLines.append(line)
            i += 1
        }
        flushParagraph()
        return ExtractedDocument(title: docTitle, blocks: blocks)
    }

    // MARK: Structured HTML & EPUB extraction

    /// Structured HTML extractor preserving `<title>`, `<h1>`–`<h6>`, `<pre>`, `<table>`/`<tr>`/`<th>`/`<td>`,
    /// `<li>`, and `<p>` blocks while skipping `<script>`, `<style>`, `<noscript>`, `<template>`, and comments.
    static func extractHTML(_ html: String) -> ExtractedDocument {
        var copy = html
        copy.makeContiguousUTF8()
        return copy.utf8.withContiguousStorageIfAvailable { bytes in
            scanStructuredHTML(bytes)
        } ?? ExtractedDocument(title: nil, blocks: [])
    }

    private struct HTMLTableState {
        var rows: [[String]] = []
        var currentRow: [String] = []
        var currentCell = ""
        var inCell = false
        var inThead = false
        var firstRowHasTH = false
        var currentRowHasTH = false

        mutating func finishCell() {
            guard inCell else { return }
            let trimmed = currentCell.trimmingCharacters(in: .whitespacesAndNewlines)
            currentRow.append(trimmed)
            currentCell = ""
            inCell = false
        }

        mutating func finishRow() {
            finishCell()
            if currentRow.contains(where: { !$0.isEmpty }) {
                if rows.isEmpty, (inThead || currentRowHasTH) { firstRowHasTH = true }
                rows.append(currentRow)
            }
            currentRow = []
            currentRowHasTH = false
        }
    }

    private static func scanStructuredHTML(_ bytes: UnsafeBufferPointer<UInt8>) -> ExtractedDocument {
        let count = bytes.count
        guard count > 0 else { return ExtractedDocument(title: nil, blocks: []) }

        var docTitle: String? = nil
        var blocks: [DocBlock] = []
        var totalBytes = 0

        var inTitle = false
        var titleBuf = ""

        var inPre = false
        var preLang: String? = nil
        var preBuf = ""

        var headingLevel: Int? = nil
        var inListItem = false

        var textBuf = ""
        var pendingSpace = false
        var pendingNewline = false

        var tableStack: [HTMLTableState] = []

        func lowerASCII(_ b: UInt8) -> UInt8 { (b >= 0x41 && b <= 0x5A) ? b + 32 : b }
        func isASCIILetter(_ b: UInt8) -> Bool { (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) }
        func isTagNameByte(_ b: UInt8) -> Bool {
            isASCIILetter(b) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x3A
        }
        func isSpace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }
        func matchesASCII(_ prefix: StaticString, at pos: Int) -> Bool {
            let n = prefix.utf8CodeUnitCount
            guard pos + n <= count else { return false }
            return prefix.withUTF8Buffer { buf in
                for k in 0..<n where bytes[pos + k] != buf[k] { return false }
                return true
            }
        }
        func tagEquals(_ start: Int, _ end: Int, _ target: StaticString) -> Bool {
            let n = target.utf8CodeUnitCount
            guard end - start == n else { return false }
            return target.withUTF8Buffer { buf in
                for k in 0..<n where lowerASCII(bytes[start + k]) != buf[k] { return false }
                return true
            }
        }
        func headingLevelForTag(_ start: Int, _ end: Int) -> Int? {
            guard end - start == 2, lowerASCII(bytes[start]) == 0x68 else { return nil }   // 'h'
            let d = bytes[start + 1]
            guard d >= 0x31 && d <= 0x36 else { return nil }
            return Int(d - 0x30)
        }
        func isParagraphBreakTag(_ start: Int, _ end: Int) -> Bool {
            switch end - start {
            case 1: return tagEquals(start, end, "p")
            case 2: return tagEquals(start, end, "hr") || tagEquals(start, end, "dt") || tagEquals(start, end, "dd")
                || tagEquals(start, end, "ul") || tagEquals(start, end, "ol")
            case 3: return tagEquals(start, end, "div") || tagEquals(start, end, "nav")
            case 4: return tagEquals(start, end, "main")
            case 5: return tagEquals(start, end, "aside")
            case 6: return tagEquals(start, end, "header") || tagEquals(start, end, "footer")
                || tagEquals(start, end, "figure") || tagEquals(start, end, "option")
            case 7: return tagEquals(start, end, "section") || tagEquals(start, end, "article")
                || tagEquals(start, end, "caption") || tagEquals(start, end, "address")
                || tagEquals(start, end, "details") || tagEquals(start, end, "summary")
            case 10: return tagEquals(start, end, "blockquote") || tagEquals(start, end, "figcaption")
            default: return false
            }
        }
        func findClosingTag(_ tagStart: Int, _ tagEnd: Int, from start: Int) -> Int {
            let tagLen = tagEnd - tagStart
            var pos = start
            while pos < count {
                if bytes[pos] == 0x3C, pos + 2 + tagLen <= count, bytes[pos + 1] == 0x2F {
                    var match = true
                    for k in 0..<tagLen where lowerASCII(bytes[pos + 2 + k]) != lowerASCII(bytes[tagStart + k]) {
                        match = false
                        break
                    }
                    if match {
                        var j = pos + 2 + tagLen
                        while j < count, isSpace(bytes[j]) { j += 1 }
                        if j < count, bytes[j] == 0x3E { return j + 1 }
                    }
                }
                pos += 1
            }
            return count
        }
        func extractLangClass(from attrStart: Int, to attrEnd: Int) -> String? {
            guard attrStart < attrEnd else { return nil }
            let attrs = String(decoding: bytes[attrStart..<attrEnd], as: UTF8.self)
            for prefix in ["language-", "lang-"] {
                if let range = attrs.range(of: prefix, options: .caseInsensitive) {
                    let tail = attrs[range.upperBound...]
                    let token = tail.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "+" || $0 == "#" }
                    if !token.isEmpty { return String(token) }
                }
            }
            return nil
        }

        func flushTextBuffer() {
            let trimmed = textBuf.trimmingCharacters(in: .whitespacesAndNewlines)
            textBuf = ""
            pendingSpace = false
            pendingNewline = false
            guard !trimmed.isEmpty, totalBytes < OfficeText.maxCharacters else { return }
            totalBytes += trimmed.utf8.count + 1
            if let level = headingLevel {
                blocks.append(.heading(level: level, text: trimmed))
            } else if inListItem {
                blocks.append(.listItem(trimmed))
            } else {
                blocks.append(.paragraph(trimmed))
            }
        }

        func appendNormalizedText(_ raw: String) {
            guard totalBytes + textBuf.utf8.count < OfficeText.maxCharacters else { return }
            if inTitle {
                titleBuf += raw
                return
            }
            if inPre {
                preBuf += raw
                return
            }
            if !tableStack.isEmpty {
                let top = tableStack.count - 1
                if tableStack[top].inCell {
                    for scalar in raw.unicodeScalars {
                        if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r"
                            || scalar.properties.isWhitespace {
                            if !tableStack[top].currentCell.isEmpty, !tableStack[top].currentCell.hasSuffix(" ") {
                                tableStack[top].currentCell.append(" ")
                            }
                        } else {
                            tableStack[top].currentCell.unicodeScalars.append(scalar)
                        }
                    }
                }
                return
            }
            for scalar in raw.unicodeScalars {
                if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r"
                    || scalar.properties.isWhitespace {
                    if !textBuf.isEmpty && !pendingNewline { pendingSpace = true }
                } else {
                    if pendingNewline {
                        textBuf.append("\n")
                        pendingNewline = false
                        pendingSpace = false
                    } else if pendingSpace {
                        textBuf.append(" ")
                        pendingSpace = false
                    }
                    textBuf.unicodeScalars.append(scalar)
                }
            }
        }

        var i = 0
        while i < count, totalBytes < OfficeText.maxCharacters {
            if bytes[i] == 0x3C {   // '<'
                if matchesASCII("<!--", at: i) {
                    var j = i + 4
                    while j + 3 <= count, !matchesASCII("-->", at: j) { j += 1 }
                    i = j + 3 <= count ? j + 3 : count
                    continue
                }
                if matchesASCII("<![CDATA[", at: i) {
                    let bodyStart = i + 9
                    var j = bodyStart
                    while j + 3 <= count, !matchesASCII("]]>", at: j) { j += 1 }
                    let bodyEnd = j + 3 <= count ? j : count
                    appendNormalizedText(String(decoding: bytes[bodyStart..<bodyEnd], as: UTF8.self))
                    i = j + 3 <= count ? j + 3 : count
                    continue
                }
                if i + 1 < count, bytes[i + 1] == 0x21 || bytes[i + 1] == 0x3F {
                    let isDecl = bytes[i + 1] == 0x21
                    var j = i + 2
                    var bracketDepth = 0
                    while j < count {
                        let b = bytes[j]
                        if isDecl, b == 0x5B { bracketDepth += 1 }
                        else if isDecl, b == 0x5D { bracketDepth = max(0, bracketDepth - 1) }
                        else if b == 0x3E, bracketDepth == 0 { break }
                        j += 1
                    }
                    i = j < count ? j + 1 : count
                    continue
                }
                let closing = i + 1 < count && bytes[i + 1] == 0x2F
                let nameStart = i + (closing ? 2 : 1)
                guard nameStart < count, isASCIILetter(bytes[nameStart]) else {
                    appendNormalizedText("<")
                    i += 1
                    continue
                }
                var nameEnd = nameStart
                while nameEnd < count, isTagNameByte(bytes[nameEnd]) { nameEnd += 1 }
                var end = nameEnd
                var firstGT: Int?
                var quote: UInt8 = 0
                let maxTagScan = min(count, nameEnd + 8192)
                while end < maxTagScan {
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
                if end == maxTagScan || end == count {
                    if let gt = firstGT {
                        end = gt
                    } else if end < count {
                        appendNormalizedText("<")
                        i += 1
                        continue
                    } else {
                        break
                    }
                }
                let selfClosing = end > nameEnd && bytes[end - 1] == 0x2F
                let attrEnd = selfClosing ? end - 1 : end
                i = end + 1

                if !closing, !selfClosing {
                    if tagEquals(nameStart, nameEnd, "script") || tagEquals(nameStart, nameEnd, "style")
                        || tagEquals(nameStart, nameEnd, "noscript") || tagEquals(nameStart, nameEnd, "template") {
                        i = findClosingTag(nameStart, nameEnd, from: i)
                        continue
                    }
                }

                if tagEquals(nameStart, nameEnd, "title") {
                    if closing {
                        if inTitle {
                            let clean = titleBuf.trimmingCharacters(in: .whitespacesAndNewlines)
                            if docTitle == nil, !clean.isEmpty { docTitle = clean }
                            titleBuf = ""
                            inTitle = false
                        }
                    } else if !selfClosing {
                        inTitle = true
                        titleBuf = ""
                    }
                    continue
                }

                if tagEquals(nameStart, nameEnd, "pre") {
                    if closing {
                        if inPre {
                            let trimmed = preBuf.trimmingCharacters(in: .newlines)
                            if !trimmed.isEmpty {
                                blocks.append(.codeBlock(language: preLang, text: trimmed))
                                totalBytes += trimmed.utf8.count + 1
                            }
                            preBuf = ""
                            preLang = nil
                            inPre = false
                        }
                    } else if !selfClosing {
                        flushTextBuffer()
                        headingLevel = nil
                        inListItem = false
                        inPre = true
                        preBuf = ""
                        preLang = extractLangClass(from: nameEnd, to: attrEnd)
                    }
                    continue
                }

                if inPre {
                    if !closing, tagEquals(nameStart, nameEnd, "code"), preLang == nil {
                        preLang = extractLangClass(from: nameEnd, to: attrEnd)
                    } else if tagEquals(nameStart, nameEnd, "br") {
                        preBuf.append("\n")
                    }
                    continue
                }

                // Table tags
                if tagEquals(nameStart, nameEnd, "table") {
                    if closing {
                        if var finished = tableStack.popLast() {
                            finished.finishRow()
                            if !finished.rows.isEmpty {
                                let headers = finished.firstRowHasTH ? finished.rows[0] : []
                                let bodyRows = finished.firstRowHasTH ? Array(finished.rows.dropFirst()) : finished.rows
                                blocks.append(.table(headers: headers, rows: bodyRows))
                                for row in finished.rows {
                                    totalBytes += row.reduce(0) { $0 + $1.utf8.count + 1 }
                                }
                            }
                        }
                    } else if !selfClosing {
                        flushTextBuffer()
                        headingLevel = nil
                        inListItem = false
                        tableStack.append(HTMLTableState())
                    }
                    continue
                }

                if !tableStack.isEmpty {
                    let top = tableStack.count - 1
                    if tagEquals(nameStart, nameEnd, "thead") {
                        tableStack[top].inThead = !closing
                    } else if tagEquals(nameStart, nameEnd, "tr") {
                        tableStack[top].finishRow()
                    } else if tagEquals(nameStart, nameEnd, "th") || tagEquals(nameStart, nameEnd, "td") {
                        if closing {
                            tableStack[top].finishCell()
                        } else {
                            tableStack[top].finishCell()
                            tableStack[top].inCell = !selfClosing
                            if tagEquals(nameStart, nameEnd, "th") {
                                tableStack[top].currentRowHasTH = true
                            }
                        }
                    } else if tagEquals(nameStart, nameEnd, "br") || tagEquals(nameStart, nameEnd, "p") {
                        if tableStack[top].inCell, !tableStack[top].currentCell.isEmpty,
                           !tableStack[top].currentCell.hasSuffix(" ") {
                            tableStack[top].currentCell.append(" ")
                        }
                    }
                    continue
                }

                if let level = headingLevelForTag(nameStart, nameEnd) {
                    flushTextBuffer()
                    if closing {
                        headingLevel = nil
                    } else if !selfClosing {
                        inListItem = false
                        headingLevel = level
                    }
                    continue
                }

                if tagEquals(nameStart, nameEnd, "li") {
                    flushTextBuffer()
                    if closing {
                        inListItem = false
                    } else if !selfClosing {
                        headingLevel = nil
                        inListItem = true
                    }
                    continue
                }

                if tagEquals(nameStart, nameEnd, "br") {
                    if !textBuf.isEmpty { pendingNewline = true; pendingSpace = false }
                    continue
                }

                if isParagraphBreakTag(nameStart, nameEnd) {
                    flushTextBuffer()
                    if closing, tagEquals(nameStart, nameEnd, "ul") || tagEquals(nameStart, nameEnd, "ol") {
                        inListItem = false
                    }
                    continue
                }
                continue
            }

            let textStart = i
            var hasAmp = false
            while i < count, bytes[i] != 0x3C {
                if bytes[i] == 0x26 { hasAmp = true }
                i += 1
            }
            let decoded = String(decoding: bytes[textStart..<i], as: UTF8.self)
            appendNormalizedText(hasAmp ? decodeHTMLEntities(decoded) : decoded)
        }

        if inPre {
            let trimmed = preBuf.trimmingCharacters(in: .newlines)
            if !trimmed.isEmpty { blocks.append(.codeBlock(language: preLang, text: trimmed)) }
        }
        while var finished = tableStack.popLast() {
            finished.finishRow()
            if !finished.rows.isEmpty {
                let headers = finished.firstRowHasTH ? finished.rows[0] : []
                let bodyRows = finished.firstRowHasTH ? Array(finished.rows.dropFirst()) : finished.rows
                blocks.append(.table(headers: headers, rows: bodyRows))
            }
        }
        flushTextBuffer()
        return ExtractedDocument(title: docTitle, blocks: blocks)
    }

    /// Structured EPUB extraction: preserves `<dc:title>` as document title and emits a `.sectionBreak` per spine
    /// chapter (with zero cross-chapter overlap) plus each chapter's headings, paragraphs, code blocks, and tables.
    static func extractEPUB(of url: URL) throws -> ExtractedDocument {
        let zip = try ZipArchive(url)
        if try isEncryptedEPUB(zip) { throw ExtractError.locked }
        let containerXML = try zip.required("META-INF/container.xml")
        var containerScan = XMLScanner(containerXML)
        var opfPath: String?
        while let event = containerScan.next() {
            if case .open(let name, let attributes, _) = event, containerScan.localEquals(name, "rootfile"),
               let fullPath = containerScan.attribute("full-path", in: attributes), !fullPath.isEmpty {
                opfPath = OfficeText.resolve(fullPath, from: "")
                break
            }
        }
        guard let opfPath, !opfPath.isEmpty else {
            throw ExtractError.unreadable("no rootfile in EPUB container.xml")
        }
        let opfXML = try zip.required(opfPath)
        let opfFolder = opfPath.split(separator: "/").dropLast().joined(separator: "/")
        var opfScan = XMLScanner(opfXML)
        var bookTitle = ""
        var inMetadata = false, inTitle = false, inManifest = false, inSpine = false
        var manifest: [String: (href: String, mediaType: String?)] = [:]
        var spine: [String] = []
        while let event = opfScan.next() {
            switch event {
            case .open(let name, let attributes, let empty):
                if opfScan.localEquals(name, "metadata") {
                    inMetadata = !empty
                } else if inMetadata, opfScan.localEquals(name, "title"), bookTitle.isEmpty {
                    inTitle = !empty
                } else if opfScan.localEquals(name, "manifest") {
                    inManifest = !empty
                } else if inManifest, opfScan.localEquals(name, "item") {
                    if let id = opfScan.attribute("id", in: attributes),
                       let rawHref = opfScan.attribute("href", in: attributes) {
                        let cleanHref = String(rawHref.split(separator: "#", maxSplits: 1).first ?? "")
                        let resolved = OfficeText.resolve(cleanHref, from: opfFolder)
                        let mediaType = opfScan.attribute("media-type", in: attributes)?.lowercased()
                        manifest[id] = (resolved, mediaType)
                    }
                } else if opfScan.localEquals(name, "spine") {
                    inSpine = !empty
                } else if inSpine, opfScan.localEquals(name, "itemref") {
                    if let idref = opfScan.attribute("idref", in: attributes) {
                        spine.append(idref)
                    }
                }
            case .close(let name):
                if opfScan.localEquals(name, "metadata") { inMetadata = false; inTitle = false }
                else if opfScan.localEquals(name, "title") { inTitle = false }
                else if opfScan.localEquals(name, "manifest") { inManifest = false }
                else if opfScan.localEquals(name, "spine") { inSpine = false }
            case .text(let range, let raw):
                if inTitle { bookTitle += opfScan.string(range, raw: raw) }
            }
        }
        let trimmedBookTitle = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        var blocks: [DocBlock] = []
        var seen: Set<String> = []
        var totalBytes = 0
        var chapterNumber = 0
        for idref in spine {
            guard totalBytes < OfficeText.maxCharacters else { break }
            guard let item = manifest[idref], !item.href.isEmpty, seen.insert(item.href).inserted else { continue }
            if let media = item.mediaType, !media.contains("html"), !media.contains("xml") { continue }
            guard let chapterBytes = try zip.data(item.href) else { continue }
            let chapterHTML = decodeText(Data(chapterBytes))
            let chapterDoc = extractHTML(chapterHTML)
            guard !chapterDoc.blocks.isEmpty else { continue }
            chapterNumber += 1
            let firstHeading: String? = chapterDoc.blocks.compactMap { block in
                if case .heading(_, let text) = block { return text }
                return nil
            }.first
            let chapterTitle: String
            if let firstHeading, !firstHeading.isEmpty {
                chapterTitle = firstHeading
            } else if let htmlTitle = chapterDoc.title, !htmlTitle.isEmpty, htmlTitle != trimmedBookTitle {
                chapterTitle = htmlTitle
            } else {
                chapterTitle = "Chapter \(chapterNumber)"
            }
            blocks.append(.sectionBreak(title: chapterTitle))
            for block in chapterDoc.blocks {
                blocks.append(block)
                totalBytes += estimatedBlockBytes(block)
                if totalBytes >= OfficeText.maxCharacters { break }
            }
        }
        return ExtractedDocument(title: trimmedBookTitle.isEmpty ? nil : trimmedBookTitle, blocks: blocks)
    }

    private static func estimatedBlockBytes(_ block: DocBlock) -> Int {
        switch block {
        case .heading(_, let text), .paragraph(let text), .codeBlock(_, let text), .listItem(let text),
             .sectionBreak(let text):
            return text.utf8.count + 1
        case .table(let headers, let rows):
            let headerBytes = headers.reduce(0) { $0 + $1.utf8.count + 1 }
            let rowBytes = rows.reduce(0) { sum, row in sum + row.reduce(0) { $0 + $1.utf8.count + 1 } }
            return headerBytes + rowBytes
        }
    }

    // MARK: Cross-platform structured DOCX & ODT extraction

    /// Cross-platform structured DOCX extraction via `ZipArchive`: preserves headings from `<w:outlineLvl>` and
    /// `<w:pStyle>` (including localized style definitions in `word/styles.xml`), `<w:tbl>` tables, lists, document
    /// title, and linked footnotes/endnotes/comments/headers/footers.
    static func extractDOCX(of url: URL) throws -> ExtractedDocument {
        let zip = try ZipArchive(url)
        let main = try OfficeText.mainPart(zip, default: "word/document.xml")
        let links = (try? OfficeText.relationships(of: main, in: zip)) ?? [:]
        var styleHeadings: [String: Int] = [:]
        if let stylesPart = links.values.first(where: { $0.type.hasSuffix("/styles") })?.target,
           let stylesXML = try? zip.data(stylesPart) {
            styleHeadings = parseDOCXStyleHeadings(stylesXML)
        } else if let stylesXML = try? zip.data("word/styles.xml") {
            styleHeadings = parseDOCXStyleHeadings(stylesXML)
        }

        var docTitle = OfficeText.xmlTitle(in: zip, part: "docProps/core.xml")
        var totalBytes = 0
        var blocks = parseDOCXBlocks(try zip.required(main), styleHeadings: styleHeadings,
                                     detectedTitle: &docTitle, bytesUsed: &totalBytes)

        let extraSuffixes = ["/footnotes", "/endnotes", "/comments", "/header", "/footer"]
        let extras = links.values
            .filter { link in extraSuffixes.contains(where: link.type.hasSuffix) }
            .map(\.target)
            .sorted()
        var seen = Set<String>([main])
        for part in extras where seen.insert(part).inserted && totalBytes < OfficeText.maxCharacters {
            if let xml = try? zip.data(part) {
                var ignoredTitle: String? = docTitle
                let extraBlocks = parseDOCXBlocks(xml, styleHeadings: styleHeadings,
                                                  detectedTitle: &ignoredTitle, bytesUsed: &totalBytes)
                blocks.append(contentsOf: extraBlocks)
            }
        }
        return ExtractedDocument(title: docTitle, blocks: blocks)
    }

    /// Parses `word/styles.xml` mapping `styleId` → heading level (1…6) via language-independent `<w:outlineLvl>`
    /// or canonical `<w:name w:val="heading N"/>`.
    static func parseDOCXStyleHeadings(_ xml: [UInt8]) -> [String: Int] {
        var scan = XMLScanner(xml)
        var map: [String: Int] = [:]
        var currentID: String? = nil
        var outlineLevel: Int? = nil
        var nameLevel: Int? = nil
        while let event = scan.next() {
            switch event {
            case .open(let name, let attributes, let empty):
                if scan.localEquals(name, "style") {
                    currentID = empty ? nil : (scan.attribute(":styleId", in: attributes) ?? scan.attribute("styleId", in: attributes))
                    outlineLevel = nil
                    nameLevel = nil
                } else if currentID != nil, scan.localEquals(name, "outlineLvl") {
                    if let val = scan.attribute(":val", in: attributes) ?? scan.attribute("val", in: attributes),
                       let num = Int(val), (0...5).contains(num) {
                        outlineLevel = num + 1
                    }
                } else if currentID != nil, scan.localEquals(name, "name") {
                    if let val = scan.attribute(":val", in: attributes) ?? scan.attribute("val", in: attributes) {
                        nameLevel = docxHeadingLevel(fromStyleName: val)
                    }
                }
            case .close(let name):
                if scan.localEquals(name, "style") {
                    if let id = currentID, let level = outlineLevel ?? nameLevel {
                        map[id] = level
                    }
                    currentID = nil
                    outlineLevel = nil
                    nameLevel = nil
                }
            case .text:
                break
            }
        }
        return map
    }

    private static func docxHeadingLevel(fromStyleName raw: String) -> Int? {
        let compact = raw.lowercased().filter { !$0.isWhitespace && $0 != "-" && $0 != "_" }
        if compact.hasPrefix("heading"), let n = Int(compact.dropFirst("heading".count)), (1...6).contains(n) {
            return n
        }
        if compact == "title" { return 1 }
        if compact == "subtitle" { return 2 }
        return nil
    }

    private struct DOCXParagraphState {
        var text = ""
        var inPPr = false
        var outlineLevel: Int? = nil
        var styleName: String? = nil
        var isListItem = false
    }

    private struct DOCXTableState {
        var rows: [[String]] = []
        var currentRow: [String] = []
        var currentCell = ""
        var inCell = false
        var inTrPr = false
        var currentRowIsHeader = false
        var firstRowIsHeader = false
    }

    static func parseDOCXBlocks(_ xml: [UInt8], styleHeadings: [String: Int] = [:],
                                detectedTitle: inout String?, bytesUsed: inout Int) -> [DocBlock] {
        var scan = XMLScanner(xml)
        var blocks: [DocBlock] = []
        var pStack: [DOCXParagraphState] = []
        var tblStack: [DOCXTableState] = []
        var bufferedBytes = 0
        var inText = 0
        var skipped = 0

        func appendToParagraph(_ chunk: String) {
            guard !chunk.isEmpty else { return }
            if !pStack.isEmpty {
                pStack[pStack.count - 1].text += chunk
                bufferedBytes += chunk.utf8.count
            }
        }

        func finishParagraph(_ p: DOCXParagraphState) {
            let line = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return }
            if !tblStack.isEmpty, tblStack[tblStack.count - 1].inCell {
                let top = tblStack.count - 1
                if tblStack[top].currentCell.utf8.count < (1 << 20) {
                    tblStack[top].currentCell += (tblStack[top].currentCell.isEmpty ? "" : " ") + line
                }
                return
            }
            bytesUsed += line.utf8.count + 1
            let styleLevel = p.styleName.flatMap { styleHeadings[$0] ?? docxHeadingLevel(fromStyleName: $0) }
            if let style = p.styleName, style.lowercased() == "title", detectedTitle == nil {
                detectedTitle = line
            }
            if let level = p.outlineLevel ?? styleLevel {
                blocks.append(.heading(level: level, text: line))
            } else if p.isListItem {
                blocks.append(.listItem(line))
            } else {
                blocks.append(.paragraph(line))
            }
        }

        while bytesUsed + bufferedBytes < OfficeText.maxCharacters, let event = scan.next() {
            switch event {
            case .open(let name, let attributes, let empty):
                if scan.localEquals(name, "tbl") {
                    if !empty { tblStack.append(DOCXTableState()) }
                } else if !tblStack.isEmpty, scan.localEquals(name, "tr") {
                    if !empty {
                        let top = tblStack.count - 1
                        tblStack[top].currentRow = []
                        tblStack[top].currentRowIsHeader = false
                    }
                } else if !tblStack.isEmpty, scan.localEquals(name, "trPr") {
                    if !empty { tblStack[tblStack.count - 1].inTrPr = true }
                } else if !tblStack.isEmpty, tblStack[tblStack.count - 1].inTrPr, scan.localEquals(name, "tblHeader") {
                    tblStack[tblStack.count - 1].currentRowIsHeader = true
                } else if !tblStack.isEmpty, scan.localEquals(name, "tc") {
                    if !empty {
                        let top = tblStack.count - 1
                        tblStack[top].inCell = true
                        tblStack[top].currentCell = ""
                    }
                } else if scan.localEquals(name, "p") {
                    if !empty { pStack.append(DOCXParagraphState()) }
                } else if !pStack.isEmpty, scan.localEquals(name, "pPr") {
                    if !empty { pStack[pStack.count - 1].inPPr = true }
                } else if !pStack.isEmpty, pStack[pStack.count - 1].inPPr, scan.localEquals(name, "outlineLvl") {
                    if let val = scan.attribute(":val", in: attributes) ?? scan.attribute("val", in: attributes),
                       let num = Int(val), (0...5).contains(num) {
                        pStack[pStack.count - 1].outlineLevel = num + 1
                    }
                } else if !pStack.isEmpty, pStack[pStack.count - 1].inPPr, scan.localEquals(name, "pStyle") {
                    if let val = scan.attribute(":val", in: attributes) ?? scan.attribute("val", in: attributes) {
                        pStack[pStack.count - 1].styleName = val
                    }
                } else if !pStack.isEmpty, pStack[pStack.count - 1].inPPr, scan.localEquals(name, "numPr") {
                    pStack[pStack.count - 1].isListItem = true
                } else if scan.localEquals(name, "t") {
                    if !empty { inText += 1 }
                } else if scan.localEquals(name, "br") || scan.localEquals(name, "cr") {
                    if skipped == 0 { appendToParagraph("\n") }
                } else if scan.localEquals(name, "tab") {
                    if skipped == 0 { appendToParagraph(" ") }
                } else if scan.localEquals(name, "noBreakHyphen") {
                    if skipped == 0 { appendToParagraph("-") }
                } else if scan.localEquals(name, "instrText") || scan.localEquals(name, "delText")
                            || scan.localEquals(name, "del") || scan.localEquals(name, "moveFrom")
                            || scan.localEquals(name, "Fallback") {
                    if !empty { skipped += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "p") {
                    if let finished = pStack.popLast() {
                        bufferedBytes = max(0, bufferedBytes - finished.text.utf8.count)
                        finishParagraph(finished)
                    }
                } else if !pStack.isEmpty, scan.localEquals(name, "pPr") {
                    pStack[pStack.count - 1].inPPr = false
                } else if !tblStack.isEmpty, scan.localEquals(name, "trPr") {
                    tblStack[tblStack.count - 1].inTrPr = false
                } else if !tblStack.isEmpty, scan.localEquals(name, "tc") {
                    let top = tblStack.count - 1
                    let cell = tblStack[top].currentCell.trimmingCharacters(in: .whitespacesAndNewlines)
                    tblStack[top].currentRow.append(cell)
                    tblStack[top].currentCell = ""
                    tblStack[top].inCell = false
                } else if !tblStack.isEmpty, scan.localEquals(name, "tr") {
                    let top = tblStack.count - 1
                    if tblStack[top].currentRow.contains(where: { !$0.isEmpty }) {
                        if tblStack[top].rows.isEmpty, tblStack[top].currentRowIsHeader {
                            tblStack[top].firstRowIsHeader = true
                        }
                        tblStack[top].rows.append(tblStack[top].currentRow)
                    }
                    tblStack[top].currentRow = []
                    tblStack[top].currentRowIsHeader = false
                } else if scan.localEquals(name, "tbl") {
                    if let finished = tblStack.popLast(), !finished.rows.isEmpty {
                        let hasHeader = finished.firstRowIsHeader
                            || (finished.rows.count >= 2 && finished.rows[0].contains {
                                $0.unicodeScalars.contains(where: CharacterSet.letters.contains)
                            })
                        let headers = hasHeader ? finished.rows[0] : []
                        let bodyRows = hasHeader ? Array(finished.rows.dropFirst()) : finished.rows
                        let block = DocBlock.table(headers: headers, rows: bodyRows)
                        blocks.append(block)
                        bytesUsed += estimatedBlockBytes(block)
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
                    appendToParagraph(scan.string(range, raw: raw))
                }
            }
        }
        while let remaining = pStack.popLast() { finishParagraph(remaining) }
        while let finished = tblStack.popLast(), !finished.rows.isEmpty {
            let hasHeader = finished.firstRowIsHeader
                || (finished.rows.count >= 2 && finished.rows[0].contains {
                    $0.unicodeScalars.contains(where: CharacterSet.letters.contains)
                })
            let headers = hasHeader ? finished.rows[0] : []
            let bodyRows = hasHeader ? Array(finished.rows.dropFirst()) : finished.rows
            blocks.append(.table(headers: headers, rows: bodyRows))
        }
        return blocks
    }

    private struct ODTTableState {
        var rows: [[String]] = []
        var currentRow: [String] = []
        var currentCell = ""
        var inCell = false
        var inHeaderRows = false
        var firstRowIsHeader = false
    }

    /// Cross-platform structured ODT extraction via `ZipArchive`: preserves `<text:h text:outline-level="N">`,
    /// `<table:table>` tables, `<text:list-item>` lists, and `<dc:title>` from `meta.xml`.
    static func extractODT(_ zip: ZipArchive) throws -> ExtractedDocument {
        let docTitle = OfficeText.xmlTitle(in: zip, part: "meta.xml")
        let blocks = parseODTBlocks(try zip.required("content.xml"))
        return ExtractedDocument(title: docTitle, blocks: blocks)
    }

    static func parseODTBlocks(_ xml: [UInt8]) -> [DocBlock] {
        var scan = XMLScanner(xml)
        var blocks: [DocBlock] = []
        var pStack: [(text: String, headingLevel: Int?)] = []
        var tblStack: [ODTTableState] = []
        var totalBytes = 0
        var bufferedBytes = 0
        var listItemDepth = 0
        var skipped = 0

        func appendText(_ chunk: String) {
            guard !chunk.isEmpty, !pStack.isEmpty else { return }
            pStack[pStack.count - 1].text += chunk
            bufferedBytes += chunk.utf8.count
        }

        func finishParagraph(_ item: (text: String, headingLevel: Int?)) {
            let line = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return }
            if !tblStack.isEmpty, tblStack[tblStack.count - 1].inCell {
                let top = tblStack.count - 1
                if tblStack[top].currentCell.utf8.count < (1 << 20) {
                    tblStack[top].currentCell += (tblStack[top].currentCell.isEmpty ? "" : " ") + line
                }
                return
            }
            totalBytes += line.utf8.count + 1
            if let level = item.headingLevel {
                blocks.append(.heading(level: level, text: line))
            } else if listItemDepth > 0 {
                blocks.append(.listItem(line))
            } else {
                blocks.append(.paragraph(line))
            }
        }

        while totalBytes + bufferedBytes < OfficeText.maxCharacters, let event = scan.next() {
            switch event {
            case .open(let name, let attributes, let empty):
                if scan.localEquals(name, "table") {
                    if !empty { tblStack.append(ODTTableState()) }
                } else if !tblStack.isEmpty, scan.localEquals(name, "table-header-rows") {
                    if !empty { tblStack[tblStack.count - 1].inHeaderRows = true }
                } else if !tblStack.isEmpty, scan.localEquals(name, "table-row") {
                    if !empty { tblStack[tblStack.count - 1].currentRow = [] }
                } else if !tblStack.isEmpty,
                          (scan.localEquals(name, "table-cell") || scan.localEquals(name, "covered-table-cell")) {
                    if !empty {
                        let top = tblStack.count - 1
                        tblStack[top].inCell = true
                        tblStack[top].currentCell = ""
                    }
                } else if scan.localEquals(name, "list-item") {
                    if !empty { listItemDepth += 1 }
                } else if scan.localEquals(name, "h") {
                    if !empty {
                        let rawLevel = scan.attribute(":outline-level", in: attributes)
                            ?? scan.attribute("outline-level", in: attributes)
                        let level = rawLevel.flatMap(Int.init).map { min(6, max(1, $0)) } ?? 1
                        pStack.append(("", level))
                    }
                } else if scan.localEquals(name, "p") {
                    if !empty { pStack.append(("", nil)) }
                } else if scan.localEquals(name, "s") || scan.localEquals(name, "tab") {
                    if !pStack.isEmpty, skipped == 0 { appendText(" ") }
                } else if scan.localEquals(name, "line-break") {
                    if !pStack.isEmpty, skipped == 0 { appendText("\n") }
                } else if scan.localEquals(name, "tracked-changes") || scan.localEquals(name, "deletion")
                            || scan.localEquals(name, "creator") || scan.localEquals(name, "date")
                            || scan.localEquals(name, "binary-data") {
                    if !empty { skipped += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "p") || scan.localEquals(name, "h") {
                    if let finished = pStack.popLast() {
                        bufferedBytes = max(0, bufferedBytes - finished.text.utf8.count)
                        finishParagraph(finished)
                    }
                } else if scan.localEquals(name, "list-item") {
                    listItemDepth = max(0, listItemDepth - 1)
                } else if !tblStack.isEmpty, scan.localEquals(name, "table-header-rows") {
                    tblStack[tblStack.count - 1].inHeaderRows = false
                } else if !tblStack.isEmpty,
                          (scan.localEquals(name, "table-cell") || scan.localEquals(name, "covered-table-cell")) {
                    let top = tblStack.count - 1
                    let cell = tblStack[top].currentCell.trimmingCharacters(in: .whitespacesAndNewlines)
                    tblStack[top].currentRow.append(cell)
                    tblStack[top].currentCell = ""
                    tblStack[top].inCell = false
                } else if !tblStack.isEmpty, scan.localEquals(name, "table-row") {
                    let top = tblStack.count - 1
                    if tblStack[top].currentRow.contains(where: { !$0.isEmpty }) {
                        if tblStack[top].rows.isEmpty, tblStack[top].inHeaderRows {
                            tblStack[top].firstRowIsHeader = true
                        }
                        tblStack[top].rows.append(tblStack[top].currentRow)
                    }
                    tblStack[top].currentRow = []
                } else if scan.localEquals(name, "table") {
                    if let finished = tblStack.popLast(), !finished.rows.isEmpty {
                        let hasHeader = finished.firstRowIsHeader
                            || (finished.rows.count >= 2 && finished.rows[0].contains {
                                $0.unicodeScalars.contains(where: CharacterSet.letters.contains)
                            })
                        let headers = hasHeader ? finished.rows[0] : []
                        let bodyRows = hasHeader ? Array(finished.rows.dropFirst()) : finished.rows
                        let block = DocBlock.table(headers: headers, rows: bodyRows)
                        blocks.append(block)
                        totalBytes += estimatedBlockBytes(block)
                    }
                } else if scan.localEquals(name, "tracked-changes") || scan.localEquals(name, "deletion")
                            || scan.localEquals(name, "creator") || scan.localEquals(name, "date")
                            || scan.localEquals(name, "binary-data") {
                    skipped = max(0, skipped - 1)
                }
            case .text(let range, let raw):
                if !pStack.isEmpty, skipped == 0 {
                    appendText(scan.string(range, raw: raw))
                }
            }
        }
        while let remaining = pStack.popLast() { finishParagraph(remaining) }
        while let finished = tblStack.popLast(), !finished.rows.isEmpty {
            let hasHeader = finished.firstRowIsHeader
                || (finished.rows.count >= 2 && finished.rows[0].contains {
                    $0.unicodeScalars.contains(where: CharacterSet.letters.contains)
                })
            let headers = hasHeader ? finished.rows[0] : []
            let bodyRows = hasHeader ? Array(finished.rows.dropFirst()) : finished.rows
            blocks.append(.table(headers: headers, rows: bodyRows))
        }
        return blocks
    }
}

/// One line, at most `limit` characters, snapping truncation to a word boundary when possible: for result lists.
func excerpt(_ text: String, limit: Int = 240) -> String {
    guard limit > 0 else { return "" }
    var out = ""
    out.reserveCapacity(min(text.utf8.count, limit + 16))
    var pendingSpace = false
    var hasOutput = false
    var charCount = 0
    var truncated = false
    var stoppedAtWordBoundary = false
    for ch in text {
        if ch.isWhitespace {
            if hasOutput { pendingSpace = true }
            continue
        }
        if pendingSpace {
            if charCount + 1 >= limit {
                truncated = true
                stoppedAtWordBoundary = true
                break
            }
            out.append(" ")
            charCount += 1
            pendingSpace = false
        }
        if charCount >= limit {
            truncated = true
            break
        }
        out.append(ch)
        charCount += 1
        hasOutput = true
    }
    guard truncated else { return out }
    if !stoppedAtWordBoundary {
        let minKeep = limit - max(1, limit / 5)
        if let lastSpace = out.lastIndex(of: " "),
           out.distance(from: out.startIndex, to: lastSpace) >= minKeep {
            return String(out[..<lastSpace]) + "…"
        }
    }
    return out + "…"
}
