import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum IndexerError: Error, CustomStringConvertible {
    case fingerprintMismatch(index: String, now: String)

    public var description: String {
        switch self {
        case .fingerprintMismatch(let index, let now):
            "this index was built with different settings or model:\n  index: \(index)\n  now:   \(now)\n"
                + "re-run with --reindex (vectors from different settings can't be compared)"
        }
    }
}

/// Keeps the index in step with the chosen folders, then extracts and embeds whatever is pending.
///
/// Model work goes to an `Embedder` (made on first use, freed by `closeWorker`). Extraction (ImageIO, Vision, PDFKit,
/// AVFoundation) runs on a second thread one batch ahead, so reading files and embedding them overlap (see `run`).
public final class Indexer {
    public struct SyncSummary: Sendable {
        public var added = 0, changed = 0, moved = 0, removed = 0, unchanged = 0
        public var crawl: CrawlReport
        /// Files this sync queued for embedding (new or changed), so a watcher can index exactly those first.
        public var queued: [Int64] = []
    }

    public struct Event: Sendable {
        public let done: Int
        public let total: Int
        public let path: String
        public let kind: FileKind
        public let state: String
        public let seconds: Double
        public let note: String?
    }

    let store: IndexStore
    let options: IndexOptions
    private let makeEmbedder: () throws -> any Embedder
    private var worker: (any Embedder)?
    private let scratch: URL

    /// When set, an index built with another model or other settings is emptied and embedded again (the app: a new
    /// version may bring a new model), and this hears about it. When nil, indexing stops with `fingerprintMismatch`.
    public var resetOnModelChange: ((_ indexed: String, _ now: String) -> Void)?

    /// Called when the worker fails with a `WorkerError` and must be discarded and recreated (e.g. so `SharedEmbedder`
    /// resets its dead instance without normal `closeWorker()`/`finish()` tearing down a sibling indexer's worker).
    public var onWorkerFailure: (() -> Void)? = nil

    /// The vector source of the embedders `makeEmbedder` makes, when it's known without starting one (llama.cpp's is):
    /// then `checkModel()` can notice a new model before anything needs embedding.
    public var embedderSource: String?
    /// The index folder, where what indexing costs on this Mac is kept (`MeasuredCosts`) for estimates. Unset: nothing
    /// is kept.
    public var costsFolder: URL?
    private var measured = MeasuredCosts()

    private struct StopRequested: Error {}
    private struct ModelResetDuringLongFile: Error {}

    public init(store: IndexStore, options: IndexOptions, makeEmbedder: @escaping () throws -> any Embedder) throws {
        self.store = store
        self.options = options
        self.makeEmbedder = makeEmbedder
        // One folder per process ($TMPDIR/DigUp-<pid>, which the helper clears up after a process that died), and one
        // in it per indexer: the helper runs two (the main index and the code index), and each clears its own away.
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUp-\(ProcessInfo.processInfo.processIdentifier)")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    deinit {
        worker?.close()
        cleanupScratch()
    }

    /// Frees the embedding model (about 1 GB) until the next file needs it.
    public func closeWorker() {
        worker?.close()
        worker = nil
    }

    /// Closes the worker and notifies `onWorkerFailure` after a `WorkerError` so a shared wrapper drops the dead worker.
    private func invalidateWorkerAfterFailure() {
        closeWorker()
        onWorkerFailure?()
    }

    /// Stops the worker and removes the scratch folder, for a process that's about to exit (deinit won't run then).
    public func finish() {
        closeWorker()
        cleanupScratch()
    }

    private func cleanupScratch() {
        try? FileManager.default.removeItem(at: scratch)
        // Atomically remove the $TMPDIR/DigUp-<pid> parent if it is now empty (harmlessly fails if another Indexer in
        // this process still holds a sibling UUID folder).
        let parent = scratch.deletingLastPathComponent()
        #if os(Windows)
        let native = parent.path.replacingOccurrences(of: "/", with: "\\")
        _ = native.withCString(encodedAs: UTF16.self) { RemoveDirectoryW($0) }
        #else
        _ = rmdir(parent.path)
        #endif
    }

    public var workerIsRunning: Bool { worker != nil }

    // MARK: Sync

    /// Normalizes a path into a reconciliation lookup key (case-folded on Windows, exact on POSIX).
    static func pathLookupKey(_ path: String) -> String {
        #if os(Windows)
        return windowsPathLookupKey(path)
        #else
        return FolderSelection.normalizedPath(path)
        #endif
    }

    /// Windows path lookup key helper (exposed internally for cross-platform unit tests).
    static func windowsPathLookupKey(_ path: String) -> String {
        FolderSelection.normalizeWindowsPath(path).lowercased()
    }

    /// Crawls `roots` and reconciles the index: new files are queued, changed ones re-queued, moved ones re-pathed
    /// (no re-embedding), and files that are gone or newly excluded are removed.
    public func sync(_ roots: [URL], progress: ((CrawlProgress) -> Void)? = nil) throws -> SyncSummary {
        // Capture both given and resolved paths BEFORE crawling so a symlinked root (e.g. ~/Drive → /Volumes/Drive)
        // that vanishes mid-crawl still protects its stored real-path rows from deletion.
        let rootSpellings: [(path: String, real: String)] = roots.map { url in
            let path = FolderSelection.normalizedPath(url.standardizedFileURL.path)
            let real = FolderSelection.normalizedPath(FolderSelection.realPath(path))
            return (path, real)
        }
        let crawl = Crawler.crawl(roots, options: options, progress: progress)
        let existing = try store.files(under: roots.map { $0.standardizedFileURL.path })
        var byPath: [String: FileRecord] = [:]
        var byInode: [String: FileRecord] = [:]
        for file in existing {
            byPath[Self.pathLookupKey(file.path)] = file
            if file.inode != 0 {
                byInode["\(file.device):\(file.inode)"] = file
            }
        }
        let seen = Set(crawl.candidates.map { Self.pathLookupKey($0.path) })
        var movedFrom = Set<String>()
        var summary = SyncSummary(crawl: crawl)
        // Protect rows under any root that vanished or cannot be listed, plus any subfolder that errored during crawl.
        var protectedFolders = Set<String>()
        for entry in rootSpellings {
            if !FileManager.default.fileExists(atPath: entry.path)
                || !Crawler.canList(URL(fileURLWithPath: entry.path)) {
                protectedFolders.insert(entry.path)
                protectedFolders.insert(entry.real)
            }
        }
        for folder in crawl.unreadableFolders {
            let norm = FolderSelection.normalizedPath(folder)
            protectedFolders.insert(norm)
            protectedFolders.insert(FolderSelection.normalizedPath(FolderSelection.realPath(norm)))
        }
        try store.db.transaction {
            for file in crawl.candidates {
                let key = Self.pathLookupKey(file.path)
                if let row = byPath[key] {
                    if row.size != file.size || abs(row.mtime - file.mtime) > 0.001 || row.kind != file.kind {
                        try store.requeue(row.id, as: file)
                        summary.changed += 1
                        summary.queued.append(row.id)
                    } else {
                        summary.unchanged += 1
                    }
                } else if file.inode != 0,
                          let row = byInode["\(file.device):\(file.inode)"],
                          !seen.contains(Self.pathLookupKey(row.path)),
                          !movedFrom.contains(Self.pathLookupKey(row.path)),
                          row.kind == file.kind,
                          row.size == file.size,
                          abs(row.mtime - file.mtime) < 0.001 {
                    try store.move(row.id, to: file.path)
                    movedFrom.insert(Self.pathLookupKey(row.path))
                    summary.moved += 1
                } else {
                    summary.queued.append(try store.insert(file))
                    summary.added += 1
                }
            }
            for row in existing where !seen.contains(Self.pathLookupKey(row.path))
                && !movedFrom.contains(Self.pathLookupKey(row.path))
                && !protectedFolders.contains(where: { FolderSelection.samePath(row.path, $0) || FolderSelection.isInside(row.path, $0) }) {
                try store.delete(row.id)
                summary.removed += 1
            }
        }
        return summary
    }

    // MARK: Run

    /// Processes pending files, screenshots first, newest first (`only`: just these files). Long PDFs and documents get
    /// their first step (`IndexOptions.pdfStep` pages, `docStep` chunks) and stay `partial` for `finishLongFiles`.
    /// Per-file problems are recorded on the file; a dead worker or a settings mismatch stops the run (pending files stay
    /// pending, so the next run resumes). `shouldStop` is asked between batches: pausing, or new files that should go
    /// first.
    @discardableResult
    public func run(limit: Int? = nil, only ids: Set<Int64>? = nil, shouldStop: () -> Bool = { false },
                    onStart: (FileRecord) -> Void = { _ in },
                    onEvent: (Event) -> Void = { _ in }) throws -> [String: Int] {
        let queue = try store.pending(limit: limit, only: ids)
        var states: [String: Int] = [:]
        var done = 0
        let jobs = Self.batches(queue, firstSingle: worker == nil).map { Job(files: $0) }
        try process(jobs, shouldStop: shouldStop, onStart: onStart) { _, job, results, seconds in
            for (offset, file) in job.files.enumerated() {
                let (state, note) = results[offset]
                states[state, default: 0] += 1
                onEvent(Event(done: done + offset + 1, total: queue.count, path: file.path, kind: file.kind,
                              state: state, seconds: seconds, note: note))
            }
            done += job.files.count
        }
        return states
    }

