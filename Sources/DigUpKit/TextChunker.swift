import Foundation

/// Script-weighted token estimator calibrated for EmbeddingGemma 2's SentencePiece tokenizer.
public enum TokenEstimator {
    /// Fast O(N) token count estimate used to keep chunks inside OpenVINO's 256-token window (and llama.cpp's batch
    /// sweet spot) across Latin, Cyrillic, Arabic, Indic, Thai, and CJK scripts.
    public static func estimatedTokens(of text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var hundredths = 0
        for scalar in text.unicodeScalars {
            hundredths += weightHundredths(of: scalar.value)
        }
        return max(1, (hundredths + 99) / 100)
    }

    static func weightHundredths(of value: UInt32) -> Int {
        if value < 0x80 {
            if (value >= 0x41 && value <= 0x5A)
                || (value >= 0x61 && value <= 0x7A)
                || value == 0x20 || value == 0x09 || value == 0x0A || value == 0x0D {
                return 25
            }
            return 50
        }
        switch value {
        // Extended Latin, Greek, Cyrillic
        case 0x0080...0x024F, 0x0370...0x052F, 0x1E00...0x1FFF:
            return 35
        // CJK, Kana, Hangul, CJK punctuation, fullwidth forms
        case 0x2E80...0x2FFF, 0x3000...0x30FF, 0x3100...0x31FF, 0x3200...0x4DBF,
             0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFE30...0xFE4F,
             0xFF00...0xFFEF, 0x20000...0x2EBEF, 0x30000...0x323AF:
            return 85
        // Hebrew, Arabic, Indic, Thai, Lao, Myanmar, Khmer, and other non-Latin scripts
        case 0x0590...0x05FF, 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF,
             0x0900...0x0DFF, 0x0E00...0x0FFF, 0x1000...0x109F, 0x1780...0x17FF,
             0xFB50...0xFDFF, 0xFE70...0xFEFF:
            return 55
        default:
            return 55
        }
    }

    static func weight(of value: UInt32) -> Double {
        Double(weightHundredths(of: value)) / 100.0
    }
}

/// A structural block inside an extracted document.
public enum DocBlock: Sendable, Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case codeBlock(language: String?, text: String)
    case table(headers: [String], rows: [[String]])
    case listItem(String)
    case sectionBreak(title: String)
}

/// Structured output of `DocExtractor.extract(of:)`: optional document title plus ordered blocks.
public struct ExtractedDocument: Sendable, Equatable {
    public let title: String?
    public let blocks: [DocBlock]

    public init(title: String? = nil, blocks: [DocBlock]) {
        self.title = title
        self.blocks = blocks
    }
}

/// One chunk produced by `TextChunker`: verbatim `text` for SQLite FTS5 & previews, plus optional `breadcrumb`
/// (heading/section path, ≤ 120 chars) and `embedPrefix` (carried table/sheet column headers) used ONLY for embedding.
public struct DocChunk: Sendable, Equatable {
    public let text: String
    public let breadcrumb: String?
    public let embedPrefix: String?

    public init(text: String, breadcrumb: String? = nil, embedPrefix: String? = nil) {
        self.text = text
        self.breadcrumb = breadcrumb
        self.embedPrefix = embedPrefix
    }
}

/// Structure- and script-aware document chunker.
public enum TextChunker {
    public static let defaultSize = 1050
    public static let defaultOverlap = 150
    public static let defaultTokenBudget = 220

    private static let maxBreadcrumbChars = 120

    /// Known non-terminal abbreviations whose trailing `.` should not end a sentence.
    private static let nonTerminalAbbreviations: Set<String> = [
        "dr", "mr", "mrs", "ms", "prof", "sr", "jr", "st", "mt", "ft",
        "gen", "col", "lt", "sgt", "capt", "rev", "hon", "pres", "gov", "sen", "rep", "supt",
        "fig", "figs", "no", "nos", "vol", "vols", "ch", "sec", "pp", "p", "eq", "ref", "art", "pt", "ver", "v", "vs",
        "cf", "nb", "ps", "viz", "approx", "dept", "est", "ext", "tel", "min", "max", "misc",
        "ave", "blvd", "rd", "ln", "ct", "apt", "ste", "bldg",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
        "mon", "tue", "wed", "thu", "fri", "sat", "sun",
        "e.g", "i.e", "u.s", "u.k", "u.s.a", "ph.d", "m.d", "a.m", "p.m", "b.c", "a.d",
        "ed", "eds", "trans", "repr", "pub", "univ", "assn", "bros", "intl", "natl",
    ]

    /// Abbreviations that do not end a sentence when followed by a lowercase word ("et al. showed").
    private static let lowercaseContinuationAbbreviations: Set<String> = [
        "al", "etc", "inc", "ltd", "corp", "co", "cit", "op",
    ]

    /// Chunks a structured `ExtractedDocument` respecting section boundaries, heading attachment, atomic code blocks,
    /// row-split tables with `embedPrefix` header carry, and sentence-/script-aware prose splitting.
    public static func chunk(
        _ document: ExtractedDocument,
        size: Int = defaultSize,
        overlap: Int = defaultOverlap,
        limit: Int? = nil
    ) -> [DocChunk] {
        guard size > 0 else { return [] }
        if let limit, limit <= 0 { return [] }
        let effectiveOverlap = max(0, min(overlap, size - 1))
        let tokenBudget = tokenBudget(for: size)

        var out: [DocChunk] = []
        var sectionTitle: String? = nil
        var headingStack: [(level: Int, text: String)] = []

        // Buffered body pieces for the current chunk, along with the breadcrumb active when body content began.
        var buffer = ""
        var bufferTokens = 0.0
        var bufferBreadcrumb: String? = nil
        var bufferEndsWithList = false
        var bufferEndsWithProse = false

        // Headings waiting to attach to the next body block so a heading is never orphaned at a chunk's tail.
        var pendingHeadings: [String] = []
        var pendingHeadingText: String { pendingHeadings.joined(separator: "\n\n") }

        func reachedLimit() -> Bool {
            if let limit, out.count >= limit { return true }
            return false
        }

        func currentBreadcrumb() -> String? {
            var parts: [String] = []
            if let sec = sectionTitle, !sec.isEmpty {
                parts.append(sec)
            }
            for item in headingStack where !item.text.isEmpty {
                if parts.last?.caseInsensitiveCompare(item.text) == .orderedSame { continue }
                parts.append(item.text)
            }
            guard !parts.isEmpty else { return nil }
            return formatBreadcrumb(parts)
        }

        func emit(_ text: String, breadcrumb: String?, embedPrefix: String? = nil) {
            guard !reachedLimit() else { return }
            let trimmed = trimOuterNewlines(text)
            guard !trimmed.isEmpty else { return }
            out.append(DocChunk(text: trimmed, breadcrumb: breadcrumb, embedPrefix: embedPrefix))
        }

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            emit(buffer, breadcrumb: bufferBreadcrumb)
            buffer = ""
            bufferTokens = 0
            bufferBreadcrumb = nil
            bufferEndsWithList = false
            bufferEndsWithProse = false
        }

