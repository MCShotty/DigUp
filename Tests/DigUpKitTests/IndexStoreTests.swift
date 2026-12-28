#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import Testing
@testable import DigUpKit
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@Suite struct IndexStoreTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    func file(_ path: String, inode: UInt64) -> Candidate {
        Candidate(path: path, kind: .image, size: 10, mtime: 1, inode: inode, device: 1)
    }

    @Test func anInnerTransactionsFailureLeavesTheOuterOne() throws {
        struct Oops: Error {}
        let store = try IndexStore(directory: folder)
        try store.db.transaction {
            try store.insert(file(folder.appendingPathComponent("a.txt").path, inode: 1))
            #expect(throws: Oops.self) {
                try store.db.transaction {
                    try store.insert(file(folder.appendingPathComponent("b.txt").path, inode: 2))
                    throw Oops()
                }
            }
            try store.insert(file(folder.appendingPathComponent("c.txt").path, inode: 3))
        }
        let names = try store.files(under: [folder.path]).map { ($0.path as NSString).lastPathComponent }.sorted()
        #expect(names == ["a.txt", "c.txt"])
    }

    @Test func pruneKeepsOnlyChosenFolders() throws {
        let store = try IndexStore(directory: folder)
        try store.insert(file("/a/x.png", inode: 1))
        try store.insert(file("/a/sub/y.png", inode: 2))
        try store.insert(file("/ab/z.png", inode: 3))   // a sibling whose name starts like "/a", not inside it
        try store.insert(file("/b/w.png", inode: 4))
        #expect(try store.prune(keepingUnder: ["/a"]) == 2)
        #expect(try store.files(under: ["/a"]).count == 2)
        #expect(try store.files(under: ["/ab", "/b"]).isEmpty)
        var keywordRows = 0
        try store.db.query("SELECT COUNT(*) FROM fts") { keywordRows = Int($0.int(0)) }
        #expect(keywordRows == 2)   // the pruned files' names left keyword search too
        #expect(try store.prune(keepingUnder: []) == 2)
    }

    @Test func scopeLimitsWhatIsWaiting() throws {
        let store = try IndexStore(directory: folder)
        try store.insert(file("/a/x.png", inode: 1))
        try store.insert(file("/drive/y.png", inode: 2))   // on a drive that's unplugged
        store.scope = ["/a"]
        #expect(try store.pendingCount() == 1)
        #expect(try store.pending(limit: nil).map(\.path) == ["/a/x.png"])
        #expect(try store.counts().byKindAndState["image"]?["pending"] == 1)
        store.scope = []
        #expect(try store.pendingCount() == 0)
        store.scope = nil
        #expect(try store.pendingCount() == 2)
    }

    @Test func aFileTheHelperStoppedOnIsNotReadAgain() throws {
        let store = try IndexStore(directory: folder)
        try store.insert(file("/a/stuck.pdf", inode: 1))
        let book = try store.insert(file("/a/book.pdf", inode: 2))
        try store.finish(book, state: "partial", info: ["read_to": "30", "read_end": "463"])
        #expect(try store.markStopped("/a/stuck.pdf", why: "took more than 15 minutes to read"))
        #expect(try store.markStopped("/a/book.pdf", why: "took more than 15 minutes to read"))
        #expect(try !store.markStopped("/a/gone.pdf", why: "took more than 15 minutes to read"))
        #expect(try store.pendingCount() == 0)
        #expect(try store.unfinishedCount().files == 0)   // the book keeps its first pages and isn't finished again
        let states = Dictionary(uniqueKeysWithValues: try store.files(under: ["/a"]).map { ($0.path, $0.state) })
        #expect(states == ["/a/stuck.pdf": "failed", "/a/book.pdf": "done"])
    }

    #if canImport(AppKit)
    @Test func picturesThatCouldntBeReadAreReadOnceMore() throws {
        // An SVG skipped by an older DigUp as "small image 0×0" (ImageIO couldn't open it): AppKit draws it now.
        let store = try IndexStore(directory: folder)
        let svg = try store.insert(file("/a/chart.svg", inode: 1))
        try store.finish(svg, state: "skipped", detail: "small image 0×0")
        let icon = try store.insert(file("/a/icon.png", inode: 2))
        try store.finish(icon, state: "skipped", detail: "small image 160×160")   // small, and rightly skipped
        #expect(try store.readAgainOnce() == 1)
        #expect(try store.pending(limit: nil).map(\.path) == ["/a/chart.svg"])
        #expect(try store.readAgainOnce() == 0)
    }
    #endif

    @Test func modelFileHashesStreamInPieces() throws {
        let small = folder.appendingPathComponent("abc")
        try Data("abc".utf8).write(to: small)
        #expect(try ModelFiles.sha256(of: small) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        // Bigger than one 8 MB piece.
        let bytes = Data((0..<(9 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let big = folder.appendingPathComponent("big")
        try bytes.write(to: big)
        let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(try ModelFiles.sha256(of: big) == expected)
    }

    @Test func missingModelFilesInDownloadOrder() throws {
        #expect(ModelFiles.missing(in: folder) == [ModelFiles.text, ModelFiles.media])
        let textURL = folder.appendingPathComponent(ModelFiles.text.name)
        _ = FileManager.default.createFile(atPath: textURL.path, contents: nil)
        // A 0-byte placeholder is still missing until it matches the exact expected byte size.
        #expect(ModelFiles.missing(in: folder) == [ModelFiles.text, ModelFiles.media])
        let handle = try FileHandle(forWritingTo: textURL)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(ModelFiles.text.bytes))
        #expect(ModelFiles.missing(in: folder) == [ModelFiles.media])
        #expect(ModelFiles.totalBytes == 864_676_480)
    }

    @Test func modelFilesComeFromTheHuggingFaceCacheWhenThere() throws {
        // As `hf download` leaves them: snapshots/<revision>/<name> → a blob. Sparse, so no disk is used.
        let hub = folder.appendingPathComponent("hub")
        let snapshot = hub.appendingPathComponent("models--ggml-org--embeddinggemma-2-GGUF/snapshots/\(ModelFiles.revision)")
        let blobs = hub.appendingPathComponent("models--ggml-org--embeddinggemma-2-GGUF/blobs")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        let blob = blobs.appendingPathComponent("2188ac1d")
        _ = FileManager.default.createFile(atPath: blob.path, contents: nil)
        try FileHandle(forWritingTo: blob).truncate(atOffset: UInt64(ModelFiles.text.bytes))
        try FileManager.default.createSymbolicLink(at: snapshot.appendingPathComponent(ModelFiles.text.name),
                                                   withDestinationURL: blob)
        setEnvironment("HF_HUB_CACHE", hub.path)
        defer { setEnvironment("HF_HUB_CACHE", nil) }
        #expect(ModelFiles.cachedCopy(of: ModelFiles.text)?.lastPathComponent == "2188ac1d")
        #expect(ModelFiles.cachedCopy(of: ModelFiles.media) == nil)   // not there
        try FileHandle(forWritingTo: blob).truncate(atOffset: 10)
        #expect(ModelFiles.cachedCopy(of: ModelFiles.text) == nil)    // not whole
    }

    @Test func syncKeepsTheRowsOfAFolderThatWentAway() throws {
        // The real path (/private/var/…), as the crawler reports it; resolvingSymlinksInPath() would drop "/private".
        let base = URL(fileURLWithPath: FolderSelection.realPath(folder.path))
        let drive = base.appendingPathComponent("drive")
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        try Data("notes from the trip".utf8).write(to: drive.appendingPathComponent("notes.txt"))
        let store = try IndexStore(directory: base.appendingPathComponent("index"))
        let indexer = try Indexer(store: store, options: IndexOptions(),
                                  makeEmbedder: { throw WorkerError.notFound("no model needed to sync") })
        #expect(try indexer.sync([drive]).added == 1)
        try FileManager.default.moveItem(at: drive, to: base.appendingPathComponent("ejected"))
        #expect(try indexer.sync([drive]).removed == 0)   // an ejected drive is not "everything deleted"
        #expect(try store.files(under: [drive.path]).count == 1)
    }

    @Test func syncFindsTheRowsOfAFolderSpelledAnotherWay() throws {
        // The walk stores paths as the disk spells them, and on a Mac these folders are chosen spelled otherwise twice
        // over: under /var where the disk says /private/var (the temporary folder), and with a name the disk keeps
        // precomposed that `standardizedFileURL` decomposes (Google Drive's "내 드라이브", "Café"). Looking their rows up
        // by that spelling found none, so the second sync took every file for new: "UNIQUE constraint failed".
        let store = try IndexStore(directory: folder.appendingPathComponent("index"))
        let indexer = try Indexer(store: store, options: IndexOptions(),
                                  makeEmbedder: { throw WorkerError.notFound("no model needed to sync") })
        var chosen: [URL] = []
        for name in ["내 드라이브", "Café"] {
            let onDisk = folder.path + "/" + name.precomposedStringWithCanonicalMapping
            #if os(Windows)
            try FileManager.default.createDirectory(atPath: onDisk, withIntermediateDirectories: false)
            #else
            #expect(mkdir(onDisk, 0o755) == 0)   // FileManager would decompose the name
            #endif
            try Data("notes from the trip".utf8).write(to: URL(fileURLWithPath: onDisk + "/notes.txt"))
            chosen.append(URL(fileURLWithPath: onDisk).standardizedFileURL)
        }
        #expect(try indexer.sync(chosen).added == 2)
        let again = try indexer.sync(chosen)
        #expect(again.added == 0 && again.unchanged == 2)
        #expect(try store.files(under: chosen.map(\.path)).count == 2)
        store.scope = chosen.map(\.path)
        #expect(try store.pendingCount() == 2)
        #expect(try store.prune(keepingUnder: chosen.map(\.path)) == 0)
    }

    @Test func markStoppedPreservesPartialInfoAndNeverDowngradesDone() throws {
        let store = try IndexStore(directory: folder.appendingPathComponent("mark-\(UUID().uuidString)"))
        let book = try store.insert(Candidate(path: "/a/book.pdf", kind: .pdf, size: 1, mtime: 1, inode: 1, device: 1))
        try store.finish(book, state: "partial", info: ["pages": "400", "scanned_pages": "12", "read_to": "30", "read_end": "400"])
        let finished = try store.insert(Candidate(path: "/a/done.pdf", kind: .pdf, size: 1, mtime: 1, inode: 2, device: 1))
        try store.finish(finished, state: "done", info: ["pages": "10"])

        #expect(try store.markStopped("/a/book.pdf", why: "ran out of memory"))
        let bookInfo = try store.info(of: book)
        #expect(bookInfo["pages"] == "400" && bookInfo["scanned_pages"] == "12")
        #expect(bookInfo["read_to"] == nil && bookInfo["read_end"] == nil)

        // Already-done files must never be downgraded to failed.
        #expect(try store.markStopped("/a/done.pdf", why: "ran out of memory"))
        let doneRecord = try store.files(under: ["/a"]).first { $0.id == finished }
        #expect(doneRecord?.state == "done")
    }

    @Test func failedFilesRespectsScopeAndCountsMatchCoveringIndex() throws {
        let store = try IndexStore(directory: folder.appendingPathComponent("scope-\(UUID().uuidString)"))
        let a = try store.insert(Candidate(path: "/a/bad.pdf", kind: .pdf, size: 1, mtime: 1, inode: 1, device: 1))
        let b = try store.insert(Candidate(path: "/b/bad.pdf", kind: .pdf, size: 1, mtime: 1, inode: 2, device: 1))
        let c = try store.insert(Candidate(path: "/a/good.txt", kind: .doc, size: 1, mtime: 1, inode: 3, device: 1))
        try store.finish(a, state: "failed", detail: "corrupt")
        try store.finish(b, state: "failed", detail: "corrupt")
        try store.addSegment(file: c, kind: .chunk, modality: .text, loc: 1, text: "hello", vector: FakeEmbedder.vector(for: "hi"))
        try store.addSegment(file: c, kind: .chunk, modality: .text, loc: 2, text: "12345", vector: nil)
        try store.addSegment(file: c, kind: .chunk, modality: .text, loc: 3, text: "badvec", vector: [])   // empty → nil

        let allCounts = try store.counts()
        #expect(allCounts.segments == 3 && allCounts.vectors == 1)

        store.scope = ["/a"]
        #expect(try store.failedFiles().map(\.path) == ["/a/bad.pdf"])
        let scopedCounts = try store.counts()
        #expect(scopedCounts.segments == 3 && scopedCounts.vectors == 1)
        store.scope = ["/b"]
        let bCounts = try store.counts()
        #expect(bCounts.segments == 0 && bCounts.vectors == 0)
    }

    @Test func databasePreservesEmbeddedNulAndZeroByteBlob() throws {
        let db = try Database(path: folder.appendingPathComponent("nul-\(UUID().uuidString).sqlite").path)
        try db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, s TEXT, b BLOB)")
        let withNul = "before\u{0}after"
        try db.run("INSERT INTO t(s, b) VALUES(?, ?)", [.text(withNul), .blob(Data())])
        var gotText: String?
        var gotBlob: Data?
        var blobWasNull = true
        try db.query("SELECT s, b FROM t") { row in
            gotText = row.text(0)
            blobWasNull = row.isNull(1)
            gotBlob = row.blob(1)
        }
        #expect(gotText == withNul)
        #expect(!blobWasNull)
        #expect(gotBlob == Data())
    }

    @Test func folderTextRespectsHomeBoundary() {
        #expect(IndexStore.folderText("/Users/me/Downloads/Invoices/a.pdf", home: "/Users/me") == "Downloads Invoices")
        #expect(IndexStore.folderText("/Users/me/a.pdf", home: "/Users/me") == "")
        #expect(IndexStore.folderText("/Users/me2/docs/a.pdf", home: "/Users/me") == "Users me2 docs")
    }

    @Test func migrateLongFilesHandlesMissingPagesAndCharsWithoutJsonNull() throws {
        let dir = folder.appendingPathComponent("mig4-\(UUID().uuidString)")
        var store: IndexStore? = try IndexStore(directory: dir)
        let pdf = try store!.insert(Candidate(path: "/m/book.pdf", kind: .pdf, size: 1, mtime: 1, inode: 1, device: 1))
        let doc = try store!.insert(Candidate(path: "/m/doc.txt", kind: .doc, size: 1, mtime: 1, inode: 2, device: 1))
        try store!.db.execute("""
            UPDATE files SET state = 'partial', info = '{"scanned_pages":"2"}' WHERE id = \(pdf);
            UPDATE files SET state = 'done', info = '{"chunks":"40"}' WHERE id = \(doc);
            PRAGMA user_version = 4;
            """)
        store = nil
        let migrated = try IndexStore(directory: dir)
        let pdfInfo = try migrated.info(of: pdf)
        let docInfo = try migrated.info(of: doc)
        #expect(pdfInfo["scanned_pages"] == "2" && pdfInfo["read_end"] != nil)
        #expect(docInfo["chunks"] == "40" && docInfo["read_end"] == "41")
    }

    @Test func syncZeroInodeNeverMatchesUnrelatedMoveAndKindChangeReindexes() throws {
        let base = URL(fileURLWithPath: FolderSelection.realPath(folder.path))
            .appendingPathComponent("inode-\(UUID().uuidString)")
        let shots = base.appendingPathComponent("Screenshots")
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        let store = try IndexStore(directory: base.appendingPathComponent("index"))
        let indexer = try Indexer(store: store, options: IndexOptions(),
                                  makeEmbedder: { throw WorkerError.notFound("no model needed") })
        // Pre-insert a deleted row with inode == 0, matching size and mtime of a brand new file.
        let file = base.appendingPathComponent("new.txt")
        try Data("hello".utf8).write(to: file)
        let info = try #require(FileSystem.info(of: file.path))
        try store.insert(Candidate(path: base.appendingPathComponent("old.txt").path, kind: .doc, size: info.size,
                                   mtime: info.mtime, inode: 0, device: 0))
        let summary = try indexer.sync([base])
        #expect(summary.moved == 0 && summary.added == 1 && summary.removed == 1)

        // Moving an image into Screenshots/ changes kind (.image → .screenshot) so it must NOT move-preserve stale kind.
        let photo = base.appendingPathComponent("pic.png")
        try Data("pngdata".utf8).write(to: photo)
        #expect(try indexer.sync([base]).added == 1)
        let moved = shots.appendingPathComponent("pic.png")
        try FileManager.default.moveItem(at: photo, to: moved)
        let moveSync = try indexer.sync([base])
        #expect(moveSync.moved == 0 && moveSync.added == 1 && moveSync.removed == 1)
        #expect(try store.files(under: [shots.path]).first?.kind == .screenshot)
    }

    #if !os(Windows)
    @Test func syncProtectsVanishedSymlinkedRootAndUnreadableSubfolder() throws {
        let base = URL(fileURLWithPath: FolderSelection.realPath(folder.path))
            .appendingPathComponent("protect-\(UUID().uuidString)")
        let target = base.appendingPathComponent("target")
        let link = base.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("important".utf8).write(to: target.appendingPathComponent("doc.txt"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let store = try IndexStore(directory: base.appendingPathComponent("index"))
        let indexer = try Indexer(store: store, options: IndexOptions(),
                                  makeEmbedder: { throw WorkerError.notFound("no model needed") })
        #expect(try indexer.sync([link]).added == 1)
        // Eject symlink target: link now dangles, rows under it must be kept (stored under real path on macOS, link path on Linux).
        try FileManager.default.moveItem(at: target, to: base.appendingPathComponent("ejected"))
        #expect(try indexer.sync([link]).removed == 0)
        #expect(try store.files(under: [link.path, target.path]).count == 1)

        // Unreadable subfolder (skip chmod test if running as root, since root bypasses 000 permissions).
        if geteuid() != 0 {
            let root = base.appendingPathComponent("root")
            let secret = root.appendingPathComponent("secret")
            let pub = root.appendingPathComponent("public")
            try FileManager.default.createDirectory(at: secret, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: pub, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: secret.appendingPathComponent("keep.txt"))
            try Data("delete".utf8).write(to: pub.appendingPathComponent("gone.txt"))
            #expect(try indexer.sync([root]).added == 2)

            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: secret.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: secret.path) }
            try FileManager.default.removeItem(at: pub.appendingPathComponent("gone.txt"))

            let resync = try indexer.sync([root])
            #expect(resync.removed == 1)   // public/gone.txt removed, secret/keep.txt protected!
            #expect(try store.files(under: [root.path]).map { ($0.path as NSString).lastPathComponent } == ["keep.txt"])
        }
    }
    #endif

    @Test func previewImagesSanitizesBadLocCreatesFolderAndCleansUpOnFailure() throws {
        let outDir = folder.appendingPathComponent("previews-\(UUID().uuidString)/nested")
        let missing = folder.appendingPathComponent("does-not-exist.pdf").path
        for badLoc: Double? in [.nan, .infinity, -.infinity, -5, 1e20, nil] {
            #expect(throws: (any Error).self) {
                _ = try PreviewImages.make(.pdf, of: missing, at: badLoc, pixels: 0, in: outDir)
            }
        }
        // Output folder was created and no empty/partial .jpg files were left behind.
        #expect(FileManager.default.fileExists(atPath: outDir.path))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: outDir.path)) ?? []
        #expect(leftovers.isEmpty)
    }

    @Test func asciiLowercasedMatchesSQLiteLowerByteForByte() throws {
        // SQLite's non-ICU LOWER() folds only ASCII A-Z, leaving non-ASCII uppercase characters (Ö, Ä, Ü, Ñ, Ж) intact.
        let sample = "C:/Users/JÖRG/Café/Übungen/Журнал/File.PDF"
        let folded = IndexStore.asciiLowercased(sample)
        #expect(folded == "c:/users/jÖrg/café/Übungen/Журнал/file.pdf")

        let db = try Database(path: folder.appendingPathComponent("ascii-\(UUID().uuidString).sqlite").path)
        var sqliteLower = ""
        try db.query("SELECT LOWER(?)", [.text(sample)]) { sqliteLower = $0.text(0) ?? "" }
        #expect(folded == sqliteLower)

        // Verify range comparison matches SQLite LOWER() for a Windows-style path with non-ASCII uppercase letters.
        try db.execute("CREATE TABLE p(path TEXT NOT NULL)")
        try db.run("INSERT INTO p(path) VALUES(?)", [.text("C:\\Users\\JÖRG\\Docs\\report.pdf")])
        let from = IndexStore.asciiLowercased("C:/Users/JÖRG/Docs/")
        let to = IndexStore.asciiLowercased("C:/Users/JÖRG/Docs/\u{10FFFF}")
        var matched = 0
        try db.query("""
            SELECT COUNT(*) FROM p
            WHERE LOWER(replace(path, '\\', '/')) >= ? AND LOWER(replace(path, '\\', '/')) < ?
            """, [.text(from), .text(to)]) { matched = Int($0.int(0)) }
        #expect(matched == 1)
    }

    #if !os(Windows)
    @Test func prunePreservesFilesBehindDanglingSymlinkedRoot() throws {
        let base = URL(fileURLWithPath: FolderSelection.realPath(folder.path))
            .appendingPathComponent("dangle-\(UUID().uuidString)")
        let drive = base.appendingPathComponent("USBDrive/Photos")
        let link = base.appendingPathComponent("link_drive")
        let other = base.appendingPathComponent("Removed")
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: drive)

        let store = try IndexStore(directory: base.appendingPathComponent("index"))
        let photoPath = drive.appendingPathComponent("beach.jpg").path
        let removedPath = other.appendingPathComponent("old.jpg").path
        try store.insert(Candidate(path: photoPath, kind: .image, size: 100, mtime: 1, inode: 1, device: 1))
        try store.insert(Candidate(path: removedPath, kind: .image, size: 100, mtime: 1, inode: 2, device: 1))

        // Unplug the target drive so `link` becomes a dangling symlink.
        try FileManager.default.removeItem(at: base.appendingPathComponent("USBDrive"))
        #expect(FolderSelection.realPath(link.path) == drive.path)

        // Pruning while keeping `link` must remove `other` but preserve the unplugged symlinked drive's indexed rows.
        #expect(try store.prune(keepingUnder: [link.path]) == 1)
        #expect(try store.files(under: [link.path]).map(\.path) == [photoPath])
    }
    #endif

    @Test func databaseRejectsWriteInsideReadTransactionAndUsesLRUCache() throws {
        let db = try Database(path: folder.appendingPathComponent("dbguard-\(UUID().uuidString).sqlite").path)
        try db.execute("CREATE TABLE kv(k INTEGER PRIMARY KEY, v TEXT)")
        try db.run("INSERT INTO kv(k, v) VALUES(1, 'a')")

        #expect(throws: Database.Failure.self) {
            try db.readTransaction {
                try db.transaction {
                    try db.run("INSERT INTO kv(k, v) VALUES(2, 'b')")
                }
            }
        }
        #expect(throws: Database.Failure.self) {
            try db.readTransaction {
                try db.ensureTransaction {
                    try db.run("INSERT INTO kv(k, v) VALUES(3, 'c')")
                }
            }
        }
        // Nested readTransaction inside readTransaction is allowed and observes a consistent snapshot.
        let count = try db.readTransaction {
            try db.readTransaction {
                var n = 0
                try db.query("SELECT COUNT(*) FROM kv") { n = Int($0.int(0)) }
                return n
            }
        }
        #expect(count == 1)

        // LRU statement cache keeps hot queries and evicts the least-recently-used entry past capacity (64).
        let hotSQL = "SELECT v FROM kv WHERE k = 1 /* hot */"
        try db.query(hotSQL) { _ in }
        for i in 0..<70 {
            let sql = "SELECT \(i) FROM kv"
            try db.query(sql) { _ in }
            if i == 30 { try db.query(hotSQL) { _ in } }   // touch hotSQL so it stays recent
        }
        #expect(db.cachedStatementCount == 64)
        #expect(db.hasCachedStatement(hotSQL))
        #expect(!db.hasCachedStatement("SELECT 0 FROM kv"))
    }

    @Test func redundantSegmentsFileIndexIsDroppedOnCreateAndOpen() throws {
        let dir = folder.appendingPathComponent("idxdrop-\(UUID().uuidString)")
        var store: IndexStore? = try IndexStore(directory: dir)
        var hasOld = false
        try store!.db.query("SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = 'segments_file'") { _ in
            hasOld = true
        }
        #expect(!hasOld)
        // Simulate an older DB that still has `segments_file`; reopening must drop it cleanly.
        try store!.db.execute("CREATE INDEX segments_file ON segments(file);")
        store = nil
        let reopened = try IndexStore(directory: dir)
        hasOld = false
        try reopened.db.query("SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = 'segments_file'") { _ in
            hasOld = true
        }
        #expect(!hasOld)
    }

    @Test func detailedIssuesAndRequeueFailed() throws {
        let store = try IndexStore(directory: folder.appendingPathComponent("issues-\(UUID().uuidString)"))
        let f1 = try store.insert(Candidate(path: "/rootA/bad1.pdf", kind: .pdf, size: 1200, mtime: 10, inode: 1, device: 1))
        let f2 = try store.insert(Candidate(path: "/rootA/bad2.jpg", kind: .image, size: 800, mtime: 20, inode: 2, device: 1))
        let f3 = try store.insert(Candidate(path: "/rootB/bad3.pdf", kind: .pdf, size: 500, mtime: 30, inode: 3, device: 1))
        let s1 = try store.insert(Candidate(path: "/rootA/tiny.png", kind: .image, size: 50, mtime: 40, inode: 4, device: 1))
        let ok = try store.insert(Candidate(path: "/rootA/good.txt", kind: .doc, size: 300, mtime: 50, inode: 5, device: 1))

        try store.addSegment(file: f1, kind: .page, modality: .text, loc: 1, text: "stale page", vector: FakeEmbedder.vector(for: "p"))
        try store.finish(f1, state: "failed", detail: "corrupt PDF")
        try store.finish(f2, state: "failed", detail: "unreadable image")
        try store.finish(f3, state: "failed", detail: "corrupt PDF")
        try store.finish(s1, state: "skipped", detail: "small image 32×32")
        try store.finish(ok, state: "done")

        let allFailed = try store.failedFilesDetailed(limit: 2, offset: 0)
        #expect(allFailed.total == 3)
        #expect(allFailed.byReason == ["corrupt PDF": 2, "unreadable image": 1])
        #expect(allFailed.items.count == 2)
        let page2 = try store.failedFilesDetailed(limit: 2, offset: 2)
        #expect(page2.items.count == 1)

        let rootAPDFs = try store.failedFilesDetailed(under: "/rootA", kind: .pdf)
        #expect(rootAPDFs.total == 1)
        #expect(rootAPDFs.items.map(\.id) == [f1])
        #expect(rootAPDFs.items.first?.indexedAt != nil)

        let skipped = try store.skippedFilesDetailed(under: "/rootA")
        #expect(skipped.total == 1)
        #expect(skipped.byReason == ["small image 32×32": 1])
        #expect(skipped.items.map(\.path) == ["/rootA/tiny.png"])

        // Requeue a single failed file by path; its non-name segments must be dropped while its name segment stays.
        let single = try store.requeueFailed(paths: ["/rootA/bad1.pdf"])
        #expect(single.requeued == 1 && single.ids == [f1])
        var segKinds: [String] = []
        try store.db.query("SELECT kind FROM segments WHERE file = ?", [.int(f1)]) { segKinds.append($0.text(0) ?? "") }
        #expect(segKinds == ["name"])

        // Requeue remaining failed PDFs (only f3 left).
        let byKind = try store.requeueFailed(kind: .pdf)
        #expect(byKind.requeued == 1 && byKind.ids == [f3])

        // Requeue everything remaining (f2), leaving done/skipped untouched.
        let rest = try store.requeueFailed()
        #expect(rest.requeued == 1 && rest.ids == [f2])
        #expect(try store.failedFilesDetailed().total == 0)
        #expect(try store.skippedFilesDetailed().total == 1)
        #expect(try store.pendingCount() == 3)
    }

    @Test func breakdownStorageHealthCompactAndRootSummary() throws {
        let store = try IndexStore(directory: folder.appendingPathComponent("stats-\(UUID().uuidString)"))
        let shot = try store.insert(Candidate(path: "/work/shot.png", kind: .screenshot, size: 2000, mtime: 1, inode: 1, device: 1))
        let pdf = try store.insert(Candidate(path: "/work/book.pdf", kind: .pdf, size: 5000, mtime: 2, inode: 2, device: 1))
        let bad = try store.insert(Candidate(path: "/work/bad.pdf", kind: .pdf, size: 1000, mtime: 3, inode: 3, device: 1))
        let skip = try store.insert(Candidate(path: "/work/empty.txt", kind: .doc, size: 0, mtime: 4, inode: 4, device: 1))
        let pend = try store.insert(Candidate(path: "/other/todo.txt", kind: .doc, size: 400, mtime: 5, inode: 5, device: 1))
        _ = pend

        let vec = FakeEmbedder.vector(for: "hello")
        try store.addSegment(file: shot, kind: .image, modality: .image, vector: vec)
        try store.addSegment(file: shot, kind: .ocr, modality: .text, text: "hello screen", vector: nil)
        try store.finish(shot, state: "done")

        try store.addSegment(file: pdf, kind: .page, modality: .text, loc: 1, text: "chapter one", vector: vec)
        try store.finish(pdf, state: "partial", info: ["pages": "100", "read_to": "30", "read_end": "100"])
        try store.finish(bad, state: "failed", detail: "corrupt")
        try store.finish(skip, state: "skipped", detail: "no text")

        let breakdown = try store.breakdown()
        #expect(breakdown.map(\.kind) == [.screenshot, .pdf, .doc])
        let shotRow = try #require(breakdown.first { $0.kind == .screenshot })
        #expect(shotRow.files == 1 && shotRow.searchable == 1 && shotRow.segments == 2 && shotRow.vectors == 1)
        #expect(shotRow.sourceBytes == 2000 && shotRow.vectorBytes == Int64(Vectors.dimension * 2))
        let pdfRow = try #require(breakdown.first { $0.kind == .pdf })
        #expect(pdfRow.files == 2 && pdfRow.searchable == 1 && pdfRow.partial == 1 && pdfRow.failed == 1)
        #expect(pdfRow.sourceBytes == 6000 && pdfRow.vectors == 1)

        let summary = try store.rootSummary(under: "/work")
        #expect(summary.files == 4)
        #expect(summary.searchable == 2)
        #expect(summary.pending == 0)
        #expect(summary.unfinished == 1)
        #expect(summary.failed == 1)
        #expect(summary.skipped == 1)
        #expect(summary.kinds == [.screenshot: 1, .pdf: 2, .doc: 1])
        #expect(summary.skippedReasons == ["no text": 1])

        let health = try store.healthCheck(deep: true)
        #expect(health.ok)
        #expect(health.integrity == "ok")
        #expect(health.schemaVersion == IndexStore.schemaVersion)
        #expect(health.orphanSegments == 0 && health.orphanFTS == 0)
        #expect(health.missingNameSegments == 0 && health.stalePartials == 0)
        #expect(health.storage.pageSize > 0 && health.storage.pageCount > 0)

        // Introduce a stale partial (missing read_to/read_end) and verify healthCheck flags it.
        try store.db.run("UPDATE files SET info = '{\"pages\":\"100\"}' WHERE id = ?", [.int(pdf)])
        let unhealthy = try store.healthCheck(deep: false)
        #expect(!unhealthy.ok)
        #expect(unhealthy.stalePartials == 1)
        #expect(!unhealthy.warnings.isEmpty)

        // Compact runs cleanly and reports valid sizes & flags.
        let compact = try store.compact(vacuum: true, optimizeFTS: true)
        #expect(compact.ftsOptimized && compact.vacuumed && compact.walCheckpointed)
        #expect(compact.bytesBefore > 0 && compact.bytesAfter > 0)
        #expect(compact.reclaimedBytes >= 0)
    }

    @Test func readOnlyStoreOpensExistingWithoutCreatingOrWriting() throws {
        let missingDir = folder.appendingPathComponent("ro-missing-\(UUID().uuidString)")
        #expect(throws: Database.Failure.self) {
            _ = try IndexStore(directory: missingDir, readOnly: true)
        }
        #expect(!FileManager.default.fileExists(atPath: missingDir.path))

        let dir = folder.appendingPathComponent("ro-exist-\(UUID().uuidString)")
        let rw = try IndexStore(directory: dir)
        let id = try rw.insert(Candidate(path: "/ro/note.txt", kind: .doc, size: 120, mtime: 1, inode: 1, device: 1))
        try rw.finish(id, state: "done")

        let ro = try IndexStore(directory: dir, readOnly: true)
        #expect(ro.db.isReadOnly)
        #expect(try ro.counts().byKindAndState["doc"]?["done"] == 1)
        #expect(try ro.breakdown().first?.files == 1)
        #expect(try ro.rootSummary(under: "/ro").searchable == 1)
        #expect(try ro.healthCheck().ok)
        #expect(throws: Database.Failure.self) {
            _ = try ro.insert(Candidate(path: "/ro/new.txt", kind: .doc, size: 1, mtime: 1, inode: 2, device: 1))
        }
    }

    @Test func requeueFailedSupportsMultipleRootsAndDeduplicates() throws {
        let store = try IndexStore(directory: folder.appendingPathComponent("requeue-roots-\(UUID().uuidString)"))
        let a1 = try store.insert(Candidate(path: "/rootA/sub/one.pdf", kind: .pdf, size: 10, mtime: 1, inode: 1, device: 1))
        let a2 = try store.insert(Candidate(path: "/rootA/two.jpg", kind: .image, size: 20, mtime: 2, inode: 2, device: 1))
        let b1 = try store.insert(Candidate(path: "/rootB/three.txt", kind: .doc, size: 30, mtime: 3, inode: 3, device: 1))
        let c1 = try store.insert(Candidate(path: "/rootC/four.txt", kind: .doc, size: 40, mtime: 4, inode: 4, device: 1))
        let c2 = try store.insert(Candidate(path: "/rootC/five.txt", kind: .doc, size: 50, mtime: 5, inode: 5, device: 1))
        let ok = try store.insert(Candidate(path: "/rootA/ok.txt", kind: .doc, size: 60, mtime: 6, inode: 6, device: 1))
        let skip = try store.insert(Candidate(path: "/rootB/skip.png", kind: .image, size: 70, mtime: 7, inode: 7, device: 1))

        try store.finish(a1, state: "failed", detail: "err")
        try store.finish(a2, state: "failed", detail: "err")
        try store.finish(b1, state: "failed", detail: "err")
        try store.finish(c1, state: "failed", detail: "err")
        try store.finish(c2, state: "failed", detail: "err")
        try store.finish(ok, state: "done")
        try store.finish(skip, state: "skipped", detail: "tiny")

        // Non-matching root returns 0 without requeuing everything.
        let empty = try store.requeueFailed(roots: ["/does-not-exist"])
        #expect(empty.requeued == 0 && empty.ids.isEmpty)
        #expect(try store.failedFilesDetailed().total == 5)

        // `paths` + `under` must intersect (not union), and `paths: []` must return 0 even when `under` is set.
        let outsideOnly = try store.requeueFailed(paths: ["/outside"], under: "/rootA")
        #expect(outsideOnly.requeued == 0 && outsideOnly.ids.isEmpty)
        let emptyPathsWithUnder = try store.requeueFailed(paths: [], under: "/rootA")
        #expect(emptyPathsWithUnder.requeued == 0 && emptyPathsWithUnder.ids.isEmpty)
        #expect(try store.failedFilesDetailed().total == 5)

        // Overlapping roots + explicit path inside rootA + explicit path outside roots (c1).
        let bulk = try store.requeueFailed(
            paths: ["/rootA/two.jpg", "/rootC/four.txt"],
            roots: ["/rootA", "/rootA/sub", "/rootB"]
        )
        #expect(bulk.requeued == 4)
        #expect(Set(bulk.ids) == Set([a1, a2, b1, c1]))

        let remaining = try store.failedFilesDetailed()
        #expect(remaining.total == 1)
        #expect(remaining.items.map(\.id) == [c2])
        #expect(try store.skippedFilesDetailed().total == 1)
    }

    @Test func markStoppedMatchesWindowsCaseAndSeparators() throws {
        let store = try IndexStore(directory: folder.appendingPathComponent("stopped-win-\(UUID().uuidString)"))
        let id = try store.insert(Candidate(
            path: "C:\\Users\\Alice\\Docs\\Runaway.PDF",
            kind: .pdf, size: 1024, mtime: 10, inode: 1, device: 1
        ))
        let partialID = try store.insert(Candidate(
            path: "D:/Projects/Big\\Spec.pdf",
            kind: .pdf, size: 2048, mtime: 20, inode: 2, device: 1
        ))
        try store.finish(partialID, state: "partial", info: ["pages": "50", "read_to": "10", "read_end": "50"])

        // Exact case mismatch fails when case-sensitive, succeeds with Windows folding.
        #expect(try store.markStopped("c:/users/alice/docs/runaway.pdf", why: "timed out", caseInsensitiveWindows: false) == false)
        #expect(try store.markStopped("c:/users/alice/docs/runaway.pdf", why: "timed out", caseInsensitiveWindows: true) == true)
        #expect(try store.markStopped("d:\\projects\\big/spec.pdf", why: "ran out of memory", caseInsensitiveWindows: true) == true)

        let files = try store.failedFiles(limit: 10)
        #expect(files.count == 1)
        #expect(files[0].path == "C:\\Users\\Alice\\Docs\\Runaway.PDF")
        #expect(files[0].detail == "It timed out")
        let partialRow = try store.files(under: ["D:/Projects"]).first { $0.id == partialID }
        #expect(partialRow?.state == "done")
        #expect(id > 0)
    }

    @Test func isAbsolutePathHandlesPOSIXDriveAndUNCPaths() {
        #expect(FolderSelection.isAbsolutePath("/Users/alice/doc.pdf", isWindows: false) == true)
        #expect(FolderSelection.isAbsolutePath("relative/doc.pdf", isWindows: false) == false)
        #expect(FolderSelection.isAbsolutePath("C:\\Users\\alice\\doc.pdf", isWindows: false) == false)

        #expect(FolderSelection.isAbsolutePath("C:\\Users\\alice\\doc.pdf", isWindows: true) == true)
        #expect(FolderSelection.isAbsolutePath("c:/Users/alice/doc.pdf", isWindows: true) == true)
        #expect(FolderSelection.isAbsolutePath("\\\\server\\share\\file.txt", isWindows: true) == true)
        #expect(FolderSelection.isAbsolutePath("//server/share/file.txt", isWindows: true) == true)
        #expect(FolderSelection.isAbsolutePath("/abs/path", isWindows: true) == true)
        #expect(FolderSelection.isAbsolutePath("C:relative.txt", isWindows: true) == false)
        #expect(FolderSelection.isAbsolutePath("C:", isWindows: true) == false)
        #expect(FolderSelection.isAbsolutePath("1:\\bad\\path", isWindows: true) == false)
        #expect(FolderSelection.isAbsolutePath("\\drive-relative.txt", isWindows: true) == false)
        #expect(FolderSelection.isAbsolutePath("", isWindows: true) == false)
    }
}

/// Sets an environment variable of this process, or removes it (nil).
private func setEnvironment(_ name: String, _ value: String?) {
    #if os(Windows)
    _ = name.withCString(encodedAs: UTF16.self) { name in
        guard let value else { return SetEnvironmentVariableW(name, nil) }
        return value.withCString(encodedAs: UTF16.self) { SetEnvironmentVariableW(name, $0) }
    }
    #else
    if let value { setenv(name, value, 1) } else { unsetenv(name) }
    #endif
}