    /// One step of the later pass: how far it has got (`done` of the `total` pages and chunks it set out to read, in
    /// `files` files), and the file it just read more of.
    public struct Step: Sendable {
        public let done: Int
        public let total: Int
        public let files: Int        // long files not finished yet, this one included until its last step
        public let path: String
        public let kind: FileKind
        public let state: String     // "partial" until the file's last step, then "done"
        public let seconds: Double
        public let note: String?
    }

    /// The later pass: reads the rest of long PDFs and documents (`partial` after their first step), in indexing order,
    /// a step at a time. Each step is saved as one transaction, so stopping between steps (pausing, new files going
    /// first) loses nothing, and the next pass goes on from there. It runs once nothing is pending: a book's last
    /// pages matter less than everything else's first ones, and they take a while (0.04–0.2 s a page, 2026-10-09).
    @discardableResult
    public func finishLongFiles(shouldStop: () -> Bool = { false },
                                onStart: (FileRecord) -> Void = { _ in },
                                onStep: (Step) -> Void = { _ in }) throws
        -> [String: Int] {
        // If model/settings already changed and we know `embedderSource`, reset before reading any later step so we
        // never commit pages 31..60 onto a wiped DB.
        if let embedderSource, try adopt("\(embedderSource) | \(options.fingerprint)") {
            return [:]
        }
        let unfinished = try store.unfinished()
        guard !unfinished.isEmpty else { return [:] }

        var ahead: (fileID: Int64, step: Range<Int>, batch: PendingBatch)?
        func dropAhead() {
            guard let pending = ahead else { return }
            ahead = nil
            pending.batch.cancel()
            let discarded = pending.batch.wait()
            if discarded.createdFolder {
                try? FileManager.default.removeItem(at: discarded.folder)
            }
        }
        defer {
            dropAhead()
            flushMeasuredCosts()
        }

        // Compute initial unit estimate across all unfinished files; grows smoothly if a file's `read_end` was
        // underestimated (e.g. schema-4 char heuristic).
        var filePlans: [(file: FileRecord, start: Int, end: Int, size: Int)] = []
        var totalUnits = 0
        for file in unfinished {
            let info = try store.info(of: file.id)
            let size = file.kind == .pdf ? options.pdfStep : options.docStep
            let start = try info["read_to"].flatMap(Int.init) ?? store.lastPlace(of: file.id) ?? 0
            let defaultEnd = start + size
            let end = max(info["read_end"].flatMap(Int.init) ?? defaultEnd, start + 1)
            filePlans.append((file, start, end, size))
            totalUnits += max(0, end - start)
        }

        var remainingFiles = filePlans.count
        var doneUnits = 0
        var states: [String: Int] = [:]

        // Cache extracted document chunks across consecutive steps of the same `.doc` file (O(N) instead of O(N²)).
        var cachedDoc: CachedDoc?

        for (planIndex, plan) in filePlans.enumerated() {
            if cachedDoc?.id != plan.file.id { cachedDoc = nil }
            var start = plan.start
            var plannedEnd = plan.end
            let file = plan.file
            let size = plan.size

            while !shouldStop() {
                let step = start..<(start + size)
                let started = Date()
                onStart(file)

                let prepared: Prepared
                if let pending = ahead, pending.fileID == file.id, pending.step == step {
                    ahead = nil
                    prepared = pending.batch.wait()
                } else {
                    dropAhead()
                    if file.kind == .doc {
                        jobsPrepared += 1
                        let folder = scratch.appendingPathComponent("batch-\(jobsPrepared)")
                        prepared = Self.prepareLongDocStep(file, step: step, options: options, into: folder,
                                                           cache: cachedDoc, cancel: nil, tracker: activeTracker)
                    } else {
                        prepared = prepare(Job(files: [file], step: step)).wait()
                    }
                }
                if let extracted = prepared.cachedDoc { cachedDoc = extracted }
                defer {
                    if prepared.createdFolder {
                        try? FileManager.default.removeItem(at: prepared.folder)
                    }
                }

                // Overlap preparing the next PDF step (or the next unfinished file's first step) with embedding this
                // step on the worker. Subsequent steps of an already-cached `.doc` are O(1) memory slices, so skip
                // background dispatch for them.
                if !shouldStop() {
                    let nextStepStart = start + size
                    if nextStepStart < plannedEnd {
                        if file.kind == .pdf {
                            let nextStep = nextStepStart..<(nextStepStart + size)
                            ahead = (file.id, nextStep, prepare(Job(files: [file], step: nextStep)))
                        }
                    } else if planIndex + 1 < filePlans.count {
                        let nextPlan = filePlans[planIndex + 1]
                        let nextStep = nextPlan.start..<(nextPlan.start + nextPlan.size)
                        if nextPlan.file.kind == .doc {
                            ahead = (nextPlan.file.id, nextStep, prepareLongDoc(nextPlan.file, step: nextStep))
                        } else {
                            ahead = (nextPlan.file.id, nextStep, prepare(Job(files: [nextPlan.file], step: nextStep)))
                        }
                    }
                }

                let modelWasRunning = worker != nil
                let results: [(String, String?)]
                do {
                    results = try autoreleasepool {
                        try commit(prepared, shouldStop: shouldStop, abortOnReset: true)
                    }
                } catch is ModelResetDuringLongFile {
                    return states
                } catch is StopRequested {
                    return states
                }

                let seconds = Date().timeIntervalSince(started)
                if modelWasRunning { measure(prepared, results: results, seconds: seconds) }

                let (state, note) = results[0]
                let updatedInfo = (try? store.info(of: file.id)) ?? [:]
                let nextStart = updatedInfo["read_to"].flatMap(Int.init)
                let nextEnd = updatedInfo["read_end"].flatMap(Int.init)
                if let nextEnd, nextEnd > plannedEnd {
                    totalUnits += nextEnd - plannedEnd
                    plannedEnd = nextEnd
                }
                let advanced: Int
                if state != "partial" {
                    advanced = max(0, plannedEnd - start)
                } else if let nextStart, nextStart > start {
                    advanced = nextStart - start
                } else {
                    advanced = step.count
                }
                doneUnits = min(totalUnits, doneUnits + advanced)
                if state != "partial" {
                    remainingFiles = max(0, remainingFiles - 1)
                    states[state, default: 0] += 1
                }
                onStep(Step(done: doneUnits, total: totalUnits, files: remainingFiles, path: file.path, kind: file.kind,
                            state: state, seconds: seconds, note: note))

                guard state == "partial" else { break }
                guard let nextStart, nextStart > start else { break }
                start = nextStart
                if let nextEnd { plannedEnd = max(nextEnd, start + 1) } else { plannedEnd = start + size }
            }
            if shouldStop() { break }
        }
        return states
    }

    struct CachedDoc: Sendable {
        let id: Int64
        let title: String?
        let chunks: [DocChunk]
        let characters: Int
    }

    private static func characterCount(of document: ExtractedDocument) -> Int {
        document.blocks.reduce(0) { total, block in
            switch block {
            case .heading(_, let text), .paragraph(let text), .codeBlock(_, let text), .listItem(let text):
                return total + text.count
            case .sectionBreak(let title):
                return total + title.count
            case .table(let headers, let rows):
                let headerCount = headers.reduce(0) { $0 + $1.count }
                let rowCount = rows.reduce(0) { sum, row in sum + row.reduce(0) { $0 + $1.count } }
                return total + headerCount + rowCount
            }
        }
    }

    private func prepareLongDoc(_ file: FileRecord, step: Range<Int>) -> PendingBatch {
        let pending = PendingBatch()
        jobsPrepared += 1
        let (options, folder, cancel, tracker) = (options, scratch.appendingPathComponent("batch-\(jobsPrepared)"),
                                                  pending.cancelToken, activeTracker)
        preparing.async {
            pending.fulfill(Self.prepareLongDocStep(file, step: step, options: options, into: folder,
                                                    cache: nil, cancel: cancel, tracker: tracker))
        }
        return pending
    }

    /// Prepares one chunk step of a long `.doc`, extracting and chunking the file at most once per `finishLongFiles` pass.
    private static func prepareLongDocStep(_ file: FileRecord, step: Range<Int>, options: IndexOptions, into folder: URL,
                                           cache: CachedDoc?, cancel: CancelToken?,
                                           tracker: ActiveTracker? = nil) -> Prepared {
        var prepared = Prepared(batch: [file], step: step, folder: folder)
        if cancel?.isCancelled == true { return prepared }
        Self.startReading(file.path, tracker: tracker)
        defer { Self.clearReading(tracker: tracker) }
        do {
            let extracted: CachedDoc
            if let existing = cache, existing.id == file.id {
                extracted = existing
            } else {
                let document = try DocExtractor.extract(of: URL(fileURLWithPath: file.path))
                let chunks = TextChunker.chunk(document, limit: options.maxChunks + 1)
                extracted = CachedDoc(id: file.id, title: document.title, chunks: chunks,
                                      characters: characterCount(of: document))
            }
            prepared.cachedDoc = extracted
            let read = step.clamped(to: 0..<min(extracted.chunks.count, options.maxChunks))
            prepared.payload = .docs([ReadyDoc(slot: 0, title: extracted.title, chunks: Array(extracted.chunks[read]),
                                               read: read, total: extracted.chunks.count,
                                               characters: extracted.characters)])
        } catch let error as ExtractError {
            if case .leftOut = error {
                prepared.outcomes[0] = Outcome(state: "skipped", detail: "\(error)")
            } else {
                prepared.outcomes[0] = Outcome(state: "failed", detail: "\(error)")
            }
            prepared.payload = .nothing
        } catch {
            prepared.outcomes[0] = Outcome(state: "failed", detail: "\(error)")
            prepared.payload = .nothing
        }
        return prepared
    }

