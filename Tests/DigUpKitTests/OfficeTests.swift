import Foundation
import Testing
@testable import DigUpKit
#if canImport(Compression)
import Compression
#endif

/// Spreadsheets and presentations (`OfficeText`), from files made here with the parts Excel, PowerPoint and LibreOffice
/// write, and a zip writer of our own.
@Suite final class OfficeTests {
    /// In Caches, not the temporary folder: the walk reports /private/var/… for /var/… (see LongFilesTests).
    let folder: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = caches.appendingPathComponent("DigUpTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url.appendingPathComponent("files"),
                                                 withIntermediateDirectories: true)
        return url
    }()

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    func file(_ name: String) -> URL { folder.appendingPathComponent("files").appendingPathComponent(name) }

    static let workbook: [(String, String)] = [
        ("_rels/.rels", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
            <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" \
            Target="xl/workbook.xml"/></Relationships>
            """),
        ("xl/workbook.xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
            xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>\
            <sheet name="Budget &amp; devis" sheetId="2" r:id="rId2"/><sheet name="Notes" sheetId="1" r:id="rId1"/>\
            </sheets></workbook>
            """),
        ("xl/_rels/workbook.xml.rels", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
            <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" \
            Target="worksheets/sheet1.xml"/>\
            <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" \
            Target="/xl/worksheets/sheet2.xml"/>\
            <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" \
            Target="sharedStrings.xml"/></Relationships>
            """),
        ("xl/sharedStrings.xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="3" uniqueCount="3">\
            <si><t>Toiture</t></si>\
            <si><r><t xml:space="preserve">Zinc </t></r><r><rPr><b/></rPr><t>quartz</t></r>\
            <rPh sb="0" eb="1"><t>ジンク</t></rPh></si>\
            <si><t>Menuiserie</t></si></sst>
            """),
        ("xl/worksheets/sheet2.xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>\
            <row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1"><v>12000</v></c><c r="C1" s="1"/></row>\
            <row r="2"><c r="A2" t="s"><v>1</v></c><c r="B2" t="b"><v>1</v></c><c r="C2" t="e"><v>#N/A</v></c></row>\
            <row r="3"><c r="A3" t="inlineStr"><is><t>&#201;chafaudage</t></is></c>\
            <c r="B3" t="str"><f>IF(B1&gt;0,"OK","")</f><v>OK</v></c></row>\
            <row r="4"/></sheetData></worksheet>
            """),
        ("xl/worksheets/sheet1.xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>\
            <row r="1"><c r="A1" t="s"><v>2</v></c></row></sheetData></worksheet>
            """),
    ]

    static let deck: [(String, String)] = [
        ("_rels/.rels", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
            <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" \
            Target="ppt/presentation.xml"/></Relationships>
            """),
        ("ppt/presentation.xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" \
            xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\
            <p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/></p:sldMasterIdLst>\
            <p:sldIdLst><p:sldId id="257" r:id="rId3"/><p:sldId id="256" r:id="rId2"/></p:sldIdLst></p:presentation>
            """),
        ("ppt/_rels/presentation.xml.rels", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
            <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster" \
            Target="slideMasters/slideMaster1.xml"/>\
            <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" \
            Target="slides/slide1.xml"/>\
            <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" \
            Target="slides/slide2.xml"/></Relationships>
            """),
        ("ppt/slides/slide2.xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
            xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"><p:cSld><p:spTree>\
            <p:sp><p:txBody><a:bodyPr/><a:p><a:r><a:rPr lang="fr-FR"/><a:t>Lancement du projet</a:t></a:r></a:p></p:txBody></p:sp>\
            <p:sp><p:txBody><a:p><a:r><a:t xml:space="preserve">Planning </a:t></a:r><a:r><a:t>T3</a:t></a:r></a:p>\
            <a:p><a:r><a:t>Budget</a:t></a:r><a:br/><a:r><a:t>validé</a:t></a:r></a:p>\
            <a:p><a:fld id="{B6F15528}" type="slidenum"><a:t>1</a:t></a:fld></a:p></p:txBody></p:sp>\
            </p:spTree></p:cSld></p:sld>
            """),
        ("ppt/slides/_rels/slide2.xml.rels", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
            <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout" \
            Target="../slideLayouts/slideLayout1.xml"/>\
            <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/notesSlide" \
            Target="../notesSlides/notesSlide1.xml"/></Relationships>
            """),
        ("ppt/notesSlides/notesSlide1.xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <p:notes xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
            xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"><p:cSld><p:spTree>\
            <p:sp><p:txBody><a:p><a:r><a:t>Rappeler le devis du couvreur</a:t></a:r></a:p></p:txBody></p:sp>\
            <p:sp><p:txBody><a:p><a:fld id="{1}" type="slidenum"><a:t>1</a:t></a:fld></a:p></p:txBody></p:sp>\
            </p:spTree></p:cSld></p:notes>
            """),
        ("ppt/slides/slide1.xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
            xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"><p:cSld><p:spTree>\
            <p:sp><p:txBody><a:p><a:r><a:t>Annexe : contacts &lt;fournisseurs&gt;</a:t></a:r></a:p></p:txBody></p:sp>\
            </p:spTree></p:cSld></p:sld>
            """),
    ]

    static let calc: [(String, String)] = [
        ("mimetype", "application/vnd.oasis.opendocument.spreadsheet"),
        ("content.xml", """
            <?xml version="1.0" encoding="UTF-8"?>
            <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" \
            xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" \
            xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" xmlns:dc="http://purl.org/dc/elements/1.1/">\
            <office:body><office:spreadsheet><table:table table:name="Inventaire">\
            <table:table-column table:number-columns-repeated="3"/>\
            <table:table-row><table:table-cell office:value-type="string"><text:p>Tuiles<text:s/>canal</text:p>\
            </table:table-cell><table:table-cell office:value-type="float" office:value="340"><text:p>340</text:p>\
            </table:table-cell><table:table-cell office:value-type="boolean" office:boolean-value="true"><text:p>VRAI</text:p>\
            </table:table-cell><table:table-cell table:number-columns-repeated="1021"/></table:table-row>\
            <table:table-row table:number-rows-repeated="1048574"><table:table-cell table:number-columns-repeated="1024"/>\
            </table:table-row>\
            <table:table-row><table:table-cell><office:annotation><dc:creator>Jean</dc:creator>\
            <dc:date>2024-01-01T00:00:00</dc:date><text:p>À recommander</text:p></office:annotation>\
            <text:p>Gouttières</text:p></table:table-cell></table:table-row>\
            </table:table></office:spreadsheet></office:body></office:document-content>
            """),
    ]

    static let impress: [(String, String)] = [
        ("mimetype", "application/vnd.oasis.opendocument.presentation"),
        ("content.xml", """
            <?xml version="1.0" encoding="UTF-8"?>
            <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" \
            xmlns:draw="urn:oasis:names:tc:opendocument:xmlns:drawing:1.0" \
            xmlns:presentation="urn:oasis:names:tc:opendocument:xmlns:presentation:1.0" \
            xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"><office:body><office:presentation>\
            <draw:page draw:name="page1"><draw:frame><draw:text-box>\
            <text:p>Bilan<text:tab/>2024</text:p>\
            <text:p><text:span>Chantier</text:span> terminé<text:line-break/>en avance</text:p>\
            </draw:text-box></draw:frame><presentation:notes><draw:page-thumbnail/><draw:frame><draw:text-box>\
            <text:p>Remercier l'équipe <text:page-number>1</text:page-number></text:p>\
            </draw:text-box></draw:frame></presentation:notes></draw:page>\
            <draw:page draw:name="page2"><draw:frame><draw:text-box><text:h>Perspectives</text:h>\
            </draw:text-box></draw:frame></draw:page>\
            </office:presentation></office:body></office:document-content>
            """),
    ]

    @Test func spreadsheetSheetsComeInTheWorkbooksOrder() throws {
        let url = file("budget.xlsx")
        try OfficeFiles.zip(Self.workbook, to: url)
        #expect(try DocExtractor.text(of: url) == """
            Budget & devis
            Toiture\t12000
            Zinc quartz
            Échafaudage\tOK

            Notes
            Menuiserie
            """)
    }

    @Test func presentationSlidesComeInTheDecksOrderWithTheirNotes() throws {
        let url = file("lancement.pptx")
        try OfficeFiles.zip(Self.deck, to: url)
        #expect(try DocExtractor.text(of: url) == """
            Lancement du projet
            Planning T3
            Budget
            validé
            Rappeler le devis du couvreur

            Annexe : contacts <fournisseurs>
            """)
    }

    @Test func openDocumentSpreadsheet() throws {
        let url = file("inventaire.ods")
        try OfficeFiles.zip(Self.calc, to: url)
        #expect(try DocExtractor.text(of: url) == """
            Inventaire
            Tuiles canal\t340
            À recommander Gouttières
            """)
    }

    @Test func openDocumentPresentation() throws {
        let url = file("bilan.odp")
        try OfficeFiles.zip(Self.impress, to: url)
        #expect(try DocExtractor.text(of: url) == """
            Bilan 2024
            Chantier terminé
            en avance
            Remercier l'équipe

            Perspectives
            """)
    }

    #if canImport(Compression)
    /// Office deflates its parts; the readers elsewhere are miniz's, as for docx.
    @Test func deflatedPartsAreRead() throws {
        let url = file("budget.xlsx")
        try OfficeFiles.zip(Self.workbook, to: url, deflate: true)
        #expect(try DocExtractor.text(of: url).hasPrefix("Budget & devis\nToiture\t12000"))
    }
    #endif

    @Test(arguments: ["docx", "DOCX", "xlsx", "pptx"])
    func passwordProtectedFileIsReportedSo(_ ext: String) throws {
        let url = file("locked.\(ext)")
        try Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1] + [UInt8](repeating: 0, count: 504)).write(to: url)
        #expect(failure(url) == "password-protected")
    }

    @Test func encryptedOfficeFilesDoNotBlockTheIndexingQueue() throws {
        // Named "locked.*" rather than "secret.*" because Rules.isSecret skips secret-prefixed files before extraction.
        for ext in ["docx", "xlsx", "pptx"] {
            let url = file("locked.\(ext)")
            try Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
                     + [UInt8](repeating: 0, count: 504)).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000)],
                                                  ofItemAtPath: url.path)
        }
        let readable = file("readable.docx")
        try OfficeFiles.zip([
            ("[Content_Types].xml", """
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
            <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
            <Override PartName="/word/document.xml"
            ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
            </Types>
            """),
            ("_rels/.rels", """
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
            <Relationship Id="rId1"
            Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument"
            Target="word/document.xml"/></Relationships>
            """),
            ("word/document.xml", """
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
            <w:body><w:p><w:r><w:t>The next document is searchable.</w:t></w:r></w:p></w:body></w:document>
            """),
        ], to: readable)
        // All the encrypted files come first in the queue (newest modification time first).
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)],
                                              ofItemAtPath: readable.path)
        let store = try IndexStore(directory: folder.appendingPathComponent("index"))
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { FakeEmbedder() })
        defer { indexer.finish() }
        _ = try indexer.sync([folder.appendingPathComponent("files")])
        #expect(try store.pending(limit: nil).last?.path == readable.path)
        #expect(try indexer.run() == ["failed": 3, "done": 1])
        #expect(try store.pendingCount() == 0)
        var locked = 0
        try store.db.query("SELECT state, detail FROM files WHERE path != ?", [.text(readable.path)]) { row in
            #expect(row.text(0) == "failed")
            #expect(row.text(1) == "password-protected")
            locked += 1
        }
        #expect(locked == 3)
        var chunks = 0
        try store.db.query("""
            SELECT COUNT(*) FROM segments s JOIN files f ON f.id = s.file
            WHERE f.path = ? AND f.state = 'done' AND s.kind = 'chunk'
            """, [.text(readable.path)]) { chunks = Int($0.int(0)) }
        #expect(chunks == 1)
    }

    @Test func otherFilesAreUnreadable() throws {
        let garbage = file("not a deck.pptx")
        try Data("plain text".utf8).write(to: garbage)
        #expect(failure(garbage) == "unreadable: not a zip file")
        let partless = file("empty.ods")
        try OfficeFiles.zip([("mimetype", "application/vnd.oasis.opendocument.spreadsheet")], to: partless)
        #expect(failure(partless) == "unreadable: no content.xml inside")
    }

    @Test func relationshipTargetsBecomeEntryNames() {
        #expect(OfficeText.resolve("../notesSlides/notesSlide1.xml", from: "ppt/slides")
                == "ppt/notesSlides/notesSlide1.xml")
        #expect(OfficeText.resolve("/xl/worksheets/sheet2.xml", from: "xl") == "xl/worksheets/sheet2.xml")
        #expect(OfficeText.resolve("xl/workbook.xml", from: "") == "xl/workbook.xml")
    }

    @Test func officeFilesAreIndexedAsDocuments() throws {
        for name in ["a.xlsx", "a.pptx", "a.ods", "a.odp", "A.XLSX"] {
            #expect(Rules.classify(file(name), values: nil, options: IndexOptions()) == .index(.doc))
        }
        let url = file("budget.xlsx")
        try OfficeFiles.zip(Self.workbook, to: url)
        let store = try IndexStore(directory: folder.appendingPathComponent("index"))
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { FakeEmbedder() })
        _ = try indexer.sync([folder.appendingPathComponent("files")])
        try indexer.run()
        var found: [String] = []
        try store.db.query("""
            SELECT f.path FROM fts JOIN segments s ON s.id = fts.rowid JOIN files f ON f.id = s.file WHERE fts MATCH ?
            """, [.text("\"quartz\"")]) { found.append($0.text(0) ?? "") }
        #expect(found == [url.path])
    }

    @Test func malformedXmlDepthUnderflowAndOdsParagraphReset() throws {
        // Stray closing </rPh> before valid text must not underflow and suppress subsequent strings.
        let xlsxParts: [(String, String)] = [
            ("_rels/.rels", Self.workbook[0].1),
            ("xl/workbook.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
                xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>\
                <sheet name="S1" sheetId="1" r:id="rId1"/></sheets></workbook>
                """),
            ("xl/_rels/workbook.xml.rels", """
                <?xml version="1.0" encoding="UTF-8"?>
                <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
                <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" \
                Target="worksheets/sheet1.xml"/>\
                <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" \
                Target="sharedStrings.xml"/></Relationships>
                """),
            ("xl/sharedStrings.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <sst><si></rPh><t>VisibleCell</t></si></sst>
                """),
            ("xl/worksheets/sheet1.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <worksheet><sheetData><row r="1"><c r="A1" t="s"><v>0</v></c></row></sheetData></worksheet>
                """),
        ]
        let xlsx = file("underflow.xlsx")
        try OfficeFiles.zip(xlsxParts, to: xlsx)
        #expect(try DocExtractor.text(of: xlsx).contains("VisibleCell"))

        // Stray </dc:creator> and stray </text:p> in ODS must neither drop text nor duplicate prior paragraphs.
        let odsParts: [(String, String)] = [
            ("mimetype", "application/vnd.oasis.opendocument.spreadsheet"),
            ("content.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" \
                xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" \
                xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" xmlns:dc="http://purl.org/dc/elements/1.1/">\
                <office:body><office:spreadsheet><table:table table:name="Sheet">\
                <table:table-row><table:table-cell></dc:creator><text:p>Once</text:p></text:p>\
                <text:p>Second</text:p></table:table-cell></table:table-row>\
                </table:table></office:spreadsheet></office:body></office:document-content>
                """),
        ]
        let ods = file("underflow.ods")
        try OfficeFiles.zip(odsParts, to: ods)
        #expect(try DocExtractor.text(of: ods) == "Sheet\nOnce Second")
    }

    @Test func htmlInlineTagsAndSinglePassEntities() {
        #expect(DocExtractor.plainText(fromHTML: "<p><b>hel</b>lo <em>wo</em>rld</p>") == "hello world")
        #expect(DocExtractor.plainText(fromHTML: "<p>&amp;lt; &amp;#39; &#X2014; &#x2014; &#39;</p>")
                == "&lt; &#39; — — '")
        #expect(DocExtractor.plainText(fromHTML: "<table><tr><td>alpha</td><td>beta</td></tr></table>")
                == "alpha beta")
        // Unclosed script/comment must terminate linearly without dropping text before them.
        #expect(DocExtractor.plainText(fromHTML: "<p>Keep</p><script>var a = '<';") == "Keep")
        #expect(DocExtractor.plainText(fromHTML: "<p>Before</p><!-- unclosed comment") == "Before")
    }

    @Test(arguments: ["odt", "ods", "odp"])
    func encryptedOpenDocumentFilesReportLocked(_ ext: String) throws {
        let url = file("locked.\(ext)")
        let manifest = """
            <?xml version="1.0" encoding="UTF-8"?>
            <manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0">
              <manifest:file-entry manifest:full-path="/" manifest:media-type="application/vnd.oasis.opendocument.text"/>
              <manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml">
                <manifest:encryption-data manifest:checksum-type="SHA256" manifest:checksum="abc">
                  <manifest:algorithm manifest:algorithm-name="http://www.w3.org/2009/xmlenc11#aes256-gcm"/>
                </manifest:encryption-data>
              </manifest:file-entry>
            </manifest:manifest>
            """
        try OfficeFiles.zip([
            ("mimetype", "application/vnd.oasis.opendocument.text"),
            ("META-INF/manifest.xml", manifest),
            ("content.xml", "raw-ciphertext-bytes"),
        ], to: url)
        #expect(failure(url) == "password-protected")
    }

    @Test func epubExtractsTitleAndChaptersInSpineOrderAndAllowsFontObfuscation() throws {
        let url = file("handbook.epub")
        let container = """
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """
        let opf = """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>Field Guide &amp; Notes</dc:title>
              </metadata>
              <manifest>
                <item id="css" href="styles.css" media-type="text/css"/>
                <item id="c1" href="text/ch%201.xhtml" media-type="application/xhtml+xml"/>
                <item id="c2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine>
                <itemref idref="c2"/>
                <itemref idref="css"/>
                <itemref idref="c1"/>
              </spine>
            </package>
            """
        // Standard IDPF font obfuscation must NOT be flagged as DRM.
        let fontEncryption = """
            <?xml version="1.0" encoding="UTF-8"?>
            <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                        xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
              <enc:EncryptedData>
                <enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
                <enc:CipherData><enc:CipherReference URI="OEBPS/fonts/body.otf"/></enc:CipherData>
              </enc:EncryptedData>
            </encryption>
            """
        try OfficeFiles.zip([
            ("mimetype", "application/epub+zip"),
            ("META-INF/container.xml", container),
            ("META-INF/encryption.xml", fontEncryption),
            ("OEBPS/content.opf", opf),
            ("OEBPS/styles.css", "body { color: black; }"),
            ("OEBPS/text/ch 1.xhtml", "<html><head><title>Ignored</title></head><body><p>Second in spine.</p></body></html>"),
            ("OEBPS/text/ch2.xhtml", "<html><body><h1>Opening</h1><p>First in spine.</p></body></html>"),
        ], to: url)
        #expect(try DocExtractor.text(of: url) == """
            Field Guide & Notes

            Opening
            First in spine.

            Second in spine.
            """)
    }

    @Test func drmEncryptedEpubReportsLocked() throws {
        let url = file("drm.epub")
        let drm = """
            <?xml version="1.0" encoding="UTF-8"?>
            <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                        xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
              <enc:EncryptedData>
                <enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>
                <enc:CipherData><enc:CipherReference URI="OEBPS/ch1.xhtml"/></enc:CipherData>
              </enc:EncryptedData>
            </encryption>
            """
        try OfficeFiles.zip([
            ("mimetype", "application/epub+zip"),
            ("META-INF/encryption.xml", drm),
            ("META-INF/container.xml", "<container><rootfiles><rootfile full-path=\"content.opf\"/></rootfiles></container>"),
        ], to: url)
        #expect(failure(url) == "password-protected")
    }

    @Test func wordBoundaryExcerptAndTrailingWhitespace() {
        #expect(excerpt("hello   world" + String(repeating: " ", count: 3000), limit: 20) == "hello world")
        #expect(excerpt("The quick brown fox jumps over", limit: 22) == "The quick brown fox…")
        #expect(excerpt("The quick brown fox jumps", limit: 19) == "The quick brown fox…")
        #expect(excerpt("The quick brown fox jumps", limit: 20) == "The quick brown fox…")
        #expect(excerpt("supercalifragilisticexpialidocious", limit: 10) == "supercalif…")
        #expect(excerpt("short", limit: 0) == "")
    }

    @Test func utf32AndUtf16BomAndSplitSurrogateDecoding() throws {
        // UTF-32LE BOM must not be misdetected as UTF-16LE.
        var utf32LE = Data([0xFF, 0xFE, 0x00, 0x00])
        for scalar in "Hi€".unicodeScalars {
            var v = scalar.value.littleEndian
            withUnsafeBytes(of: &v) { utf32LE.append(contentsOf: $0) }
        }
        #expect(DocExtractor.decodeText(utf32LE) == "Hi€")

        var utf32BE = Data([0x00, 0x00, 0xFE, 0xFF])
        for scalar in "Hi€".unicodeScalars {
            var v = scalar.value.bigEndian
            withUnsafeBytes(of: &v) { utf32BE.append(contentsOf: $0) }
        }
        #expect(DocExtractor.decodeText(utf32BE) == "Hi€")

        // Truncated UTF-16LE landing on a lone high surrogate (0xD83D) must drop it cleanly instead of Latin-1 fallback.
        let utf16LETruncated = Data([0xFF, 0xFE, 0x4F, 0x00, 0x4B, 0x00, 0x3D, 0xD8])
        #expect(DocExtractor.decodeText(utf16LETruncated, truncated: true) == "OK")

        let utf16BETruncated = Data([0xFE, 0xFF, 0x00, 0x4F, 0x00, 0x4B, 0xD8, 0x3D])
        #expect(DocExtractor.decodeText(utf16BETruncated, truncated: true) == "OK")

        let url = file("utf32.txt")
        try utf32LE.write(to: url)
        #expect(try DocExtractor.text(of: url) == "Hi€")
    }

    @Test func htmlTitleUnclosedQuotesNulEntityAndDtdSubset() throws {
        let htmlFile = file("page.html")
        let html = """
            <!DOCTYPE html [<!ENTITY ignored "x">]>
            <html><head><title>Annual Report</title><style>body{}</style><noscript>skip</noscript></head>
            <body><img alt="unclosed><p>Body survives &#0; &#x0; ok</p></body></html>
            """
        try Data(html.utf8).write(to: htmlFile)
        let extracted = try DocExtractor.text(of: htmlFile)
        #expect(extracted.hasPrefix("Annual Report\n"))
        #expect(extracted.contains("Body survives"))
        #expect(!extracted.contains("ignored"))
        #expect(!extracted.contains("]>"))
        #expect(!extracted.contains("\0"))
        #expect(extracted.contains("\u{FFFD}"))

        // XMLScanner must ignore internal DTD subsets and reject &#0;.
        let xml = Array("<!DOCTYPE doc [<!ENTITY a \"b\">]><root>Hello&#0;World</root>".utf8)
        var scan = XMLScanner(xml)
        var texts: [String] = []
        while let event = scan.next() {
            if case .text(let range, let raw) = event { texts.append(scan.string(range, raw: raw)) }
        }
        let joined = texts.joined()
        #expect(!joined.contains("]>"))
        #expect(!joined.contains("\0"))
        #expect(joined.contains("Hello") && joined.contains("World"))
    }

    @Test func officeXmlNestedParagraphsFallbackTrackedChangesAndEncodedRels() throws {
        #expect(OfficeText.resolve("worksheets/sheet%201.xml", from: "xl") == "xl/worksheets/sheet 1.xml")
        #expect(OfficeText.resolve("worksheets\\sheet1.xml", from: "xl") == "xl/worksheets/sheet1.xml")

        // ODS nested <text:p>, tracked-changes/deletion skip, non-default prefixes, and unnamed table.
        let ods = file("nested.ods")
        try OfficeFiles.zip([
            ("mimetype", "application/vnd.oasis.opendocument.spreadsheet"),
            ("content.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <o:document-content xmlns:o="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
                                    xmlns:t="urn:oasis:names:tc:opendocument:xmlns:table:1.0"
                                    xmlns:x="urn:oasis:names:tc:opendocument:xmlns:text:1.0">
                  <o:body><o:spreadsheet>
                    <x:tracked-changes><x:deletion><x:p>DeletedText</x:p></x:deletion></x:tracked-changes>
                    <t:table>
                      <t:table-row>
                        <t:table-cell o:value-type="string">
                          <x:p>Outer <o:annotation><x:p>Inner</x:p></o:annotation> tail</x:p>
                        </t:table-cell>
                        <t:table-cell o:value-type="boolean"><x:p>TRUE</x:p></t:table-cell>
                      </t:table-row>
                    </t:table>
                  </o:spreadsheet></o:body>
                </o:document-content>
                """),
        ], to: ods)
        let odsText = try DocExtractor.text(of: ods)
        #expect(odsText.contains("Inner"))
        #expect(odsText.contains("Outer  tail") || odsText.contains("Outer tail"))
        #expect(!odsText.contains("DeletedText"))
        #expect(!odsText.contains("TRUE"))

        // PPTX mc:Fallback must be skipped so text isn't duplicated.
        let pptx = file("fallback.pptx")
        try OfficeFiles.zip([
            ("_rels/.rels", Self.deck[0].1),
            ("ppt/presentation.xml", """
                <p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"
                                xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
                  <p:sldIdLst><p:sldId id="256" r:id="rId1"/></p:sldIdLst>
                </p:presentation>
                """),
            ("ppt/_rels/presentation.xml.rels", """
                <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide"
                                Target="slides/slide%201.xml"/>
                </Relationships>
                """),
            ("ppt/slides/slide 1.xml", """
                <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
                       xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"
                       xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006">
                  <p:cSld><p:spTree>
                    <p:sp><p:txBody><a:p><a:r><a:t>Primary</a:t></a:r></a:p></p:txBody></p:sp>
                    <mc:Fallback><p:sp><p:txBody><a:p><a:r><a:t>DuplicateFallback</a:t></a:r></a:p></p:txBody></p:sp></mc:Fallback>
                  </p:spTree></p:cSld>
                </p:sld>
                """),
        ], to: pptx)
        #expect(try DocExtractor.text(of: pptx) == "Primary")
    }

    @Test func chunksNormalizesCRLFAndStopsAtLimit() {
        let crlf = "  Hello\t\u{00A0}world\r\n\r\n\r\nSecond\rparagraph  "
        #expect(DocExtractor.chunks(crlf, size: 500, overlap: 50, limit: 10) == ["Hello world\n\nSecond\nparagraph"])
        #expect(DocExtractor.chunks("alpha beta", size: 500, overlap: 50, limit: 0).isEmpty)
        let big = (1...2000).map { "token\($0)" }.joined(separator: " ")
        let limited = DocExtractor.chunks(big, size: 200, overlap: 40, limit: 2)
        #expect(limited.count == 2)
        #expect(limited.allSatisfy { $0.count <= 200 })
    }

    private func failure(_ url: URL) -> String? {
        do {
            _ = try DocExtractor.text(of: url)
            return nil
        } catch {
            return "\(error)"
        }
    }
}

