import Foundation

/// Spreadsheets and presentations (xlsx, pptx, ods, odp), read for their words from the XML inside their zip, the same
/// way on every system: the Cocoa text system doesn't read them either. A sheet comes out as its name, then a line per
/// row with its cells separated by tabs; a presentation as its slides in order, each followed by its speaker notes.
/// Formulas (their last value is kept), styles, charts and pictures are left out. Old binary .xls and .ppt aren't read.
enum OfficeText {
    /// Reading stops past what the index keeps of a document (`IndexOptions.maxChunks`, 5,000 chunks of ~1,800
    /// characters), so a sheet of a million rows doesn't fill memory with text that would be cut anyway.
    static let maxCharacters = 10_000_000

    static func text(of url: URL, type ext: String) throws -> String {
        // An Office file with a password is an OLE compound file holding the encrypted zip.
        if isCompoundFile(url) { throw ExtractError.locked }
        let zip = try ZipArchive(url)
        var out = Output()
        switch ext {
        case "xlsx": try workbook(zip, into: &out)
        case "pptx": try presentation(zip, into: &out)
        case "ods":
            if try isEncryptedOpenDocument(zip) { throw ExtractError.locked }
            spreadsheet(try zip.required("content.xml"), into: &out)
        default:   // odp
            if try isEncryptedOpenDocument(zip) { throw ExtractError.locked }
            slides(try zip.required("content.xml"), into: &out)
        }
        return out.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Structured extraction for spreadsheets and presentations: sheets emit `.sectionBreak` + `.table` (enabling
    /// column-header carry in `embedPrefix` and zero cross-sheet overlap); slides emit per-slide `.sectionBreak`
    /// keeping slide body and speaker notes together.
    static func extract(of url: URL, type ext: String) throws -> ExtractedDocument {
        if isCompoundFile(url) { throw ExtractError.locked }
        let zip = try ZipArchive(url)
        switch ext {
        case "xlsx":
            let title = xmlTitle(in: zip, part: "docProps/core.xml")
            return ExtractedDocument(title: title, blocks: try extractWorkbook(zip))
        case "pptx":
            let title = xmlTitle(in: zip, part: "docProps/core.xml")
            return ExtractedDocument(title: title, blocks: try extractPresentation(zip))
        case "ods":
            if try isEncryptedOpenDocument(zip) { throw ExtractError.locked }
            let title = xmlTitle(in: zip, part: "meta.xml")
            return ExtractedDocument(title: title, blocks: extractSpreadsheet(try zip.required("content.xml")))
        default:   // odp
            if try isEncryptedOpenDocument(zip) { throw ExtractError.locked }
            let title = xmlTitle(in: zip, part: "meta.xml")
            return ExtractedDocument(title: title, blocks: extractSlides(try zip.required("content.xml")))
        }
    }

    /// Reads `<dc:title>` (or `<title>`) from OOXML `docProps/core.xml` or OpenDocument `meta.xml`.
    static func xmlTitle(in zip: ZipArchive, part: String) -> String? {
        guard let xml = try? zip.data(part) else { return nil }
        var scan = XMLScanner(xml)
        var inTitle = false
        var title = ""
        while let event = scan.next() {
            switch event {
            case .open(let name, _, let empty):
                if scan.localEquals(name, "title"), title.isEmpty {
                    inTitle = !empty
                }
            case .close(let name):
                if scan.localEquals(name, "title") { inTitle = false }
            case .text(let range, let raw):
                if inTitle { title += scan.string(range, raw: raw) }
            }
        }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Shared with the Word reader: encrypted docx, xlsx and pptx use the same OLE container.
    static func isCompoundFile(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 8)).map(Array.init) == [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
    }

    /// True when an OpenDocument archive's `META-INF/manifest.xml` marks its content as encrypted
    /// (`<manifest:encryption-data>`). Unlike OOXML (OLE2), encrypted ODF is a valid zip holding ciphertext.
    static func isEncryptedOpenDocument(_ zip: ZipArchive) throws -> Bool {
        guard let manifest = try zip.data("META-INF/manifest.xml") else { return false }
        var scan = XMLScanner(manifest)
        while let event = scan.next() {
            if case .open(let name, _, _) = event, scan.localEquals(name, "encryption-data") {
                return true
            }
        }
        return false
    }

    // MARK: Office Open XML (xlsx, pptx)

    /// Sheets in the workbook's order, cells with their shared strings or their last computed value.
    private static func workbook(_ zip: ZipArchive, into out: inout Output) throws {
        let book = try mainPart(zip, default: "xl/workbook.xml")
        let links = try relationships(of: book, in: zip)
        var shared: [String] = []
        if let part = links.values.first(where: { $0.type.hasSuffix("/sharedStrings") })?.target,
           let xml = try zip.data(part) {
            shared = sharedStrings(xml)
        }
        var scan = XMLScanner(try zip.required(book))
        var sheets: [(name: String, part: String)] = []
        while let event = scan.next() {
            if case .open(let name, let attributes, _) = event, scan.localEquals(name, "sheet"),
               let id = scan.attribute(":id", in: attributes), let link = links[id], link.type.hasSuffix("/worksheet") {
                sheets.append((scan.attribute("name", in: attributes) ?? "", link.target))
            }
        }
        for sheet in sheets where !out.full {
            guard let xml = try zip.data(sheet.part) else { continue }
            out.paragraph()
            if !sheet.name.isEmpty { out.line(sheet.name) }
            worksheet(xml, shared: shared, into: &out)
        }
    }

    /// The table of strings cells point to: the text of each `<si>`, its runs joined, phonetic readings left out.
    private static func sharedStrings(_ xml: [UInt8]) -> [String] {
        var scan = XMLScanner(xml)
        var strings: [String] = []
        var current = "", inText = false, phonetic = 0
        while let event = scan.next() {
            switch event {
            case .open(let name, _, let empty):
                if scan.localEquals(name, "si") {
                    current = ""
                    if empty { strings.append("") }
                } else if scan.localEquals(name, "t") {
                    inText = !empty
                } else if scan.localEquals(name, "rPh") {
                    if !empty { phonetic += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "si") {
                    strings.append(current)
                } else if scan.localEquals(name, "t") {
                    inText = false
                } else if scan.localEquals(name, "rPh") {
                    phonetic = max(0, phonetic - 1)
                }
            case .text(let range, let raw):
                if inText, phonetic == 0 { current += scan.string(range, raw: raw) }
            }
        }
        return strings
    }

    /// Per-row byte cap so a single malformed million-cell row cannot blow memory before `</row>`.
    private static let maxRowBytes = 1 << 20

    private static func worksheet(_ xml: [UInt8], shared: [String], into out: inout Output) {
        var scan = XMLScanner(xml)
        var row: [String] = []
        var rowBytes = 0
        var type = "n", value = ""
        var inValue = false, inline = false, inText = false, phonetic = 0
        while !out.full, out.text.utf8.count + rowBytes < OfficeText.maxCharacters, let event = scan.next() {
            switch event {
            case .open(let name, let attributes, let empty):
                if scan.localEquals(name, "row") {
                    row = []
                    rowBytes = 0
                } else if scan.localEquals(name, "c") {
                    (type, value) = (scan.attribute("t", in: attributes) ?? "n", "")
                } else if scan.localEquals(name, "v") {
                    inValue = !empty
                } else if scan.localEquals(name, "is") {
                    inline = !empty
                } else if scan.localEquals(name, "t") {
                    inText = !empty
                } else if scan.localEquals(name, "rPh") {
                    if !empty { phonetic += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "row") {
                    if !row.isEmpty { out.line(row.joined(separator: "\t")) }
                    row = []
                    rowBytes = 0
                } else if scan.localEquals(name, "c") {
                    let shown: String
                    switch type {
                    case "s": shown = Int(value.trimmingCharacters(in: .whitespaces)).flatMap {
                        shared.indices.contains($0) ? shared[$0] : nil
                    } ?? ""
                    case "b", "e": shown = ""   // TRUE/FALSE and #N/A say nothing to search for
                    default: shown = value      // numbers, dates (as day counts), strings computed by formulas
                    }
                    let cell = shown.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cell.isEmpty, rowBytes < Self.maxRowBytes {
                        row.append(cell)
                        rowBytes += cell.utf8.count + 1
                    }
                    value = ""
                } else if scan.localEquals(name, "v") {
                    inValue = false
                } else if scan.localEquals(name, "is") {
                    inline = false
                } else if scan.localEquals(name, "t") {
                    inText = false
                } else if scan.localEquals(name, "rPh") {
                    phonetic = max(0, phonetic - 1)
                }
            case .text(let range, let raw):
                if (inValue || (inline && inText && phonetic == 0)),
                   rowBytes + value.utf8.count < Self.maxRowBytes {
                    value += scan.string(range, raw: raw)
                }
            }
        }
        if !row.isEmpty, !out.full { out.line(row.joined(separator: "\t")) }
    }

    /// Slides in the presentation's order (not their file names'), each followed by its notes.
    private static func presentation(_ zip: ZipArchive, into out: inout Output) throws {
        let deck = try mainPart(zip, default: "ppt/presentation.xml")
        let links = try relationships(of: deck, in: zip)
        var scan = XMLScanner(try zip.required(deck))
        var slides: [String] = []
        while let event = scan.next() {
            if case .open(let name, let attributes, _) = event, scan.localEquals(name, "sldId"),
               let id = scan.attribute(":id", in: attributes), let link = links[id], link.type.hasSuffix("/slide") {
                slides.append(link.target)
            }
        }
        for slide in slides where !out.full {
            guard let xml = try zip.data(slide) else { continue }
            out.paragraph()
            drawingText(xml, into: &out)
            let links = try relationships(of: slide, in: zip)
            if let notes = links.values.first(where: { $0.type.hasSuffix("/notesSlide") }),
               let xml = try zip.data(notes.target) {
                drawingText(xml, into: &out)
            }
        }
    }

    /// The text of a slide or notes page: `<a:t>` runs, a line per paragraph. Fields (the slide number on a notes
    /// page, a date) and duplicate `mc:Fallback` shapes are left out.
    private static func drawingText(_ xml: [UInt8], into out: inout Output) {
        var scan = XMLScanner(xml)
        var paragraph = ""
        var inText = false, skipped = 0
        while !out.full, out.text.utf8.count + paragraph.utf8.count < OfficeText.maxCharacters, let event = scan.next() {
            switch event {
            case .open(let name, _, let empty):
                if scan.localEquals(name, "t") {
                    inText = !empty
                } else if scan.localEquals(name, "br") {
                    if skipped == 0 { paragraph += "\n" }
                } else if scan.localEquals(name, "fld") || scan.localEquals(name, "Fallback") {
                    if !empty { skipped += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "t") {
                    inText = false
                } else if scan.localEquals(name, "fld") || scan.localEquals(name, "Fallback") {
                    skipped = max(0, skipped - 1)
                } else if scan.localEquals(name, "p") {
                    let line = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !line.isEmpty { out.line(line) }
                    paragraph = ""
                }
            case .text(let range, let raw):
                if inText, skipped == 0 { paragraph += scan.string(range, raw: raw) }
            }
        }
        let trailing = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailing.isEmpty, !out.full { out.line(trailing) }
    }

    /// The package's main part (`xl/workbook.xml`, `ppt/presentation.xml`, `word/document.xml`) as `_rels/.rels` names it.
    static func mainPart(_ zip: ZipArchive, default name: String) throws -> String {
        try relationships(of: "", in: zip).values.first { $0.type.hasSuffix("/officeDocument") }?.target ?? name
    }

    /// A part's links to other parts, by id, from the `_rels` file beside it, with their targets as zip entry names.
    static func relationships(of part: String, in zip: ZipArchive) throws
        -> [String: (type: String, target: String)] {
        let folder = part.split(separator: "/").dropLast().joined(separator: "/")
        let file = part.split(separator: "/").last.map(String.init) ?? ""
        let rels = (folder.isEmpty ? "" : folder + "/") + "_rels/" + file + ".rels"
        guard let xml = try zip.data(rels) else { return [:] }
        var scan = XMLScanner(xml)
        var links: [String: (type: String, target: String)] = [:]
        while let event = scan.next() {
            guard case .open(let name, let attributes, _) = event, scan.localEquals(name, "Relationship"),
                  scan.attribute("TargetMode", in: attributes) != "External",
                  let id = scan.attribute("Id", in: attributes), let target = scan.attribute("Target", in: attributes)
            else { continue }
            links[id] = (scan.attribute("Type", in: attributes) ?? "", resolve(target, from: folder))
        }
        return links
    }

    /// A relationship's target as a zip entry name: absolute ones start at the package's root, others at the part's
    /// folder ("../notesSlides/notesSlide1.xml" from ppt/slides), percent-decoded with `\` normalized to `/`.
    static func resolve(_ target: String, from folder: String) -> String {
        let decoded = target.removingPercentEncoding ?? target
        let normalized = decoded.replacingOccurrences(of: "\\", with: "/")
        let normFolder = folder.replacingOccurrences(of: "\\", with: "/")
        var path: [Substring] = normalized.hasPrefix("/") ? [] : normFolder.split(separator: "/")
        for piece in normalized.split(separator: "/") {
            switch piece {
            case ".": continue
            case "..": _ = path.popLast()
            default: path.append(piece)
            }
        }
        return path.joined(separator: "/")
    }

    // MARK: OpenDocument (ods, odp)

    /// Each sheet's name, then its rows, cells separated by tabs. Comments' authors, dates, and tracked deletions are left out.
    private static func spreadsheet(_ xml: [UInt8], into out: inout Output) {
        var scan = XMLScanner(xml)
        var row: [String] = [], cell = ""
        var rowBytes = 0
        var stack: [String] = []
        var bufferedBytes = 0
        var inCell = false, boolean = false, skipped = 0
        while !out.full, out.text.utf8.count + rowBytes + bufferedBytes < OfficeText.maxCharacters,
              let event = scan.next() {
            switch event {
            case .open(let name, let attributes, let empty):
                if scan.localEquals(name, "table") {
                    out.paragraph()
                    let tableName = scan.attribute(":name", in: attributes) ?? scan.attribute("name", in: attributes) ?? ""
                    if !tableName.isEmpty { out.line(tableName) }
                } else if scan.localEquals(name, "table-row") {
                    row = []
                    rowBytes = 0
                } else if scan.localEquals(name, "table-cell") || scan.localEquals(name, "covered-table-cell") {
                    // TRUE/FALSE say nothing to search for, as in xlsx.
                    let valueType = scan.attribute(":value-type", in: attributes)
                        ?? scan.attribute("value-type", in: attributes)
                    boolean = valueType == "boolean"
                    (inCell, cell) = (!empty, "")
                } else if scan.localEquals(name, "p") || scan.localEquals(name, "h") {
                    if !empty { stack.append("") }
                } else if scan.localEquals(name, "s") || scan.localEquals(name, "tab")
                            || scan.localEquals(name, "line-break") {
                    if !stack.isEmpty, skipped == 0, rowBytes + bufferedBytes < Self.maxRowBytes {
                        stack[stack.count - 1] += " "
                        bufferedBytes += 1
                    }
                } else if scan.localEquals(name, "creator") || scan.localEquals(name, "date")
                            || scan.localEquals(name, "tracked-changes") || scan.localEquals(name, "deletion")
                            || scan.localEquals(name, "binary-data") {
                    if !empty { skipped += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "table-row") {
                    if !row.isEmpty { out.line(row.joined(separator: "\t")) }
                    row = []
                    rowBytes = 0
                } else if scan.localEquals(name, "table-cell") || scan.localEquals(name, "covered-table-cell") {
                    let text = cell.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty, !boolean, rowBytes < Self.maxRowBytes {
                        row.append(text)
                        rowBytes += text.utf8.count + 1
                    }
                    cell = ""
                    inCell = false
                } else if scan.localEquals(name, "p") || scan.localEquals(name, "h") {
                    if let finished = stack.popLast() {
                        bufferedBytes = max(0, bufferedBytes - finished.utf8.count)
                        let text = finished.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            if inCell {
                                if cell.utf8.count < Self.maxRowBytes {
                                    cell += (cell.isEmpty ? "" : " ") + text
                                }
                            } else {
                                out.line(text)
                            }
                        }
                    }
                } else if scan.localEquals(name, "creator") || scan.localEquals(name, "date")
                            || scan.localEquals(name, "tracked-changes") || scan.localEquals(name, "deletion")
                            || scan.localEquals(name, "binary-data") {
                    skipped = max(0, skipped - 1)
                }
            case .text(let range, let raw):
                if !stack.isEmpty, skipped == 0, rowBytes + bufferedBytes < Self.maxRowBytes {
                    let chunk = scan.string(range, raw: raw)
                    stack[stack.count - 1] += chunk
                    bufferedBytes += chunk.utf8.count
                }
            }
        }
        while let remaining = stack.popLast() {
            let text = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, !out.full {
                if inCell { cell += (cell.isEmpty ? "" : " ") + text } else { out.line(text) }
            }
        }
        if !cell.isEmpty, !boolean, rowBytes < Self.maxRowBytes {
            row.append(cell.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if !row.isEmpty, !out.full { out.line(row.joined(separator: "\t")) }
    }

    /// Each page's text, a line per paragraph, its notes at the end of it. Page numbers, dates, and deletions are left out.
    private static func slides(_ xml: [UInt8], into out: inout Output) {
        var scan = XMLScanner(xml)
        var stack: [String] = []
        var bufferedBytes = 0
        var skipped = 0
        while !out.full, out.text.utf8.count + bufferedBytes < OfficeText.maxCharacters, let event = scan.next() {
            switch event {
            case .open(let name, _, let empty):
                if scan.localEquals(name, "page") {
                    out.paragraph()
                } else if scan.localEquals(name, "p") || scan.localEquals(name, "h") {
                    if !empty { stack.append("") }
                } else if scan.localEquals(name, "s") || scan.localEquals(name, "tab") {
                    if !stack.isEmpty, skipped == 0 {
                        stack[stack.count - 1] += " "
                        bufferedBytes += 1
                    }
                } else if scan.localEquals(name, "line-break") {
                    if !stack.isEmpty, skipped == 0 {
                        stack[stack.count - 1] += "\n"
                        bufferedBytes += 1
                    }
                } else if scan.localEquals(name, "page-number") || scan.localEquals(name, "date-time")
                            || scan.localEquals(name, "creator") || scan.localEquals(name, "date")
                            || scan.localEquals(name, "tracked-changes") || scan.localEquals(name, "deletion")
                            || scan.localEquals(name, "binary-data") {
                    if !empty { skipped += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "p") || scan.localEquals(name, "h") {
                    if let finished = stack.popLast() {
                        bufferedBytes = max(0, bufferedBytes - finished.utf8.count)
                        let text = finished.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { out.line(text) }
                    }
                } else if scan.localEquals(name, "page-number") || scan.localEquals(name, "date-time")
                            || scan.localEquals(name, "creator") || scan.localEquals(name, "date")
                            || scan.localEquals(name, "tracked-changes") || scan.localEquals(name, "deletion")
                            || scan.localEquals(name, "binary-data") {
                    skipped = max(0, skipped - 1)
                }
            case .text(let range, let raw):
                if !stack.isEmpty, skipped == 0 {
                    let chunk = scan.string(range, raw: raw)
                    stack[stack.count - 1] += chunk
                    bufferedBytes += chunk.utf8.count
                }
            }
        }
        while let remaining = stack.popLast() {
            let text = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, !out.full { out.line(text) }
        }
    }

    // MARK: Structured extraction (xlsx, pptx, ods, odp)

    private static func makeTableBlock(from rows: [[String]]) -> DocBlock? {
        guard !rows.isEmpty else { return nil }
        if rows.count >= 2, rows[0].contains(where: { $0.unicodeScalars.contains(where: CharacterSet.letters.contains) }) {
            return .table(headers: rows[0], rows: Array(rows.dropFirst()))
        }
        return .table(headers: [], rows: rows)
    }

    private static func slideSectionTitle(number: Int, paragraphs: [String]) -> String {
        guard let first = paragraphs.first(where: { !$0.isEmpty }) else { return "Slide \(number)" }
        let singleLine = first
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" })
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        guard !singleLine.isEmpty else { return "Slide \(number)" }
        let clipped = singleLine.count > 80 ? String(singleLine.prefix(79)) + "…" : singleLine
        return "Slide \(number): \(clipped)"
    }

    private static func extractWorkbook(_ zip: ZipArchive) throws -> [DocBlock] {
        let book = try mainPart(zip, default: "xl/workbook.xml")
        let links = try relationships(of: book, in: zip)
        var shared: [String] = []
        if let part = links.values.first(where: { $0.type.hasSuffix("/sharedStrings") })?.target,
           let xml = try zip.data(part) {
            shared = sharedStrings(xml)
        }
        var scan = XMLScanner(try zip.required(book))
        var sheets: [(name: String, part: String)] = []
        while let event = scan.next() {
            if case .open(let name, let attributes, _) = event, scan.localEquals(name, "sheet"),
               let id = scan.attribute(":id", in: attributes), let link = links[id], link.type.hasSuffix("/worksheet") {
                sheets.append((scan.attribute("name", in: attributes) ?? "", link.target))
            }
        }
        var blocks: [DocBlock] = []
        var totalBytes = 0
        for (index, sheet) in sheets.enumerated() where totalBytes < OfficeText.maxCharacters {
            guard let xml = try zip.data(sheet.part) else { continue }
            let rows = worksheetRows(xml, shared: shared, budgetRemaining: OfficeText.maxCharacters - totalBytes,
                                     bytesUsed: &totalBytes)
            guard let table = makeTableBlock(from: rows) else { continue }
            let sheetName = sheet.name.trimmingCharacters(in: .whitespacesAndNewlines)
            blocks.append(.sectionBreak(title: sheetName.isEmpty ? "Sheet \(index + 1)" : sheetName))
            blocks.append(table)
        }
        return blocks
    }

    private static func worksheetRows(_ xml: [UInt8], shared: [String], budgetRemaining: Int,
                                      bytesUsed: inout Int) -> [[String]] {
        var scan = XMLScanner(xml)
        var rows: [[String]] = []
        var row: [String] = []
        var rowBytes = 0
        var sheetBytes = 0
        var type = "n", value = ""
        var inValue = false, inline = false, inText = false, phonetic = 0
        while sheetBytes + rowBytes < budgetRemaining, let event = scan.next() {
            switch event {
            case .open(let name, let attributes, let empty):
                if scan.localEquals(name, "row") {
                    row = []
                    rowBytes = 0
                } else if scan.localEquals(name, "c") {
                    (type, value) = (scan.attribute("t", in: attributes) ?? "n", "")
                } else if scan.localEquals(name, "v") {
                    inValue = !empty
                } else if scan.localEquals(name, "is") {
                    inline = !empty
                } else if scan.localEquals(name, "t") {
                    inText = !empty
                } else if scan.localEquals(name, "rPh") {
                    if !empty { phonetic += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "row") {
                    if !row.isEmpty {
                        rows.append(row)
                        sheetBytes += rowBytes + 1
                    }
                    row = []
                    rowBytes = 0
                } else if scan.localEquals(name, "c") {
                    let shown: String
                    switch type {
                    case "s": shown = Int(value.trimmingCharacters(in: .whitespaces)).flatMap {
                        shared.indices.contains($0) ? shared[$0] : nil
                    } ?? ""
                    case "b", "e": shown = ""
                    default: shown = value
                    }
                    let cell = shown.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cell.isEmpty, rowBytes < Self.maxRowBytes {
                        row.append(cell)
                        rowBytes += cell.utf8.count + 1
                    }
                    value = ""
                } else if scan.localEquals(name, "v") {
                    inValue = false
                } else if scan.localEquals(name, "is") {
                    inline = false
                } else if scan.localEquals(name, "t") {
                    inText = false
                } else if scan.localEquals(name, "rPh") {
                    phonetic = max(0, phonetic - 1)
                }
            case .text(let range, let raw):
                if (inValue || (inline && inText && phonetic == 0)),
                   rowBytes + value.utf8.count < Self.maxRowBytes {
                    value += scan.string(range, raw: raw)
                }
            }
        }
        if !row.isEmpty, sheetBytes < budgetRemaining {
            rows.append(row)
            sheetBytes += rowBytes + 1
        }
        bytesUsed += sheetBytes
        return rows
    }

    private static func extractPresentation(_ zip: ZipArchive) throws -> [DocBlock] {
        let deck = try mainPart(zip, default: "ppt/presentation.xml")
        let links = try relationships(of: deck, in: zip)
        var scan = XMLScanner(try zip.required(deck))
        var slideParts: [String] = []
        while let event = scan.next() {
            if case .open(let name, let attributes, _) = event, scan.localEquals(name, "sldId"),
               let id = scan.attribute(":id", in: attributes), let link = links[id], link.type.hasSuffix("/slide") {
                slideParts.append(link.target)
            }
        }
        var blocks: [DocBlock] = []
        var totalBytes = 0
        for (index, slidePart) in slideParts.enumerated() where totalBytes < OfficeText.maxCharacters {
            guard let xml = try zip.data(slidePart) else { continue }
            let bodyParagraphs = drawingParagraphs(xml, budgetRemaining: OfficeText.maxCharacters - totalBytes,
                                                   bytesUsed: &totalBytes)
            var notesParagraphs: [String] = []
            if totalBytes < OfficeText.maxCharacters {
                let slideLinks = try relationships(of: slidePart, in: zip)
                if let notes = slideLinks.values.first(where: { $0.type.hasSuffix("/notesSlide") }),
                   let notesXML = try zip.data(notes.target) {
                    notesParagraphs = drawingParagraphs(notesXML, budgetRemaining: OfficeText.maxCharacters - totalBytes,
                                                        bytesUsed: &totalBytes)
                }
            }
            guard !bodyParagraphs.isEmpty || !notesParagraphs.isEmpty else { continue }
            let titleSource = bodyParagraphs.isEmpty ? notesParagraphs : bodyParagraphs
            blocks.append(.sectionBreak(title: slideSectionTitle(number: index + 1, paragraphs: titleSource)))
            for p in bodyParagraphs { blocks.append(.paragraph(p)) }
            for n in notesParagraphs { blocks.append(.paragraph(n)) }
        }
        return blocks
    }

    private static func drawingParagraphs(_ xml: [UInt8], budgetRemaining: Int, bytesUsed: inout Int) -> [String] {
        var scan = XMLScanner(xml)
        var out: [String] = []
        var paragraph = ""
        var used = 0
        var inText = false, skipped = 0
        while used + paragraph.utf8.count < budgetRemaining, let event = scan.next() {
            switch event {
            case .open(let name, _, let empty):
                if scan.localEquals(name, "t") {
                    inText = !empty
                } else if scan.localEquals(name, "br") {
                    if skipped == 0 { paragraph += "\n" }
                } else if scan.localEquals(name, "fld") || scan.localEquals(name, "Fallback") {
                    if !empty { skipped += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "t") {
                    inText = false
                } else if scan.localEquals(name, "fld") || scan.localEquals(name, "Fallback") {
                    skipped = max(0, skipped - 1)
                } else if scan.localEquals(name, "p") {
                    let line = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !line.isEmpty {
                        out.append(line)
                        used += line.utf8.count + 1
                    }
                    paragraph = ""
                }
            case .text(let range, let raw):
                if inText, skipped == 0 { paragraph += scan.string(range, raw: raw) }
            }
        }
        let trailing = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailing.isEmpty, used < budgetRemaining {
            out.append(trailing)
            used += trailing.utf8.count + 1
        }
        bytesUsed += used
        return out
    }

    private static func extractSpreadsheet(_ xml: [UInt8]) -> [DocBlock] {
        var scan = XMLScanner(xml)
        var blocks: [DocBlock] = []
        var totalBytes = 0
        var sheetIndex = 0
        var currentSheetName = ""
        var currentRows: [[String]] = []
        var row: [String] = []
        var cell = ""
        var rowBytes = 0
        var stack: [String] = []
        var bufferedBytes = 0
        var inTable = false, inCell = false, boolean = false, skipped = 0

        func finishSheet() {
            if let table = makeTableBlock(from: currentRows) {
                sheetIndex += 1
                let trimmed = currentSheetName.trimmingCharacters(in: .whitespacesAndNewlines)
                blocks.append(.sectionBreak(title: trimmed.isEmpty ? "Sheet \(sheetIndex)" : trimmed))
                blocks.append(table)
            }
            currentRows = []
            currentSheetName = ""
        }

        while totalBytes + rowBytes + bufferedBytes < OfficeText.maxCharacters, let event = scan.next() {
            switch event {
            case .open(let name, let attributes, let empty):
                if scan.localEquals(name, "table") {
                    if inTable { finishSheet() }
                    inTable = !empty
                    currentSheetName = scan.attribute(":name", in: attributes)
                        ?? scan.attribute("name", in: attributes) ?? ""
                    currentRows = []
                } else if scan.localEquals(name, "table-row") {
                    row = []
                    rowBytes = 0
                } else if scan.localEquals(name, "table-cell") || scan.localEquals(name, "covered-table-cell") {
                    let valueType = scan.attribute(":value-type", in: attributes)
                        ?? scan.attribute("value-type", in: attributes)
                    boolean = valueType == "boolean"
                    (inCell, cell) = (!empty, "")
                } else if scan.localEquals(name, "p") || scan.localEquals(name, "h") {
                    if !empty { stack.append("") }
                } else if scan.localEquals(name, "s") || scan.localEquals(name, "tab")
                            || scan.localEquals(name, "line-break") {
                    if !stack.isEmpty, skipped == 0, rowBytes + bufferedBytes < Self.maxRowBytes {
                        stack[stack.count - 1] += " "
                        bufferedBytes += 1
                    }
                } else if scan.localEquals(name, "creator") || scan.localEquals(name, "date")
                            || scan.localEquals(name, "tracked-changes") || scan.localEquals(name, "deletion")
                            || scan.localEquals(name, "binary-data") {
                    if !empty { skipped += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "table") {
                    if !row.isEmpty {
                        currentRows.append(row)
                        totalBytes += rowBytes + 1
                        row = []
                        rowBytes = 0
                    }
                    finishSheet()
                    inTable = false
                } else if scan.localEquals(name, "table-row") {
                    if !row.isEmpty {
                        currentRows.append(row)
                        totalBytes += rowBytes + 1
                    }
                    row = []
                    rowBytes = 0
                } else if scan.localEquals(name, "table-cell") || scan.localEquals(name, "covered-table-cell") {
                    let text = cell.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty, !boolean, rowBytes < Self.maxRowBytes {
                        row.append(text)
                        rowBytes += text.utf8.count + 1
                    }
                    cell = ""
                    inCell = false
                } else if scan.localEquals(name, "p") || scan.localEquals(name, "h") {
                    if let finished = stack.popLast() {
                        bufferedBytes = max(0, bufferedBytes - finished.utf8.count)
                        let text = finished.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            if inCell {
                                if cell.utf8.count < Self.maxRowBytes {
                                    cell += (cell.isEmpty ? "" : " ") + text
                                }
                            } else {
                                blocks.append(.paragraph(text))
                                totalBytes += text.utf8.count + 1
                            }
                        }
                    }
                } else if scan.localEquals(name, "creator") || scan.localEquals(name, "date")
                            || scan.localEquals(name, "tracked-changes") || scan.localEquals(name, "deletion")
                            || scan.localEquals(name, "binary-data") {
                    skipped = max(0, skipped - 1)
                }
            case .text(let range, let raw):
                if !stack.isEmpty, skipped == 0, rowBytes + bufferedBytes < Self.maxRowBytes {
                    let chunk = scan.string(range, raw: raw)
                    stack[stack.count - 1] += chunk
                    bufferedBytes += chunk.utf8.count
                }
            }
        }
        while let remaining = stack.popLast() {
            let text = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, totalBytes < OfficeText.maxCharacters {
                if inCell { cell += (cell.isEmpty ? "" : " ") + text } else { blocks.append(.paragraph(text)) }
            }
        }
        if !cell.isEmpty, !boolean, rowBytes < Self.maxRowBytes {
            row.append(cell.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if !row.isEmpty { currentRows.append(row) }
        if !currentRows.isEmpty { finishSheet() }
        return blocks
    }

    private static func extractSlides(_ xml: [UInt8]) -> [DocBlock] {
        var scan = XMLScanner(xml)
        var blocks: [DocBlock] = []
        var totalBytes = 0
        var slideIndex = 0
        var bodyParagraphs: [String] = []
        var notesParagraphs: [String] = []
        var stack: [String] = []
        var bufferedBytes = 0
        var inPage = false, inNotes = 0, skipped = 0

        func finishSlide() {
            guard !bodyParagraphs.isEmpty || !notesParagraphs.isEmpty else { return }
            slideIndex += 1
            let titleSource = bodyParagraphs.isEmpty ? notesParagraphs : bodyParagraphs
            blocks.append(.sectionBreak(title: slideSectionTitle(number: slideIndex, paragraphs: titleSource)))
            for p in bodyParagraphs { blocks.append(.paragraph(p)) }
            for n in notesParagraphs { blocks.append(.paragraph(n)) }
            bodyParagraphs = []
            notesParagraphs = []
        }

        while totalBytes + bufferedBytes < OfficeText.maxCharacters, let event = scan.next() {
            switch event {
            case .open(let name, _, let empty):
                if scan.localEquals(name, "page") {
                    if inPage { finishSlide() }
                    inPage = !empty
                    bodyParagraphs = []
                    notesParagraphs = []
                } else if scan.localEquals(name, "notes") {
                    if !empty { inNotes += 1 }
                } else if scan.localEquals(name, "p") || scan.localEquals(name, "h") {
                    if !empty { stack.append("") }
                } else if scan.localEquals(name, "s") || scan.localEquals(name, "tab") {
                    if !stack.isEmpty, skipped == 0 {
                        stack[stack.count - 1] += " "
                        bufferedBytes += 1
                    }
                } else if scan.localEquals(name, "line-break") {
                    if !stack.isEmpty, skipped == 0 {
                        stack[stack.count - 1] += "\n"
                        bufferedBytes += 1
                    }
                } else if scan.localEquals(name, "page-number") || scan.localEquals(name, "date-time")
                            || scan.localEquals(name, "creator") || scan.localEquals(name, "date")
                            || scan.localEquals(name, "tracked-changes") || scan.localEquals(name, "deletion")
                            || scan.localEquals(name, "binary-data") {
                    if !empty { skipped += 1 }
                }
            case .close(let name):
                if scan.localEquals(name, "page") {
                    finishSlide()
                    inPage = false
                } else if scan.localEquals(name, "notes") {
                    inNotes = max(0, inNotes - 1)
                } else if scan.localEquals(name, "p") || scan.localEquals(name, "h") {
                    if let finished = stack.popLast() {
                        bufferedBytes = max(0, bufferedBytes - finished.utf8.count)
                        let text = finished.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            if inNotes > 0 { notesParagraphs.append(text) } else { bodyParagraphs.append(text) }
                            totalBytes += text.utf8.count + 1
                        }
                    }
                } else if scan.localEquals(name, "page-number") || scan.localEquals(name, "date-time")
                            || scan.localEquals(name, "creator") || scan.localEquals(name, "date")
                            || scan.localEquals(name, "tracked-changes") || scan.localEquals(name, "deletion")
                            || scan.localEquals(name, "binary-data") {
                    skipped = max(0, skipped - 1)
                }
            case .text(let range, let raw):
                if !stack.isEmpty, skipped == 0 {
                    let chunk = scan.string(range, raw: raw)
                    stack[stack.count - 1] += chunk
                    bufferedBytes += chunk.utf8.count
                }
            }
        }
        while let remaining = stack.popLast() {
            let text = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, totalBytes < OfficeText.maxCharacters {
                if inNotes > 0 { notesParagraphs.append(text) } else { bodyParagraphs.append(text) }
            }
        }
        finishSlide()
        return blocks
    }

    // MARK: Helpers

    /// A tag's name without its namespace prefix ("a:t" → "t"): writers don't all use the same prefixes.
    static func local(_ name: String) -> Substring {
        name.lastIndex(of: ":").map { name[name.index(after: $0)...] } ?? name[...]
    }

    /// The text being built, a line at a time, up to `maxCharacters`.
    private struct Output {
        var text = ""
        var full: Bool { text.utf8.count >= OfficeText.maxCharacters }

        mutating func line(_ line: String) {
            guard !full else { return }
            text += line
            text += "\n"
        }

        /// A blank line between sheets or slides.
        mutating func paragraph() {
            if !text.isEmpty, !text.hasSuffix("\n\n") { text += "\n" }
        }
    }
}

extension ZipArchive {
    /// Larger entries aren't inflated: a zip bomb, or XML far past what the index keeps of a document (5,000 chunks,
    /// about 9 M characters). `Zip.maxEntryBytes` on Linux and Windows.
    static let maxEntrySize = 64 << 20

    /// An entry the format can't do without.
    func required(_ name: String) throws -> [UInt8] {
        guard let bytes = try data(name) else { throw ExtractError.unreadable("no \(name) inside") }
        return bytes
    }
}

/// A small XML reader for the parts of Office and EPUB files: tags with their attributes, and text with entities
/// decoded. Tag names are returned as byte ranges for zero-allocation scanning via `localEquals`.
struct XMLScanner {
    enum Event {
        /// A start tag (name byte range, attribute byte range) and whether it closes itself (`<a/>`).
        case open(Range<Int>, Range<Int>, empty: Bool)
        case close(Range<Int>)
        /// Text between tags, read with `string`; `raw` for CDATA, whose `&` is a plain `&`.
        case text(Range<Int>, raw: Bool)
    }

    private static let cdataStart: [UInt8] = Array("<![CDATA[".utf8)
    private static let cdataEnd: [UInt8] = Array("]]>".utf8)
    private static let commentStart: [UInt8] = Array("<!--".utf8)
    private static let commentEnd: [UInt8] = Array("-->".utf8)

    private let bytes: [UInt8]
    private var position = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func next() -> Event? {
        while position < bytes.count {
            let start = position
            guard bytes[start] == UInt8(ascii: "<") else {
                while position < bytes.count, bytes[position] != UInt8(ascii: "<") { position += 1 }
                return .text(start..<position, raw: false)
            }
            if start + 1 < bytes.count, bytes[start + 1] == UInt8(ascii: "!") {
                if starts(with: Self.cdataStart, at: start) {
                    let end = find(Self.cdataEnd, from: start + 9) ?? bytes.count
                    position = min(bytes.count, end + 3)
                    return .text(start + 9..<end, raw: true)
                }
                if starts(with: Self.commentStart, at: start) {
                    position = min(bytes.count, (find(Self.commentEnd, from: start + 4) ?? bytes.count) + 3)
                    continue
                }
            }
            // The tag's end: the first `>` outside quotes (and outside `[...]` internal DTD subsets in `<!DOCTYPE`).
            let isDeclaration = start + 1 < bytes.count && bytes[start + 1] == UInt8(ascii: "!")
            var end = start + 1, quote: UInt8 = 0, bracketDepth = 0
            while end < bytes.count {
                let byte = bytes[end]
                if quote != 0 {
                    if byte == quote { quote = 0 }
                } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                    quote = byte
                } else if isDeclaration, byte == UInt8(ascii: "[") {
                    bracketDepth += 1
                } else if isDeclaration, byte == UInt8(ascii: "]") {
                    bracketDepth = max(0, bracketDepth - 1)
                } else if byte == UInt8(ascii: ">"), bracketDepth == 0 {
                    break
                }
                end += 1
            }
            position = min(bytes.count, end + 1)
            guard start + 1 < end else { continue }
            let first = bytes[start + 1]
            if first == UInt8(ascii: "?") || first == UInt8(ascii: "!") { continue }   // declarations, DOCTYPE
            let closing = first == UInt8(ascii: "/")
            var nameEnd = start + (closing ? 2 : 1)
            let nameStart = nameEnd
            while nameEnd < end, !isSpace(bytes[nameEnd]), bytes[nameEnd] != UInt8(ascii: "/") { nameEnd += 1 }
            let nameRange = nameStart..<nameEnd
            if closing { return .close(nameRange) }
            let empty = bytes[end - 1] == UInt8(ascii: "/")
            return .open(nameRange, nameEnd..<(empty ? end - 1 : end), empty: empty)
        }
        return nil
    }

    /// The local part of a tag name range (everything after the last `:`).
    func localRange(of name: Range<Int>) -> Range<Int> {
        var i = name.upperBound
        while i > name.lowerBound {
            i -= 1
            if bytes[i] == UInt8(ascii: ":") { return (i + 1)..<name.upperBound }
        }
        return name
    }

    /// Zero-allocation comparison of a tag's local name against a compile-time ASCII literal.
    func localEquals(_ name: Range<Int>, _ expected: StaticString) -> Bool {
        let local = localRange(of: name)
        let count = expected.utf8CodeUnitCount
        guard local.count == count else { return false }
        return expected.withUTF8Buffer { target in
            for k in 0..<count where bytes[local.lowerBound + k] != target[k] { return false }
            return true
        }
    }

    /// The value of attribute `name` among a tag's `attributes`. A name starting with ":" matches any prefix
    /// (":id" finds "r:id" but not "id").
    func attribute(_ name: String, in attributes: Range<Int>) -> String? {
        let wanted = name.utf8
        let wantedCount = wanted.count
        let anyPrefix = wanted.first == UInt8(ascii: ":")
        var i = attributes.lowerBound
        while i < attributes.upperBound {
            while i < attributes.upperBound, isSpace(bytes[i]) { i += 1 }
            let keyStart = i
            while i < attributes.upperBound, bytes[i] != UInt8(ascii: "="), !isSpace(bytes[i]) { i += 1 }
            let key = bytes[keyStart..<i]
            while i < attributes.upperBound, isSpace(bytes[i]) || bytes[i] == UInt8(ascii: "=") { i += 1 }
            guard i < attributes.upperBound else { return nil }
            let quote = bytes[i]
            guard quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") else { return nil }
            let valueStart = i + 1
            i = valueStart
            while i < attributes.upperBound, bytes[i] != quote { i += 1 }
            let matches = anyPrefix ? key.count > wantedCount && key.suffix(wantedCount).elementsEqual(wanted)
                : key.elementsEqual(wanted)
            if matches { return string(valueStart..<min(i, attributes.upperBound), raw: false) }
            i += 1
        }
        return nil
    }

    /// Text or an attribute's value, with `&amp;`, `&#233;` and the like decoded (rejecting illegal `&#0;`).
    func string(_ range: Range<Int>, raw: Bool) -> String {
        let slice = bytes[range]
        let text = String(decoding: slice, as: UTF8.self)
        guard !raw, slice.contains(UInt8(ascii: "&")) else { return text }
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var rest = text[...]
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            guard let semicolon = rest[amp...].prefix(12).firstIndex(of: ";") else {
                out += "&"
                rest = rest[rest.index(after: amp)...]
                continue
            }
            let entity = rest[rest.index(after: amp)..<semicolon]
            let decoded: String? = switch entity {
            case "amp": "&"
            case "lt": "<"
            case "gt": ">"
            case "quot": "\""
            case "apos": "'"
            default:
                if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                    UInt32(entity.dropFirst(2), radix: 16)
                        .flatMap { $0 == 0 ? nil : Unicode.Scalar($0) }
                        .map { String(Character($0)) }
                } else if entity.hasPrefix("#") {
                    UInt32(entity.dropFirst())
                        .flatMap { $0 == 0 ? nil : Unicode.Scalar($0) }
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

    private func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private func starts(with prefix: [UInt8], at index: Int) -> Bool {
        index + prefix.count <= bytes.count && bytes[index..<index + prefix.count].elementsEqual(prefix)
    }

    private func find(_ needle: [UInt8], from index: Int) -> Int? {
        guard !needle.isEmpty else { return index }
        let first = needle[0]
        var i = index
        while i + needle.count <= bytes.count {
            if bytes[i] == first, bytes[i..<i + needle.count].elementsEqual(needle) { return i }
            i += 1
        }
        return nil
    }
}
