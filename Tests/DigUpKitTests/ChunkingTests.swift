import Foundation
import Testing
@testable import DigUpKit

/// Tests for the Wave 2 chunking & retrieval pipeline: `TextChunker`, `TokenEstimator`, structured
/// `DocExtractor.extract(of:)` / `OfficeText.extract(of:type:)`, structure-aware `CodeExtractor`, dense PDF
/// sub-chunking, `chunking_v2` migration, code fingerprint / estimator updates, and `AudioExtractor.hasAudibleEnergy`.
@Suite final class ChunkingTests {
    let folder: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = caches.appendingPathComponent("DigUpChunkingTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    private func file(_ name: String) -> URL {
        folder.appendingPathComponent(name)
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = file(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: false, encoding: .utf8)
        return url
    }

    // MARK: 1. Markdown & Typst hierarchy

    @Test func markdownFrontmatterBreadcrumbsAndNoOrphanedHeadings() throws {
        let fillerA = String(repeating: "Storage layers write pages sequentially to keep disk throughput steady. ", count: 10)
        let fillerB = String(repeating: "Vector indexes quantize embeddings to float16 blocks for rapid scanning. ", count: 10)
        let md = """
            ---
            title: Architecture Handbook
            author: DigUp
            ---

            # Storage Engine

            \(fillerA)

            ```bash
            # Not a Markdown heading inside a code fence
            echo "hello world"
            ```

            ## Index Layout

            ### Block Format

            \(fillerB)
            """
        let url = try write("handbook.md", md)
        let doc = try DocExtractor.extract(of: url)
        #expect(doc.title == "Architecture Handbook")

        // `# Not a Markdown heading inside a code fence` must be inside `.codeBlock`, never a `.heading`.
        let headings = doc.blocks.compactMap { block -> String? in
            if case .heading(_, let text) = block { return text }
            return nil
        }
        #expect(headings == ["Storage Engine", "Index Layout", "Block Format"])
        #expect(!headings.contains(where: { $0.contains("Not a Markdown heading") }))

        let chunks = TextChunker.chunk(doc)
        #expect(chunks.count >= 2)
        // Heading hierarchy must propagate into breadcrumbs on later chunks.
        let deepChunk = try #require(chunks.first { $0.text.contains("quantize embeddings") })
        #expect(deepChunk.breadcrumb == "Storage Engine > Index Layout > Block Format")

        // No chunk may end with an orphaned heading line.
        for chunk in chunks {
            let lastLine = chunk.text.split(separator: "\n").last.map(String.init) ?? ""
            #expect(!headings.contains(lastLine), "Heading '\(lastLine)' was orphaned at the tail of a chunk")
        }
    }

    @Test func markdownAtomicFencedCodeBlockAndGFMTableHeaderCarry() throws {
        let intro = String(repeating: "This introductory prose fills more than half the first chunk cleanly. ", count: 9)
        let codeLines = (1...8).map { "    let step\($0) = computeValue(input: \($0))" }.joined(separator: "\n")
        var rows: [String] = []
        for i in 1...40 {
            rows.append("| service-\(i) | eu-west-\(i % 3) | \(100 + i)ms | active deployment node \(i) |")
        }
        let md = """
            # Deployment Spec

            \(intro)

            ```swift
            func runPipeline() {
            \(codeLines)
            }
            ```

            ## Service Inventory

            | Service | Region | Latency | Notes |
            | --- | --- | --- | --- |
            \(rows.joined(separator: "\n"))
            """
        let doc = DocExtractor.parseMarkdown(md)
        let chunks = TextChunker.chunk(doc)

        // Atomic fenced code block stays whole in a single chunk with indentation preserved.
        let codeChunks = chunks.filter { $0.text.contains("func runPipeline()") }
        #expect(codeChunks.count == 1)
        #expect(codeChunks[0].text.contains("    let step1 = computeValue(input: 1)"))
        #expect(codeChunks[0].text.contains("    let step8 = computeValue(input: 8)"))

        // Oversized GFM table splits strictly on row boundaries with header carry in `embedPrefix` only on chunks 2..N.
        let tableChunks = chunks.filter { $0.breadcrumb == "Deployment Spec > Service Inventory" }
        #expect(tableChunks.count >= 2)
        #expect(tableChunks[0].text.contains("Service\tRegion\tLatency\tNotes"))
        #expect(tableChunks[0].embedPrefix == nil)
        for continuation in tableChunks.dropFirst() {
            #expect(continuation.embedPrefix == "Service\tRegion\tLatency\tNotes")
            #expect(!continuation.text.contains("Service\tRegion\tLatency\tNotes"))
            #expect(continuation.text.count <= TextChunker.defaultSize)
        }
        // Zero row overlap across table splits: every service-N row appears exactly once.
        for i in 1...40 {
            let matches = tableChunks.filter { $0.text.contains("service-\(i)\t") }
            #expect(matches.count == 1, "service-\(i) appeared \(matches.count) times across table chunks")
        }
    }

    @Test func typstHeadingsTitleAndCodeBlocks() throws {
        let typ = """
            #set document(title: "Signal Processing Notes")

            = Sampling Theorem

            Continuous signals bandlimited to half the sampling rate can be reconstructed exactly.

            == Filter Design

            ```python
            def lowpass(x):
                return x * 0.5
            ```
            """
        let url = try write("notes.typ", typ)
        let doc = try DocExtractor.extract(of: url)
        #expect(doc.title == "Signal Processing Notes")
        #expect(doc.blocks.contains(.heading(level: 1, text: "Sampling Theorem")))
        #expect(doc.blocks.contains(.heading(level: 2, text: "Filter Design")))
        #expect(doc.blocks.contains(.codeBlock(language: "python", text: "def lowpass(x):\n    return x * 0.5")))
    }

