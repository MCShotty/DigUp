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
            byPath[file.path] = file
            if file.inode != 0 {
                byInode["\(file.device):\(file.inode)"] = file
            }
        }
        let seen = Set(crawl.candidates.map(\.path))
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
                if let row = byPath[file.path] {
                    if row.size != file.size || abs(row.mtime - file.mtime) > 0.001 || row.kind != file.kind {
                        try store.requeue(row.id, as: file)
                        summary.changed += 1
                        summary.queued.append(row.id)
                    } else {
                        summary.unchanged += 1
                    }
                } else if file.inode != 0,
                          let row = byInode["\(file.device):\(file.inode)"],
                          !seen.contains(row.path),
                          !movedFrom.contains(row.path),
                          row.kind == file.kind,
                          row.size == file.size,
                          abs(row.mtime - file.mtime) < 0.001 {
                    try store.move(row.id, to: file.path)
                    movedFrom.insert(row.path)
                    summary.moved += 1
                } else {
                    summary.queued.append(try store.insert(file))
                    summary.added += 1
                }
            }
            for row in existing where !seen.contains(row.path) && !movedFrom.contains(row.path)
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
        try process(Self.batches(queue).map { Job(files: $0) }, shouldStop: shouldStop, onStart: onStart) { _, job, results, seconds in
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

        defer { flushMeasuredCosts() }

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

        for plan in filePlans {
            cachedDoc = nil
            var start = plan.start
            var plannedEnd = plan.end
            let file = plan.file
            let size = plan.size

            while !shouldStop() {
                let step = start..<(start + size)
                let started = Date()
                onStart(file)

                jobsPrepared += 1
                let folder = scratch.appendingPathComponent("batch-\(jobsPrepared)")
                defer { try? FileManager.default.removeItem(at: folder) }

                let prepared: Prepared
                if file.kind == .doc {
                    prepared = prepareLongDocStep(file, step: step, into: folder, cache: &cachedDoc)
                } else {
                    prepared = Self.prepare(Job(files: [file], step: step), options: options, into: folder)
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

    private struct CachedDoc {
        let id: Int64
        let chunks: [String]
        let characters: Int
    }

    /// Prepares one chunk step of a long `.doc`, extracting and chunking the file at most once per `finishLongFiles` pass.
    private func prepareLongDocStep(_ file: FileRecord, step: Range<Int>, into folder: URL,
                                    cache: inout CachedDoc?) -> Prepared {
        var prepared = Prepared(batch: [file], step: step, folder: folder)
        Self.startReading(file.path)
        defer { Self.clearReading() }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let extracted: CachedDoc
            if let existing = cache, existing.id == file.id {
                extracted = existing
            } else {
                let text = try DocExtractor.text(of: URL(fileURLWithPath: file.path))
                let chunks = DocExtractor.chunks(text, limit: options.maxChunks + 1)
                let fresh = CachedDoc(id: file.id, chunks: chunks, characters: text.count)
                cache = fresh
                extracted = fresh
            }
            let read = step.clamped(to: 0..<min(extracted.chunks.count, options.maxChunks))
            prepared.payload = .doc(chunks: Array(extracted.chunks[read]), read: read,
                                    total: extracted.chunks.count, characters: extracted.characters)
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
        defer {
            // A job prepared for a run that stopped early: cancel it so pending work aborts fast, then clean its folder.
            if let ahead {
                ahead.batch.cancel()
                try? FileManager.default.removeItem(at: ahead.batch.wait().folder)
            }
            flushMeasuredCosts()
        }
        for (index, job) in jobs.enumerated() {
            guard !shouldStop() else { break }
            if skip(job) {
                if let pending = ahead, pending.index == index {
                    pending.batch.cancel()
                    try? FileManager.default.removeItem(at: pending.batch.wait().folder)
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
                    try? FileManager.default.removeItem(at: pending.batch.wait().folder)
                    ahead = nil
                }
                currentBatch = prepare(job)
            }
            let prepared = currentBatch.wait()
            defer { try? FileManager.default.removeItem(at: prepared.folder) }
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
        case .doc(let chunks, _, _, _):
            guard let state = results.first?.0, state == "done" || state == "partial" else { return }
            // Chunks with a vector: a data dump's go to keyword search only and take next to nothing, which isn't
            // what a chunk of prose costs (the estimate can't tell them apart from a file's size).
            let worded = chunks.filter(SearchText.hasProse).count
            if worded > 0 { measured.add("docChunk", units: Double(worded), seconds: seconds) }
        case .audio(let pieces, let duration):
            guard results.first?.0 == "done", !pieces.isEmpty, duration > 0 else { return }
            measured.add("audioSecond", units: duration, seconds: seconds)
        case .video(let frames, let sound, let duration):
            guard results.first?.0 == "done", (!frames.isEmpty || !sound.isEmpty), duration > 0 else { return }
            measured.add("videoSecond", units: duration, seconds: seconds)
        case .code(let file):
            guard results.first?.0 == "done" else { return }
            let worded = file.pieces.filter { SearchText.hasWords($0.text) }.count
            if worded > 0 { measured.add("codeStretch", units: Double(worded), seconds: seconds) }
        case .nothing: break
        }
    }

    /// Files read and embedded together (images 8 at a time, other files one by one), or one step of a long file
    /// (`step`: the pages of a PDF or the chunks of a document to read, from 0). The first step comes with the file.
    struct Job: Sendable {
        let files: [FileRecord]
        var step: Range<Int>?
    }

    /// Images and screenshots go to the model 8 at a time; other files one by one.
    static func batches(_ queue: [FileRecord]) -> [[FileRecord]] {
        var batches: [[FileRecord]] = []
        var index = 0
        while index < queue.count {
            var batch = [queue[index]]
            if batch[0].kind == .image || batch[0].kind == .screenshot {
                while index + batch.count < queue.count, batch.count < 8,
                      queue[index + batch.count].kind == batch[0].kind {
                    batch.append(queue[index + batch.count])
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

    /// A job read from disk and decoded, ready for the model. Its scratch files live in `folder`.
    struct Prepared: Sendable {
        let batch: [FileRecord]
        let step: Range<Int>?                // a long file's later step (`Job.step`)
        let folder: URL
        var outcomes: [Int: Outcome] = [:]   // files already settled (skipped or failed while reading)
        var payload = Payload.nothing
    }

    struct Outcome: Sendable {
        let state: String
        let detail: String?
    }

    enum Payload: Sendable {
        case nothing
        case images(screenshot: Bool, ready: [ReadyImage])
        /// `read`: the pages read (from 0) of the PDF's `total`.
        case pdf(pages: [PDFExtractor.Page], read: Range<Int>, total: Int, title: String?)
        /// `chunks`: the ones in `read` (from 0) of the document's `total` (counted up to `IndexOptions.maxChunks` + 1).
        case doc(chunks: [String], read: Range<Int>, total: Int, characters: Int)
        case audio(pieces: [MediaPiece], duration: Double)
        case video(frames: [MediaPiece], sound: [MediaPiece], duration: Double)
        case code(CodeExtractor.File)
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

    /// The file being read (extracted) right now, and since when: for a watchdog. Apple's frameworks have run away on
    /// some files (PDF text extraction growing by gigabytes a minute, never returning), and nothing stops them from
    /// outside but ending the process, so it has to know which file that was. One value for the whole process, since
    /// files are read one at a time.
    public static var nowReading: (path: String, since: Date)? { readingLock.withLock { reading } }
    /// The file currently being embedded and committed to SQLite, and since when.
    public static var nowCommitting: (path: String, since: Date)? { readingLock.withLock { committing } }
    /// The file currently active for Watchdog attribution: the committing file when embedding/writing is underway
    /// (preventing prefetched `ahead` extraction from taking the blame), else the file being extracted.
    public static var activeFile: (path: String, since: Date)? { readingLock.withLock { committing ?? reading } }
    nonisolated(unsafe) private static var reading: (path: String, since: Date)?
    nonisolated(unsafe) private static var committing: (path: String, since: Date)?
    private static let readingLock = NSLock()

    private static func startReading(_ path: String) {
        readingLock.withLock { reading = (path, Date()) }
    }

    private static func clearReading() {
        readingLock.withLock { reading = nil }
    }

    private static func startCommitting(_ path: String) {
        readingLock.withLock { committing = (path, Date()) }
    }

    private static func clearCommitting() {
        readingLock.withLock { committing = nil }
    }

    private func prepare(_ job: Job) -> PendingBatch {
        let pending = PendingBatch()
        jobsPrepared += 1
        let (options, folder, cancel) = (options, scratch.appendingPathComponent("batch-\(jobsPrepared)"),
                                         pending.cancelToken)
        preparing.async {
            pending.fulfill(Self.prepare(job, options: options, into: folder, cancel: cancel))
        }
        return pending
    }

    static func prepare(_ job: Job, options: IndexOptions, into folder: URL, cancel: CancelToken? = nil) -> Prepared {
        let batch = job.files
        var prepared = Prepared(batch: batch, step: job.step, folder: folder)
        if cancel?.isCancelled == true { return prepared }
        let url = URL(fileURLWithPath: batch[0].path)
        startReading(batch[0].path)
        defer { clearReading() }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            switch batch[0].kind {
            case .image, .screenshot:
                let screenshot = batch[0].kind == .screenshot
                var ready: [ReadyImage] = []
                for (slot, file) in batch.enumerated() {
                    if cancel?.isCancelled == true { break }
                    let url = URL(fileURLWithPath: file.path)
                    startReading(file.path)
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
                let text = try DocExtractor.text(of: url)
                let chunks = DocExtractor.chunks(text, limit: options.maxChunks + 1)
                let read = (job.step ?? 0..<options.docStep).clamped(to: 0..<min(chunks.count, options.maxChunks))
                prepared.payload = .doc(chunks: Array(chunks[read]), read: read, total: chunks.count,
                                        characters: text.count)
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
                prepared.payload = .code(try CodeExtractor.read(url, options: options))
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

    private func commit(_ prepared: Prepared, shouldStop: () -> Bool = { false },
                        abortOnReset: Bool = false) throws -> [(String, String?)] {
        let batch = prepared.batch
        let later = prepared.step != nil
        if let first = batch.first { Self.startCommitting(first.path) }
        defer { Self.clearCommitting() }
        if let step = prepared.step, let outcome = prepared.outcomes[0] {
            return [try stopReading(batch[0], at: step.lowerBound, because: outcome.detail ?? outcome.state)]
        }
        // In a mixed image batch where some files failed during `prepare` and others need the worker, run model adoption
        // BEFORE writing `prepared.outcomes` so `store.resetAll()` doesn't immediately revert those outcomes to pending.
        if !later, !prepared.outcomes.isEmpty, case .images(_, let ready) = prepared.payload, !ready.isEmpty {
            _ = try fullWorker()
        }
        var results = [(String, String?)](repeating: ("failed", nil), count: batch.count)
        for (slot, outcome) in prepared.outcomes {
            try store.finish(batch[slot].id, state: outcome.state, detail: outcome.detail)
            results[slot] = (outcome.state, outcome.detail)
        }
        do {
            switch prepared.payload {
            case .nothing:
                break
            case .images(let screenshot, let ready):
                try images(batch, screenshot: screenshot, ready: ready, results: &results)
            case .pdf(let pages, let read, let total, let title):
                results[0] = try pdf(batch[0], pages: pages, read: read, total: total, title: title, later: later,
                                     shouldStop: shouldStop, abortOnReset: abortOnReset)
            case .doc(let chunks, let read, let total, let characters):
                results[0] = try doc(batch[0], chunks: chunks, read: read, total: total, characters: characters,
                                     later: later, abortOnReset: abortOnReset)
            case .audio(let pieces, let duration):
                results[0] = try audio(batch[0], pieces: pieces, duration: duration, shouldStop: shouldStop)
            case .video(let frames, let sound, let duration):
                results[0] = try video(batch[0], frames: frames, sound: sound, duration: duration,
                                       shouldStop: shouldStop)
            case .code(let code):
                results[0] = try self.code(batch[0], code)
            }
        } catch let error as WorkerError {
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
            for (slot, file) in batch.enumerated() where prepared.outcomes[slot] == nil {
                try store.finish(file.id, state: "failed", detail: "\(error)")
                results[slot] = ("failed", "\(error)")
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
                        results: inout [(String, String?)]) throws {
        guard !ready.isEmpty else { return }
        let worker = try fullWorker()
        let vectors = try worker.embedImages(ready.map(\.image.path),
                                             budget: screenshot ? options.screenshotBudget : options.photoBudget)
        try store.db.transaction {
            for (position, item) in ready.enumerated() {
                let file = batch[item.slot]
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

    /// Pages `read` of a PDF (all of a short one, a step of a long one). A long one stays `partial` with `read_to` and
    /// `read_end` (pages, from 0) in its info until its last step.
    private func pdf(_ file: FileRecord, pages: [PDFExtractor.Page], read: Range<Int>, total: Int, title: String?,
                     later: Bool, shouldStop: () -> Bool, abortOnReset: Bool) throws -> (String, String?) {
        let end = min(total, options.maxPages)
        let unread = read.upperBound < end
        guard !pages.isEmpty || later || unread else {
            try store.finish(file.id, state: "skipped", detail: "no pages")
            return ("skipped", "no pages")
        }
        let title = title ?? URL(fileURLWithPath: file.path).deletingPathExtension().lastPathComponent
        let textPages = pages.filter { $0.imagePath == nil }
        // A page that's mostly digits (a table, a data listing) gets keyword search only.
        let wordPages = textPages.filter { SearchText.hasProse($0.text) }
        let imagePages = pages.filter { $0.imagePath != nil }
        let garbledPages = pages.filter { $0.garbled != nil }   // rendered too: among `imagePages`
        var textVectors: [Int: [Float]] = [:]   // by page number
        var imageVectors: [Embedding] = []
        var garbledVectors: [[Float]] = []
        if !wordPages.isEmpty || !imagePages.isEmpty || !garbledPages.isEmpty {
            let worker = try fullWorker(abortOnReset: abortOnReset)
            if !wordPages.isEmpty {
                let vectors = try worker.embedTexts(wordPages.map {
                    Prompts.document(title: title, text: String($0.text.prefix(4000)))
                })
                for (page, vector) in zip(wordPages, vectors) where Vectors.isValid(vector) {
                    textVectors[page.number] = vector
                }
            }
            if !imagePages.isEmpty {
                imageVectors = try embedImagesChunked(worker, paths: imagePages.compactMap(\.imagePath),
                                                      budget: options.pageBudget, shouldStop: shouldStop)
            }
            if !garbledPages.isEmpty {
                garbledVectors = try worker.embedTexts(garbledPages.map {
                    Prompts.document(title: title, text: String($0.garbled!.prefix(4000)))
                })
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
        let anySearchableOutput = !textPages.isEmpty || validGarbledCount > 0 || !validImagePages.isEmpty
        if !imagePages.isEmpty, imageSucceeded == 0, !anySearchableOutput {
            let reason = firstImageError ?? "image embedding failed"
            if later {
                return try stopReading(file, at: read.lowerBound, because: reason)
            }
            try store.finish(file.id, state: "failed", detail: reason)
            return ("failed", reason)
        }

        try store.db.transaction {
            // Meaning only: the garbled words are never shown or matched against what you type.
            for (page, vector) in zip(garbledPages, garbledVectors) where Vectors.isValid(vector) {
                try store.addSegment(file: file.id, kind: .page, modality: .text, loc: Double(page.number), vector: vector)
            }
            for page in textPages {
                try store.addSegment(file: file.id, kind: .page, modality: .text, loc: Double(page.number),
                                     excerpt: excerpt(page.text), text: page.text, vector: textVectors[page.number])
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

    /// Chunks `read` of a document (all of a short one, a step of a long one), the way `pdf` reads pages.
    private func doc(_ file: FileRecord, chunks: [String], read: Range<Int>, total: Int, characters: Int, later: Bool,
                     abortOnReset: Bool) throws -> (String, String?) {
        guard total > 0 else {
            try store.finish(file.id, state: "skipped", detail: "no text")
            return ("skipped", "no text")
        }
        let title = URL(fileURLWithPath: file.path).deletingPathExtension().lastPathComponent
        // Text that's mostly digits (a data dump saved as .txt) gets keyword search only.
        let worded = chunks.indices.filter { SearchText.hasProse(chunks[$0]) }
        let vectors = worded.isEmpty ? [] : try fullWorker(abortOnReset: abortOnReset).embedTexts(worded.map {
            Prompts.document(title: title, text: chunks[$0])
        })
        var vector: [Int: [Float]] = [:]
        for (idx, vec) in zip(worded, vectors) where Vectors.isValid(vec) {
            vector[idx] = vec
        }
        if !worded.isEmpty, vector.isEmpty {
            let reason = "text embedding returned invalid vectors"
            if later { return try stopReading(file, at: read.lowerBound, because: reason) }
            try store.finish(file.id, state: "failed", detail: reason)
            return ("failed", reason)
        }
        let end = min(total, options.maxChunks)
        let unread = read.upperBound < end
        try store.db.transaction {
            for (offset, chunk) in chunks.enumerated() {
                try store.addSegment(file: file.id, kind: .chunk, modality: .text,
                                     loc: Double(read.lowerBound + offset + 1), excerpt: excerpt(chunk), text: chunk,
                                     vector: vector[offset])
            }
            var info = ["chunks": "\(end)", "chars": "\(characters)"]
            info["read_to"] = unread ? "\(read.upperBound)" : nil
            info["read_end"] = unread ? "\(end)" : nil
            let detail = unread ? "read to chunk \(read.upperBound) of \(end)" : end < total ? "the first \(end) chunks" : nil
            try store.finish(file.id, state: unread ? "partial" : "done", detail: detail, info: info)
        }
        let span = later ? "chunks \(read.lowerBound + 1)–\(read.upperBound) of \(end)"
            : unread ? "\(chunks.count) of \(end) chunks" : "\(chunks.count) chunks"
        return (unread ? "partial" : "done",
                span + (worded.count < chunks.count ? ", \(chunks.count - worded.count) for keywords only" : ""))
    }

    /// A code file's stretches of lines (a notebook's of cells), each embedded with the file's path in its repo as its
    /// title, and kept with its lines for keyword search and for opening at the place.
    private func code(_ file: FileRecord, _ code: CodeExtractor.File) throws -> (String, String?) {
        guard !code.pieces.isEmpty else {
            try store.finish(file.id, state: "skipped", detail: "no code")
            return ("skipped", "no code")
        }
        // Lines that are mostly numbers and symbols (a table of constants) get keyword search only.
        let worded = code.pieces.indices.filter { SearchText.hasWords(code.pieces[$0].text) }
        let vectors = worded.isEmpty ? [] : try fullWorker().embedTexts(worded.map {
            Prompts.document(title: code.title, text: code.pieces[$0].text)
        })
        var vector: [Int: [Float]] = [:]
        for (idx, vec) in zip(worded, vectors) where Vectors.isValid(vec) {
            vector[idx] = vec
        }
        if !worded.isEmpty, vector.isEmpty {
            let reason = "code embedding returned invalid vectors"
            try store.finish(file.id, state: "failed", detail: reason)
            return ("failed", reason)
        }
        try store.db.transaction {
            for (offset, piece) in code.pieces.enumerated() {
                try store.addSegment(file: file.id, kind: code.cells == nil ? .lines : .cells, modality: .text,
                                     loc: Double(piece.first), locEnd: Double(piece.last),
                                     excerpt: CodeExtractor.summary(piece.text), text: piece.text, vector: vector[offset])
            }
            var info = ["lines": "\(code.lines)"]
            info["cells"] = code.cells.map(String.init)
            info["repo"] = code.repo
            try store.finish(file.id, state: "done", info: info)
        }
        return ("done", "\(code.pieces.count) stretches, \(code.cells.map { "\($0) cells" } ?? "\(code.lines) lines")"
                + (worded.count < code.pieces.count ? ", \(code.pieces.count - worded.count) for keywords only" : ""))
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