    private func flushMeasuredCosts() {
        if let costsFolder, !measured.tallies.isEmpty {
            MeasuredCosts.merge(measured, into: costsFolder)
            measured = MeasuredCosts()
        }
    }

    /// Runs `jobs` in order until `shouldStop` (asked between jobs), passing each one's results to `committed` (with
    /// its place in `jobs`). Jobs that `skip` turns down when their turn comes are left out.
    ///
    /// Two stages overlap: while the model embeds one job, the next one is read and decoded on another thread
    /// (images scaled, screenshots OCR'd, PDF pages rendered, audio and video decoded). OCR alone is ~0.24 s per Retina
    /// screenshot, about as long as embedding it.
    private func process(_ jobs: [Job], shouldStop: () -> Bool,
                         onStart: (FileRecord) -> Void = { _ in },
                         committed: (Int, Job, [(String, String?)], Double) -> Void,
                         skip: (Job) -> Bool = { _ in false }) throws {
        var ahead: (index: Int, batch: PendingBatch)?
        func cleanup(_ prepared: Prepared) {
            if prepared.createdFolder {
                try? FileManager.default.removeItem(at: prepared.folder)
            }
        }
        defer {
            // A job prepared for a run that stopped early: cancel it so pending work aborts fast, then clean its folder.
            if let ahead {
                ahead.batch.cancel()
                cleanup(ahead.batch.wait())
            }
            flushMeasuredCosts()
        }
        for (index, job) in jobs.enumerated() {
            guard !shouldStop() else { break }
            if skip(job) {
                if let pending = ahead, pending.index == index {
                    pending.batch.cancel()
                    cleanup(pending.batch.wait())
                    ahead = nil
                }
                continue
            }
            let started = Date()
            if let first = job.files.first { onStart(first) }
            let currentBatch: PendingBatch
            if let pending = ahead, pending.index == index {
                currentBatch = pending.batch
                ahead = nil
            } else {
                if let pending = ahead {
                    pending.batch.cancel()
                    cleanup(pending.batch.wait())
                    ahead = nil
                }
                currentBatch = prepare(job)
            }
            let prepared = currentBatch.wait()
            defer { cleanup(prepared) }
            // Prefetch the next non-skipped job while this one commits.
            if let nextIndex = ((index + 1)..<jobs.count).first(where: { !skip(jobs[$0]) }) {
                ahead = (nextIndex, prepare(jobs[nextIndex]))
            }
            // The helper's and the CLI's main thread has no run loop to drain what Foundation autoreleases while a job
            // commits: without a pool per job it all stayed until the process exited (~30 KB a text chunk).
            let modelWasRunning = worker != nil
            let results: [(String, String?)]
            do {
                results = try autoreleasepool { try commit(prepared, shouldStop: shouldStop) }
            } catch is StopRequested {
                break
            }
            let seconds = Date().timeIntervalSince(started)
            if modelWasRunning { measure(prepared, results: results, seconds: seconds) }   // else it's seconds of the model starting
            committed(index, job, results, seconds / Double(job.files.count))
        }
    }

    /// What a job actually embedded and how long it took (its reading and its model's work, which overlap), for
    /// `MeasuredCosts`. Skipped and failed jobs (or 0-unit silent media) are left out so they don't skew estimates.
    private func measure(_ prepared: Prepared, results: [(String, String?)], seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        switch prepared.payload {
        case .images(let screenshot, let ready):
            let doneCount = ready.filter { $0.slot < results.count && results[$0.slot].0 == "done" }.count
            if doneCount > 0 {
                measured.add(screenshot ? "screenshot" : "image", units: Double(doneCount), seconds: seconds)
            }
        case .pdf(let pages, _, _, _):
            guard let state = results.first?.0, state == "done" || state == "partial", !pages.isEmpty else { return }
            let embedded = pages.filter { $0.imagePath != nil || $0.garbled != nil || SearchText.hasProse($0.text) }.count
            if embedded > 0 { measured.add("pdfPage", units: Double(pages.count), seconds: seconds) }
        case .docs(let ready):
            // Chunks with a vector: a data dump's go to keyword search only and take next to nothing, which isn't
            // what a chunk of prose costs (the estimate can't tell them apart from a file's size).
            var worded = 0
            for entry in ready where entry.slot < results.count {
                let state = results[entry.slot].0
                if state == "done" || state == "partial" {
                    worded += entry.chunks.filter { SearchText.hasProse($0.text) }.count
                }
            }
            if worded > 0 { measured.add("docChunk", units: Double(worded), seconds: seconds) }
        case .audio(let pieces, let duration):
            guard results.first?.0 == "done", !pieces.isEmpty, duration > 0 else { return }
            measured.add("audioSecond", units: duration, seconds: seconds)
        case .video(let frames, let sound, let duration):
            guard results.first?.0 == "done", (!frames.isEmpty || !sound.isEmpty), duration > 0 else { return }
            measured.add("videoSecond", units: duration, seconds: seconds)
        case .codes(let ready):
            var worded = 0
            for entry in ready where entry.slot < results.count && results[entry.slot].0 == "done" {
                worded += entry.file.pieces.filter { SearchText.hasWords($0.text) }.count
            }
            if worded > 0 { measured.add("codeStretch", units: Double(worded), seconds: seconds) }
        case .nothing: break
        }
    }

    /// Files read and embedded together (images 8 at a time, small docs/code up to 16 at a time, larger files one by
    /// one), or one step of a long file (`step`: the pages of a PDF or the chunks of a document to read, from 0).
    struct Job: Sendable {
        let files: [FileRecord]
        var step: Range<Int>?
    }

    private static let smallTextBatchMaxFiles = 16
    private static let smallTextBatchMaxFileBytes: Int64 = 16 * 1024
    private static let smallTextBatchMaxTotalBytes: Int64 = 48 * 1024

    /// Images and screenshots go to the model 8 at a time; consecutive small `.doc`/`.code` files batch up to 16
    /// files (~48 KB) per RPC & transaction once the model is warm; other files run one by one.
    static func batches(_ queue: [FileRecord], firstSingle: Bool = false) -> [[FileRecord]] {
        var batches: [[FileRecord]] = []
        var index = 0
        while index < queue.count {
            let first = queue[index]
            var batch = [first]
            if first.kind == .image || first.kind == .screenshot {
                while index + batch.count < queue.count, batch.count < 8,
                      queue[index + batch.count].kind == first.kind {
                    batch.append(queue[index + batch.count])
                }
            } else if (first.kind == .doc || first.kind == .code),
                      !(firstSingle && index == 0),
                      first.size >= 0, first.size <= smallTextBatchMaxFileBytes {
                var totalBytes = first.size
                while index + batch.count < queue.count, batch.count < smallTextBatchMaxFiles {
                    let candidate = queue[index + batch.count]
                    guard candidate.kind == first.kind,
                          candidate.size >= 0,
                          candidate.size <= smallTextBatchMaxFileBytes,
                          totalBytes + candidate.size <= smallTextBatchMaxTotalBytes else { break }
                    batch.append(candidate)
                    totalBytes += candidate.size
                }
            }
            batches.append(batch)
            index += batch.count
        }
        return batches
    }

    /// Compares the index with the current model and settings (`embedderSource`), without starting the model; a
    /// change empties the index (see `resetOnModelChange`) or throws `fingerprintMismatch`. Without a known source the
    /// check waits for the first file to embed.
    public func checkModel() throws {
        guard let embedderSource else { return }
        _ = try adopt("\(embedderSource) | \(options.fingerprint)")
    }

    /// Checks whether the index fingerprint matches `fingerprint`. Returns `true` if `store.resetAll()` ran.
    @discardableResult
    private func adopt(_ fingerprint: String) throws -> Bool {
        guard let indexed = try store.meta("fingerprint"), indexed != fingerprint else { return false }
        guard let resetOnModelChange else { throw IndexerError.fingerprintMismatch(index: indexed, now: fingerprint) }
        // Everything is queued again: a run that's under way goes on with its batch, and later runs take the rest.
        try store.resetAll()
        resetOnModelChange(indexed, fingerprint)
        return true
    }