    // MARK: 2. Multilingual & CJK

    @Test func multilingualSentenceSplitsTokenBudgetAndUnspacedOverlap() {
        // Script-weighted estimator scales appropriately across scripts.
        let enTok = TokenEstimator.estimatedTokens(of: String(repeating: "a", count: 400))
        let arTok = TokenEstimator.estimatedTokens(of: String(repeating: "ع", count: 400))
        let cjkTok = TokenEstimator.estimatedTokens(of: String(repeating: "漢", count: 400))
        #expect(enTok == 100)
        #expect(arTok == 220)
        #expect(cjkTok == 340)

        // Bengali `।` sentence splits + token capping (~400 chars for ~220 est. tokens).
        let bengaliSentence = "কলকাতায় আজ সকাল থেকে হালকা বৃষ্টি হচ্ছে এবং নদীর ধারে ঠান্ডা বাতাস বইছে। "
        let bengaliDoc = String(repeating: bengaliSentence, count: 25)
        let bengaliChunks = TextChunker.chunk(bengaliDoc)
        #expect(bengaliChunks.count >= 3)
        for chunk in bengaliChunks {
            #expect(TokenEstimator.estimatedTokens(of: chunk.text) <= TextChunker.defaultTokenBudget)
            #expect(chunk.text.count <= 450)
        }
        #expect(bengaliChunks[0].text.hasSuffix("।"))

        // Arabic `؟` sentence splits + token capping.
        let arabicSentence = "هل يمكننا تحسين جودة البحث الدلالي في المستندات العربية الطويلة؟ "
        let arabicDoc = String(repeating: arabicSentence, count: 25)
        let arabicChunks = TextChunker.chunk(arabicDoc)
        #expect(arabicChunks.count >= 3)
        for chunk in arabicChunks {
            #expect(TokenEstimator.estimatedTokens(of: chunk.text) <= TextChunker.defaultTokenBudget)
            #expect(chunk.text.count <= 450)
        }
        #expect(arabicChunks[0].text.hasSuffix("؟"))

        // CJK `。` sentence splits + ~260-char cap + non-zero overlap.
        let jpSentence = "東京の天気は晴れで、春の風が心地よく吹いています。"
        let jpDoc = String(repeating: jpSentence, count: 35)
        let jpChunks = TextChunker.chunk(jpDoc)
        #expect(jpChunks.count >= 3)
        for chunk in jpChunks {
            #expect(TokenEstimator.estimatedTokens(of: chunk.text) <= TextChunker.defaultTokenBudget)
            #expect(chunk.text.count <= 280)
        }
        #expect(jpChunks[0].text.hasSuffix("。"))
        // Verify non-zero overlap between chunk 0 and chunk 1.
        let tailJP = String(jpChunks[0].text.suffix(12))
        #expect(jpChunks[1].text.contains(tailJP))

        // Unspaced continuous CJK with NO punctuation at all must STILL have non-zero overlap (Bug #3 fix).
        let unspacedCJK = (0..<600).map { i -> String in
            let scalar = Unicode.Scalar(0x4E00 + (i % 200))!
            return String(scalar)
        }.joined()
        let unspacedChunks = TextChunker.chunk(unspacedCJK)
        #expect(unspacedChunks.count >= 3)
        let cjkOverlapTail = String(unspacedChunks[0].text.suffix(15))
        #expect(unspacedChunks[1].text.hasPrefix(cjkOverlapTail) || unspacedChunks[1].text.contains(cjkOverlapTail))

        // Unspaced Thai must also preserve non-zero overlap.
        let thaiUnit = "การค้นหาเอกสารภาษาไทยแบบอัตโนมัติ"
        let thaiText = String(repeating: thaiUnit, count: 40)
        let thaiChunks = TextChunker.chunk(thaiText)
        #expect(thaiChunks.count >= 3)
        let thaiTail = String(thaiChunks[0].text.suffix(15))
        #expect(thaiChunks[1].text.contains(thaiTail))
    }

    // MARK: 3. Sentence splitter edge cases, word boundary, normalization, orphan tail

    @Test func sentenceSplitterGuardsAbbreviationsDecimalsAndNumberedLists() {
        // Place abbreviations, decimals, and numbered lists inside the split search window while forcing a split
        // before "Next topic" (~260 chars total, > size 240).
        let prefix = String(repeating: "alpha ", count: 18)   // 108 chars
        let withAbbrev = prefix + "Ask Dr. Smith about Fig. 2 and the U.S. budget, e.g. costs at 3.14 percent. Next topic begins cleanly here and continues onward with more words and extra context."
        let chunks = TextChunker.chunk(withAbbrev, size: 240, overlap: 0)
        #expect(chunks.count == 2)
        // Must split at "percent." — NOT after "Dr.", "Fig.", "U.S.", "e.g.", or "3.14".
        #expect(chunks[0].text.hasSuffix("3.14 percent."))
        #expect(chunks[1].text.hasPrefix("Next topic"))

        // Numbered list: must not split right after "1." or "2.".
        let listText = "Steps to follow carefully before deploying to production servers:\n"
            + "1. First prepare the environment and verify every setting carefully.\n"
            + "2. Second build the artifacts and check every checksum before upload.\n"
            + "3. Third publish the release notes and notify the team promptly."
        let listChunks = TextChunker.chunk(listText, size: 150, overlap: 0)
        for chunk in listChunks {
            #expect(!chunk.text.hasSuffix("1."))
            #expect(!chunk.text.hasSuffix("2."))
            #expect(!chunk.text.hasSuffix("3."))
        }
    }