        func flushPendingHeadingsOnly() {
            guard !pendingHeadings.isEmpty else { return }
            let combined = pendingHeadingText
            pendingHeadings.removeAll(keepingCapacity: true)
            let crumb = currentBreadcrumb()
            if buffer.isEmpty {
                if combined.count <= size, TokenEstimator.estimatedTokens(of: combined) <= tokenBudget {
                    emit(combined, breadcrumb: crumb)
                } else {
                    let pieces = splitProse(combined, size: size, tokenBudget: tokenBudget,
                                            overlap: effectiveOverlap, remainingLimit: remainingLimit())
                    for piece in pieces { emit(piece, breadcrumb: crumb) }
                }
            } else {
                let sep = "\n\n"
                let candCount = buffer.count + sep.count + combined.count
                let candTokens = Int((bufferTokens + tokenWeight(of: sep) + tokenWeight(of: combined)).rounded(.up))
                if candCount <= size && candTokens <= tokenBudget {
                    buffer += sep + combined
                    bufferTokens += tokenWeight(of: sep) + tokenWeight(of: combined)
                    flushBuffer()
                } else {
                    flushBuffer()
                    if combined.count <= size, TokenEstimator.estimatedTokens(of: combined) <= tokenBudget {
                        emit(combined, breadcrumb: crumb)
                    } else {
                        let pieces = splitProse(combined, size: size, tokenBudget: tokenBudget,
                                                overlap: effectiveOverlap, remainingLimit: remainingLimit())
                        for piece in pieces { emit(piece, breadcrumb: crumb) }
                    }
                }
            }
        }

        func remainingLimit() -> Int? {
            guard let limit else { return nil }
            return max(0, limit - out.count)
        }

        func fitsInBudget(chars: Int, tokens: Double) -> Bool {
            chars <= size && Int(tokens.rounded(.up)) <= tokenBudget
        }

        func appendToBuffer(_ piece: String, sep: String, breadcrumb: String?, isList: Bool, isProse: Bool) {
            if buffer.isEmpty {
                buffer = piece
                bufferTokens = tokenWeight(of: piece)
                bufferBreadcrumb = breadcrumb
            } else {
                buffer += sep + piece
                bufferTokens += tokenWeight(of: sep) + tokenWeight(of: piece)
                if let breadcrumb {
                    if bufferBreadcrumb == nil || breadcrumb.hasPrefix((bufferBreadcrumb ?? "") + " > ") {
                        bufferBreadcrumb = breadcrumb
                    }
                }
            }
            bufferEndsWithList = isList
            bufferEndsWithProse = isProse
        }

        /// Flushes `buffer` if attaching `pendingHeadings` + `bodyMinChars` wouldn't fit comfortably.
        func prepareForBody(bodyChars: Int, bodyTokens: Double, isList: Bool, isProse: Bool) -> String? {
            let head = pendingHeadingText
            guard !head.isEmpty else { return nil }
            pendingHeadings.removeAll(keepingCapacity: true)
            if !buffer.isEmpty {
                let sep = "\n\n"
                let minFollowChars = min(bodyChars, max(80, size / 6))
                let minFollowTok = min(bodyTokens, max(20.0, Double(tokenBudget) / 6.0))
                let neededChars = buffer.count + sep.count + head.count + 2 + minFollowChars
                let neededTok = bufferTokens + tokenWeight(of: sep) + tokenWeight(of: head) + 0.5 + minFollowTok
                if !fitsInBudget(chars: neededChars, tokens: neededTok) {
                    flushBuffer()
                }
            }
            return head
        }