/// A zip of the given parts: stored, or deflated as Office writes them where the Compression framework is there.
enum OfficeFiles {
    static func zip(_ parts: [(String, String)], to url: URL, deflate: Bool = false) throws {
        var file: [UInt8] = [], directory: [UInt8] = []
        func number(_ value: Int, _ size: Int, into bytes: inout [UInt8]) {
            for index in 0..<size { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * index))) }
        }
        for (name, text) in parts {
            let data = Array(text.utf8), path = Array(name.utf8)
            var stored = data, method = 0
            #if canImport(Compression)
            if deflate, !data.isEmpty {
                var out = [UInt8](repeating: 0, count: data.count + 1024)
                let size = compression_encode_buffer(&out, out.count, data, data.count, nil, COMPRESSION_ZLIB)
                if size > 0 { (stored, method) = (Array(out[..<size]), 8) }
            }
            #endif
            let crc = crc32(data)
            var common: [UInt8] = []
            number(20, 2, into: &common)            // version needed
            number(0x0800, 2, into: &common)        // flags: UTF-8 names
            number(method, 2, into: &common)
            number(0, 4, into: &common)             // time and date
            number(Int(crc), 4, into: &common)
            number(stored.count, 4, into: &common)
            number(data.count, 4, into: &common)
            number(path.count, 2, into: &common)
            number(0, 2, into: &common)             // extra field
            let offset = file.count
            number(0x0403_4B50, 4, into: &file)
            file += common + path + stored
            number(0x0201_4B50, 4, into: &directory)
            number(20, 2, into: &directory)         // made by
            directory += common
            number(0, 2, into: &directory)          // comment
            number(0, 4, into: &directory)          // disk, internal attributes
            number(0, 4, into: &directory)          // external attributes
            number(offset, 4, into: &directory)
            directory += path
        }
        let start = file.count
        file += directory
        number(0x0605_4B50, 4, into: &file)
        number(0, 4, into: &file)                   // disks
        number(parts.count, 2, into: &file)
        number(parts.count, 2, into: &file)
        number(directory.count, 4, into: &file)
        number(start, 4, into: &file)
        number(0, 2, into: &file)                   // comment
        try Data(file).write(to: url)
    }

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }
}