    @Test func wordBoundaryExactFitDoesNotDropFinalWord() {
        // Bug #5 regression: "alpha beta" is exactly 10 chars and followed by space at index 10.
        let text = "alpha beta gamma delta"
        let chunks = DocExtractor.chunks(text, size: 10, overlap: 0, limit: 10)
        #expect(chunks.first == "alpha beta")
        #expect(chunks.allSatisfy { $0.count <= 10 })
    }

    @Test func normalizationPreservesTabsAndIndentation() {
        // Bug #6 regression: pure `\t` delimiters survive, leading indentation survives consistently after \n and \n\n.
        let tsv = "Item\tPrice\tQty\nApple\t1.50\t10"
        #expect(DocExtractor.chunks(tsv, size: 500, overlap: 0, limit: 10) == [tsv])

        let indented = "Outline:\n  - parent\n    - child\n\n    indented paragraph"
        #expect(DocExtractor.chunks(indented, size: 500, overlap: 0, limit: 10) == [indented])
    }

    @Test func balancedPenultimateSplitPreventsTinyOrphanTail() {
        // ~930 chars (~235 est. tokens): slightly over 1 chunk (~860 chars), would leave a ~60-char orphan without balancing.
        let sentence = "The observatory records clear skies above the valley ridge tonight. "
        let text = String(repeating: sentence, count: 14)   // 924 chars
        let chunks = TextChunker.chunk(text, size: TextChunker.defaultSize, overlap: 0)
        #expect(chunks.count == 2)
        #expect(chunks[0].text.count >= 350)
        #expect(chunks[1].text.count >= 350)
        #expect(chunks.allSatisfy { $0.text.count <= TextChunker.defaultSize })
    }

    // MARK: 4. Structured Office, HTML, EPUB, DOCX, ODT

    @Test func xlsxAndOdsSheetIsolationAndHeaderCarryInEmbedPrefix() throws {
        // Build an XLSX with 2 sheets where Sheet 1 has 40 rows (triggering row split + embedPrefix header carry).
        var sharedItems = ["Department", "Location", "Budget", "Notes", "SummaryItem"]
        var sheet1Rows = "<row r=\"1\"><c r=\"A1\" t=\"s\"><v>0</v></c><c r=\"B1\" t=\"s\"><v>1</v></c><c r=\"C1\" t=\"s\"><v>2</v></c><c r=\"D1\" t=\"s\"><v>3</v></c></row>"
        for i in 1...40 {
            let idx = sharedItems.count
            sharedItems.append("Engineering Team \(i) Infrastructure Allocation")
            sheet1Rows += "<row r=\"\(i + 1)\"><c r=\"A\(i + 1)\" t=\"s\"><v>\(idx)</v></c><c r=\"B\(i + 1)\" t=\"inlineStr\"><is><t>Zurich-\(i)</t></is></c><c r=\"C\(i + 1)\"><v>\(i * 1000)</v></c><c r=\"D\(i + 1)\" t=\"inlineStr\"><is><t>Approved Q\((i % 4) + 1)</t></is></c></row>"
        }
        let sharedXML = "<sst xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">"
            + sharedItems.map { "<si><t>\($0)</t></si>" }.joined() + "</sst>"

        let xlsxURL = file("multi.xlsx")
        try OfficeFiles.zip([
            ("_rels/.rels", OfficeTests.workbook[0].1),
            ("xl/workbook.xml", """
                <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
                          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
                  <sheets>
                    <sheet name="Expenses" sheetId="1" r:id="rId1"/>
                    <sheet name="Summary" sheetId="2" r:id="rId2"/>
                  </sheets>
                </workbook>
                """),
            ("xl/_rels/workbook.xml.rels", """
                <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
                  <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>
                  <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>
                </Relationships>
                """),
            ("xl/sharedStrings.xml", sharedXML),
            ("xl/worksheets/sheet1.xml", "<worksheet><sheetData>\(sheet1Rows)</sheetData></worksheet>"),
            ("xl/worksheets/sheet2.xml", "<worksheet><sheetData><row r=\"1\"><c r=\"A1\" t=\"s\"><v>4</v></c></row></sheetData></worksheet>"),
        ], to: xlsxURL)

        let xlsxDoc = try DocExtractor.extract(of: xlsxURL)
        let xlsxChunks = TextChunker.chunk(xlsxDoc)
        let expenseChunks = xlsxChunks.filter { $0.breadcrumb == "Expenses" }
        let summaryChunks = xlsxChunks.filter { $0.breadcrumb == "Summary" }
        #expect(expenseChunks.count >= 2)
        #expect(summaryChunks.count == 1)
        // Zero cross-sheet bleed: Summary chunk has no Expenses rows, and Expenses chunks have no SummaryItem.
        #expect(!summaryChunks[0].text.contains("Engineering Team"))
        #expect(expenseChunks.allSatisfy { !$0.text.contains("SummaryItem") })
        // Column headers live in chunk 0 `text`, and ONLY in `embedPrefix` on chunks 2..N (not duplicated in FTS text).
        #expect(expenseChunks[0].text.contains("Department\tLocation\tBudget\tNotes"))
        #expect(expenseChunks[0].embedPrefix == nil)
        for cont in expenseChunks.dropFirst() {
            #expect(cont.embedPrefix == "Department\tLocation\tBudget\tNotes")
            #expect(!cont.text.contains("Department\tLocation\tBudget\tNotes"))
        }

        // ODS sheet isolation & header carry.
        var odsRows = "<table:table-row><table:table-cell><text:p>Product</text:p></table:table-cell><table:table-cell><text:p>Category</text:p></table:table-cell></table:table-row>"
        for i in 1...35 {
            odsRows += "<table:table-row><table:table-cell><text:p>Widget Model Alpha-\(i)</text:p></table:table-cell><table:table-cell><text:p>Hardware Component Series \(i)</text:p></table:table-cell></table:table-row>"
        }
        let odsURL = file("catalog.ods")
        try OfficeFiles.zip([
            ("mimetype", "application/vnd.oasis.opendocument.spreadsheet"),
            ("content.xml", """
                <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
                                         xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0"
                                         xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">
                  <office:body><office:spreadsheet>
                    <table:table table:name="Catalog">\(odsRows)</table:table>
                    <table:table table:name="Archive">
                      <table:table-row><table:table-cell><text:p>Legacy Record</text:p></table:table-cell></table:table-row>
                    </table:table>
                  </office:spreadsheet></office:body>
                </office:document-content>
                """),
        ], to: odsURL)
        let odsChunks = TextChunker.chunk(try DocExtractor.extract(of: odsURL))
        let catChunks = odsChunks.filter { $0.breadcrumb == "Catalog" }
        let archChunks = odsChunks.filter { $0.breadcrumb == "Archive" }
        #expect(catChunks.count >= 2)
        #expect(archChunks.count == 1)
        #expect(catChunks[0].embedPrefix == nil)
        #expect(catChunks[1].embedPrefix == "Product\tCategory")
        #expect(!catChunks[1].text.contains("Product\tCategory"))
        #expect(!archChunks[0].text.contains("Widget Model"))
    }

