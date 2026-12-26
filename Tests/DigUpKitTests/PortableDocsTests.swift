// The readers Linux and Windows use for documents (a Mac reads them through Cocoa): what a crafted file does to them.
#if !canImport(AppKit)
import CMiniz
import Foundation
import Testing
@testable import DigUpKit

@Suite struct PortableDocsTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUp-PortableDocs-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// A zip with one deflated entry, as Word and LibreOffice write theirs.
    private func zip(named file: String, entry: String, _ bytes: [UInt8]) throws -> URL {
        var archive = mz_zip_archive()
        guard mz_zip_writer_init_heap(&archive, 0, 0) != 0 else { throw ExtractError.unreadable("can't start a zip") }
        defer { mz_zip_writer_end(&archive) }
        let added = bytes.withUnsafeBytes { mz_zip_writer_add_mem(&archive, entry, $0.baseAddress, $0.count, 1) }
        guard added != 0 else { throw ExtractError.unreadable("can't add the entry") }
        var pointer: UnsafeMutableRawPointer?
        var size = 0
        guard mz_zip_writer_finalize_heap_archive(&archive, &pointer, &size) != 0, let pointer else {
            throw ExtractError.unreadable("can't finish the zip")
        }
        defer { mz_free(pointer) }
        let url = folder.appendingPathComponent(file)
        try Data(bytes: pointer, count: size).write(to: url)
        return url
    }

    /// A zip of a few KB can declare an entry of any size, and extracting allocates the declared size whole.
    @Test func zipEntriesOverTheCapAreRefusedBeforeAnythingIsAllocated() throws {
        let small = try zip(named: "notes.docx", entry: "word/document.xml",
                            Array("<w:document><w:p>hello there</w:p></w:document>".utf8))
        #expect(try Zip.entry("word/document.xml", in: small).contains("hello there"))
        let declared = Int(Zip.maxEntryBytes) + 1
        let huge = try zip(named: "bomb.docx", entry: "word/document.xml", [UInt8](repeating: 0x41, count: declared))
        #expect(try FileManager.default.attributesOfItem(atPath: huge.path)[.size] as? Int ?? 0 < 1 << 20)
        #expect(throws: ExtractError.self) { try Zip.entry("word/document.xml", in: huge) }
    }

    @Test func fileReaderRejectsInvalidOffsetsAndStopsAtTheEndOfTheFile() throws {
        let url = folder.appendingPathComponent("bytes.bin")
        try Data([0x41, 0x42, 0x43]).write(to: url)
        let reader = try FileReader(url)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 8, alignment: 1)
        defer { buffer.deallocate() }
        for offset in [reader.size, reader.size + 1, UInt64(Int64.max) + 1, UInt64.max] {
            #expect(reader.read(at: offset, into: buffer, count: 8) == 0)
        }
        #expect(reader.read(at: 0, into: buffer, count: 0) == 0)
        #expect(reader.read(at: 0, into: buffer, count: -1) == 0)
        #expect(reader.read(at: 1, into: buffer, count: 8) == 2)
        #expect(Array(UnsafeRawBufferPointer(start: buffer, count: 2)) == [0x42, 0x43])
        #expect(reader.read(at: 0, into: buffer, count: 3) == 3)
        #expect(Array(UnsafeRawBufferPointer(start: buffer, count: 3)) == [0x41, 0x42, 0x43])
    }

    @Test func malformedAndTruncatedZipsAreRejectedBeforeMiniz() throws {
        let ole = folder.appendingPathComponent("legacy.docx")
        try Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1] + [UInt8](repeating: 0, count: 64)).write(to: ole)
        do {
            _ = try ZipArchive(ole)
            Issue.record("expected OLE2 file to fail ZipArchive validation")
        } catch let error as ExtractError {
            #expect("\(error)" == "unreadable: not a zip file")
        }

        let valid = try zip(named: "full.docx", entry: "word/document.xml",
                            Array("<w:document><w:p>hello</w:p></w:document>".utf8))
        let bytes = try Data(contentsOf: valid)
        // Cut off the end-of-central-directory record while leaving a valid PK\x03\x04 local header (> 22 bytes).
        let truncated = folder.appendingPathComponent("half.docx")
        try bytes.prefix(max(30, bytes.count - 24)).write(to: truncated)
        do {
            _ = try ZipArchive(truncated)
            Issue.record("expected truncated zip to fail EOCD validation")
        } catch let error as ExtractError {
            #expect("\(error)" == "unreadable: not a zip file (truncated)")
        }
    }

    /// \\uN is a signed 16-bit value; anything past that used to trap the conversion and end the helper.
    @Test func rtfUnicodeValuesOutOfRangeAreDropped() {
        let text = RTF.text("{\\rtf1 a\\u99999999999?b\\u-99999?c\\u8364?d}")
        #expect(text.contains("€"))
        #expect(text.hasPrefix("a") && text.hasSuffix("d"))
        #expect(RTF.text("{\\rtf1 \\u4294967296?x}") == "x")
    }

    @Test func rtfSurrogatePairsUcStackAndWhitespaceGroups() {
        // UTF-16 surrogate pair for 😀 (U+1F600 = 0xD83D 0xDE00 = -10179, -8704)
        #expect(RTF.text("{\\rtf1 hi \\u-10179?\\u-8704? ok}") == "hi 😀 ok")
        // \ucN is scoped to its enclosing {...} group and clamped >= 0.
        #expect(RTF.text("{\\rtf1 \\uc2 {\\uc0 \\u8364 a}\\u8364 ??b}") == "€a€b")
        #expect(RTF.text("{\\rtf1 \\uc-4 \\u8364 x}") == "€x")
        // Whitespace/newlines between { and \ destination name must still skip destination groups.
        #expect(RTF.text("{\\rtf1 {\r\n\\fonttbl {\\f0 Arial;}}Hello}") == "Hello")
    }

    @Test func docxAndOdtKeepSplitWordsAndSkipFieldsAndDeletions() throws {
        let docxXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" \
            xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006">
              <w:body>
                <w:p>
                  <w:r><w:t>hel</w:t></w:r>
                  <w:proofErr w:type="spellStart"/>
                  <w:r><w:t>lo</w:t></w:r>
                  <w:r><w:instrText>HYPERLINK "https://example.com"</w:instrText></w:r>
                  <w:del><w:r><w:delText>removed</w:delText></w:r></w:del>
                  <w:r><w:tab/><w:t>world</w:t></w:r>
                </w:p>
                <mc:Fallback><w:p><w:r><w:t>duplicate</w:t></w:r></w:p></mc:Fallback>
              </w:body>
            </w:document>
            """
        let docx = try zip(named: "runs.docx", entry: "word/document.xml", Array(docxXML.utf8))
        let docxText = try DocExtractor.text(of: docx)
        #expect(docxText == "hello world")

        let odtXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" \
            xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">
              <office:body><office:text>
                <text:tracked-changes><text:changed-region><text:deletion><text:p>deleted</text:p></text:deletion></text:changed-region></text:tracked-changes>
                <text:p>hel<text:span>lo</text:span><text:s/>world</text:p>
              </office:text></office:body>
            </office:document-content>
            """
        let odt = try zip(named: "runs.odt", entry: "content.xml", Array(odtXML.utf8))
        #expect(try DocExtractor.text(of: odt) == "hello world")
    }

    @Test func encryptedDocxReportsLocked() throws {
        let locked = folder.appendingPathComponent("secret.docx")
        try Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1] + [UInt8](repeating: 0, count: 504)).write(to: locked)
        do {
            _ = try DocExtractor.text(of: locked)
            Issue.record("expected encrypted docx to fail with ExtractError.locked")
        } catch let error as ExtractError {
            #expect("\(error)" == "password-protected")
        }
    }

    #if !canImport(UniformTypeIdentifiers)
    @Test func win32PathReparseFileTimeAndExecutableLookup() throws {
        #expect(FileSystem.win32Path("C:/Users/me/docs/") == "\\\\?\\C:\\Users\\me\\docs")
        #expect(FileSystem.win32Path("/C:/Users/me/docs/") == "\\\\?\\C:\\Users\\me\\docs")
        #expect(FileSystem.win32Path("C:/") == "\\\\?\\C:\\")
        #expect(FileSystem.win32Path("\\\\server\\share\\dir\\") == "\\\\?\\UNC\\server\\share\\dir")
        #expect(FileSystem.win32Path("\\\\?\\C:\\a\\b\\..\\c\\") == "\\\\?\\C:\\a\\c")
        #expect(FileSystem.win32SearchPattern("C:/") == "\\\\?\\C:\\*")
        #expect(FileSystem.win32SearchPattern("C:/Users/me/") == "\\\\?\\C:\\Users\\me\\*")
        #expect(FileSystem.win32SearchPattern("\\\\server\\share\\") == "\\\\?\\UNC\\server\\share\\*")

        let reparseAttr: UInt32 = 0x0000_0400
        #expect(FileSystem.isReparseLink(attributes: reparseAttr, tag: 0xA000_000C))   // symlink
        #expect(FileSystem.isReparseLink(attributes: reparseAttr, tag: 0xA000_0003))   // junction
        #expect(FileSystem.isReparseLink(attributes: reparseAttr, tag: 0xA000_001D))   // WSL symlink
        #expect(FileSystem.isReparseLink(attributes: reparseAttr, tag: 0x8000_001B))   // AppExecLink
        #expect(!FileSystem.isReparseLink(attributes: reparseAttr, tag: 0x9000_001A))  // OneDrive cloud
        #expect(!FileSystem.isReparseLink(attributes: 0, tag: 0xA000_000C))

        #expect(FileSystem.unixTime(fileTimeTicks: 116_444_736_000_000_000) == 0)
        #expect(FileSystem.unixTime(fileTimeTicks: 116_444_736_000_000_000 + 10_000_005) == 1.0000005)
        #expect(FileSystem.unixTime(fileTimeTicks: -1) < 0)

        #if !os(Windows)
        // A directory with +x matching the binary name must be skipped, and quoted PATH entries must work.
        let dir1 = folder.appendingPathComponent("path1")
        let dir2 = folder.appendingPathComponent("path with spaces")
        try FileManager.default.createDirectory(at: dir1.appendingPathComponent("faketool"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        let realBin = dir2.appendingPathComponent("faketool")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: realBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: realBin.path)
        let found = FileSystem.executable("faketool", inPath: "\(dir1.path):\"\(dir2.path)/\"", separator: ":")
        #expect(found == realBin.path)
        #endif
    }
    #endif

    #if !canImport(CryptoKit)
    @Test func portableSHA256MatchesAcrossChunkBoundaries() {
        let abcHex = SHA256.hash(data: Data("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(abcHex == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        // Verify streaming with awkward chunk sizes (crossing 55/56/64/128-byte boundaries) and sliced Data.
        let payload = Data((0..<1027).map { UInt8(truncatingIfNeeded: $0 &* 73 &+ 19) })
        let expected = SHA256.hash(data: payload)
        for chunkSizes in [[1, 2, 3, 55, 1, 64, 65, 130], [56, 63, 64, 65, 200], [7, 13, 19]] {
            var hasher = SHA256()
            var offset = 0
            var stepIndex = 0
            while offset < payload.count {
                let size = chunkSizes[stepIndex % chunkSizes.count]
                let end = min(payload.count, offset + size)
                hasher.update(data: payload[offset..<end])
                offset = end
                stepIndex += 1
            }
            #expect(hasher.finalize() == expected)
        }
    }
    #endif
}
#endif