    private func fullWorker(abortOnReset: Bool = false) throws -> any Embedder {
        if let worker { return worker }
        let started = try makeEmbedder()
        let fingerprint = "\(started.info.vectorSource) | \(options.fingerprint)"
        let didReset: Bool
        do {
            didReset = try adopt(fingerprint)
        } catch {
            started.close()
            throw error
        }
        try store.setMeta("fingerprint", fingerprint)
        try store.setMeta("vector_source", started.info.vectorSource)
        worker = started
        if didReset && abortOnReset {
            throw ModelResetDuringLongFile()
        }
        return started
    }

    // MARK: Prepare (any thread: files only, no database, no model)

    /// A job read from disk and decoded, ready for the model. Its scratch files live in `folder` when `createdFolder`.
    struct Prepared: Sendable {
        let batch: [FileRecord]
        let step: Range<Int>?                // a long file's later step (`Job.step`)
        let folder: URL
        var createdFolder = false
        var outcomes: [Int: Outcome] = [:]   // files already settled (skipped or failed while reading)
        var payload = Payload.nothing
        var cachedDoc: CachedDoc?
    }

    struct Outcome: Sendable {
        let state: String
        let detail: String?
    }

    struct ReadyDoc: Sendable {
        let slot: Int
        let title: String?
        let chunks: [DocChunk]
        let read: Range<Int>
        let total: Int
        let characters: Int
    }

    struct ReadyCode: Sendable {
        let slot: Int
        let file: CodeExtractor.File
    }

    enum Payload: Sendable {
        case nothing
        case images(screenshot: Bool, ready: [ReadyImage])
        /// `read`: the pages read (from 0) of the PDF's `total`.
        case pdf(pages: [PDFExtractor.Page], read: Range<Int>, total: Int, title: String?)
        /// One or more extracted documents ready to embed together.
        case docs([ReadyDoc])
        case audio(pieces: [MediaPiece], duration: Double)
        case video(frames: [MediaPiece], sound: [MediaPiece], duration: Double)
        /// One or more extracted code files ready to embed together.
        case codes([ReadyCode])
    }

    struct ReadyImage: Sendable {
        let slot: Int
        let image: ImageExtractor.Prepared
        let ocr: String
    }