    @Test func pptxAndOdpSlideLevelChunkingKeepsNotesAttached() throws {
        let pptxURL = file("deck.pptx")
        try OfficeFiles.zip(OfficeTests.deck, to: pptxURL)
        let pptxChunks = TextChunker.chunk(try DocExtractor.extract(of: pptxURL))
        #expect(pptxChunks.count == 2)
        #expect(pptxChunks[0].breadcrumb == "Slide 1: Lancement du projet")
        #expect(pptxChunks[0].text.contains("Planning T3"))
        #expect(pptxChunks[0].text.contains("Rappeler le devis du couvreur"))   // speaker notes attached!
        #expect(!pptxChunks[0].text.contains("fournisseurs"))                  // zero cross-slide bleed!
        #expect(pptxChunks[1].breadcrumb == "Slide 2: Annexe : contacts <fournisseurs>")
        #expect(!pptxChunks[1].text.contains("couvreur"))

        let odpURL = file("slides.odp")
        try OfficeFiles.zip(OfficeTests.impress, to: odpURL)
        let odpChunks = TextChunker.chunk(try DocExtractor.extract(of: odpURL))
        #expect(odpChunks.count == 2)
        #expect(odpChunks[0].breadcrumb == "Slide 1: Bilan 2024")
        #expect(odpChunks[0].text.contains("Remercier l'équipe"))              // ODP notes attached!
        #expect(!odpChunks[0].text.contains("Perspectives"))
        #expect(odpChunks[1].breadcrumb == "Slide 2: Perspectives")
    }

    @Test func docxHeadingsTablesAndFootnotes() throws {
        let docxURL = file("report.docx")
        try OfficeFiles.zip([
            ("_rels/.rels", """
                <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
                </Relationships>
                """),
            ("docProps/core.xml", """
                <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
                                   xmlns:dc="http://purl.org/dc/elements/1.1/">
                  <dc:title>Quarterly Review</dc:title>
                </cp:coreProperties>
                """),
            ("word/_rels/document.xml.rels", """
                <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
                  <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/footnotes" Target="footnotes.xml"/>
                </Relationships>
                """),
            ("word/styles.xml", """
                <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
                  <w:style w:type="paragraph" w:styleId="Titre2">
                    <w:pPr><w:outlineLvl w:val="1"/></w:pPr>
                  </w:style>
                </w:styles>
                """),
            ("word/document.xml", """
                <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
                  <w:body>
                    <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Operations</w:t></w:r></w:p>
                    <w:p><w:pPr><w:pStyle w:val="Titre2"/></w:pPr><w:r><w:t>Regional Metrics</w:t></w:r></w:p>
                    <w:p><w:pPr><w:outlineLvl w:val="2"/></w:pPr><w:r><w:t>Europe</w:t></w:r></w:p>
                    <w:p><w:r><w:t>Throughput increased steadily across all regions.</w:t></w:r></w:p>
                    <w:tbl>
                      <w:tr><w:trPr><w:tblHeader/></w:trPr>
                        <w:tc><w:p><w:r><w:t>City</w:t></w:r></w:p></w:tc>
                        <w:tc><w:p><w:r><w:t>Uptime</w:t></w:r></w:p></w:tc>
                      </w:tr>
                      <w:tr>
                        <w:tc><w:p><w:r><w:t>Paris</w:t></w:r></w:p></w:tc>
                        <w:tc><w:p><w:r><w:t>99.98%</w:t></w:r></w:p></w:tc>
                      </w:tr>
                    </w:tbl>
                  </w:body>
                </w:document>
                """),
            ("word/footnotes.xml", """
                <w:footnotes xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
                  <w:footnote w:id="1"><w:p><w:r><w:t>Measured over 90 days.</w:t></w:r></w:p></w:footnote>
                </w:footnotes>
                """),
        ], to: docxURL)

        let doc = try DocExtractor.extract(of: docxURL)
        #expect(doc.title == "Quarterly Review")
        #expect(doc.blocks.contains(.heading(level: 1, text: "Operations")))
        #expect(doc.blocks.contains(.heading(level: 2, text: "Regional Metrics")))
        #expect(doc.blocks.contains(.heading(level: 3, text: "Europe")))
        #expect(doc.blocks.contains(.table(headers: ["City", "Uptime"], rows: [["Paris", "99.98%"]])))
        #expect(doc.blocks.contains(.paragraph("Measured over 90 days.")))
        let chunks = TextChunker.chunk(doc)
        #expect(chunks.first?.breadcrumb == "Operations > Regional Metrics > Europe")
    }

