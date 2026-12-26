import Foundation
import Testing
@testable import DigUpKit

/// Unit tests covering Wave 2 Swift core bug fixes (#195: #1, #2, #5, #6, #8, #11, #14, #15, #16, #17b)
/// and structured chunking / PDF sub-chunking / code context / chunking_v2 migration integration (#191, #197).
@Suite final class CoreBugFixesTests {
    static let pictures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Pictures")

    let folder: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUpCoreBugFixesTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return URL(fileURLWithPath: FolderSelection.realPath(url.path))
    }()

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeStore(_ name: String) throws -> IndexStore {
        try IndexStore(directory: folder.appendingPathComponent(name))
    }

    private func makeFixtureImages(count: Int, in dir: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sample = Self.pictures.appendingPathComponent("pattern-o6.jpg")
        let data = try Data(contentsOf: sample)
        var urls: [URL] = []
        for i in 0..<count {
            let dst = dir.appendingPathComponent("photo-\(i).jpg")
            try data.write(to: dst)
            // Distinct mtimes so indexing order (mtime DESC) is deterministic: photo-(count-1) first, photo-0 last.
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(i * 60))],
                ofItemAtPath: dst.path
            )
            urls.append(dst)
        }
        return urls
    }

    // MARK: Bug #1 — SharedEmbedder worker invalidation & systemic WorkerError.died abort

    @Test func multiImageBatchIsolatesSinglePoisonImageUsingOnWorkerFailure() throws {
        // Simulates `SharedEmbedder`: `Kept.close()` is a no-op, while `onWorkerFailure` resets the dead model.
        final class MockWorker: Embedder {
            let info = WorkerInfo(model: "mock", revision: "1111111", runtime: "test", dtype: "f32",
                                  dim: Vectors.dimension, textOnly: false, loadSeconds: nil)
            let generation: Int
            let poisonBatchIndex: Int
            var closed = false
            var singleCallIndex: () -> Int

            init(generation: Int, poisonBatchIndex: Int, singleCallIndex: @escaping () -> Int) {
                self.generation = generation
                self.poisonBatchIndex = poisonBatchIndex
                self.singleCallIndex = singleCallIndex
            }

            func embedTexts(_ texts: [String]) throws -> [[Float]] { texts.map(FakeEmbedder.vector(for:)) }
            func embedImages(_ paths: [String], budget: Int) throws -> [Embedding] {
                if closed { throw WorkerError.died("worker is closed") }
                if paths.count > 1 {
                    closed = true
                    throw WorkerError.died("batch crashed on poison image")
                }
                let call = singleCallIndex()
                if call == poisonBatchIndex {
                    closed = true
                    throw WorkerError.died("poison image crashed worker")
                }
                return paths.map { Embedding(vector: FakeEmbedder.vector(for: $0), error: nil) }
            }
            func embedAudio(_ paths: [String]) throws -> [Embedding] { [] }
            func close() { closed = true }
        }

        final class SharedWrapper {
            final class Kept: Embedder {
                let model: MockWorker
                init(_ model: MockWorker) { self.model = model }
                var info: WorkerInfo { model.info }
                func embedTexts(_ texts: [String]) throws -> [[Float]] { try model.embedTexts(texts) }
                func embedImages(_ paths: [String], budget: Int) throws -> [Embedding] {
                    try model.embedImages(paths, budget: budget)
                }
                func embedAudio(_ paths: [String]) throws -> [Embedding] { try model.embedAudio(paths) }
                func close() {}   // no-op, matching `IndexService.SharedEmbedder.Kept`
            }

            var current: MockWorker?
            var created = 0
            var resets = 0
            var singleAttempt = 0
            let poisonIndex: Int

            init(poisonIndex: Int) { self.poisonIndex = poisonIndex }

            func embedder() -> any Embedder {
                if current == nil {
                    created += 1
                    let gen = created
                    current = MockWorker(generation: gen, poisonBatchIndex: poisonIndex) { [self] in
                        let idx = singleAttempt
                        singleAttempt += 1
                        return idx
                    }
                }
                return Kept(current!)
            }

            func reset() {
                resets += 1
                current?.close()
                current = nil
            }
        }

        let filesDir = folder.appendingPathComponent("bug1-poison")
        _ = try makeFixtureImages(count: 4, in: filesDir)
        let store = try makeStore("bug1-poison-idx")
        let shared = SharedWrapper(poisonIndex: 1)

        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { shared.embedder() })
        indexer.onWorkerFailure = { shared.reset() }
        _ = try indexer.sync([filesDir])
        let states = try indexer.run()

        // 3 healthy images succeed, 1 poison image fails, and shared worker was reset & recreated cleanly.
        #expect(states["done"] == 3)
        #expect(states["failed"] == 1)
        #expect(shared.resets == 2)   // once after batch crash, once after single poison image crash
        #expect(shared.created == 3)

        // Normal `finish()` must NOT invoke `onWorkerFailure`.
        let resetsBeforeFinish = shared.resets
        indexer.finish()
        #expect(shared.resets == resetsBeforeFinish)
    }

    @Test func systemicWorkerDeathDuringImageRetryAbortsKeepingImagesPending() throws {
        final class AlwaysDyingWorker: Embedder {
            let info = WorkerInfo(model: "dying", revision: "2222222", runtime: "test", dtype: "f32",
                                  dim: Vectors.dimension, textOnly: false, loadSeconds: nil)
            func embedTexts(_ texts: [String]) throws -> [[Float]] { throw WorkerError.died("worker dead") }
            func embedImages(_ paths: [String], budget: Int) throws -> [Embedding] {
                throw WorkerError.died("worker crashed every time")
            }
            func embedAudio(_ paths: [String]) throws -> [Embedding] { [] }
            func close() {}
        }

        let filesDir = folder.appendingPathComponent("bug1-systemic")
        _ = try makeFixtureImages(count: 4, in: filesDir)
        let store = try makeStore("bug1-systemic-idx")
        var failureCallbacks = 0

        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { AlwaysDyingWorker() })
        indexer.onWorkerFailure = { failureCallbacks += 1 }
        _ = try indexer.sync([filesDir])

        #expect(throws: WorkerError.self) {
            _ = try indexer.run()
        }
        // Batch death + 2 consecutive single-image deaths -> abort without marking images `failed`.
        #expect(failureCallbacks == 3)
        #expect(try store.pendingCount() == 4)
        #expect(try store.failedFiles().isEmpty)
    }

    @Test func singleDocWorkerErrorTriggersOnWorkerFailureAndKeepsPending() throws {
        final class DyingTextWorker: Embedder {
            let info = WorkerInfo(model: "dying-text", revision: "3333333", runtime: "test", dtype: "f32",
                                  dim: Vectors.dimension, textOnly: false, loadSeconds: nil)
            func embedTexts(_ texts: [String]) throws -> [[Float]] { throw WorkerError.died("npu reset") }
            func embedImages(_ paths: [String], budget: Int) throws -> [Embedding] { [] }
            func embedAudio(_ paths: [String]) throws -> [Embedding] { [] }
            func close() {}
        }

        let filesDir = folder.appendingPathComponent("bug1-doc")
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
        try "This document has plenty of normal English prose words to embed.".write(
            to: filesDir.appendingPathComponent("note.txt"), atomically: false, encoding: .utf8
        )
        let store = try makeStore("bug1-doc-idx")
        var failureCallbacks = 0
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { DyingTextWorker() })
        indexer.onWorkerFailure = { failureCallbacks += 1 }
        _ = try indexer.sync([filesDir])

        #expect(throws: WorkerError.self) {
            _ = try indexer.run()
        }
        #expect(failureCallbacks == 1)
        #expect(try store.pendingCount() == 1)
    }

    // MARK: Bug #2 — Symlinked chosen sub-roots in FolderSelection & IndexStore.files(under:)

    #if !os(Windows)
    @Test func symlinkedChosenSubRootIsNotCollapsedAndSyncsRepeatedlyWithoutUniqueConstraintError() throws {
        let base = folder.appendingPathComponent("bug2-symlink")
        let docs = base.appendingPathComponent("Docs")
        let skip = docs.appendingPathComponent("Skip")
        let external = base.appendingPathComponent("External/Drive")
        let normalSub = docs.appendingPathComponent("NormalSub")
        try FileManager.default.createDirectory(at: skip, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: normalSub, withIntermediateDirectories: true)

        let driveLink = skip.appendingPathComponent("DriveLink")
        let unskippedLink = docs.appendingPathComponent("UnskippedLink")
        try FileManager.default.createSymbolicLink(at: driveLink, withDestinationURL: external)
        try FileManager.default.createSymbolicLink(at: unskippedLink, withDestinationURL: external)

        try "Local note in docs folder.".write(to: docs.appendingPathComponent("local.txt"),
                                               atomically: false, encoding: .utf8)
        try "External drive document content.".write(to: external.appendingPathComponent("remote.txt"),
                                                     atomically: false, encoding: .utf8)

        // 1. FolderSelection.folders must NOT collapse a symlinked chosen folder into its lexical parent when
        //    realPath(entry) is outside realPath(parent), while still collapsing a real subfolder.
        let selection = FolderSelection(chosen: [docs.path, unskippedLink.path, normalSub.path])
        #expect(selection.folders.contains(docs.path))
        #expect(selection.folders.contains(unskippedLink.path))
        #expect(!selection.folders.contains(normalSub.path))

        // 2. IndexStore.files(under:) must include rows stored under the symlink target, and repeated syncs must
        //    succeed with zero `UNIQUE constraint failed: files.path` errors.
        let store = try makeStore("bug2-idx")
        var options = IndexOptions()
        options.excludedFolders = [skip.path]
        let indexer = try Indexer(store: store, options: options, makeEmbedder: { FakeEmbedder() })

        let first = try indexer.sync([docs, driveLink])
        #expect(first.added == 2)
        #expect(first.unchanged == 0)

        let listed = try store.files(under: [docs.path, driveLink.path])
        #expect(listed.count == 2)

        let second = try indexer.sync([docs, driveLink])
        #expect(second.added == 0)
        #expect(second.removed == 0)
        #expect(second.unchanged == 2)
    }
    #endif

    // MARK: Bug #5 — Windows FileSystem.canList on empty drive roots / UNC shares

    #if !canImport(UniformTypeIdentifiers)
    @Test func windowsCanListTreatsEmptyDirectoriesAsListableAndRejectsInvalidAttributes() throws {
        let dirAttr: UInt32 = 0x0000_0010          // FILE_ATTRIBUTE_DIRECTORY
        let driveRootAttr: UInt32 = 0x0000_0016    // DIRECTORY | HIDDEN | SYSTEM
        let fileAttr: UInt32 = 0x0000_0020         // FILE_ATTRIBUTE_ARCHIVE
        let invalidAttr: UInt32 = UInt32.max       // INVALID_FILE_ATTRIBUTES (0xFFFFFFFF)

        #expect(FileSystem.canListWindowsResult(findSucceeded: true, lastError: 0, attributes: 0))
        // Empty drive root (`E:\`) or UNC share (`\\server\share`) -> ERROR_FILE_NOT_FOUND (2) / ERROR_NO_MORE_FILES (18)
        #expect(FileSystem.canListWindowsResult(findSucceeded: false, lastError: 2, attributes: dirAttr))
        #expect(FileSystem.canListWindowsResult(findSucceeded: false, lastError: 2, attributes: driveRootAttr))
        #expect(FileSystem.canListWindowsResult(findSucceeded: false, lastError: 18, attributes: dirAttr))
        // Nonexistent path (`INVALID_FILE_ATTRIBUTES` has all bits set including 0x10!) MUST return false.
        #expect(!FileSystem.canListWindowsResult(findSucceeded: false, lastError: 2, attributes: invalidAttr))
        #expect(!FileSystem.canListWindowsResult(findSucceeded: false, lastError: 18, attributes: invalidAttr))
        // Regular file or access denied (5) MUST return false.
        #expect(!FileSystem.canListWindowsResult(findSucceeded: false, lastError: 2, attributes: fileAttr))
        #expect(!FileSystem.canListWindowsResult(findSucceeded: false, lastError: 5, attributes: dirAttr))

        // Live POSIX/Portable check on an empty directory and nonexistent directory.
        let emptyDir = folder.appendingPathComponent("empty-dir")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        #expect(FileSystem.canList(emptyDir.path))
        #expect(!FileSystem.canList(folder.appendingPathComponent("does-not-exist").path))
    }
    #endif

    // MARK: Bug #6 — IndexStore.init(readOnly: true) validates schema & page-1 readability

    @Test func readOnlyIndexStoreRejectsCorruptEmptyAndNonDigUpFiles() throws {
        // 1. Non-SQLite garbage file
        let garbageDir = folder.appendingPathComponent("bug6-garbage")
        try FileManager.default.createDirectory(at: garbageDir, withIntermediateDirectories: true)
        try Data("this is completely corrupted garbage, not a sqlite db".utf8)
            .write(to: garbageDir.appendingPathComponent(IndexStore.mainFile))
        #expect(throws: (any Error).self) {
            _ = try IndexStore(directory: garbageDir, readOnly: true)
        }

        // 2. Empty 0-byte file
        let emptyDir = folder.appendingPathComponent("bug6-empty")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        try Data().write(to: emptyDir.appendingPathComponent(IndexStore.mainFile))
        #expect(throws: (any Error).self) {
            _ = try IndexStore(directory: emptyDir, readOnly: true)
        }

        // 3. Valid SQLite DB missing DigUp tables
        let foreignDir = folder.appendingPathComponent("bug6-foreign")
        try FileManager.default.createDirectory(at: foreignDir, withIntermediateDirectories: true)
        do {
            let db = try Database(path: foreignDir.appendingPathComponent(IndexStore.mainFile).path)
            try db.execute("CREATE TABLE other(x INTEGER); PRAGMA user_version = 5;")
        }
        #expect(throws: (any Error).self) {
            _ = try IndexStore(directory: foreignDir, readOnly: true)
        }

        // 4. Valid DigUp DB with future schema version
        let futureDir = folder.appendingPathComponent("bug6-future")
        do {
            let store = try IndexStore(directory: futureDir)
            try store.db.execute("PRAGMA user_version = 99;")
        }
        #expect(throws: (any Error).self) {
            _ = try IndexStore(directory: futureDir, readOnly: true)
        }

        // 5. Valid DigUp DB opens cleanly read-only
        let validDir = folder.appendingPathComponent("bug6-valid")
        _ = try IndexStore(directory: validDir)
        let ro = try IndexStore(directory: validDir, readOnly: true)
        #expect(try ro.counts().segments == 0)
    }

    // MARK: Bug #11 — Indexer.readingBaselineFootprint & readingState

    @Test func readingBaselineFootprintCapturesStartMemoryAndClearsOnFinish() {
        Indexer.clearReading()
        #expect(Indexer.readingBaselineFootprint == nil)
        #expect(Indexer.readingState == nil)

        Indexer.startReading("/tmp/runaway.pdf")
        defer { Indexer.clearReading() }

        let baseline = Indexer.readingBaselineFootprint
        let state = Indexer.readingState
        #expect(baseline != nil && baseline! > 0)
        #expect(state?.path == "/tmp/runaway.pdf")
        #expect(state?.baselineFootprint == baseline)

        Indexer.clearReading()
        #expect(Indexer.readingBaselineFootprint == nil)
        #expect(Indexer.readingState == nil)
    }

    // MARK: Bug #14 — SearchFilter.merged(with:) narrows extensions & ANDs folder groups

    @Test func searchFilterMergeIntersectsExtensionsAndAndsFolderGroups() throws {
        // Disjoint extensions must yield an unsatisfiable filter (NOT match-all empty set!).
        let pdfOnly = SearchFilter(extensions: ["pdf"])
        let pngOnly = SearchFilter(extensions: ["png"])
        let disjoint = pdfOnly.merged(with: pngOnly)
        #expect(disjoint.extensions.isEmpty)
        #expect(!disjoint.isEmpty)
        #expect(disjoint.isUnsatisfiable)
        #expect(!disjoint.matches(path: "/Work/a.pdf", kind: .pdf, modified: 1000, size: 100))
        #expect(!disjoint.matches(path: "/Work/a.png", kind: .image, modified: 1000, size: 100))
        #expect(!disjoint.matches(path: "/Work/a.txt", kind: .doc, modified: 1000, size: 100))
        // Merging again keeps unsatisfiable state.
        let stillDisjoint = disjoint.merged(with: SearchFilter(extensions: ["pdf"]))
        #expect(stillDisjoint.isUnsatisfiable)
        #expect(!stillDisjoint.matches(path: "/Work/a.pdf", kind: .pdf, modified: 1000, size: 100))

        // Overlapping extensions keep only the intersection.
        let overlap = SearchFilter(extensions: ["pdf", "md"]).merged(with: SearchFilter(extensions: ["md", "txt"]))
        #expect(overlap.extensions == ["md"])
        #expect(!overlap.isUnsatisfiable)
        #expect(overlap.matches(path: "/Work/notes.md", kind: .doc, modified: 1000, size: 100))
        #expect(!overlap.matches(path: "/Work/report.pdf", kind: .pdf, modified: 1000, size: 100))
        #expect(!overlap.matches(path: "/Work/readme.txt", kind: .doc, modified: 1000, size: 100))

        // Merging folder filters MUST AND across filters (never OR-widen outside explicit folder!).
        let workFilter = SearchFilter(folders: ["/Work"])
        let invoicesFilter = SearchFilter(folders: ["Invoices"])
        let narrowed = workFilter.merged(with: invoicesFilter)
        #expect(narrowed.matches(path: "/Work/Invoices/q1.pdf", kind: .pdf, modified: 1000, size: 100))
        #expect(!narrowed.matches(path: "/Personal/Invoices/q1.pdf", kind: .pdf, modified: 1000, size: 100))
        #expect(!narrowed.matches(path: "/Work/Reports/q1.pdf", kind: .pdf, modified: 1000, size: 100))

        // OR within a single filter is preserved while ANDing with another filter's group.
        let twoRoots = SearchFilter(folders: ["/Work", "/Client"])
        let twoRootsAndInvoices = twoRoots.merged(with: invoicesFilter)
        #expect(twoRootsAndInvoices.matches(path: "/Work/Invoices/a.pdf", kind: .pdf, modified: 1000, size: 100))
        #expect(twoRootsAndInvoices.matches(path: "/Client/Invoices/b.pdf", kind: .pdf, modified: 1000, size: 100))
        #expect(!twoRootsAndInvoices.matches(path: "/Personal/Invoices/c.pdf", kind: .pdf, modified: 1000, size: 100))
        #expect(!twoRootsAndInvoices.matches(path: "/Work/Notes/d.pdf", kind: .pdf, modified: 1000, size: 100))

        // End-to-end Searcher integration: explicit filter + inline operator strictly narrow.
        let store = try makeStore("bug14-search")
        try store.db.transaction {
            func add(_ path: String, kind: FileKind, text: String) throws {
                let id = try store.insert(Candidate(path: path, kind: kind, size: 1000, mtime: 1000,
                                                    inode: UInt64(abs(path.hashValue)), device: 1))
                try store.addSegment(file: id, kind: kind == .pdf ? .page : .chunk, modality: .text, loc: 1, text: text)
                try store.finish(id, state: "done")
            }
            try add("/Work/Invoices/budget.pdf", kind: .pdf, text: "annual budget review")
            try add("/Personal/Invoices/budget.pdf", kind: .pdf, text: "annual budget review")
            try add("/Work/Reports/budget.pdf", kind: .pdf, text: "annual budget review")
        }
        let searcher = try Searcher(store: store, loadVectors: false)

        let scoped = try searcher.searchDetailed("budget in:Invoices", queryVector: nil,
                                                 filter: SearchFilter(folders: ["/Work"]))
        #expect(scoped.hits.map(\.path) == ["/Work/Invoices/budget.pdf"])

        let disjointSearch = try searcher.searchDetailed("budget ext:png", queryVector: nil,
                                                         filter: SearchFilter(extensions: ["pdf"]))
        #expect(disjointSearch.hits.isEmpty)
        #expect(disjointSearch.totalMatches == 0)
    }

    // MARK: Bug #15 — Windows case-insensitive path lookup keys

    @Test func windowsPathLookupKeysNormalizeCaseAndSeparators() {
        #expect(Crawler.windowsPathKey(#"C:\Users\Alice\Docs\Report.PDF"#)
                == Crawler.windowsPathKey("/c:/users/alice/docs/report.pdf"))
        #expect(Crawler.windowsPathKey(#"C:\Docs\"#) == Crawler.windowsPathKey("c:/docs"))
        #expect(Indexer.windowsPathLookupKey(#"D:\Work\Sub\Notes.TXT"#)
                == Indexer.windowsPathLookupKey("d:/work/sub/notes.txt"))
    }

    // MARK: Bug #16 — IndexStore.compact() post-VACUUM walCheckpointed accuracy

    @Test func compactReportsWalCheckpointedFalseWhenPostCheckpointIsBlocked() throws {
        let dir = folder.appendingPathComponent("bug16-compact")
        let store = try IndexStore(directory: dir)
        let id = try store.insert(Candidate(path: "/work/a.txt", kind: .doc, size: 10, mtime: 1, inode: 1, device: 1))
        try store.addSegment(file: id, kind: .chunk, modality: .text, loc: 1, text: "hello world")
        try store.finish(id, state: "done")

        // Unblocked compact reports walCheckpointed == true.
        let clean = try store.compact(vacuum: true, optimizeFTS: true)
        #expect(clean.vacuumed)
        #expect(clean.walCheckpointed)

        // Hold an active read transaction on a second connection so TRUNCATE checkpoint returns busy != 0.
        let reader = try IndexStore(directory: dir, readOnly: true)
        try reader.db.execute("BEGIN;")
        defer { try? reader.db.execute("COMMIT;") }
        try reader.db.query("SELECT COUNT(*) FROM files") { _ in }

        // Write a new row to populate WAL while the reader holds an older snapshot.
        let id2 = try store.insert(Candidate(path: "/work/b.txt", kind: .doc, size: 20, mtime: 2, inode: 2, device: 1))
        try store.addSegment(file: id2, kind: .chunk, modality: .text, loc: 1, text: "second file")
        try store.finish(id2, state: "done")

        try store.db.execute("PRAGMA busy_timeout = 50;")
        let blocked = try store.compact(vacuum: false, optimizeFTS: false, busyTimeoutMs: nil)
        #expect(!blocked.walCheckpointed)
    }

    // MARK: Bug #17b — GitFiles.list safe.directory=* and IntelNPU.readAllData

    @Test func gitFilesIncludesSafeDirectoryAndListsTrackedAndUnignoredFiles() throws {
        let args = GitFiles.arguments(for: "/tmp/repo", nullDevice: "/dev/null")
        #expect(args.prefix(2) == ["-c", "safe.directory=*"])
        #expect(args.contains("core.fsmonitor=false"))

        guard let git = FileSystem.git else { return }
        let repo = folder.appendingPathComponent("bug17-repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        func runGit(_ arguments: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: git)
            p.arguments = ["-C", repo.path] + arguments
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0)
        }

        try runGit(["init"])
        try "ignored.log\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: false, encoding: .utf8)
        try "print(1)\n".write(to: repo.appendingPathComponent("tracked.swift"), atomically: false, encoding: .utf8)
        try "print(2)\n".write(to: repo.appendingPathComponent("untracked.swift"), atomically: false, encoding: .utf8)
        try "noise\n".write(to: repo.appendingPathComponent("ignored.log"), atomically: false, encoding: .utf8)
        try runGit(["add", "tracked.swift", ".gitignore"])

        let listed = try #require(GitFiles.list(repo.path))
        #expect(listed.contains("tracked.swift"))
        #expect(listed.contains("untracked.swift"))
        #expect(!listed.contains("ignored.log"))
    }

    // MARK: Chunking Integration — Structured Docs, Dense PDFs, Code Context, chunking_v2 Migration

    @Test func indexerWiresStructuredDocBreadcrumbsEmbedPrefixAndVerbatimFTS() throws {
        final class CapturingEmbedder: Embedder {
            let info = WorkerInfo(model: "cap", revision: "4444444", runtime: "test", dtype: "f32",
                                  dim: Vectors.dimension, textOnly: false, loadSeconds: nil)
            var prompts: [String] = []
            func embedTexts(_ texts: [String]) throws -> [[Float]] {
                prompts.append(contentsOf: texts)
                return texts.map(FakeEmbedder.vector(for:))
            }
            func embedImages(_ paths: [String], budget: Int) throws -> [Embedding] { [] }
            func embedAudio(_ paths: [String]) throws -> [Embedding] { [] }
            func close() {}
        }

        let filesDir = folder.appendingPathComponent("chunk-doc")
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)

        var tableRows = ""
        for i in 1...40 {
            tableRows += "| Item \(i) | Quarterly budget allocation for engineering team \(i) | $\(i * 1000) |\n"
        }
        let markdown = """
        ---
        title: Payments Guide
        ---
        # Architecture

        ## Storage Engine

        The storage engine records every settlement transaction cleanly in a durable write-ahead ledger.

        | Entry | Description | Amount |
        | --- | --- | --- |
        \(tableRows)
        """
        let mdURL = filesDir.appendingPathComponent("guide.md")
        try markdown.write(to: mdURL, atomically: false, encoding: .utf8)

        let store = try makeStore("chunk-doc-idx")
        let embedder = CapturingEmbedder()
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { embedder })
        _ = try indexer.sync([filesDir])
        let states = try indexer.run()
        #expect(states["done"] == 1)
        #expect(embedder.prompts.count >= 2)

        // Embedding prompts carry the extracted frontmatter title + heading breadcrumb.
        #expect(embedder.prompts.allSatisfy { $0.hasPrefix("title: Payments Guide > ") })
        #expect(embedder.prompts.contains { $0.contains("Storage Engine") })
        // Continuation table chunk carries column headers via embedPrefix in the embedding prompt...
        let continuationPrompts = embedder.prompts.dropFirst().filter { $0.contains("Item 30") }
        #expect(continuationPrompts.contains { $0.contains("Entry") && $0.contains("Amount") })

        // ...while SQLite FTS stores verbatim chunk text without `title:` or duplicated table header prefix.
        var ftsRows: [String] = []
        try store.db.query("""
            SELECT COALESCE(fts.original, fts.body) FROM fts JOIN segments s ON s.id = fts.rowid
            WHERE s.kind = 'chunk' ORDER BY s.loc
            """) { ftsRows.append($0.text(0) ?? "") }
        #expect(!ftsRows.isEmpty)
        #expect(ftsRows.allSatisfy { !$0.hasPrefix("title: ") })
        if let tailFTS = ftsRows.first(where: { $0.contains("Item 30") }) {
            #expect(!tailFTS.contains("Entry | Description | Amount"))
        }
    }

    @Test func indexerSubChunksDensePDFPageWithout4000CharTruncation() throws {
        final class CapturingEmbedder: Embedder {
            let info = WorkerInfo(model: "cap-pdf", revision: "5555555", runtime: "test", dtype: "f32",
                                  dim: Vectors.dimension, textOnly: false, loadSeconds: nil)
            var prompts: [String] = []
            func embedTexts(_ texts: [String]) throws -> [[Float]] {
                prompts.append(contentsOf: texts)
                return texts.map(FakeEmbedder.vector(for:))
            }
            func embedImages(_ paths: [String], budget: Int) throws -> [Embedding] { [] }
            func embedAudio(_ paths: [String]) throws -> [Embedding] { [] }
            func close() {}
        }

        let filesDir = folder.appendingPathComponent("chunk-pdf")
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)

        // Must exceed `IndexOptions.minPageText` (200 chars) so page 1 is indexed as text, yet stay <= 1,400 chars.
        let shortPage = String(
            repeating: "Page one summarizes ordinary field observations with clear English prose for testing. ",
            count: 4
        )
        #expect(shortPage.count > 250 && shortPage.count <= 1400)
        let fillerSentence = "The hydrological survey recorded seasonal rainfall across every coastal watershed basin. "
        let densePage = String(repeating: fillerSentence, count: 60) + "The rare platypus_tail_token appears at the end."
        #expect(densePage.count > 5000)

        let pdfURL = filesDir.appendingPathComponent("DenseReport.pdf")
        try TextPDF.write([shortPage, densePage], to: pdfURL)

        let store = try makeStore("chunk-pdf-idx")
        let embedder = CapturingEmbedder()
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { embedder })
        _ = try indexer.sync([filesDir])
        let states = try indexer.run()
        #expect(states["done"] == 1)

        // Page 1 remains 1 segment; dense Page 2 splits into multiple `.page` segments all with loc == 2 and vectors.
        var pageLocs: [Int] = []
        var pageVectors = 0
        try store.db.query("""
            SELECT s.loc, s.vec IS NOT NULL FROM segments s JOIN files f ON f.id = s.file
            WHERE f.path = ? AND s.kind = 'page' ORDER BY s.id
            """, [.text(pdfURL.path)]) { row in
            pageLocs.append(Int(row.double(0)))
            if row.int(1) != 0 { pageVectors += 1 }
        }
        #expect(pageLocs.filter { $0 == 1 }.count == 1)
        #expect(pageLocs.filter { $0 == 2 }.count >= 3)
        #expect(pageVectors == pageLocs.count)

        // Tail word past character 4,000 is embedded AND searchable in FTS on page 2.
        #expect(embedder.prompts.contains { $0.contains("platypus_tail_token") })
        var foundPages: [Int] = []
        try store.db.query("""
            SELECT s.loc FROM fts JOIN segments s ON s.id = fts.rowid WHERE fts MATCH '"platypus_tail_token"'
            """) { foundPages.append(Int($0.double(0))) }
        #expect(foundPages == [2])
    }

    @Test func indexerEmbedsCodePieceContextWhileStoringVerbatimText() throws {
        final class CapturingEmbedder: Embedder {
            let info = WorkerInfo(model: "cap-code", revision: "6666666", runtime: "test", dtype: "f32",
                                  dim: Vectors.dimension, textOnly: false, loadSeconds: nil)
            var prompts: [String] = []
            func embedTexts(_ texts: [String]) throws -> [[Float]] {
                prompts.append(contentsOf: texts)
                return texts.map(FakeEmbedder.vector(for:))
            }
            func embedImages(_ paths: [String], budget: Int) throws -> [Embedding] { [] }
            func embedAudio(_ paths: [String]) throws -> [Embedding] { [] }
            func close() {}
        }

        let filesDir = folder.appendingPathComponent("chunk-code")
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)

        var methods = ""
        for i in 1...12 {
            methods += """

                /// Processes ledger batch number \(i) and validates checksums for settlement reconciliation.
                func reconcileBatch\(i)(items: [String]) -> Int {
                    let filtered = items.filter { !$0.isEmpty && $0.count > \(i) }
                    let summary = "Reconciling batch \(i) with \\(filtered.count) validated settlement entries"
                    return summary.count + filtered.count
                }
            """
        }
        let swiftSource = """
        import Foundation

        final class SettlementEngine {
        \(methods)
        }
        """
        let swiftURL = filesDir.appendingPathComponent("SettlementEngine.swift")
        try swiftSource.write(to: swiftURL, atomically: false, encoding: .utf8)

        let store = try makeStore("chunk-code-idx")
        var options = IndexOptions()
        options.code = true
        let embedder = CapturingEmbedder()
        let indexer = try Indexer(store: store, options: options, makeEmbedder: { embedder })
        _ = try indexer.sync([filesDir])
        let states = try indexer.run()
        #expect(states["done"] == 1)

        // Later stretches inside `SettlementEngine` embed with `" — SettlementEngine"` in the prompt title.
        #expect(embedder.prompts.count >= 2)
        #expect(embedder.prompts.contains { $0.contains(" — SettlementEngine | text: ") })

        // SQLite FTS stores verbatim code lines without prompt titles or `" — "`.
        var ftsRows: [String] = []
        try store.db.query("""
            SELECT COALESCE(fts.original, fts.body) FROM fts JOIN segments s ON s.id = fts.rowid
            WHERE s.kind = 'lines'
            """) { ftsRows.append($0.text(0) ?? "") }
        #expect(!ftsRows.isEmpty)
        #expect(ftsRows.allSatisfy { !$0.hasPrefix("title: ") })
    }

    @Test func chunkingV2MigrationRequeuesDocsAndDensePDFsOnceWithNPUThreshold() throws {
        let store = try makeStore("chunking-v2-migration")
        // Fresh store seeds `chunking_v2 = "1"` so `readAgainOnce()` does nothing.
        #expect(try store.meta("chunking_v2") == "1")
        #expect(try store.readAgainOnce() == 0)

        func insertDone(_ path: String, kind: FileKind, state: String = "done",
                        segKind: SegmentKind? = nil, text: String? = nil, inode: UInt64) throws -> Int64 {
            let id = try store.insert(Candidate(path: path, kind: kind, size: 100, mtime: 100, inode: inode, device: 1))
            if let segKind {
                try store.addSegment(file: id, kind: segKind, modality: .text, loc: 1, text: text,
                                     vector: FakeEmbedder.vector(for: path))
            }
            try store.finish(id, state: state)
            return id
        }

        _ = try insertDone("/a/done.md", kind: .doc, state: "done", segKind: .chunk, text: "short doc", inode: 1)
        _ = try insertDone("/a/partial.txt", kind: .doc, state: "partial", segKind: .chunk, text: "part one", inode: 2)
        _ = try insertDone("/a/dense.pdf", kind: .pdf, state: "done", segKind: .page,
                           text: String(repeating: "a", count: 1600), inode: 3)
        _ = try insertDone("/a/medium.pdf", kind: .pdf, state: "done", segKind: .page,
                           text: String(repeating: "b", count: 1100), inode: 4)
        _ = try insertDone("/a/short.pdf", kind: .pdf, state: "done", segKind: .page,
                           text: String(repeating: "c", count: 500), inode: 5)
        _ = try insertDone("/a/photo.jpg", kind: .image, state: "done", segKind: .image, text: nil, inode: 6)
        _ = try insertDone("/a/clip.mp4", kind: .video, state: "done", segKind: .frame, text: nil, inode: 7)

        // Simulate pre-v2 index on llama.cpp (threshold > 1400): requeues done doc, partial doc, and dense PDF only.
        try store.setMeta("chunking_v2", nil)
        try store.setMeta("scans_ocr", "1")
        try store.setMeta("pictures_drawn", "1")
        try store.setMeta("vector_source", "google/embeddinggemma-2@abc llama.cpp-vectors1 f16")

        let requeued = try store.readAgainOnce()
        #expect(requeued == 3)
        #expect(try store.meta("chunking_v2") == "1")
        let pendingPaths = Set(try store.pending(limit: nil).map(\.path))
        #expect(pendingPaths == ["/a/done.md", "/a/partial.txt", "/a/dense.pdf"])

        // Idempotent on second call.
        #expect(try store.readAgainOnce() == 0)

        // Under OpenVINO Intel NPU (`vector_source` contains `"openvino-intel-npu"`), threshold is > 900 chars,
        // so `medium.pdf` (1,100 chars) is also requeued while `short.pdf`, `photo.jpg`, and `clip.mp4` stay done.
        try store.setMeta("chunking_v2", nil)
        try store.setMeta("vector_source", "google/embeddinggemma-2@abc openvino-intel-npu-v2 ov-int8+fp32")
        let npuRequeued = try store.readAgainOnce()
        #expect(npuRequeued == 1)
        let pendingAfterNPU = Set(try store.pending(limit: nil).map(\.path))
        #expect(pendingAfterNPU == ["/a/done.md", "/a/partial.txt", "/a/dense.pdf", "/a/medium.pdf"])
    }
}