    final class CancelToken: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() { lock.withLock { cancelled = true } }
        var isCancelled: Bool { lock.withLock { cancelled } }
    }

    /// A batch being prepared on the preparation queue.
    final class PendingBatch: @unchecked Sendable {
        private let ready = DispatchSemaphore(value: 0)
        private var value: Prepared?
        let cancelToken = CancelToken()

        func cancel() { cancelToken.cancel() }

        fileprivate func fulfill(_ prepared: Prepared) {
            value = prepared
            ready.signal()
        }

        /// Blocks until it's ready. Call once.
        func wait() -> Prepared {
            ready.wait()
            return value!
        }
    }

    private let preparing = DispatchQueue(label: "DigUp.prepare", qos: .utility)
    private var jobsPrepared = 0   // names the scratch folders

    struct ActivePhase: Sendable {
        let path: String
        let since: Date
        let baselineFootprint: UInt64?
        let owner: ObjectIdentifier?
    }

    /// Per-instance active reading/committing state guarded by `readingLock` so `@Sendable` prefetch closures can
    /// update their owning `Indexer`'s state without capturing non-`Sendable` `Indexer` or creating a retain cycle.
    final class ActiveTracker: @unchecked Sendable {
        var reading: ActivePhase?
        var committing: ActivePhase?
    }

    private let activeTracker = ActiveTracker()

    /// The file being read (extracted) right now, and since when: for a watchdog. Apple's frameworks have run away on
    /// some files (PDF text extraction growing by gigabytes a minute, never returning), and nothing stops them from
    /// outside but ending the process, so it has to know which file that was. One value for the whole process, since
    /// files are read one at a time.
    public static var nowReading: (path: String, since: Date)? {
        readingLock.withLock { reading.map { ($0.path, $0.since) } }
    }
    /// The process + child worker memory footprint captured when `startReading` began extracting the current file.
    /// Exposed for `Watchdog` so OOM attribution compares against the pre-extraction baseline instead of a delayed poll.
    public static var readingBaselineFootprint: UInt64? {
        readingLock.withLock { reading?.baselineFootprint }
    }
    /// Atomic snapshot of the currently reading file, its start timestamp, and its captured pre-extraction baseline.
    public static var readingState: (path: String, since: Date, baselineFootprint: UInt64?)? {
        readingLock.withLock { reading.map { ($0.path, $0.since, $0.baselineFootprint) } }
    }
    /// The file currently being embedded and committed to SQLite, and since when.
    public static var nowCommitting: (path: String, since: Date)? {
        readingLock.withLock { committing.map { ($0.path, $0.since) } }
    }

    private static func resolveActiveFile(committing c: ActivePhase?, reading r: ActivePhase?) -> (path: String, since: Date)? {
        switch (c, r) {
        case (nil, nil): return nil
        case (let c?, nil): return (c.path, c.since)
        case (nil, let r?): return (r.path, r.since)
        case (let c?, let r?):
            if let current = Self.totalProcessFootprint(),
               let rBase = r.baselineFootprint,
               current > rBase,
               current - rBase > (256 << 20) {
                return (r.path, r.since)
            }
            return (c.path, c.since)
        }
    }

    /// The file currently active for Watchdog attribution: when both prefetch extraction (`reading`) and `committing`
    /// overlap, attributes OOM growth (> 256 MB above extraction's start baseline) to `reading` so a runaway prefetched
    /// PDF never blames an innocent committing JPEG; otherwise prefers `committing`, then `reading`.
    public static var activeFile: (path: String, since: Date)? {
        let (c, r) = readingLock.withLock { (committing, reading) }
        return resolveActiveFile(committing: c, reading: r)
    }

    /// Per-instance active file view (isolated from other `Indexer` instances running concurrently in tests).
    var instanceActiveFile: (path: String, since: Date)? {
        let (c, r) = Self.readingLock.withLock { (activeTracker.committing, activeTracker.reading) }
        return Self.resolveActiveFile(committing: c, reading: r)
    }

    nonisolated(unsafe) private static var reading: ActivePhase?
    nonisolated(unsafe) private static var committing: ActivePhase?
    private static let readingLock = NSLock()

    static func startReading(_ path: String, tracker: ActiveTracker? = nil) {
        let footprint = totalProcessFootprint()
        let phase = ActivePhase(path: path, since: Date(), baselineFootprint: footprint,
                                owner: tracker.map(ObjectIdentifier.init))
        readingLock.withLock {
            tracker?.reading = phase
            reading = phase
        }
    }

    static func clearReading(tracker: ActiveTracker? = nil) {
        let owner = tracker.map(ObjectIdentifier.init)
        readingLock.withLock {
            tracker?.reading = nil
            if owner == nil || reading?.owner == owner {
                reading = nil
            }
        }
    }

    private static func startCommitting(_ path: String, tracker: ActiveTracker? = nil) {
        let phase = ActivePhase(path: path, since: Date(), baselineFootprint: nil,
                                owner: tracker.map(ObjectIdentifier.init))
        readingLock.withLock {
            tracker?.committing = phase
            committing = phase
        }
    }

    private static func clearCommitting(tracker: ActiveTracker? = nil) {
        let owner = tracker.map(ObjectIdentifier.init)
        readingLock.withLock {
            tracker?.committing = nil
            if owner == nil || committing?.owner == owner {
                committing = nil
            }
        }
    }

    /// Current process memory plus any live child `EmbeddingWorker` processes, matching `Watchdog.footprint()`.
    private static func totalProcessFootprint() -> UInt64? {
        guard var total = processFootprint() else { return nil }
        for pid in EmbeddingWorker.activeProcessIDs() {
            if let child = processFootprint(pid: pid) {
                total &+= child
            }
        }
        return total
    }

    private static func processFootprint() -> UInt64? {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
        #elseif os(Linux)
        guard let statm = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8),
              let pages = statm.split(separator: " ").dropFirst().first.flatMap({ UInt64($0) }) else { return nil }
        return pages * UInt64(getpagesize())
        #elseif os(Windows)
        var counters = PROCESS_MEMORY_COUNTERS_EX()
        let size = DWORD(MemoryLayout<PROCESS_MEMORY_COUNTERS_EX>.size)
        counters.cb = size
        let ok = withUnsafeMutablePointer(to: &counters) { ptr in
            ptr.withMemoryRebound(to: PROCESS_MEMORY_COUNTERS.self, capacity: 1) {
                K32GetProcessMemoryInfo(GetCurrentProcess(), $0, size)
            }
        }
        guard ok else { return nil }
        return max(UInt64(counters.WorkingSetSize), UInt64(counters.PrivateUsage))
        #else
        return nil
        #endif
    }

    private static func processFootprint(pid: Int32) -> UInt64? {
        guard pid > 0 else { return nil }
        #if canImport(Darwin)
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        return result == 0 ? info.ri_phys_footprint : nil
        #elseif os(Linux)
        guard let statm = try? String(contentsOfFile: "/proc/\(pid)/statm", encoding: .utf8),
              let pages = statm.split(separator: " ").dropFirst().first.flatMap({ UInt64($0) }) else { return nil }
        return pages * UInt64(getpagesize())
        #elseif os(Windows)
        let access = DWORD(PROCESS_QUERY_LIMITED_INFORMATION) | DWORD(0x0010) // PROCESS_VM_READ
        let handle = OpenProcess(access, false, DWORD(pid))
            ?? OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(pid))
        guard let handle else { return nil }
        defer { _ = CloseHandle(handle) }
        var counters = PROCESS_MEMORY_COUNTERS_EX()
        let size = DWORD(MemoryLayout<PROCESS_MEMORY_COUNTERS_EX>.size)
        counters.cb = size
        let ok = withUnsafeMutablePointer(to: &counters) { ptr in
            ptr.withMemoryRebound(to: PROCESS_MEMORY_COUNTERS.self, capacity: 1) {
                K32GetProcessMemoryInfo(handle, $0, size)
            }
        }
        guard ok else { return nil }
        return max(UInt64(counters.WorkingSetSize), UInt64(counters.PrivateUsage))
        #else
        return nil
        #endif
    }

    private func prepare(_ job: Job) -> PendingBatch {
        let pending = PendingBatch()
        jobsPrepared += 1
        let (options, folder, cancel, tracker) = (options, scratch.appendingPathComponent("batch-\(jobsPrepared)"),
                                                  pending.cancelToken, activeTracker)
        preparing.async {
            pending.fulfill(Self.prepare(job, options: options, into: folder, cancel: cancel, tracker: tracker))
        }
        return pending
    }

    static func prepare(_ job: Job, options: IndexOptions, into folder: URL, cancel: CancelToken? = nil,
                        tracker: ActiveTracker? = nil) -> Prepared {
        let batch = job.files
        var prepared = Prepared(batch: batch, step: job.step, folder: folder)
        if cancel?.isCancelled == true { return prepared }
        let url = URL(fileURLWithPath: batch[0].path)
        startReading(batch[0].path, tracker: tracker)
        defer { clearReading(tracker: tracker) }
        do {
            // Only create the per-batch scratch folder for kinds that actually write temporary media files.
            switch batch[0].kind {
            case .image, .screenshot, .pdf, .audio, .video:
                prepared.createdFolder = true
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            case .doc, .code:
                break
            }
            switch batch[0].kind {
            case .image, .screenshot:
                let screenshot = batch[0].kind == .screenshot
                var ready: [ReadyImage] = []
                for (slot, file) in batch.enumerated() {
                    if cancel?.isCancelled == true { break }
                    let url = URL(fileURLWithPath: file.path)
                    startReading(file.path, tracker: tracker)
                    do {
                        let image = try ImageExtractor.prepare(url, maxPixel: screenshot ? 1536 : 1024,
                                                               minSide: options.minImageSide, to: folder,
                                                               png: screenshot)
                        let ocr = screenshot ? OCR.text(ofImageAt: url) : ""
                        ready.append(ReadyImage(slot: slot, image: image, ocr: ocr))
                    } catch let error as ExtractError {
                        if case .tooSmall = error {
                            prepared.outcomes[slot] = Outcome(state: "skipped", detail: "\(error)")
                        } else {
                            prepared.outcomes[slot] = Outcome(state: "failed", detail: "\(error)")
                        }
                    } catch {
                        // Catch Foundation/I/O errors per slot so one unreadable image never fails 7 innocent siblings.
                        prepared.outcomes[slot] = Outcome(state: "failed", detail: "\(error)")
                    }
                }
                prepared.payload = .images(screenshot: screenshot, ready: ready)
            case .pdf:
                // Long PDFs (books) get their first pages now and the rest after everything else.
                var wanted = 0..<0
                let read = try PDFExtractor.pages(of: url, range: { total in
                    wanted = (job.step ?? (total > options.bigPDFPages ? 0..<options.pdfStep : 0..<options.maxPages))
                        .clamped(to: 0..<min(total, options.maxPages))
                    return wanted
                }, minText: options.minPageText, renderPixels: 1400, to: folder)
                prepared.payload = .pdf(pages: read.pages, read: wanted, total: read.total, title: read.title)
            case .doc:
                // The chunks are cut the same way every time, so a later step goes on where the last one stopped.
                var ready: [ReadyDoc] = []
                for (slot, file) in batch.enumerated() {
                    if cancel?.isCancelled == true { break }
                    startReading(file.path, tracker: tracker)
                    do {
                        let document = try DocExtractor.extract(of: URL(fileURLWithPath: file.path))
                        let chunks = TextChunker.chunk(document, limit: options.maxChunks + 1)
                        let read = (job.step ?? 0..<options.docStep).clamped(to: 0..<min(chunks.count, options.maxChunks))
                        ready.append(ReadyDoc(slot: slot, title: document.title, chunks: Array(chunks[read]), read: read,
                                              total: chunks.count, characters: characterCount(of: document)))
                    } catch let error as ExtractError {
                        if case .leftOut = error {
                            prepared.outcomes[slot] = Outcome(state: "skipped", detail: "\(error)")
                        } else {
                            prepared.outcomes[slot] = Outcome(state: "failed", detail: "\(error)")
                        }
                    } catch {
                        prepared.outcomes[slot] = Outcome(state: "failed", detail: "\(error)")
                    }
                }
                prepared.payload = .docs(ready)
            case .audio:
                let (window, hop) = (options.audioWindow, options.audioHop)
                let (pieces, duration) = try runBlocking {
                    try await AudioExtractor.windows(of: url, window: window, hop: hop, to: folder)
                }
                prepared.payload = .audio(pieces: pieces, duration: duration)
            case .video:
                let (interval, window, hop) = (options.frameInterval, options.audioWindow, options.audioHop)
                let (frames, duration, hasAudio) = try runBlocking {
                    try await VideoExtractor.keyframes(of: url, every: interval, maxPixel: 1024, to: folder)
                }
                if cancel?.isCancelled == true { return prepared }
                let sound = hasAudio
                    ? try runBlocking { try await AudioExtractor.windows(of: url, window: window, hop: hop, to: folder) }
                        .pieces
                    : []
                prepared.payload = .video(frames: frames, sound: sound, duration: duration)
            case .code:
                var ready: [ReadyCode] = []
                for (slot, file) in batch.enumerated() {
                    if cancel?.isCancelled == true { break }
                    startReading(file.path, tracker: tracker)
                    do {
                        let extracted = try CodeExtractor.read(URL(fileURLWithPath: file.path), options: options)
                        ready.append(ReadyCode(slot: slot, file: extracted))
                    } catch let error as ExtractError {
                        if case .leftOut = error {
                            prepared.outcomes[slot] = Outcome(state: "skipped", detail: "\(error)")
                        } else {
                            prepared.outcomes[slot] = Outcome(state: "failed", detail: "\(error)")
                        }
                    } catch {
                        prepared.outcomes[slot] = Outcome(state: "failed", detail: "\(error)")
                    }
                }
                prepared.payload = .codes(ready)
            }
        } catch let error as ExtractError {
            if case .leftOut = error {
                prepared.outcomes[0] = Outcome(state: "skipped", detail: "\(error)")
            } else {
                for slot in batch.indices where prepared.outcomes[slot] == nil {
                    prepared.outcomes[slot] = Outcome(state: "failed", detail: "\(error)")
                }
            }
            prepared.payload = .nothing
        } catch {
            for slot in batch.indices where prepared.outcomes[slot] == nil {
                prepared.outcomes[slot] = Outcome(state: "failed", detail: "\(error)")
            }
            prepared.payload = .nothing
        }
        return prepared
    }

    // MARK: Commit (the indexing thread: the model and the database)

    private static func payloadHasWork(_ payload: Payload) -> Bool {
        switch payload {
        case .images(_, let ready): return !ready.isEmpty
        case .docs(let ready): return ready.contains { $0.total > 0 && $0.chunks.contains { SearchText.hasProse($0.text) } }
        case .codes(let ready): return ready.contains { $0.file.pieces.contains { SearchText.hasWords($0.text) } }
        default: return false
        }
    }

    private func commit(_ prepared: Prepared, shouldStop: () -> Bool = { false },
                        abortOnReset: Bool = false) throws -> [(String, String?)] {
        let batch = prepared.batch
        let later = prepared.step != nil
        if let first = batch.first { Self.startCommitting(first.path, tracker: activeTracker) }
        defer { Self.clearCommitting(tracker: activeTracker) }
        if let step = prepared.step, let outcome = prepared.outcomes[0] {
            return [try stopReading(batch[0], at: step.lowerBound, because: outcome.detail ?? outcome.state)]
        }
        // In a mixed batch where some files failed during `prepare` and others need the worker, run model adoption
        // BEFORE writing `prepared.outcomes` so `store.resetAll()` doesn't immediately revert those outcomes to pending.
        if !later, !prepared.outcomes.isEmpty, Self.payloadHasWork(prepared.payload) {
            _ = try fullWorker()
        }
        var results = [(String, String?)](repeating: ("failed", nil), count: batch.count)
        if !prepared.outcomes.isEmpty {
            try store.db.transaction {
                for (slot, outcome) in prepared.outcomes {
                    try store.finish(batch[slot].id, state: outcome.state, detail: outcome.detail)
                    results[slot] = (outcome.state, outcome.detail)
                }
            }
        }
        do {
            switch prepared.payload {
            case .nothing:
                break
            case .images(let screenshot, let ready):
                try images(batch, screenshot: screenshot, ready: ready, shouldStop: shouldStop, results: &results)
            case .pdf(let pages, let read, let total, let title):
                results[0] = try pdf(batch[0], pages: pages, read: read, total: total, title: title, later: later,
                                     stepStart: prepared.step?.lowerBound, shouldStop: shouldStop,
                                     abortOnReset: abortOnReset)
            case .docs(let ready):
                try docs(batch, ready: ready, later: later, stepStart: prepared.step?.lowerBound,
                         shouldStop: shouldStop, abortOnReset: abortOnReset, results: &results)
            case .audio(let pieces, let duration):
                results[0] = try audio(batch[0], pieces: pieces, duration: duration, shouldStop: shouldStop)
            case .video(let frames, let sound, let duration):
                results[0] = try video(batch[0], frames: frames, sound: sound, duration: duration,
                                       shouldStop: shouldStop)
            case .codes(let ready):
                try codes(batch, ready: ready, shouldStop: shouldStop, results: &results)
            }
        } catch let error as WorkerError {
            if worker != nil { invalidateWorkerAfterFailure() }
            throw error
        } catch let error as IndexerError {
            throw error
        } catch let error as Database.Failure {
            throw error
        } catch let error as ModelResetDuringLongFile {
            throw error
        } catch let error as StopRequested {
            throw error
        } catch {
            if let step = prepared.step { return [try stopReading(batch[0], at: step.lowerBound, because: "\(error)")] }
            try store.db.transaction {
                for (slot, file) in batch.enumerated() where prepared.outcomes[slot] == nil {
                    try store.finish(file.id, state: "failed", detail: "\(error)")
                    results[slot] = ("failed", "\(error)")
                }
            }
        }
        return results
    }

    /// A long file that can't be read any further: it keeps the pages or chunks read so far, which stay searchable,
    /// and counts as done rather than failed or waiting to be tried again and again.
    private func stopReading(_ file: FileRecord, at place: Int, because problem: String) throws -> (String, String?) {
        var info = try store.info(of: file.id)
        info["read_to"] = nil
        info["read_end"] = nil
        let unit = file.kind == .pdf ? "page" : "chunk"
        try store.finish(file.id, state: "done", detail: "read to \(unit) \(place), not after: \(problem)", info: info)
        return ("done", "stopped before \(unit) \(place + 1): \(problem)")
    }

    private func embedTextsChunked(_ worker: any Embedder, texts: [String],
                                   chunkSize: Int = 32, shouldStop: () -> Bool) throws -> [[Float]] {
        guard !texts.isEmpty else { return [] }
        if texts.count <= chunkSize { return try worker.embedTexts(texts) }
        var out: [[Float]] = []
        out.reserveCapacity(texts.count)
        var start = 0
        while start < texts.count {
            if start > 0, shouldStop() { throw StopRequested() }
            let end = min(start + chunkSize, texts.count)
            out.append(contentsOf: try worker.embedTexts(Array(texts[start..<end])))
            start = end
        }
        return out
    }

    private func embedImagesChunked(_ worker: any Embedder, paths: [String], budget: Int,
                                    chunkSize: Int = 16, shouldStop: () -> Bool) throws -> [Embedding] {
        guard !paths.isEmpty else { return [] }
        if paths.count <= chunkSize { return try worker.embedImages(paths, budget: budget) }
        var out: [Embedding] = []
        out.reserveCapacity(paths.count)
        var start = 0
        while start < paths.count {
            if start > 0, shouldStop() { throw StopRequested() }
            let end = min(start + chunkSize, paths.count)
            out.append(contentsOf: try worker.embedImages(Array(paths[start..<end]), budget: budget))
            start = end
        }
        return out
    }

    private func embedAudioChunked(_ worker: any Embedder, paths: [String],
                                   chunkSize: Int = 4, shouldStop: () -> Bool) throws -> [Embedding] {
        guard !paths.isEmpty else { return [] }
        if paths.count <= chunkSize { return try worker.embedAudio(paths) }
        var out: [Embedding] = []
        out.reserveCapacity(paths.count)
        var start = 0
        while start < paths.count {
            if start > 0, shouldStop() { throw StopRequested() }
            let end = min(start + chunkSize, paths.count)
            out.append(contentsOf: try worker.embedAudio(Array(paths[start..<end])))
            start = end
        }
        return out
    }

    private func validEmbeddingVector(_ embedding: Embedding?) -> (vector: [Float]?, error: String?) {
        guard let embedding else { return (nil, "embedding missing") }
        if let error = embedding.error { return (nil, error) }
        guard let vector = embedding.vector else { return (nil, "embedding returned no vector") }
        guard Vectors.isValid(vector) else { return (nil, "embedding returned invalid vector") }
        return (vector, nil)
    }

    private func images(_ batch: [FileRecord], screenshot: Bool, ready: [ReadyImage],
                        shouldStop: () -> Bool, results: inout [(String, String?)]) throws {
        guard !ready.isEmpty else { return }
        let budget = screenshot ? options.screenshotBudget : options.photoBudget
        Self.startCommitting(batch[ready[0].slot].path, tracker: activeTracker)
        let worker = try fullWorker()
        let vectors: [Embedding]
        do {
            vectors = try worker.embedImages(ready.map(\.image.path), budget: budget)
        } catch let error as WorkerError where ready.count > 1 {
            // Isolate which image in a multi-image batch tripped the worker by restarting once and embedding singly
            // with per-image Watchdog attribution rather than blaming `batch[0]` or failing innocent siblings.
            invalidateWorkerAfterFailure()
            var retryWorker = try fullWorker()
            var singleVectors: [Embedding] = []
            singleVectors.reserveCapacity(ready.count)
            var consecutiveDeaths = 0
            for (position, item) in ready.enumerated() {
                if position > 0, shouldStop() { throw StopRequested() }
                Self.startCommitting(batch[item.slot].path, tracker: activeTracker)
                do {
                    let reply = try retryWorker.embedImages([item.image.path], budget: budget)
                    singleVectors.append(reply.first ?? Embedding(vector: nil, error: "embedding missing"))
                    consecutiveDeaths = 0
                } catch let itemError as WorkerError {
                    invalidateWorkerAfterFailure()
                    if case .died = itemError {
                        consecutiveDeaths += 1
                        if consecutiveDeaths >= 2 {
                            // Systemic worker failure: abort without committing so images remain `pending`.
                            throw itemError
                        }
                    } else {
                        consecutiveDeaths = 0
                    }
                    singleVectors.append(Embedding(vector: nil, error: "\(itemError)"))
                    if position + 1 < ready.count {
                        retryWorker = try fullWorker()
                    }
                }
            }
            _ = error
            vectors = singleVectors
        }
        try store.db.transaction {
            for (position, item) in ready.enumerated() {
                let file = batch[item.slot]
                Self.startCommitting(file.path, tracker: activeTracker)
                let checked = validEmbeddingVector(position < vectors.count ? vectors[position] : nil)
                guard let vector = checked.vector else {
                    try store.finish(file.id, state: "failed", detail: checked.error)
                    results[item.slot] = ("failed", checked.error)
                    continue
                }
                try store.addSegment(file: file.id, kind: .image, modality: .image, vector: vector)
                // The words on screen are for keyword search: codes, names and errors typed exactly. Meaning comes from
                // the picture alone; a vector of the words made screenshots outrank better matches (2026-10-08).
                if !item.ocr.isEmpty {
                    try store.addSegment(file: file.id, kind: .ocr, modality: .text, excerpt: excerpt(item.ocr),
                                         text: item.ocr)
                }
                var info = ["width": "\(item.image.width)", "height": "\(item.image.height)"]
                if let taken = item.image.taken { info["taken"] = taken }
                if screenshot { info["ocr_chars"] = "\(item.ocr.count)" }
                try store.finish(file.id, state: "done", info: info)
                results[item.slot] = ("done", screenshot ? "ocr \(item.ocr.count) chars" : nil)
            }
        }
    }

    /// Formats the embedding title by combining the document title with an optional section/heading breadcrumb.
    private static func embeddingTitle(docTitle: String, breadcrumb: String?) -> String {
        guard let raw = breadcrumb?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return docTitle
        }
        if raw.caseInsensitiveCompare(docTitle) == .orderedSame {
            return docTitle
        }
        if raw.lowercased().hasPrefix(docTitle.lowercased() + " > ") {
            return raw
        }
        return "\(docTitle) > \(raw)"
    }

    /// Pages `read` of a PDF (all of a short one, a step of a long one). A long one stays `partial` with `read_to` and
    /// `read_end` (pages, from 0) in its info until its last step.
    private func pdf(_ file: FileRecord, pages: [PDFExtractor.Page], read: Range<Int>, total: Int, title: String?,
                     later: Bool, stepStart: Int?, shouldStop: () -> Bool, abortOnReset: Bool) throws -> (String, String?) {
        let end = min(total, options.maxPages)
        let unread = read.upperBound < end
        guard !pages.isEmpty || later || unread else {
            try store.finish(file.id, state: "skipped", detail: "no pages")
            return ("skipped", "no pages")
        }
        let title = title ?? URL(fileURLWithPath: file.path).deletingPathExtension().lastPathComponent
        let textPages = pages.filter { $0.imagePath == nil }
        // Sub-chunk dense text pages without a 4,000-char cutoff; normal pages remain 1 segment.
        var textSegments: [(pageNumber: Int, chunk: DocChunk, hasProse: Bool)] = []
        for page in textPages {
            let subChunks = TextChunker.chunkPDFPage(page.text)
            let pieces = subChunks.isEmpty
                ? [DocChunk(text: page.text, breadcrumb: nil, embedPrefix: nil)]
                : subChunks
            for chunk in pieces {
                // A sub-chunk that's mostly digits (a table, a data listing) gets keyword search only.
                textSegments.append((page.number, chunk, SearchText.hasProse(chunk.text)))
            }
        }
        var textPromptIndices: [Int] = []
        var textPrompts: [String] = []
        for (index, segment) in textSegments.enumerated() where segment.hasProse {
            textPromptIndices.append(index)
            let embedTitle = Self.embeddingTitle(docTitle: title, breadcrumb: segment.chunk.breadcrumb)
            let embedText: String
            if let prefix = segment.chunk.embedPrefix, !prefix.isEmpty {
                embedText = "\(prefix)\n\(segment.chunk.text)"
            } else {
                embedText = segment.chunk.text
            }
            textPrompts.append(Prompts.document(title: embedTitle, text: embedText))
        }

        let imagePages = pages.filter { $0.imagePath != nil }
        let garbledPages = pages.filter { $0.garbled != nil }   // rendered too: among `imagePages`
        var garbledSegments: [(pageNumber: Int, text: String)] = []
        for page in garbledPages {
            guard let garbled = page.garbled, !garbled.isEmpty else { continue }
            let subChunks = TextChunker.chunkPDFPage(garbled, limit: 4)
            if subChunks.isEmpty {
                garbledSegments.append((page.number, garbled))
            } else {
                for chunk in subChunks {
                    garbledSegments.append((page.number, chunk.text))
                }
            }
        }

        var textVectors: [Int: [Float]] = [:]   // by flat index in `textSegments`
        var imageVectors: [Embedding] = []
        var garbledVectors: [[Float]] = []
        if !textPrompts.isEmpty || !imagePages.isEmpty || !garbledSegments.isEmpty {
            let worker = try fullWorker(abortOnReset: abortOnReset)
            if !textPrompts.isEmpty {
                let vectors = try embedTextsChunked(worker, texts: textPrompts, shouldStop: shouldStop)
                for (segmentIndex, vector) in zip(textPromptIndices, vectors) where Vectors.isValid(vector) {
                    textVectors[segmentIndex] = vector
                }
            }
            if !imagePages.isEmpty {
                if !textPrompts.isEmpty, shouldStop() { throw StopRequested() }
                imageVectors = try embedImagesChunked(worker, paths: imagePages.compactMap(\.imagePath),
                                                      budget: options.pageBudget, shouldStop: shouldStop)
            }
            if !garbledSegments.isEmpty {
                if (!textPrompts.isEmpty || !imagePages.isEmpty), shouldStop() { throw StopRequested() }
                garbledVectors = try embedTextsChunked(worker, texts: garbledSegments.map {
                    Prompts.document(title: title, text: $0.text)
                }, shouldStop: shouldStop)
            }
        }

        // Verify per-page image embeddings so non-OCR scanned PDFs never silently become 0-vector "done".
        var validImagePages: [(page: PDFExtractor.Page, vector: [Float]?)] = []
        var imageSucceeded = 0
        var firstImageError: String?
        for (offset, page) in imagePages.enumerated() {
            let checked = validEmbeddingVector(offset < imageVectors.count ? imageVectors[offset] : nil)
            if let vector = checked.vector {
                imageSucceeded += 1
                validImagePages.append((page, vector))
            } else {
                firstImageError = firstImageError ?? checked.error
                if !page.text.isEmpty {
                    validImagePages.append((page, nil))
                }
            }
        }
        let validGarbledCount = garbledVectors.filter(Vectors.isValid).count
        let needsEmbedding = !textPrompts.isEmpty || !garbledSegments.isEmpty || !imagePages.isEmpty
        if needsEmbedding, textVectors.isEmpty, imageSucceeded == 0, validGarbledCount == 0 {
            let reason = firstImageError ?? "text embedding returned invalid vectors"
            if later {
                return try stopReading(file, at: stepStart ?? read.lowerBound, because: reason)
            }
            try store.finish(file.id, state: "failed", detail: reason)
            return ("failed", reason)
        }

        try store.db.transaction {
            // Meaning only: the garbled words are never shown or matched against what you type.
            for (segment, vector) in zip(garbledSegments, garbledVectors) where Vectors.isValid(vector) {
                try store.addSegment(file: file.id, kind: .page, modality: .text,
                                     loc: Double(segment.pageNumber), vector: vector)
            }
            for (index, segment) in textSegments.enumerated() {
                try store.addSegment(file: file.id, kind: .page, modality: .text,
                                     loc: Double(segment.pageNumber), excerpt: excerpt(segment.chunk.text),
                                     text: segment.chunk.text, vector: textVectors[index])
            }
            for entry in validImagePages {
                try store.addSegment(file: file.id, kind: .pageImage, modality: .image, loc: Double(entry.page.number),
                                     excerpt: entry.page.text.isEmpty ? nil : excerpt(entry.page.text),
                                     text: entry.page.text, vector: entry.vector)
            }
            var info = later ? try store.info(of: file.id) : [:]
            info["pages"] = "\(total)"
            info["scanned_pages"] = "\((info["scanned_pages"].flatMap(Int.init) ?? 0) + imageSucceeded)"
            info["read_to"] = unread ? "\(read.upperBound)" : nil
            info["read_end"] = unread ? "\(end)" : nil
            let detail = unread ? "read to page \(read.upperBound) of \(total)"
                : end < total ? "the first \(end) of \(total) pages" : nil
            try store.finish(file.id, state: unread ? "partial" : "done", detail: detail, info: info)
        }
        let ocr = pages.filter(\.ocr).count
        let span = later ? "pages \(read.lowerBound + 1)–\(read.upperBound) of \(total)" : "\(pages.count)/\(total) pages"
        return (unread ? "partial" : "done", "\(span), \(imageSucceeded) as images" + (ocr > 0 ? ", \(ocr) read by OCR" : ""))
    }

    /// Chunks `read` of one or more documents (all of short ones batched together, or a step of a long one).
    private func docs(_ batch: [FileRecord], ready: [ReadyDoc], later: Bool, stepStart: Int?,
                      shouldStop: () -> Bool, abortOnReset: Bool, results: inout [(String, String?)]) throws {
        guard !ready.isEmpty else { return }
        var prompts: [String] = []
        var promptRefs: [(entryIndex: Int, chunkIndex: Int)] = []
        var wordedCounts = [Int](repeating: 0, count: ready.count)
        for (entryIndex, entry) in ready.enumerated() where entry.total > 0 {
            let file = batch[entry.slot]
            let fallbackTitle = URL(fileURLWithPath: file.path).deletingPathExtension().lastPathComponent
            let extractedTitle = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let docTitle = (extractedTitle?.isEmpty == false) ? extractedTitle! : fallbackTitle
            // Text that's mostly digits (a data dump saved as .txt) gets keyword search only.
            for (chunkIndex, chunk) in entry.chunks.enumerated() where SearchText.hasProse(chunk.text) {
                wordedCounts[entryIndex] += 1
                promptRefs.append((entryIndex, chunkIndex))
                let embedTitle = Self.embeddingTitle(docTitle: docTitle, breadcrumb: chunk.breadcrumb)
                let embedText: String
                if let prefix = chunk.embedPrefix, !prefix.isEmpty {
                    embedText = "\(prefix)\n\(chunk.text)"
                } else {
                    embedText = chunk.text
                }
                prompts.append(Prompts.document(title: embedTitle, text: embedText))
            }
        }
        var vectorsByEntry: [[Int: [Float]]] = Array(repeating: [:], count: ready.count)
        if !prompts.isEmpty {
            Self.startCommitting(batch[ready[0].slot].path, tracker: activeTracker)
            let worker = try fullWorker(abortOnReset: abortOnReset)
            let vectors = try embedTextsChunked(worker, texts: prompts, shouldStop: shouldStop)
            for (ref, vec) in zip(promptRefs, vectors) where Vectors.isValid(vec) {
                vectorsByEntry[ref.entryIndex][ref.chunkIndex] = vec
            }
        }
        try store.db.transaction {
            for (entryIndex, entry) in ready.enumerated() {
                let file = batch[entry.slot]
                Self.startCommitting(file.path, tracker: activeTracker)
                guard entry.total > 0 else {
                    if later {
                        results[entry.slot] = try stopReading(file, at: stepStart ?? entry.read.lowerBound,
                                                              because: "no text")
                    } else {
                        try store.finish(file.id, state: "skipped", detail: "no text")
                        results[entry.slot] = ("skipped", "no text")
                    }
                    continue
                }
                let wordedCount = wordedCounts[entryIndex]
                let vector = vectorsByEntry[entryIndex]
                if wordedCount > 0, vector.isEmpty {
                    let reason = "text embedding returned invalid vectors"
                    if later {
                        results[entry.slot] = try stopReading(file, at: stepStart ?? entry.read.lowerBound,
                                                              because: reason)
                    } else {
                        try store.finish(file.id, state: "failed", detail: reason)
                        results[entry.slot] = ("failed", reason)
                    }
                    continue
                }
                let end = min(entry.total, options.maxChunks)
                let unread = entry.read.upperBound < end
                for (offset, chunk) in entry.chunks.enumerated() {
                    try store.addSegment(file: file.id, kind: .chunk, modality: .text,
                                         loc: Double(entry.read.lowerBound + offset + 1), excerpt: excerpt(chunk.text),
                                         text: chunk.text, vector: vector[offset])
                }
                var info = ["chunks": "\(end)", "chars": "\(entry.characters)"]
                info["read_to"] = unread ? "\(entry.read.upperBound)" : nil
                info["read_end"] = unread ? "\(end)" : nil
                let detail = unread ? "read to chunk \(entry.read.upperBound) of \(end)"
                    : end < entry.total ? "the first \(end) chunks" : nil
                try store.finish(file.id, state: unread ? "partial" : "done", detail: detail, info: info)
                let span = later ? "chunks \(entry.read.lowerBound + 1)–\(entry.read.upperBound) of \(end)"
                    : unread ? "\(entry.chunks.count) of \(end) chunks" : "\(entry.chunks.count) chunks"
                results[entry.slot] = (
                    unread ? "partial" : "done",
                    span + (wordedCount < entry.chunks.count ? ", \(entry.chunks.count - wordedCount) for keywords only" : "")
                )
            }
        }
    }

    /// One or more code files' stretches of lines (or notebook cells), embedded together in chunked `embedTexts` RPCs
    /// and committed in a single SQLite transaction.
    private func codes(_ batch: [FileRecord], ready: [ReadyCode], shouldStop: () -> Bool,
                       results: inout [(String, String?)]) throws {
        guard !ready.isEmpty else { return }
        var prompts: [String] = []
        var promptRefs: [(entryIndex: Int, pieceIndex: Int)] = []
        var wordedCounts = [Int](repeating: 0, count: ready.count)
        for (entryIndex, entry) in ready.enumerated() where !entry.file.pieces.isEmpty {
            // Lines that are mostly numbers and symbols (a table of constants) get keyword search only.
            for (pieceIndex, piece) in entry.file.pieces.enumerated() where SearchText.hasWords(piece.text) {
                wordedCounts[entryIndex] += 1
                promptRefs.append((entryIndex, pieceIndex))
                let embedTitle: String
                if let context = piece.context, !context.isEmpty {
                    embedTitle = "\(entry.file.title) — \(context)"
                } else {
                    embedTitle = entry.file.title
                }
                prompts.append(Prompts.document(title: embedTitle, text: piece.text))
            }
        }
        var vectorsByEntry: [[Int: [Float]]] = Array(repeating: [:], count: ready.count)
        if !prompts.isEmpty {
            Self.startCommitting(batch[ready[0].slot].path, tracker: activeTracker)
            let worker = try fullWorker()
            let vectors = try embedTextsChunked(worker, texts: prompts, shouldStop: shouldStop)
            for (ref, vec) in zip(promptRefs, vectors) where Vectors.isValid(vec) {
                vectorsByEntry[ref.entryIndex][ref.pieceIndex] = vec
            }
        }
        try store.db.transaction {
            for (entryIndex, entry) in ready.enumerated() {
                let file = batch[entry.slot]
                let code = entry.file
                Self.startCommitting(file.path, tracker: activeTracker)
                guard !code.pieces.isEmpty else {
                    try store.finish(file.id, state: "skipped", detail: "no code")
                    results[entry.slot] = ("skipped", "no code")
                    continue
                }
                let wordedCount = wordedCounts[entryIndex]
                let vector = vectorsByEntry[entryIndex]
                if wordedCount > 0, vector.isEmpty {
                    let reason = "code embedding returned invalid vectors"
                    try store.finish(file.id, state: "failed", detail: reason)
                    results[entry.slot] = ("failed", reason)
                    continue
                }
                for (offset, piece) in code.pieces.enumerated() {
                    try store.addSegment(file: file.id, kind: code.cells == nil ? .lines : .cells, modality: .text,
                                         loc: Double(piece.first), locEnd: Double(piece.last),
                                         excerpt: CodeExtractor.summary(piece.text), text: piece.text,
                                         vector: vector[offset], isCode: true)
                }
                var info = ["lines": "\(code.lines)"]
                info["cells"] = code.cells.map(String.init)
                info["repo"] = code.repo
                try store.finish(file.id, state: "done", info: info)
                results[entry.slot] = (
                    "done",
                    "\(code.pieces.count) stretches, \(code.cells.map { "\($0) cells" } ?? "\(code.lines) lines")"
                        + (wordedCount < code.pieces.count ? ", \(code.pieces.count - wordedCount) for keywords only" : "")
                )
            }
        }
    }

    private func audio(_ file: FileRecord, pieces: [MediaPiece], duration: Double,
                       shouldStop: () -> Bool) throws -> (String, String?) {
        guard !pieces.isEmpty else {
            try store.finish(file.id, state: "skipped", detail: "silent or shorter than 2 s")
            return ("skipped", "silent or too short")
        }
        let vectors = try embedAudioChunked(try fullWorker(), paths: pieces.map(\.path), shouldStop: shouldStop)
        var valid: [(piece: MediaPiece, vector: [Float])] = []
        var firstError: String?
        for (offset, piece) in pieces.enumerated() {
            let checked = validEmbeddingVector(offset < vectors.count ? vectors[offset] : nil)
            if let vector = checked.vector {
                valid.append((piece, vector))
            } else {
                firstError = firstError ?? checked.error
            }
        }
        guard !valid.isEmpty else {
            let reason = firstError ?? "audio embedding failed"
            try store.finish(file.id, state: "failed", detail: reason)
            return ("failed", reason)
        }
        try store.db.transaction {
            for entry in valid {
                try store.addSegment(file: file.id, kind: .audio, modality: .audio, loc: entry.piece.start,
                                     locEnd: entry.piece.end, vector: entry.vector)
            }
            try store.finish(file.id, state: "done", info: ["duration": String(format: "%.1f", duration)])
        }
        return ("done", "\(valid.count) windows, \(Int(duration)) s")
    }

    private func video(_ file: FileRecord, frames: [MediaPiece], sound: [MediaPiece], duration: Double,
                       shouldStop: () -> Bool) throws -> (String, String?) {
        guard !frames.isEmpty || !sound.isEmpty else {
            try store.finish(file.id, state: "skipped", detail: "no frames or sound")
            return ("skipped", "no frames or sound")
        }
        let worker = try fullWorker()
        let frameVectors = try embedImagesChunked(worker, paths: frames.map(\.path), budget: options.frameBudget,
                                                  shouldStop: shouldStop)
        if !frames.isEmpty, !sound.isEmpty, shouldStop() { throw StopRequested() }
        let soundVectors = try embedAudioChunked(worker, paths: sound.map(\.path), shouldStop: shouldStop)

        var validFrames: [(piece: MediaPiece, vector: [Float])] = []
        var validSound: [(piece: MediaPiece, vector: [Float])] = []
        var firstError: String?
        for (offset, frame) in frames.enumerated() {
            let checked = validEmbeddingVector(offset < frameVectors.count ? frameVectors[offset] : nil)
            if let vector = checked.vector {
                validFrames.append((frame, vector))
            } else {
                firstError = firstError ?? checked.error
            }
        }
        for (offset, piece) in sound.enumerated() {
            let checked = validEmbeddingVector(offset < soundVectors.count ? soundVectors[offset] : nil)
            if let vector = checked.vector {
                validSound.append((piece, vector))
            } else {
                firstError = firstError ?? checked.error
            }
        }
        guard !validFrames.isEmpty || !validSound.isEmpty else {
            let reason = firstError ?? "video embedding failed"
            try store.finish(file.id, state: "failed", detail: reason)
            return ("failed", reason)
        }
        try store.db.transaction {
            for entry in validFrames {
                try store.addSegment(file: file.id, kind: .frame, modality: .image, loc: entry.piece.start,
                                     locEnd: entry.piece.end, vector: entry.vector)
            }
            for entry in validSound {
                try store.addSegment(file: file.id, kind: .audio, modality: .audio, loc: entry.piece.start,
                                     locEnd: entry.piece.end, vector: entry.vector)
            }
            try store.finish(file.id, state: "done", info: ["duration": String(format: "%.1f", duration),
                                                            "frames": "\(validFrames.count)",
                                                            "sound_windows": "\(validSound.count)"])
        }
        return ("done", "\(validFrames.count) frames, \(validSound.count) sound windows, \(Int(duration)) s")
    }
}