    @Test func odtOutlineLevelHeadingsAndTables() throws {
        let odtURL = file("spec.odt")
        try OfficeFiles.zip([
            ("mimetype", "application/vnd.oasis.opendocument.text"),
            ("meta.xml", """
                <office:document-meta xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
                                      xmlns:dc="http://purl.org/dc/elements/1.1/">
                  <office:meta><dc:title>Protocol Spec</dc:title></office:meta>
                </office:document-meta>
                """),
            ("content.xml", """
                <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
                                         xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"
                                         xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0">
                  <office:body><office:text>
                    <text:h text:outline-level="1">Handshake</text:h>
                    <text:h text:outline-level="2">Wire Frame</text:h>
                    <text:p>Every frame starts with a four-byte magic header.</text:p>
                    <table:table>
                      <table:table-header-rows>
                        <table:table-row>
                          <table:table-cell><text:p>Field</text:p></table:table-cell>
                          <table:table-cell><text:p>Bytes</text:p></table:table-cell>
                        </table:table-row>
                      </table:table-header-rows>
                      <table:table-row>
                        <table:table-cell><text:p>Magic</text:p></table:table-cell>
                        <table:table-cell><text:p>4</text:p></table:table-cell>
                      </table:table-row>
                    </table:table>
                  </office:text></office:body>
                </office:document-content>
                """),
        ], to: odtURL)

        let doc = try DocExtractor.extract(of: odtURL)
        #expect(doc.title == "Protocol Spec")
        #expect(doc.blocks.contains(.heading(level: 1, text: "Handshake")))
        #expect(doc.blocks.contains(.heading(level: 2, text: "Wire Frame")))
        #expect(doc.blocks.contains(.table(headers: ["Field", "Bytes"], rows: [["Magic", "4"]])))
        let chunks = TextChunker.chunk(doc)
        #expect(chunks.first?.breadcrumb == "Handshake > Wire Frame")
    }

    @Test func htmlAndEpubStructuredExtractionAndChapterIsolation() throws {
        let html = """
            <html>
              <head><title>API Guide</title><style>body{color:black}</style></head>
              <body>
                <h1>Endpoints</h1>
                <h2>Search</h2>
                <p>Send a <b>GET</b> request to query documents.</p>
                <pre><code class="language-json">{\n  "query": "rust"\n}</code></pre>
                <table>
                  <thead><tr><th>Param</th><th>Type</th></tr></thead>
                  <tbody><tr><td>q</td><td>string</td></tr></tbody>
                </table>
              </body>
            </html>
            """
        let htmlURL = try write("api.html", html)
        let htmlDoc = try DocExtractor.extract(of: htmlURL)
        #expect(htmlDoc.title == "API Guide")
        #expect(htmlDoc.blocks.contains(.heading(level: 1, text: "Endpoints")))
        #expect(htmlDoc.blocks.contains(.heading(level: 2, text: "Search")))
        #expect(htmlDoc.blocks.contains(.codeBlock(language: "json", text: "{\n  \"query\": \"rust\"\n}")))
        #expect(htmlDoc.blocks.contains(.table(headers: ["Param", "Type"], rows: [["q", "string"]])))

        // EPUB: preserves <dc:title> and emits per-chapter sectionBreak with zero cross-chapter overlap.
        let epubURL = file("book.epub")
        let container = """
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
            </container>
            """
        let opf = """
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Field Manual</dc:title></metadata>
              <manifest>
                <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="c1"/><itemref idref="c2"/></spine>
            </package>
            """
        try OfficeFiles.zip([
            ("mimetype", "application/epub+zip"),
            ("META-INF/container.xml", container),
            ("OEBPS/content.opf", opf),
            ("OEBPS/ch1.xhtml", "<html><body><h1>Arrival</h1><p>Alpha camp coordinates recorded at dawn.</p></body></html>"),
            ("OEBPS/ch2.xhtml", "<html><body><h1>Departure</h1><p>Omega convoy crossed the bridge at dusk.</p></body></html>"),
        ], to: epubURL)
        let epubDoc = try DocExtractor.extract(of: epubURL)
        #expect(epubDoc.title == "Field Manual")
        let epubChunks = TextChunker.chunk(epubDoc)
        #expect(epubChunks.count == 2)
        #expect(epubChunks[0].breadcrumb == "Arrival")
        #expect(epubChunks[1].breadcrumb == "Departure")
        #expect(!epubChunks[0].text.contains("Omega"))
        #expect(!epubChunks[1].text.contains("Alpha"))
    }

    // MARK: 5. Code & Notebook chunking