        for block in document.blocks {
            if reachedLimit() { break }

            switch block {
            case .sectionBreak(let rawTitle):
                flushPendingHeadingsOnly()
                flushBuffer()
                headingStack.removeAll(keepingCapacity: true)
                let cleaned = normalizeInline(rawTitle)
                sectionTitle = cleaned.isEmpty ? nil : cleaned

            case .heading(let rawLevel, let rawText):
                let cleaned = normalizeInline(rawText)
                guard !cleaned.isEmpty else { continue }
                let level = min(6, max(1, rawLevel))
                // Flush current body buffer if already >= 45% full so new headings start cleanly at the top of a chunk.
                if !buffer.isEmpty {
                    let charThreshold = (size * 45) / 100
                    let tokThreshold = Double(tokenBudget) * 0.45
                    if buffer.count >= charThreshold || bufferTokens >= tokThreshold {
                        flushPendingHeadingsOnly()
                        flushBuffer()
                    }
                }
                while let last = headingStack.last, last.level >= level {
                    headingStack.removeLast()
                }
                headingStack.append((level, cleaned))
                pendingHeadings.append(cleaned)

            case .codeBlock(let language, let rawCode):
                let trimmedCode = trimOuterNewlines(rawCode.replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n"))
                guard !trimmedCode.isEmpty else { continue }
                let rendered: String
                if let lang = language?.trimmingCharacters(in: .whitespacesAndNewlines), !lang.isEmpty {
                    rendered = "```\(lang)\n\(trimmedCode)\n```"
                } else {
                    rendered = trimmedCode
                }
                let codeTok = tokenWeight(of: rendered)
                let crumb = currentBreadcrumb()
                let head = prepareForBody(bodyChars: rendered.count, bodyTokens: codeTok, isList: false, isProse: false)

                let withHead = head.map { "\($0)\n\n\(rendered)" } ?? rendered
                let withHeadTok = tokenWeight(of: withHead)

                if !buffer.isEmpty {
                    let candChars = buffer.count + 2 + withHead.count
                    let candTok = bufferTokens + 0.5 + withHeadTok
                    if fitsInBudget(chars: candChars, tokens: candTok) {
                        appendToBuffer(withHead, sep: "\n\n", breadcrumb: crumb, isList: false, isProse: false)
                        continue
                    }
                    flushBuffer()
                }

                if fitsInBudget(chars: withHead.count, tokens: withHeadTok) {
                    appendToBuffer(withHead, sep: "\n\n", breadcrumb: crumb, isList: false, isProse: false)
                } else {
                    // Oversized code block: split on blank lines, then line boundaries (zero overlap).
                    let parts = splitCodeBlock(
                        trimmedCode,
                        language: language?.trimmingCharacters(in: .whitespacesAndNewlines),
                        headingPrefix: head,
                        size: size,
                        tokenBudget: tokenBudget,
                        remainingLimit: remainingLimit()
                    )
                    for part in parts { emit(part, breadcrumb: crumb) }
                }

            case .table(let rawHeaders, let rawRows):
                let headers = rawHeaders.map { normalizeInline($0) }
                let hasHeaders = headers.contains { !$0.isEmpty }
                let headerLine = hasHeaders ? headers.joined(separator: "\t") : ""
                let rowLines = rawRows.compactMap { cells -> String? in
                    let cleaned = cells.map { normalizeInline($0) }
                    guard cleaned.contains(where: { !$0.isEmpty }) else { return nil }
                    return cleaned.joined(separator: "\t")
                }
                if headerLine.isEmpty && rowLines.isEmpty { continue }

                var allLines: [String] = []
                if !headerLine.isEmpty { allLines.append(headerLine) }
                allLines.append(contentsOf: rowLines)
                let fullTable = allLines.joined(separator: "\n")
                let fullTok = tokenWeight(of: fullTable)
                let crumb = currentBreadcrumb()
                let head = prepareForBody(bodyChars: fullTable.count, bodyTokens: fullTok, isList: false, isProse: false)

                let withHead = head.map { "\($0)\n\n\(fullTable)" } ?? fullTable
                let withHeadTok = tokenWeight(of: withHead)

                if !buffer.isEmpty {
                    let candChars = buffer.count + 2 + withHead.count
                    let candTok = bufferTokens + 0.5 + withHeadTok
                    if fitsInBudget(chars: candChars, tokens: candTok) {
                        appendToBuffer(withHead, sep: "\n\n", breadcrumb: crumb, isList: false, isProse: false)
                        continue
                    }
                    flushBuffer()
                }

                if fitsInBudget(chars: withHead.count, tokens: withHeadTok) {
                    appendToBuffer(withHead, sep: "\n\n", breadcrumb: crumb, isList: false, isProse: false)
                } else {
                    let tableChunks = splitTable(
                        headerLine: headerLine,
                        rowLines: rowLines,
                        headingPrefix: head,
                        breadcrumb: crumb,
                        size: size,
                        tokenBudget: tokenBudget,
                        remainingLimit: remainingLimit()
                    )
                    for chunk in tableChunks {
                        guard !reachedLimit() else { break }
                        out.append(chunk)
                    }
                }

            case .listItem(let rawItem):
                let item = normalizeText(rawItem, preserveFirstLineIndent: !buffer.isEmpty)
                guard !item.isEmpty else { continue }
                let itemTok = tokenWeight(of: item)
                let crumb = currentBreadcrumb()
                let head = prepareForBody(bodyChars: item.count, bodyTokens: itemTok, isList: true, isProse: false)

                if let head {
                    let combined = "\(head)\n\n\(item)"
                    let combTok = tokenWeight(of: combined)
                    if !buffer.isEmpty {
                        let candChars = buffer.count + 2 + combined.count
                        let candTok = bufferTokens + 0.5 + combTok
                        if fitsInBudget(chars: candChars, tokens: candTok) {
                            appendToBuffer(combined, sep: "\n\n", breadcrumb: crumb, isList: true, isProse: false)
                            continue
                        }
                        flushBuffer()
                    }
                    if fitsInBudget(chars: combined.count, tokens: combTok) {
                        appendToBuffer(combined, sep: "\n\n", breadcrumb: crumb, isList: true, isProse: false)
                    } else {
                        let pieces = splitProse(item, headingPrefix: head, size: size, tokenBudget: tokenBudget,
                                                overlap: effectiveOverlap, remainingLimit: remainingLimit())
                        for piece in pieces { emit(piece, breadcrumb: crumb) }
                    }
                } else {
                    let sep = bufferEndsWithList ? "\n" : "\n\n"
                    if !buffer.isEmpty {
                        let candChars = buffer.count + sep.count + item.count
                        let candTok = bufferTokens + tokenWeight(of: sep) + itemTok
                        if fitsInBudget(chars: candChars, tokens: candTok) {
                            appendToBuffer(item, sep: sep, breadcrumb: crumb, isList: true, isProse: false)
                            continue
                        }
                        flushBuffer()
                    }
                    if fitsInBudget(chars: item.count, tokens: itemTok) {
                        appendToBuffer(item, sep: "\n", breadcrumb: crumb, isList: true, isProse: false)
                    } else {
                        let pieces = splitProse(item, size: size, tokenBudget: tokenBudget,
                                                overlap: effectiveOverlap, remainingLimit: remainingLimit())
                        for piece in pieces { emit(piece, breadcrumb: crumb) }
                    }
                }

            case .paragraph(let rawPara):
                let para = normalizeText(rawPara, preserveFirstLineIndent: !buffer.isEmpty)
                guard !para.isEmpty else { continue }
                let paraTok = tokenWeight(of: para)
                let crumb = currentBreadcrumb()
                let head = prepareForBody(bodyChars: para.count, bodyTokens: paraTok, isList: false, isProse: true)

                if let head {
                    let combined = "\(head)\n\n\(para)"
                    let combTok = tokenWeight(of: combined)
                    if !buffer.isEmpty {
                        let candChars = buffer.count + 2 + combined.count
                        let candTok = bufferTokens + 0.5 + combTok
                        if fitsInBudget(chars: candChars, tokens: candTok) {
                            appendToBuffer(combined, sep: "\n\n", breadcrumb: crumb, isList: false, isProse: true)
                            continue
                        }
                        flushBuffer()
                    }
                    if fitsInBudget(chars: combined.count, tokens: combTok) {
                        appendToBuffer(combined, sep: "\n\n", breadcrumb: crumb, isList: false, isProse: true)
                    } else {
                        let pieces = splitProse(para, headingPrefix: head, size: size, tokenBudget: tokenBudget,
                                                overlap: effectiveOverlap, remainingLimit: remainingLimit())
                        for piece in pieces { emit(piece, breadcrumb: crumb) }
                    }
                } else {
                    if !buffer.isEmpty {
                        let candChars = buffer.count + 2 + para.count
                        let candTok = bufferTokens + 0.5 + paraTok
                        if fitsInBudget(chars: candChars, tokens: candTok) {
                            appendToBuffer(para, sep: "\n\n", breadcrumb: crumb, isList: false, isProse: true)
                            continue
                        }
                        // If the incoming paragraph itself overflows a single chunk and the current prose buffer is
                        // less than half full, combine them so we don't emit a tiny stub before splitting.
                        if bufferEndsWithProse, !fitsInBudget(chars: para.count, tokens: paraTok),
                           buffer.count < size / 2, bufferTokens < Double(tokenBudget) * 0.5 {
                            let merged = buffer + "\n\n" + para
                            let mergedCrumb = bufferBreadcrumb ?? crumb
                            buffer = ""
                            bufferTokens = 0
                            bufferBreadcrumb = nil
                            bufferEndsWithList = false
                            bufferEndsWithProse = false
                            let pieces = splitProse(merged, size: size, tokenBudget: tokenBudget,
                                                    overlap: effectiveOverlap, remainingLimit: remainingLimit())
                            for piece in pieces { emit(piece, breadcrumb: mergedCrumb) }
                            continue
                        }
                        let prevBuffer = buffer
                        let wasProse = bufferEndsWithProse
                        flushBuffer()
                        // Carry a trailing sentence of overlap across consecutive prose paragraphs within the same
                        // section, as long as it doesn't force an otherwise-fitting paragraph to split.
                        if wasProse, effectiveOverlap > 0, fitsInBudget(chars: para.count, tokens: paraTok),
                           let tail = trailingSentenceOverlap(of: prevBuffer, maxChars: effectiveOverlap,
                                                              tokenBudget: tokenBudget) {
                            let withOverlap = tail + "\n\n" + para
                            let withOverlapTok = tokenWeight(of: withOverlap)
                            if fitsInBudget(chars: withOverlap.count, tokens: withOverlapTok) {
                                appendToBuffer(withOverlap, sep: "\n\n", breadcrumb: crumb, isList: false, isProse: true)
                                continue
                            }
                        }
                    }
                    if fitsInBudget(chars: para.count, tokens: paraTok) {
                        appendToBuffer(para, sep: "\n\n", breadcrumb: crumb, isList: false, isProse: true)
                    } else {
                        let pieces = splitProse(para, size: size, tokenBudget: tokenBudget,
                                                overlap: effectiveOverlap, remainingLimit: remainingLimit())
                        for piece in pieces { emit(piece, breadcrumb: crumb) }
                    }
                }
            }
        }

        if !reachedLimit() {
            flushPendingHeadingsOnly()
            flushBuffer()
        }
        return out
    }

    /// Chunks plain text using the same pipeline as plain-text `DocExtractor.extract(of:)`.
    public static func chunk(
        _ text: String,
        size: Int = defaultSize,
        overlap: Int = defaultOverlap,
        limit: Int? = nil
    ) -> [DocChunk] {
        guard size > 0 else { return [] }
        if let limit, limit <= 0 { return [] }
        let maxScalars: Int?
        if let limit {
            let scalarsPerChunk = size <= Int.max / 4 ? size * 4 : Int.max
            if limit < Int.max / max(1, scalarsPerChunk) - 4 {
                maxScalars = (limit + 4) * scalarsPerChunk
            } else {
                maxScalars = nil
            }
        } else {
            maxScalars = nil
        }
        let doc = plainDocument(from: text, maxScalars: maxScalars)
        return chunk(doc, size: size, overlap: overlap, limit: limit)
    }

