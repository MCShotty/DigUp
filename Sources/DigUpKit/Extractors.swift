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

    /// Normalizes whitespace in a single pass (`\r\n`/`\r` → `\n`, runs of spaces/tabs/NBSP → one space, 3+ newlines
    /// → `\n\n`, outer whitespace trimmed), stopping early once enough text for `limit` chunks has been collected.
    private static func normalizeForChunks(_ text: String, maxScalars: Int?) -> String {
        var out = String.UnicodeScalarView()
        let reserve = maxScalars.map { min(text.unicodeScalars.count, $0) } ?? text.unicodeScalars.count
        out.reserveCapacity(reserve)
        var hasOutput = false
        var newlineCount = 0
        var pendingInlineSpace = false
        var prevCR = false
        var emitted = 0
        for scalar in text.unicodeScalars {
            if prevCR {
                prevCR = false
                if scalar == "\n" { continue }
            }
            if scalar == "\r" {
                prevCR = true
                if hasOutput { newlineCount += 1 }
                pendingInlineSpace = false
                continue
            }
            if scalar == "\n" {
                if hasOutput { newlineCount += 1 }
                pendingInlineSpace = false
                continue
            }
            if scalar == " " || scalar == "\t" || scalar == "\u{00A0}" {
                if hasOutput { pendingInlineSpace = true }
                continue
            }
            if scalar.properties.isWhitespace {
                if !hasOutput { continue }
                if newlineCount > 0 { continue }
                pendingInlineSpace = true
                continue
            }
            if hasOutput {
                if newlineCount >= 2 {
                    out.append("\n")
                    out.append("\n")
                    emitted += 2
                } else if newlineCount == 1 {
                    out.append("\n")
                    emitted += 1
                    if pendingInlineSpace {
                        out.append(" ")
                        emitted += 1
                    }
                } else if pendingInlineSpace {
                    out.append(" ")
                    emitted += 1
                }
            }
            newlineCount = 0
            pendingInlineSpace = false
            out.append(scalar)
            emitted += 1
            hasOutput = true
            if let cap = maxScalars, emitted >= cap { break }
        }
        return String(out)
    }

    /// Splits text into ~`size`-character pieces (~450 tokens) that overlap a little, breaking at whitespace.
    static func chunks(_ text: String, size: Int = 1800, overlap: Int = 200, limit: Int) -> [String] {
        guard limit > 0, size > 0 else { return [] }
        let effectiveOverlap = max(0, min(overlap, size - 1))
        let scalarsPerChunk = size <= Int.max / 4 ? size * 4 : Int.max
        let maxScalars: Int? = (limit < Int.max / max(1, scalarsPerChunk) - 2) ? (limit + 2) * scalarsPerChunk : nil
        let clean = normalizeForChunks(text, maxScalars: maxScalars)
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
            var next = clean.index(end, offsetBy: -effectiveOverlap, limitedBy: start) ?? end
            if next <= start { next = end }
            // Start the next chunk on a word boundary.
            while next < end, !clean[next].isWhitespace { next = clean.index(after: next) }
            start = next < end ? next : end
        }
        return chunks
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