    @Test func codeIndentedMethodsDocCommentsDecoratorsAndScopeContext() {
        // Swift class with indented methods, /// doc comments, and @MainActor attribute.
        let bodyLines = (1...14).map { "        let item\($0) = \"\(String(repeating: "a", count: 40))\"" }
            .joined(separator: "\n")
        let swiftSrc = """
            class Searcher {
                /// First method documentation comment.
                @MainActor
                func alpha() {
            \(bodyLines)
                }

                /// Second method documentation comment.
                @MainActor
                func beta() {
            \(bodyLines)
                }
            }
            """
        let swiftPieces = CodeExtractor.lines(swiftSrc, size: 1100, language: "Swift")
        #expect(swiftPieces.count == 2)
        #expect(swiftPieces[0].context == nil)   // top-level stretch opens `class Searcher`
        #expect(swiftPieces[1].context == "Searcher")
        // Doc comment & attribute stay attached to `func beta()`, never stranded at the end of stretch 0.
        #expect(!swiftPieces[0].text.contains("Second method documentation"))
        #expect(swiftPieces[1].text.hasPrefix("    /// Second method documentation comment.\n    @MainActor\n    func beta()"))

        // Mid-method split carries `"Searcher > runSearch"` in `context`.
        let hugeMethodBody = (1...60).map { "        let row\($0) = \"\(String(repeating: "z", count: 40))\"" }
            .joined(separator: "\n")
        let nestedSwift = "class Searcher {\n    func runSearch() {\n\(hugeMethodBody)\n    }\n}\n"
        let nestedPieces = CodeExtractor.lines(nestedSwift, size: 1000, language: "Swift")
        #expect(nestedPieces.count >= 3)
        #expect(nestedPieces[0].context == nil)
        #expect(nestedPieces[1].context == "Searcher > runSearch")

        // Python class with indented methods, # comments, and @staticmethod decorator.
        let pyBody = (1...14).map { "        val_\($0) = \"\(String(repeating: "p", count: 40))\"" }
            .joined(separator: "\n")
        let pySrc = """
            class AuthService:
                # Handles login flow
                def login(self):
            \(pyBody)

                # Validates incoming token
                @staticmethod
                def validate_token(tok):
            \(pyBody)
            """
        let pyPieces = CodeExtractor.lines(pySrc, size: 1100, language: "Python")
        #expect(pyPieces.count == 2)
        #expect(pyPieces[0].context == nil)
        #expect(pyPieces[1].context == "AuthService")
        #expect(!pyPieces[0].text.contains("Validates incoming token"))
        #expect(pyPieces[1].text.hasPrefix("    # Validates incoming token\n    @staticmethod\n    def validate_token"))

        // Rust impl block with `#[inline]` & `///` doc comments & lifetimes `'a`.
        let rsBody = (1...14).map { "        let v\($0): &'a str = \"\(String(repeating: "r", count: 35))\";" }
            .joined(separator: "\n")
        let rsSrc = """
            impl<'a> Parser<'a> {
                /// Parses header bytes.
                #[inline]
                pub fn parse_header(&self) {
            \(rsBody)
                }

                /// Parses payload bytes.
                #[inline]
                pub fn parse_payload(&self) {
            \(rsBody)
                }
            }
            """
        let rsPieces = CodeExtractor.lines(rsSrc, size: 1100, language: "Rust")
        #expect(rsPieces.count == 2)
        #expect(rsPieces[0].context == nil)
        #expect(rsPieces[1].context == "Parser")
        #expect(rsPieces[1].text.hasPrefix("    /// Parses payload bytes.\n    #[inline]\n    pub fn parse_payload"))

        // TypeScript class with JSDoc block comment & indented async method.
        let tsBody = (1...14).map { "        const step\($0) = \"\(String(repeating: "t", count: 38))\";" }
            .joined(separator: "\n")
        let tsSrc = """
            export class Router {
                /**
                 * Routes GET requests.
                 */
                async handleGet(req: Request) {
            \(tsBody)
                }

                /**
                 * Routes POST requests.
                 */
                async handlePost(req: Request) {
            \(tsBody)
                }
            }
            """
        let tsPieces = CodeExtractor.lines(tsSrc, size: 1100, language: "TypeScript")
        #expect(tsPieces.count == 2)
        #expect(tsPieces[0].context == nil)
        #expect(tsPieces[1].context == "Router")
        #expect(tsPieces[1].text.contains("Routes POST requests."))
        #expect(tsPieces[1].text.contains("async handlePost"))
        #expect(!tsPieces[0].text.contains("Routes POST requests."))
    }

    @Test func codeNeverEmitsOrphanClosingBraceChunk() {
        // Construct a function with a blank line right before `}` near the split point.
        let lines = (1...22).map { "    let line\($0) = \"\(String(repeating: "k", count: 35))\"" }
            .joined(separator: "\n")
        let src = "class Box {\n    func fill() {\n\(lines)\n\n    }\n}\n"
        let pieces = CodeExtractor.lines(src, size: 1100, language: "Swift")
        for piece in pieces {
            #expect(SearchText.hasWords(piece.text), "Orphan closer-only piece emitted: \(piece.text)")
        }
    }