    /// Chunks a single PDF page's text. Normal pages (`text.count <= 1400 && estimatedTokens <= 280` at default size)
    /// stay 1 chunk; dense pages are sub-chunked cleanly without any 4,000-character truncation.
    public static func chunkPDFPage(
        _ text: String,
        size: Int = defaultSize,
        overlap: Int = defaultOverlap,
        limit: Int = 20
    ) -> [DocChunk] {
        guard size > 0, limit > 0 else { return [] }
        let clean = normalizeText(text)
        guard !clean.isEmpty else { return [] }
        if size == defaultSize {
            if clean.count <= 1400 && TokenEstimator.estimatedTokens(of: clean) <= 280 {
                return [DocChunk(text: clean)]
            }
        } else {
            if clean.count <= size && TokenEstimator.estimatedTokens(of: clean) <= tokenBudget(for: size) {
                return [DocChunk(text: clean)]
            }
        }
        return chunk(plainDocument(from: clean), size: size, overlap: overlap, limit: limit)
    }

    // MARK: Plain-text normalization & block building

    /// Converts plain text into paragraph blocks separated by blank lines (`\n\n`), preserving tabs and indentation.
    static func plainDocument(from text: String, maxScalars: Int? = nil) -> ExtractedDocument {
        let clean = normalizeText(text, maxScalars: maxScalars)
        guard !clean.isEmpty else { return ExtractedDocument(title: nil, blocks: []) }
        var blocks: [DocBlock] = []
        var start = clean.startIndex
        while start < clean.endIndex {
            if let range = clean.range(of: "\n\n", range: start..<clean.endIndex) {
                let piece = String(clean[start..<range.lowerBound])
                if !piece.isEmpty { blocks.append(.paragraph(piece)) }
                start = range.upperBound
            } else {
                let piece = String(clean[start..<clean.endIndex])
                if !piece.isEmpty { blocks.append(.paragraph(piece)) }
                break
            }
        }
        return ExtractedDocument(title: nil, blocks: blocks)
    }

    /// Normalizes line endings (`\r\n`/`\r` → `\n`), collapses 3+ newlines → `\n\n`, trims outer whitespace and
    /// trailing horizontal whitespace on every line, preserves leading indentation consistently after both `\n` and
    /// `\n\n`, and preserves pure `\t` column delimiters while collapsing space/NBSP/mixed inline whitespace runs to
    /// a single `" "`.
    static func normalizeText(_ text: String, maxScalars: Int? = nil, preserveFirstLineIndent: Bool = false) -> String {
        guard !text.isEmpty else { return "" }
        var out = String.UnicodeScalarView()
        let reserve = maxScalars.map { min(text.unicodeScalars.count, $0) } ?? text.unicodeScalars.count
        out.reserveCapacity(reserve)

        var hasOutput = false
        var newlineCount = 0
        var prevCR = false
        var emitted = 0

        // Leading indentation collected after one or more newlines (or before first line when preserveFirstLineIndent).
        var pendingIndent = String.UnicodeScalarView()
        // Mid-line horizontal whitespace run (between non-whitespace scalars on the same line).
        var sawInlineTab = false
        var sawInlineSpace = false

        for scalar in text.unicodeScalars {
            if prevCR {
                prevCR = false
                if scalar == "\n" { continue }
            }
            if scalar == "\r" {
                prevCR = true
                if hasOutput { newlineCount += 1 }
                pendingIndent.removeAll(keepingCapacity: true)
                sawInlineTab = false
                sawInlineSpace = false
                continue
            }
            if scalar == "\n" {
                if hasOutput { newlineCount += 1 }
                pendingIndent.removeAll(keepingCapacity: true)
                sawInlineTab = false
                sawInlineSpace = false
                continue
            }
            if scalar == " " || scalar == "\t" || scalar == "\u{00A0}" || scalar.properties.isWhitespace {
                if !hasOutput {
                    if preserveFirstLineIndent {
                        pendingIndent.append(scalar == "\t" ? "\t" : " ")
                    }
                    continue
                }
                if newlineCount > 0 {
                    // Preserve leading indentation (tabs/spaces; normalize NBSP and other inline whitespace to space).
                    if scalar == "\t" {
                        pendingIndent.append("\t")
                    } else {
                        pendingIndent.append(" ")
                    }
                } else if scalar == "\t" {
                    sawInlineTab = true
                } else {
                    sawInlineSpace = true
                }
                continue
            }

            if hasOutput {
                if newlineCount >= 2 {
                    out.append("\n")
                    out.append("\n")
                    emitted += 2
                    for ind in pendingIndent {
                        out.append(ind)
                        emitted += 1
                    }
                } else if newlineCount == 1 {
                    out.append("\n")
                    emitted += 1
                    for ind in pendingIndent {
                        out.append(ind)
                        emitted += 1
                    }
                } else if sawInlineSpace {
                    out.append(" ")
                    emitted += 1
                } else if sawInlineTab {
                    out.append("\t")
                    emitted += 1
                }
            } else if preserveFirstLineIndent && !pendingIndent.isEmpty {
                for ind in pendingIndent {
                    out.append(ind)
                    emitted += 1
                }
            }
            newlineCount = 0
            pendingIndent.removeAll(keepingCapacity: true)
            sawInlineTab = false
            sawInlineSpace = false
            out.append(scalar)
            emitted += 1
            hasOutput = true
            if let cap = maxScalars, emitted >= cap { break }
        }
        return String(out)
    }

    private static func normalizeInline(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        var pendingSpace = false
        var hasOutput = false
        for scalar in text.unicodeScalars {
            if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar == "\u{00A0}"
                || scalar.properties.isWhitespace {
                if hasOutput { pendingSpace = true }
                continue
            }
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.append(scalar)
            hasOutput = true
        }
        return String(out)
    }

    private static func trimOuterNewlines(_ text: String) -> String {
        var start = text.startIndex
        var end = text.endIndex
        while start < end, text[start] == "\n" || text[start] == "\r" || text[start] == "\r\n" {
            start = text.index(after: start)
        }
        while end > start {
            let prev = text.index(before: end)
            if text[prev] == "\n" || text[prev] == "\r" || text[prev] == "\r\n" {
                end = prev
            } else {
                break
            }
        }
        return String(text[start..<end])
    }

    // MARK: Token budgets & breadcrumbs

    static func tokenBudget(for size: Int) -> Int {
        if size == defaultSize { return defaultTokenBudget }
        return max(32, size / 4)
    }

    private static func tokenWeight(of text: String) -> Double {
        var total = 0.0
        for scalar in text.unicodeScalars {
            total += TokenEstimator.weight(of: scalar.value)
        }
        return total
    }

    private static func formatBreadcrumb(_ parts: [String]) -> String {
        var kept = parts
        var joined = kept.joined(separator: " > ")
        while joined.count > maxBreadcrumbChars, kept.count > 1 {
            kept.removeFirst()
            joined = kept.joined(separator: " > ")
        }
        if joined.count > maxBreadcrumbChars {
            return String(joined.prefix(maxBreadcrumbChars - 1)) + "…"
        }
        return joined
    }

    // MARK: Oversized prose splitting

    /// Indexed view over a string's grapheme clusters and cumulative token weights for O(1) slice checks.
    private struct IndexedText {
        let text: String
        let chars: [Character]
        let indices: [String.Index]
        let prefixTokens: [Double]

        var count: Int { chars.count }

        init(_ text: String) {
            self.text = text
            var chars: [Character] = []
            var indices: [String.Index] = []
            var prefixTokens: [Double] = [0.0]
            let estimated = text.utf8.count
            chars.reserveCapacity(estimated)
            indices.reserveCapacity(estimated + 1)
            prefixTokens.reserveCapacity(estimated + 1)
            var idx = text.startIndex
            var running = 0.0
            while idx < text.endIndex {
                let ch = text[idx]
                chars.append(ch)
                indices.append(idx)
                for scalar in ch.unicodeScalars {
                    running += TokenEstimator.weight(of: scalar.value)
                }
                prefixTokens.append(running)
                idx = text.index(after: idx)
            }
            indices.append(text.endIndex)
            self.chars = chars
            self.indices = indices
            self.prefixTokens = prefixTokens
        }