    @Test func codeNotebookHeadingAttachmentAndContext() throws {
        let nbCells: [[String: Any]] = [
            ["cell_type": "code", "metadata": [:], "source": [String(repeating: "a = 1\n", count: 60)]],
            ["cell_type": "markdown", "metadata": [:], "source": ["## Feature Scaling\n"]],
            ["cell_type": "code", "metadata": [:], "source": [String(repeating: "scaled = normalize(x)\n", count: 20)]],
            ["cell_type": "code", "metadata": [:], "source": [String(repeating: "model.fit(scaled)\n", count: 50)]],
        ]
        let data = try JSONSerialization.data(withJSONObject: ["cells": nbCells, "nbformat": 4, "nbformat_minor": 5])
        let typed = try CodeExtractor.notebookTypedCells(data)
        let pieces = CodeExtractor.cells(typed, size: 900)
        #expect(pieces.count >= 3)
        // Cell 1 code flushes BEFORE Cell 2 `## Feature Scaling`, so Cell 2 pairs with Cell 3 code!
        #expect(pieces[0].first == 1 && pieces[0].last == 1)
        #expect(!pieces[0].text.contains("Feature Scaling"))
        #expect(pieces[1].first == 2 && pieces[1].last == 3)
        #expect(pieces[1].text.hasPrefix("## Feature Scaling"))
        #expect(pieces[1].text.contains("scaled = normalize(x)"))
        // Overflowing Cell 4 under `## Feature Scaling` carries the active Markdown heading in `Piece.context`.
        #expect(pieces[2].first == 4)
        #expect(pieces[2].context == "Feature Scaling")
    }

    @Test func codeSummarySkipsRustAttributesAndDocstringClosers() {
        #expect(CodeExtractor.summary("#[derive(Debug, Clone)]\n#[inline]\nlet counter = 42;\n") == "let counter = 42;")
        #expect(CodeExtractor.summary("\"\"\"\nMulti-line docstring\n\"\"\"\nresult = run_task()\n") == "result = run_task()")
        #expect(CodeExtractor.summary("'''\nSingle-quoted docstring\n'''\nvalue = 99\n") == "value = 99")
    }

    // MARK: 6. Dense PDF page sub-chunking

    @Test func pdfPageShortStaysSingleAndDensePageSubChunksWithout4000Truncation() throws {
        // Short page stays 1 chunk.
        let shortPage = "Page 1. This is a normal short PDF page with a few hundred characters of prose."
        let shortChunks = TextChunker.chunkPDFPage(shortPage)
        #expect(shortChunks.count == 1)
        #expect(shortChunks[0].text == shortPage)

        // Dense page (> 5,000 chars) with unique token past char 4,000 is sub-chunked without truncation.
        let sentence = "Dense academic two-column prose discussing distributed consensus protocols and fault tolerance. "
        let densePage = String(repeating: sentence, count: 55) + " Final discovery: platypus99 thrives in eastern rivers."
        #expect(densePage.count > 5_000)
        let denseChunks = TextChunker.chunkPDFPage(densePage)
        #expect(denseChunks.count >= 5)
        #expect(denseChunks.contains { $0.text.contains("platypus99") })

        // End-to-end Indexer check on a real PDF with 1 short page + 1 dense > 5,000-char page.
        let pdfDir = folder.appendingPathComponent("pdfs")
        try FileManager.default.createDirectory(at: pdfDir, withIntermediateDirectories: true)
        let pdfURL = pdfDir.appendingPathComponent("dense.pdf")
        try TextPDF.write([
            "Page one short summary about harbour logistics and morning departures with enough English words to exceed the minimum text threshold so the PDF extractor keeps it as a text page rather than rendering an image. Vessels depart at dawn after cargo inspection and crew briefing.",
            densePage,
        ], to: pdfURL)

        let store = try IndexStore(directory: folder.appendingPathComponent("pdf-index"))
        let embedder = FakeEmbedder()
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { embedder })
        _ = try indexer.sync([pdfDir])
        #expect(try indexer.run() == ["done": 1])

        var pageLocs: [Int] = []
        try store.db.query("SELECT loc FROM segments WHERE kind = 'page' ORDER BY id") {
            pageLocs.append(Int($0.double(0)))
        }
        // Page 1 stays 1 segment; page 2 emits multiple `.page` segments all with loc == 2.
        #expect(pageLocs.filter { $0 == 1 }.count == 1)
        #expect(pageLocs.filter { $0 == 2 }.count >= 5)