        func slice(_ range: Range<Int>) -> String {
            String(text[indices[range.lowerBound]..<indices[range.upperBound]])
        }

        func tokens(in range: Range<Int>) -> Int {
            let delta = prefixTokens[range.upperBound] - prefixTokens[range.lowerBound]
            guard delta > 0 else { return 0 }
            return max(1, Int(delta.rounded(.up)))
        }

        /// Largest `end <= min(count, start + maxChars)` with `tokens(in: start..<end) <= maxTokens` (always > start).
        func maxEnd(from start: Int, maxChars: Int, maxTokens: Int) -> Int {
            let hiBound = min(count, start + max(1, maxChars))
            let base = prefixTokens[start]
            let budget = Double(max(1, maxTokens))
            if prefixTokens[hiBound] - base <= budget { return hiBound }
            var lo = start + 1
            var hi = hiBound
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if prefixTokens[mid] - base <= budget {
                    lo = mid
                } else {
                    hi = mid - 1
                }
            }
            return max(start + 1, lo)
        }

        func skipLeadingWhitespace(from pos: Int) -> Int {
            var i = pos
            while i < count, chars[i].isWhitespace { i += 1 }
            return i
        }

        func trimTrailingWhitespace(from start: Int, to end: Int) -> Int {
            var e = end
            while e > start, chars[e - 1].isWhitespace { e -= 1 }
            return e
        }
    }

    private static func splitProse(
        _ text: String,
        headingPrefix: String? = nil,
        size: Int,
        tokenBudget: Int,
        overlap: Int,
        remainingLimit: Int?
    ) -> [String] {
        let indexed = IndexedText(text)
        guard indexed.count > 0 else { return [] }
        if let remainingLimit, remainingLimit <= 0 { return [] }

        var results: [String] = []
        var activePrefix = headingPrefix
        var start = indexed.skipLeadingWhitespace(from: 0)

        // If the heading prefix alone leaves too little room for body text, emit the heading separately first.
        if let prefix = activePrefix {
            let overheadChars = prefix.count + 2
            let overheadTokens = Int((tokenWeight(of: prefix) + 0.5).rounded(.up))
            if overheadChars >= size - max(24, size / 5) || overheadTokens >= tokenBudget - max(8, tokenBudget / 5) {
                if prefix.count <= size && TokenEstimator.estimatedTokens(of: prefix) <= tokenBudget {
                    results.append(prefix)
                } else {
                    results.append(contentsOf: splitProse(prefix, size: size, tokenBudget: tokenBudget,
                                                          overlap: 0, remainingLimit: remainingLimit))
                }
                activePrefix = nil
            }
        }

        let minTailChars = min(120, max(20, size / 5))
        let minTailTokens = min(30, max(6, tokenBudget / 5))

        while start < indexed.count {
            if let remainingLimit, results.count >= remainingLimit { break }

            let currentMaxChars: Int
            let currentMaxTokens: Int
            if let prefix = activePrefix {
                currentMaxChars = max(1, size - prefix.count - 2)
                currentMaxTokens = max(1, tokenBudget - Int((tokenWeight(of: prefix) + 0.5).rounded(.up)))
            } else {
                currentMaxChars = size
                currentMaxTokens = tokenBudget
            }

            let maxEnd = indexed.maxEnd(from: start, maxChars: currentMaxChars, maxTokens: currentMaxTokens)
            var end: Int
            if maxEnd >= indexed.count {
                end = indexed.count
            } else {
                // Check for a tiny orphan tail at the very end of the paragraph and balance the penultimate split.
                let canHaveSecondChunk = remainingLimit.map { results.count + 1 < $0 } ?? true
                let tailEnd = indexed.trimTrailingWhitespace(from: maxEnd, to: indexed.count)
                let remChars = max(0, tailEnd - maxEnd)
                let remTok = tailEnd > maxEnd ? (indexed.prefixTokens[tailEnd] - indexed.prefixTokens[maxEnd]) : 0.0
                let totalSpanChars = tailEnd - start
                let totalSpanTok = indexed.prefixTokens[tailEnd] - indexed.prefixTokens[start]
                var balanced: Int? = nil

                if canHaveSecondChunk,
                   activePrefix == nil,
                   (remChars < minTailChars || remTok < Double(minTailTokens)),
                   totalSpanChars <= size * 2 - min(overlap, size / 4),
                   totalSpanTok <= Double(tokenBudget) * 1.85 {
                    let targetTok = indexed.prefixTokens[start] + totalSpanTok / 2.0
                    var mid = start + totalSpanChars / 2
                    // Refine midpoint by token weight.
                    let lo = start + max(1, totalSpanChars / 3)
                    let hi = min(maxEnd, start + (totalSpanChars * 2) / 3)
                    if lo < hi {
                        var l = lo, r = hi
                        while l < r {
                            let m = (l + r) / 2
                            if indexed.prefixTokens[m] < targetTok { l = m + 1 } else { r = m }
                        }
                        mid = l
                        let searchLow = max(start + 1, min(mid, start + (totalSpanChars * 30) / 100))
                        let searchHigh = min(maxEnd, max(mid, start + (totalSpanChars * 75) / 100))
                        let candidate = bestSplitBoundary(in: indexed, start: start, floor: searchLow,
                                                          ceiling: searchHigh, preferred: mid)
                        let candTrimmed = indexed.trimTrailingWhitespace(from: start, to: candidate)
                        if candTrimmed > start {
                            let candNext = computeOverlapStart(in: indexed, chunkStart: start, chunkEnd: candTrimmed,
                                                               overlap: overlap, tokenBudget: tokenBudget)
                            let secondChars = tailEnd - candNext
                            let secondTok = indexed.tokens(in: candNext..<tailEnd)
                            if secondChars <= size && secondTok <= tokenBudget && candTrimmed - start >= minTailChars / 2 {
                                balanced = candTrimmed
                            }
                        }
                    }
                }

                if let balanced {
                    end = balanced
                } else {
                    let floor = start + max(1, (maxEnd - start) / 2)
                    end = bestSplitBoundary(in: indexed, start: start, floor: floor, ceiling: maxEnd, preferred: nil)
                }
            }

            let trimmedEnd = indexed.trimTrailingWhitespace(from: start, to: end)
            if trimmedEnd > start {
                let body = indexed.slice(start..<trimmedEnd)
                if let prefix = activePrefix {
                    results.append("\(prefix)\n\n\(body)")
                    activePrefix = nil
                } else {
                    results.append(body)
                }
            }

            let afterEnd = indexed.skipLeadingWhitespace(from: end)
            guard afterEnd < indexed.count else { break }

            let nextStart = computeOverlapStart(
                in: indexed,
                chunkStart: start,
                chunkEnd: trimmedEnd > start ? trimmedEnd : end,
                overlap: overlap,
                tokenBudget: tokenBudget
            )
            if nextStart > start && nextStart < indexed.count {
                start = nextStart
            } else {
                start = max(start + 1, afterEnd)
            }
        }
        return results
    }

    /// 5-tier boundary cascade inside `[floor...ceiling]`:
    /// 1. Paragraph break (`\n\n`)
    /// 2. Sentence boundary (with abbreviation, decimal, numbered-list & Unicode terminator rules)
    /// 3. Line break (`\n`)
    /// 4. Clause boundary (`;:,،、；：—–`)
    /// 5. Word boundary (checking `ceiling < count && !chars[ceiling].isWhitespace` so exact-fit words aren't dropped!)
    /// 6. Grapheme boundary (`preferred ?? ceiling`)
    private static func bestSplitBoundary(
        in indexed: IndexedText,
        start: Int,
        floor: Int,
        ceiling: Int,
        preferred: Int?
    ) -> Int {
        let lo = max(start + 1, floor)
        let hi = min(indexed.count, ceiling)
        guard lo <= hi else { return max(start + 1, hi) }

        func pickBest(_ candidates: [Int]) -> Int? {
            guard !candidates.isEmpty else { return nil }
            if let target = preferred {
                return candidates.min { abs($0 - target) < abs($1 - target) }
            }
            return candidates.last
        }

        // 1. Paragraph break (\n\n)
        var paraCuts: [Int] = []
        if hi >= 2 {
            for i in lo..<hi where i + 1 < indexed.count && indexed.chars[i] == "\n" && indexed.chars[i + 1] == "\n" {
                paraCuts.append(i)
            }
        }
        if let cut = pickBest(paraCuts) { return cut }

        // 2. Sentence boundary
        var sentenceCuts: [Int] = []
        for i in (lo - 1)..<hi {
            if let endPos = sentenceBoundaryEnd(in: indexed, punctuationIndex: i, maxEnd: hi),
               endPos >= lo, endPos <= hi {
                sentenceCuts.append(endPos)
            }
        }
        if let cut = pickBest(sentenceCuts) { return cut }

        // 3. Line break (\n)
        var lineCuts: [Int] = []
        for i in lo..<hi where indexed.chars[i] == "\n" {
            lineCuts.append(i)
        }
        if let cut = pickBest(lineCuts) { return cut }

        // 4. Clause boundary
        var clauseCuts: [Int] = []
        for i in (lo - 1)..<hi {
            if let endPos = clauseBoundaryEnd(in: indexed, punctuationIndex: i, maxEnd: hi),
               endPos >= lo, endPos <= hi {
                clauseCuts.append(endPos)
            }
        }
        if let cut = pickBest(clauseCuts) { return cut }

        // 5. Word boundary (Bug #5 fix: if `hi` is already at EOF or followed by whitespace, the final word fits!)
        if preferred == nil {
            if hi == indexed.count || indexed.chars[hi].isWhitespace {
                return hi
            }
            for i in stride(from: hi - 1, through: lo, by: -1) where indexed.chars[i].isWhitespace {
                return i
            }
        } else {
            var wordCuts: [Int] = []
            if hi == indexed.count || indexed.chars[hi].isWhitespace { wordCuts.append(hi) }
            for i in lo..<hi where indexed.chars[i].isWhitespace {
                wordCuts.append(i)
            }
            if let cut = pickBest(wordCuts) { return cut }
        }

        // 6. Grapheme boundary
        return preferred.map { min(hi, max(lo, $0)) } ?? hi
    }

    private static func isClosingWrapper(_ ch: Character) -> Bool {
        switch ch {
        case "\"", "'", "”", "’", ")", "]", "」", "』", "》", "）", "】", "›", "»": true
        default: false
        }
    }

    private static func isUnicodeSentenceTerminator(_ ch: Character) -> Bool {
        switch ch {
        case "。", "！", "？", "।", "॥", "؟", "۔", "｡": true
        default: false
        }
    }

    /// If `punctuationIndex` ends a sentence, returns the exclusive split index (after punctuation + closing quotes)
    /// when `<= maxEnd`; otherwise `nil`.
    private static func sentenceBoundaryEnd(in indexed: IndexedText, punctuationIndex p: Int, maxEnd: Int) -> Int? {
        guard p >= 0, p < indexed.count else { return nil }
        let ch = indexed.chars[p]

        if isUnicodeSentenceTerminator(ch) {
            // Skip ahead only if this is the last char in a terminator run (e.g. "！？").
            if p + 1 < indexed.count && isUnicodeSentenceTerminator(indexed.chars[p + 1]) { return nil }
            var end = p + 1
            while end < indexed.count, isClosingWrapper(indexed.chars[end]) { end += 1 }
            return end <= maxEnd ? end : nil
        }

        guard ch == "." || ch == "!" || ch == "?" else { return nil }

        // Don't split inside an ellipsis ("...") or repeated "?!".
        if p + 1 < indexed.count {
            let next = indexed.chars[p + 1]
            if next == "." || next == "!" || next == "?" { return nil }
        }

        var end = p + 1
        while end < indexed.count, isClosingWrapper(indexed.chars[end]) { end += 1 }
        guard end <= maxEnd else { return nil }

        // ASCII sentence punctuation must be followed by whitespace or EOF (blocks decimals like 3.14 & URLs).
        guard end == indexed.count || indexed.chars[end].isWhitespace else { return nil }

        if ch == "." {
            // Guard: decimals ("3.14" already blocked above, also guard trailing decimal before space if preceded by `.`).
            if p > 0, indexed.chars[p - 1] == "." {
                // Ellipsis "..." followed by space: treat as sentence break only if next word is uppercase/EOF.
                let nextWordIdx = indexed.skipLeadingWhitespace(from: end)
                if nextWordIdx < indexed.count, indexed.chars[nextWordIdx].isLowercase { return nil }
                return end
            }

            // Extract the token immediately preceding `.`.
            var tokStart = p
            while tokStart > 0 {
                let prev = indexed.chars[tokStart - 1]
                if prev.isWhitespace || "([{\"'“‘«/—–-".contains(prev) { break }
                tokStart -= 1
            }
            guard tokStart < p else { return nil }
            let token = indexed.slice(tokStart..<p)
            let lower = token.lowercased()

            // Guard: known non-terminal abbreviations ("Dr.", "Fig.", "e.g.", "U.S.", ...).
            if nonTerminalAbbreviations.contains(lower) { return nil }

            // Guard: single ASCII letter initial ("J. K. Rowling", "A. Smith").
            if token.count == 1, let first = token.unicodeScalars.first,
               (first.value >= 0x41 && first.value <= 0x5A) || (first.value >= 0x61 && first.value <= 0x7A) {
                return nil
            }

            // Guard: dotted multi-part abbreviations ("e.g.", "i.e.", "U.S.", "Ph.D.", "B.Sc.").
            if token.contains(".") {
                let lastPart = token.split(separator: ".").last ?? ""
                if !lastPart.isEmpty && lastPart.count <= 3 && lastPart.allSatisfy(\.isLetter) {
                    return nil
                }
            }

            // Guard: trailing abbreviations followed by lowercase continuation ("et al. showed").
            if lowercaseContinuationAbbreviations.contains(lower) {
                let nextWordIdx = indexed.skipLeadingWhitespace(from: end)
                if nextWordIdx < indexed.count, indexed.chars[nextWordIdx].isLowercase { return nil }
            }

            // Guard: numbered list markers ("1. First item", "\n2. Second item", "1. Install. 2. Test.").
            if token.allSatisfy({ $0.isASCII && $0.isNumber }) {
                // Check if at start of line (only horizontal whitespace before tokStart on this line).
                var scan = tokStart
                while scan > 0, indexed.chars[scan - 1] == " " || indexed.chars[scan - 1] == "\t" {
                    scan -= 1
                }
                if scan == 0 || indexed.chars[scan - 1] == "\n" {
                    return nil
                }
                // Inline numbered list: 1-3 digits immediately after sentence end / colon / semicolon / paren.
                if token.count <= 3 {
                    var prevNonWS = tokStart
                    while prevNonWS > 0, indexed.chars[prevNonWS - 1].isWhitespace { prevNonWS -= 1 }
                    if prevNonWS == 0 || ".!?:;(".contains(indexed.chars[prevNonWS - 1]) {
                        return nil
                    }
                }
            }
        }

        return end
    }

    private static func clauseBoundaryEnd(in indexed: IndexedText, punctuationIndex p: Int, maxEnd: Int) -> Int? {
        guard p >= 0, p < indexed.count else { return nil }
        let ch = indexed.chars[p]
        switch ch {
        case "、", "，", "；", "：", "،", "؛":
            let end = p + 1
            return end <= maxEnd ? end : nil
        case ";", ":", ",", "—", "–":
            let end = p + 1
            guard end <= maxEnd else { return nil }
            if ch == "," || ch == ":" {
                // Don't split inside numbers ("1,000") or timestamps/ratios ("10:30").
                guard end == indexed.count || indexed.chars[end].isWhitespace else { return nil }
            }
            return end
        default:
            return nil
        }
    }

    /// Computes the next chunk's start index within `(chunkStart..<chunkEnd]` for semantic overlap:
    /// prefers 1–2 trailing complete sentences, then line start, then word start, then clause/grapheme boundary for
    /// unspaced scripts (fixing Bug #3 zero-overlap on CJK/Thai).
    private static func computeOverlapStart(
        in indexed: IndexedText,
        chunkStart: Int,
        chunkEnd: Int,
        overlap: Int,
        tokenBudget: Int
    ) -> Int {
        let afterEnd = indexed.skipLeadingWhitespace(from: chunkEnd)
        guard overlap > 0, chunkEnd > chunkStart + 1 else { return afterEnd }

        let prevLen = chunkEnd - chunkStart
        let targetChars = min(overlap, max(1, prevLen / 4))
        let maxOverlapTokens = Double(max(4, tokenBudget / 4))
        let endTok = indexed.prefixTokens[chunkEnd]

        var overlapFloor = max(chunkStart + 1, chunkEnd - targetChars)
        while overlapFloor < chunkEnd, endTok - indexed.prefixTokens[overlapFloor] > maxOverlapTokens {
            overlapFloor += 1
        }
        guard overlapFloor < chunkEnd else { return afterEnd }

        // 1. Start of trailing 1–2 complete sentences inside [overlapFloor..<chunkEnd].
        var sentenceStarts: [Int] = []
        let scanFrom = max(chunkStart, overlapFloor - 2)
        for p in scanFrom..<chunkEnd {
            if let boundaryEnd = sentenceBoundaryEnd(in: indexed, punctuationIndex: p, maxEnd: chunkEnd) {
                let nextStart = indexed.skipLeadingWhitespace(from: boundaryEnd)
                if nextStart >= overlapFloor && nextStart < chunkEnd && nextStart > chunkStart {
                    sentenceStarts.append(nextStart)
                }
            }
        }
        if !sentenceStarts.isEmpty {
            // Keep at most 2 complete trailing sentences.
            let chosen = sentenceStarts.count >= 2 ? sentenceStarts[sentenceStarts.count - 2] : sentenceStarts[0]
            return chosen
        }

        // 2. Start of a line (\n) inside [overlapFloor..<chunkEnd].
        for i in overlapFloor..<chunkEnd where indexed.chars[i] == "\n" {
            let nextStart = indexed.skipLeadingWhitespace(from: i + 1)
            if nextStart < chunkEnd && nextStart > chunkStart { return nextStart }
        }

        // 3. Word boundary inside [overlapFloor..<chunkEnd].
        if overlapFloor > chunkStart && indexed.chars[overlapFloor - 1].isWhitespace {
            let nextStart = indexed.skipLeadingWhitespace(from: overlapFloor)
            if nextStart < chunkEnd && nextStart > chunkStart { return nextStart }
        }
        for i in overlapFloor..<chunkEnd where indexed.chars[i].isWhitespace {
            let nextStart = indexed.skipLeadingWhitespace(from: i + 1)
            if nextStart < chunkEnd && nextStart > chunkStart { return nextStart }
        }

        // 4. Unspaced scripts (CJK/Japanese/Thai/etc.) or whitespace-free runs: clause boundary, else grapheme boundary.
        for i in overlapFloor..<chunkEnd {
            if let clauseEnd = clauseBoundaryEnd(in: indexed, punctuationIndex: i, maxEnd: chunkEnd) {
                let nextStart = indexed.skipLeadingWhitespace(from: clauseEnd)
                if nextStart < chunkEnd && nextStart > chunkStart { return nextStart }
            }
        }

        let hasWhitespaceInChunk = (chunkStart..<chunkEnd).contains { indexed.chars[$0].isWhitespace }
        let tailHasUnspacedScript = (overlapFloor..<chunkEnd).contains { idx in
            indexed.chars[idx].unicodeScalars.contains { Script.isUnspaced($0.value) }
        }
        if !hasWhitespaceInChunk || tailHasUnspacedScript {
            return overlapFloor
        }
        return afterEnd
    }

    /// Extracts up to 1 trailing complete sentence from `prevChunk` for inter-paragraph prose overlap.
    private static func trailingSentenceOverlap(of prevChunk: String, maxChars: Int, tokenBudget: Int) -> String? {
        guard maxChars > 0, !prevChunk.isEmpty else { return nil }
        let indexed = IndexedText(prevChunk)
        let chunkEnd = indexed.trimTrailingWhitespace(from: 0, to: indexed.count)
        guard chunkEnd > 4 else { return nil }
        let targetChars = min(maxChars, max(1, chunkEnd / 4))
        let maxTok = Double(max(4, tokenBudget / 4))
        let endTok = indexed.prefixTokens[chunkEnd]
        var floor = max(1, chunkEnd - targetChars)
        while floor < chunkEnd, endTok - indexed.prefixTokens[floor] > maxTok { floor += 1 }
        guard floor < chunkEnd else { return nil }

        var lastSentenceStart: Int? = nil
        for p in max(0, floor - 2)..<chunkEnd {
            if let bEnd = sentenceBoundaryEnd(in: indexed, punctuationIndex: p, maxEnd: chunkEnd) {
                let s = indexed.skipLeadingWhitespace(from: bEnd)
                if s >= floor && s < chunkEnd { lastSentenceStart = s }
            }
        }
        guard let start = lastSentenceStart else { return nil }
        let tail = indexed.slice(start..<chunkEnd)
        return tail.isEmpty ? nil : tail
    }

    // MARK: Oversized code block & table splitting

    private static func splitCodeBlock(
        _ code: String,
        language: String?,
        headingPrefix: String?,
        size: Int,
        tokenBudget: Int,
        remainingLimit: Int?
    ) -> [String] {
        if let remainingLimit, remainingLimit <= 0 { return [] }
        let lang = (language?.isEmpty == false) ? language : nil
        let openFence = lang.map { "```\($0)\n" } ?? ""
        let closeFence = lang != nil ? "\n```" : ""
        let fenceOverheadChars = openFence.count + closeFence.count
        let fenceOverheadTok = Int((tokenWeight(of: openFence) + tokenWeight(of: closeFence)).rounded(.up))

        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var results: [String] = []
        var activeHeading = headingPrefix
        var currentLines: [String] = []
        var currentChars = 0
        var currentTok = 0.0

        func flushCurrent() {
            guard !currentLines.isEmpty else { return }
            let body = openFence + currentLines.joined(separator: "\n") + closeFence
            if let head = activeHeading {
                results.append("\(head)\n\n\(body)")
                activeHeading = nil
            } else {
                results.append(body)
            }
            currentLines.removeAll(keepingCapacity: true)
            currentChars = 0
            currentTok = 0
        }

        for line in lines {
            if let remainingLimit, results.count >= remainingLimit { break }
            let headChars = activeHeading.map { $0.count + 2 } ?? 0
            let headTok = activeHeading.map { tokenWeight(of: $0) + 0.5 } ?? 0.0
            let availChars = max(1, size - fenceOverheadChars - headChars)
            let availTok = max(1.0, Double(tokenBudget - fenceOverheadTok) - headTok)

            let lineTok = tokenWeight(of: line)
            let sepChars = currentLines.isEmpty ? 0 : 1
            let sepTok = currentLines.isEmpty ? 0.0 : 0.25

            if !currentLines.isEmpty,
               (currentChars + sepChars + line.count > availChars
                || Int((currentTok + sepTok + lineTok).rounded(.up)) > Int(availTok)) {
                // Prefer breaking at the last blank line in the back half of `currentLines`.
                if let blankIdx = currentLines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }),
                   blankIdx >= currentLines.count / 2, blankIdx < currentLines.count - 1 {
                    let carried = Array(currentLines[(blankIdx + 1)...])
                    currentLines = Array(currentLines[..<blankIdx])
                    flushCurrent()
                    if let remainingLimit, results.count >= remainingLimit { break }
                    currentLines = carried
                    currentChars = carried.reduce(0) { $0 + $1.count } + max(0, carried.count - 1)
                    currentTok = carried.reduce(0.0) { $0 + tokenWeight(of: $1) } + Double(max(0, carried.count - 1)) * 0.25
                } else {
                    flushCurrent()
                    if let remainingLimit, results.count >= remainingLimit { break }
                }
            }

            let freshHeadChars = activeHeading.map { $0.count + 2 } ?? 0
            let freshHeadTok = activeHeading.map { tokenWeight(of: $0) + 0.5 } ?? 0.0
            let freshAvailChars = max(1, size - fenceOverheadChars - freshHeadChars)
            let freshAvailTok = max(1, tokenBudget - fenceOverheadTok - Int(freshHeadTok.rounded(.up)))

            if currentLines.isEmpty,
               (line.count > freshAvailChars || TokenEstimator.estimatedTokens(of: line) > freshAvailTok) {
                // Single huge line: split cleanly by grapheme/word budget.
                let pieces = splitProse(line, size: max(1, size - fenceOverheadChars),
                                        tokenBudget: max(1, tokenBudget - fenceOverheadTok),
                                        overlap: 0, remainingLimit: remainingLimit.map { $0 - results.count })
                for piece in pieces {
                    let wrapped = openFence + piece + closeFence
                    if let head = activeHeading,
                       head.count + 2 + wrapped.count <= size,
                       TokenEstimator.estimatedTokens(of: "\(head)\n\n\(wrapped)") <= tokenBudget {
                        results.append("\(head)\n\n\(wrapped)")
                        activeHeading = nil
                    } else {
                        if let head = activeHeading {
                            results.append(head)
                            activeHeading = nil
                            if let remainingLimit, results.count >= remainingLimit { break }
                        }
                        results.append(wrapped)
                    }
                }
                continue
            }

            if !currentLines.isEmpty {
                currentChars += 1
                currentTok += 0.25
            }
            currentLines.append(line)
            currentChars += line.count
            currentTok += lineTok
        }

        if let remainingLimit {
            if results.count < remainingLimit { flushCurrent() }
        } else {
            flushCurrent()
        }
        return results
    }

    private static func splitTable(
        headerLine: String,
        rowLines: [String],
        headingPrefix: String?,
        breadcrumb: String?,
        size: Int,
        tokenBudget: Int,
        remainingLimit: Int?
    ) -> [DocChunk] {
        if let remainingLimit, remainingLimit <= 0 { return [] }
        var chunks: [DocChunk] = []
        let hasHeader = !headerLine.isEmpty
        let headerTokens = hasHeader ? tokenWeight(of: headerLine) : 0.0

        var activeHeading = headingPrefix
        var isFirstTableChunk = true
        var currentRows: [String] = []
        var currentChars = 0
        var currentTok = 0.0

        func currentBudgets() -> (chars: Int, tokens: Int) {
            var availChars = size
            var availTok = Double(tokenBudget)
            if isFirstTableChunk {
                if let head = activeHeading {
                    availChars -= head.count + 2
                    availTok -= tokenWeight(of: head) + 0.5
                }
                if hasHeader {
                    availChars -= headerLine.count + 1
                    availTok -= headerTokens + 0.25
                }
            } else if hasHeader {
                // Reserve token budget for embedPrefix header carried on continuation chunks.
                availTok -= min(headerTokens + 1.0, Double(tokenBudget) / 3.0)
            }
            return (max(1, availChars), max(16, Int(availTok.rounded(.down))))
        }

        func flushTableChunk() {
            guard !currentRows.isEmpty || (isFirstTableChunk && hasHeader) else { return }
            let text: String
            let embedPrefix: String?
            if isFirstTableChunk {
                var parts: [String] = []
                if let head = activeHeading {
                    parts.append(head)
                    activeHeading = nil
                }
                var tablePart: [String] = []
                if hasHeader { tablePart.append(headerLine) }
                tablePart.append(contentsOf: currentRows)
                parts.append(tablePart.joined(separator: "\n"))
                text = parts.joined(separator: "\n\n")
                embedPrefix = nil
                isFirstTableChunk = false
            } else {
                text = currentRows.joined(separator: "\n")
                embedPrefix = hasHeader ? headerLine : nil
            }
            if !text.isEmpty {
                chunks.append(DocChunk(text: text, breadcrumb: breadcrumb, embedPrefix: embedPrefix))
            }
            currentRows.removeAll(keepingCapacity: true)
            currentChars = 0
            currentTok = 0
        }

        // If heading + header alone exceeds size, emit heading first so the table gets full budget.
        if let head = activeHeading {
            let overhead = head.count + 2 + (hasHeader ? headerLine.count + 1 : 0)
            if overhead >= size - max(24, size / 5) {
                let headPieces = splitProse(head, size: size, tokenBudget: tokenBudget,
                                            overlap: 0, remainingLimit: remainingLimit)
                for piece in headPieces {
                    chunks.append(DocChunk(text: piece, breadcrumb: breadcrumb, embedPrefix: nil))
                }
                activeHeading = nil
            }
        }

        if rowLines.isEmpty, hasHeader {
            flushTableChunk()
            return chunks
        }

        for row in rowLines {
            if let remainingLimit, chunks.count >= remainingLimit { break }
            let rowTok = tokenWeight(of: row)
            let budgets = currentBudgets()
            let sepChars = currentRows.isEmpty ? 0 : 1
            let sepTok = currentRows.isEmpty ? 0.0 : 0.25

            if !currentRows.isEmpty,
               (currentChars + sepChars + row.count > budgets.chars
                || Int((currentTok + sepTok + rowTok).rounded(.up)) > budgets.tokens) {
                flushTableChunk()
                if let remainingLimit, chunks.count >= remainingLimit { break }
            }

            let freshBudgets = currentBudgets()
            if currentRows.isEmpty,
               (row.count > freshBudgets.chars || TokenEstimator.estimatedTokens(of: row) > freshBudgets.tokens) {
                // Single oversized row: split without exceeding `size`.
                let rowPieces = splitProse(
                    row,
                    size: freshBudgets.chars,
                    tokenBudget: freshBudgets.tokens,
                    overlap: 0,
                    remainingLimit: remainingLimit.map { $0 - chunks.count }
                )
                for piece in rowPieces {
                    currentRows = [piece]
                    flushTableChunk()
                    if let remainingLimit, chunks.count >= remainingLimit { break }
                }
                continue
            }

            if !currentRows.isEmpty {
                currentChars += 1
                currentTok += 0.25
            }
            currentRows.append(row)
            currentChars += row.count
            currentTok += rowTok
        }

        if !currentRows.isEmpty {
            if remainingLimit.map({ chunks.count < $0 }) ?? true {
                flushTableChunk()
            }
        }
        return chunks
    }
}