        // Word at char > 5,000 is searchable via FTS AND embedded via vector.
        let hits = try Searcher(store: store).search("platypus99", queryVector: FakeEmbedder.vector(for: "platypus99"))
        #expect(hits.first?.loc == 2)
        var page2VecCount = 0
        try store.db.query("SELECT COUNT(*) FROM segments WHERE kind = 'page' AND loc = 2 AND vec IS NOT NULL") {
            page2VecCount = Int($0.int(0))
        }
        #expect(page2VecCount >= 5)
    }

    // MARK: 7. Migration (`chunking_v2`), code fingerprint (`code2`), & Estimator (`1100`)

    @Test func chunkingV2MigrationRequeuesDocsAndDensePDFsOnlyOnce() throws {
        let store = try IndexStore(directory: folder.appendingPathComponent("migration-index"))
        // Fresh store seeds chunking_v2 = "1".
        #expect(try store.meta("chunking_v2") == "1")

        let docDone = try store.insert(Candidate(path: "/docs/a.md", kind: .doc, size: 100, mtime: 1, inode: 1, device: 1))
        let docPartial = try store.insert(Candidate(path: "/docs/b.txt", kind: .doc, size: 100_000, mtime: 1, inode: 2, device: 1))
        let pdfShort = try store.insert(Candidate(path: "/docs/short.pdf", kind: .pdf, size: 500, mtime: 1, inode: 3, device: 1))
        let pdfDense = try store.insert(Candidate(path: "/docs/dense.pdf", kind: .pdf, size: 50_000, mtime: 1, inode: 4, device: 1))
        let img = try store.insert(Candidate(path: "/pics/photo.jpg", kind: .image, size: 2000, mtime: 1, inode: 5, device: 1))
        let shot = try store.insert(Candidate(path: "/pics/shot.png", kind: .screenshot, size: 2000, mtime: 1, inode: 6, device: 1))
        let audio = try store.insert(Candidate(path: "/media/clip.mp3", kind: .audio, size: 2000, mtime: 1, inode: 7, device: 1))
        let video = try store.insert(Candidate(path: "/media/movie.mp4", kind: .video, size: 2000, mtime: 1, inode: 8, device: 1))

        try store.addSegment(file: docDone, kind: .chunk, modality: .text, loc: 1, text: "Old v1 doc chunk text.")
        try store.addSegment(file: docPartial, kind: .chunk, modality: .text, loc: 1, text: "Old v1 partial doc chunk.")
        try store.addSegment(file: pdfShort, kind: .page, modality: .text, loc: 1, text: "Short PDF page under 1400 chars.")
        try store.addSegment(file: pdfDense, kind: .page, modality: .text, loc: 1,
                             text: String(repeating: "Dense page words here. ", count: 100))
        try store.addSegment(file: img, kind: .image, modality: .image, vector: FakeEmbedder.vector(for: "img"))
        try store.addSegment(file: shot, kind: .image, modality: .image, vector: FakeEmbedder.vector(for: "shot"))
        try store.addSegment(file: audio, kind: .audio, modality: .audio, vector: FakeEmbedder.vector(for: "audio"))
        try store.addSegment(file: video, kind: .frame, modality: .image, vector: FakeEmbedder.vector(for: "video"))

        try store.finish(docDone, state: "done")
        try store.finish(docPartial, state: "partial", info: ["read_to": "40", "read_end": "60"])
        try store.finish(pdfShort, state: "done")
        try store.finish(pdfDense, state: "done")
        try store.finish(img, state: "done")
        try store.finish(shot, state: "done")
        try store.finish(audio, state: "done")
        try store.finish(video, state: "done")

        // Simulate an existing pre-v2 index.
        try store.setMeta("chunking_v2", nil)
        let requeued = try store.readAgainOnce()
        #expect(requeued == 3)
        #expect(try store.meta("chunking_v2") == "1")

        func stateOf(_ path: String) throws -> String {
            var s = ""
            try store.db.query("SELECT state FROM files WHERE path = ?", [.text(path)]) { s = $0.text(0) ?? "" }
            return s
        }
        #expect(try stateOf("/docs/a.md") == "pending")
        #expect(try stateOf("/docs/b.txt") == "pending")
        #expect(try stateOf("/docs/dense.pdf") == "pending")
        #expect(try stateOf("/docs/short.pdf") == "done")
        #expect(try stateOf("/pics/photo.jpg") == "done")
        #expect(try stateOf("/pics/shot.png") == "done")
        #expect(try stateOf("/media/clip.mp3") == "done")
        #expect(try stateOf("/media/movie.mp4") == "done")

        // Idempotent on second call.
        #expect(try store.readAgainOnce() == 0)
    }

    @Test func codeFingerprintAndEstimatorDivisorUpdated() {
        var codeOpts = IndexOptions()
        codeOpts.code = true
        #expect(codeOpts.fingerprint == "code2 lines1800")

        let mainOpts = IndexOptions()
        #expect(mainOpts.fingerprint == "photo140 shot280 page280 frame70/3.0s audio30.0/25.0s")

        let docCandidate = Candidate(path: "/docs/manual.md", kind: .doc, size: 11_000, mtime: 1, inode: 1, device: 1)
        let est = Estimator.estimate([docCandidate], options: mainOpts)
        #expect(est.docChunks == 10)   // 11,000 / 1100
    }

    // MARK: 8. Audio `hasAudibleEnergy`

    @Test func audioHasAudibleEnergyRejectsDCBiasAndAcceptsBriefUtterance() {
        let empty: [Int16] = []
        #expect(!AudioExtractor.hasAudibleEnergy(empty[...]))

        // Pure silence rejected.
        let silence = [Int16](repeating: 0, count: 16_000 * 30)
        #expect(!AudioExtractor.hasAudibleEnergy(silence[...]))

        // DC-biased silence: raw RMS is ~0.061 (would pass old > 0.003 check), but AC energy is 0 -> rejected!
        let dcBias = [Int16](repeating: 2000, count: 16_000 * 30)
        #expect(AudioExtractor.rms(dcBias[...]) > 0.05)
        #expect(!AudioExtractor.hasAudibleEnergy(dcBias[...]))

        // 1 second of quiet speech (amplitude 450 sine -> sub-frame AC RMS ~0.0097 > 0.008, whole-window AC RMS
        // ~0.0018 < 0.003) embedded inside 29 seconds of silence -> accepted!
        var briefSpeech = [Int16](repeating: 0, count: 16_000 * 30)
        let startSample = 16_000 * 14   // 14 s into the 30 s window
        for i in 0..<16_000 {
            let phase = 2.0 * Double.pi * 440.0 * Double(i) / 16_000.0
            briefSpeech[startSample + i] = Int16((sin(phase) * 450.0).rounded())
        }
        #expect(AudioExtractor.rms(briefSpeech[...]) < 0.003)
        #expect(AudioExtractor.hasAudibleEnergy(briefSpeech[...]))

        // Steady low-level signal (AC RMS ~0.005 > 0.003) -> accepted.
        let steadyQuiet: [Int16] = (0..<(16_000 * 5)).map { i in
            let phase = 2.0 * Double.pi * 300.0 * Double(i) / 16_000.0
            return Int16((sin(phase) * 240.0).rounded())
        }
        #expect(AudioExtractor.hasAudibleEnergy(steadyQuiet[...]))
    }
}
