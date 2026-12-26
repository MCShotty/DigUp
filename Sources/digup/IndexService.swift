import DigUpKit
import Foundation
#if os(Windows)
import WinSDK
#endif

/// `digup index-service`: the app's indexing helper, one process per stretch of work.
///
/// Extraction (Vision OCR, ImageIO, PDFKit, AVFoundation) runs here and not in the app. Vision alone keeps ~100 MB
/// of models cached in whatever process ran OCR (measured: the app went from 16 to 93 MB after indexing 11
/// screenshots, and stayed there), and all of it goes back to the system when this process exits.
///
/// Protocol: one command per line on stdin, one JSON event per line on stdout.
///   stdin:  sync | sync code | retry failed | retry failed code | stop | backfill on | backfill off   (EOF = stop)
///   stdout: {"event": "missing" | "pruned" | "scanning" | "sync" | "requeued" | "file" | "rest" | "summary" |
///            "waiting" | "idle" | "error" | "exit", ...}; events about the code index say "code": true
///
/// The loop: sync, index what the sync just queued (if it's a few files: new files go first, on any power source),
/// then the backfill if allowed; then the code index the same way (`--code-root`: its own sync, asked for with
/// "sync code"; its folders are crawled with the first sync, so their counts show at once); then the rest of long
/// files (`Indexer.finishLongFiles`) under the same rules. Between batches it yields to stop and to "backfill off" at
/// once, and to a new sync once indexing has had about as long as the last sync took (`yieldAt`). When it's done it
/// keeps a warm worker for `linger` seconds (screenshots come in bursts), then exits.
///
/// Before the model has downloaded it only syncs (file names are searchable at once), says it's "waiting", and exits.
/// Folders that aren't there (an unplugged drive) or can't be read are skipped, and what was indexed from them stays.
/// That's checked before every sync, not once: a drive ejected while this runs must not crawl as "all deleted".
final class IndexService: @unchecked Sendable {
    /// One index: its store, its indexer, its folders.
    struct Part {
        let store: IndexStore
        let indexer: Indexer
        /// The chosen folders, there or not.
        let roots: [URL]
        /// When set, files under none of these folders leave the index (folders taken out of the app).
        let keepOnly: [URL]?
        var code: Bool { store.file.lastPathComponent == IndexStore.codeFile }
    }

    private let main: Part
    /// The code index (`--code-root`), when there are code folders.
    private let code: Part?
    /// The index folder (where `Watchdog` leaves a note about a file it stopped on).
    private let folder: URL
    private let model: SharedEmbedder
    /// The last report of folders that aren't there or can't be read, by index (said again only when it changes).
    private var unavailable: [Bool: (missing: [String], unreadable: [String])] = [:]
    private let modelReady: () -> Bool
    private let newFilesLimit: Int
    /// A pass's progress by index (code or not): files done and the total so far, across the runs a pass takes (a sync
    /// between runs adds files and must not start the apps' bar over). Cleared when the index goes idle.
    private var pass: [Bool: (done: Int, total: Int)] = [:]
    /// Files committed per index since the last idle `PRAGMA optimize` + passive WAL checkpoint.
    private var committedSinceMaintain: [Bool: Int] = [:]
    private let linger: Double

    private let lock = NSLock()
    private var syncRequested = true       // the first thing it does
    private var codeSyncRequested = true
    private var retryFailedRequested = false
    private var retryCodeFailedRequested = false
    private var stopRequested = false
    private var backfillAllowed: Bool
    /// A sync asked for while files are being indexed waits until then, tracked per index (`false` main, `true` code)
    /// so a quick code sync never clobbers a long main sync's cooldown. Indexing gets at least as long as the sync
    /// before it (2 s at the least).
    private var yieldAt: [Bool: Date] = [:]
    private let wake = DispatchSemaphore(value: 0)

    init(main: Part, code: Part?, folder: URL, model: SharedEmbedder, modelReady: @escaping () -> Bool,
         backfill: Bool, newFilesLimit: Int, linger: Double) {
        self.main = main
        self.code = code
        self.folder = folder
        self.model = model
        self.modelReady = modelReady
        self.backfillAllowed = backfill
        self.newFilesLimit = newFilesLimit
        self.linger = linger
        for part in [main] + (code.map { [$0] } ?? []) where part.indexer.onWorkerFailure == nil {
            part.indexer.onWorkerFailure = { [model] in model.reset() }
        }
    }

    private var parts: [Part] { [main] + (code.map { [$0] } ?? []) }

    func serve() -> Int32 {
        removeStaleScratchFolders()
        do {
            // A file an earlier helper had to stop on (`Watchdog`) isn't read again until it changes.
            if let stopped = StoppedFile.take(from: folder), let path = stopped.path {
                for part in parts {
                    guard try part.store.markStopped(path, why: stopped.why) else { continue }
                    emit(["event": "stopped", "path": path, "why": stopped.why, "code": part.code])
                }
            }
            let again = try main.store.readAgainOnce()   // what older indexes couldn't read: scans' words, SVGs
            if again > 0 { emit(["event": "rescan", "files": again]) }
            for part in parts {
                try part.indexer.checkModel()   // a new model: everything is queued again
                if let keepOnly = part.keepOnly {
                    let pruned = try part.store.prune(keepingUnder: keepOnly.map(\.path))
                    if pruned > 0 { emit(["event": "pruned", "files": pruned, "code": part.code]) }
                }
            }
        } catch {
            emit(["event": "error", "message": "\(error)", "fatal": true])
            finish()
            return 1
        }
        Thread.detachNewThread { [self] in readCommands() }
        var newFiles = Set<Int64>(), newCode = Set<Int64>()
        var codeCounted = code == nil
        var failed = false
        while true {
            if lock.withLock({ () -> Bool in defer { syncRequested = false }; return syncRequested }) {
                sync(main, into: &newFiles)
            }
            if lock.withLock({ () -> Bool in defer { retryFailedRequested = false }; return retryFailedRequested }) {
                retryFailed(main, into: &newFiles)
            }
            if lock.withLock({ stopRequested }) { break }
            // The code folders are crawled with the first sync, so their counts show from the start (a big first pass
            // of the main index takes hours); their files are read once the main index has nothing waiting, below.
            if !codeCounted, let code {
                codeCounted = true
                if lock.withLock({ () -> Bool in defer { codeSyncRequested = false }; return codeSyncRequested }) {
                    sync(code, into: &newCode)
                }
            }
            if let code {
                if lock.withLock({ () -> Bool in defer { retryCodeFailedRequested = false }; return retryCodeFailedRequested }) {
                    retryFailed(code, into: &newCode)
                }
            } else {
                lock.withLock { retryCodeFailedRequested = false }
            }
            if lock.withLock({ stopRequested }) { break }
            guard modelReady() else {
                // Nothing to embed with yet; the app starts another helper once the download is done.
                emitCounts("waiting", ["for": "model"])
                break
            }
            if !newFiles.isEmpty {
                guard run(main, only: newFiles) else { failed = true; break }
                if lock.withLock({ stopRequested }) { break }
                newFiles = left(main, of: newFiles)
                continue
            }
            if (try? main.store.pendingCount()) ?? 0 > 0, lock.withLock({ backfillAllowed }) {
                guard run(main, only: nil) else { failed = true; break }
                if lock.withLock({ stopRequested }) { break }
                if lock.withLock({ syncRequested || retryFailedRequested }) { continue }
            }
            // The code index once the main one has nothing waiting: its own sync (code changes come in a while after
            // they settle), what it just queued at once, the rest under the backfill's rules.
            if let code, (try? main.store.pendingCount()) ?? 1 == 0 || !lock.withLock({ backfillAllowed }) {
                if lock.withLock({ () -> Bool in defer { codeSyncRequested = false }; return codeSyncRequested }) {
                    sync(code, into: &newCode)
                }
                if lock.withLock({ () -> Bool in defer { retryCodeFailedRequested = false }; return retryCodeFailedRequested }) {
                    retryFailed(code, into: &newCode)
                }
                if lock.withLock({ stopRequested }) { break }
                if !newCode.isEmpty {
                    guard run(code, only: newCode) else { failed = true; break }
                    if lock.withLock({ stopRequested }) { break }
                    newCode = left(code, of: newCode)
                    continue
                }
                if (try? code.store.pendingCount()) ?? 0 > 0, lock.withLock({ backfillAllowed }) {
                    guard run(code, only: nil) else { failed = true; break }
                    if lock.withLock({ stopRequested }) { break }
                    if lock.withLock({ syncRequested || codeSyncRequested || retryFailedRequested || retryCodeFailedRequested }) {
                        continue
                    }
                }
            }
            // Once nothing is waiting: the rest of long PDFs and documents, the same way.
            if lock.withLock({ backfillAllowed }), (try? main.store.pendingCount()) ?? 1 == 0,
               (try? code?.store.pendingCount() ?? 0) ?? 1 == 0, (try? main.store.unfinishedCount().files) ?? 0 > 0 {
                guard finishLongFiles() else { failed = true; break }
                if lock.withLock({ stopRequested }) { break }
                if lock.withLock({ syncRequested || codeSyncRequested || retryFailedRequested || retryCodeFailedRequested }) {
                    continue
                }
            }
            if lock.withLock({ stopRequested }) { break }
            let hasPendingCommand = lock.withLock {
                syncRequested || retryFailedRequested
                    || (code != nil && (codeSyncRequested || retryCodeFailedRequested))
            }
            if hasPendingCommand || !newFiles.isEmpty || (code != nil && !newCode.isEmpty) { continue }
            // Re-check backfill work so a `backfill off` → `backfill on` race right after yielding never emits a false
            // "idle" or exits with pending/unfinished files still queued.
            if lock.withLock({ backfillAllowed }),
               parts.contains(where: { (try? $0.store.pendingCount()) ?? 0 > 0 })
                   || (try? main.store.unfinishedCount().files) ?? 0 > 0 {
                continue
            }
            maintainIdleDatabases()
            pass = [:]   // the pass is over: the next one counts from zero
            emitCounts("idle")
            // Nothing warm to keep around: leave now. Else wait a little for more work.
            guard model.isRunning, waitForWork() else { break }
        }
        finish()
        emit(["event": "exit"])
        return failed ? 1 : 0
    }

    private func finish() {
        for part in parts { part.indexer.finish() }
        model.close()
    }

    /// Runs non-blocking SQLite maintenance (`PRAGMA optimize` and passive WAL checkpoint) before idling after large
    /// indexing passes so planner statistics stay fresh and `-wal` frames fold back without stalling readers.
    private func maintainIdleDatabases() {
        for part in parts where (committedSinceMaintain[part.code] ?? 0) >= 100 {
            committedSinceMaintain[part.code] = 0
            try? part.store.db.execute("PRAGMA optimize;")
            try? part.store.db.query("PRAGMA wal_checkpoint(PASSIVE)") { _ in }
        }
    }

    /// New files a run stopped before (a sync or stop came first): kept for the next round. Done: anything still
    /// pending joins the backfill.
    private func left(_ part: Part, of files: Set<Int64>) -> Set<Int64> {
        let yielded = lock.withLock {
            syncRequested || stopRequested || retryFailedRequested
                || (part.code && (codeSyncRequested || retryCodeFailedRequested))
        }
        return yielded ? Set((try? part.store.pending(limit: nil, only: files).map(\.id)) ?? []) : []
    }

    /// Scratch folders ($TMPDIR/DigUp-<pid>) of indexing processes that are gone (killed mid-batch).
    private func removeStaleScratchFolders() {
        let temp = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? [] {
            guard name.hasPrefix("DigUp-"), let pid = Int32(name.dropFirst("DigUp-".count)),
                  pid != ProcessInfo.processInfo.processIdentifier, Self.isGone(pid) else { continue }
            try? FileManager.default.removeItem(at: temp.appendingPathComponent(name))
        }
    }

    /// No process has this id now.
    private static func isGone(_ pid: Int32) -> Bool {
        #if os(Windows)
        guard let process = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(pid)) else {
            return GetLastError() != DWORD(ERROR_ACCESS_DENIED)
        }
        defer { CloseHandle(process) }
        var code: DWORD = 0
        return GetExitCodeProcess(process, &code) && code != 259   // STILL_ACTIVE
        #else
        return kill(pid, 0) != 0 && errno == ESRCH
        #endif
    }

    /// A part's chosen folders that are there and readable right now; also what `pending` and the counts look at.
    private func availableRoots(_ part: Part) -> [URL] {
        let missing = part.roots.filter { !Arguments.isFolder($0) }
        let unreadable = part.roots.filter { !missing.contains($0) && !Arguments.isReadable($0) }
        let report = (missing.map(\.path), unreadable.map(\.path))
        if unavailable[part.code].map({ $0 != report }) ?? !(missing.isEmpty && unreadable.isEmpty) {
            emit(["event": "missing", "folders": report.0, "unreadable": report.1, "code": part.code])
        }
        unavailable[part.code] = report
        let available = part.roots.filter { !missing.contains($0) && !unreadable.contains($0) }
        part.store.scope = available.map(\.path)
        return available
    }

    private func retryFailed(_ part: Part, into newFiles: inout Set<Int64>) {
        do {
            _ = availableRoots(part)
            let result = try part.store.requeueFailed()
            if result.requeued > 0, result.ids.count <= newFilesLimit {
                newFiles.formUnion(result.ids)
            }
            emit(["event": "requeued", "count": result.requeued, "code": part.code])
        } catch {
            emit(["event": "error", "message": "retry failed: \(error)", "code": part.code])
        }
    }

    private func sync(_ part: Part, into newFiles: inout Set<Int64>) {
        let started = Date()
        defer {
            let took = Date().timeIntervalSince(started)
            lock.withLock { yieldAt[part.code] = Date() + max(took, 2) }
        }
        do {
            let roots = availableRoots(part)
            emit(["event": "scanning", "checked": 0, "code": part.code])
            let summary = try part.indexer.sync(roots) { progress in
                var event: [String: Any] = ["event": "scanning", "checked": progress.checked, "code": part.code]
                if let root = progress.root { event["root"] = root }
                emit(event)
            }
            if summary.queued.count <= newFilesLimit { newFiles.formUnion(summary.queued) }
            emitCounts("sync", [
                "code": part.code,
                "new": newFiles.count,   // about to be indexed, whatever the power source
                "added": summary.added, "changed": summary.changed, "moved": summary.moved,
                "removed": summary.removed, "unchanged": summary.unchanged,
                "ms": Int(Date().timeIntervalSince(started) * 1000),
                "started": started.timeIntervalSince1970,   // the app checks its sync request came before this
                "left_out": summary.crawl.leftOut,          // chosen folder → reason → files, for the Folders tab
            ])
        } catch {
            emit(["event": "error", "message": "sync failed: \(error)", "code": part.code])
        }
    }

    /// Embeds a part's pending files (`only` some). False when indexing has to stop (the worker died, or the index was
    /// built with other settings).
    private func run(_ part: Part, only ids: Set<Int64>?) -> Bool {
        let started = Date()
        let isNew = ids != nil
        // Cumulative over the pass: what earlier runs did, plus everything pending now (or just the new burst when
        // backfill is paused/on battery so the bar never flashes `1 / 10001` before going idle).
        var soFar = pass[part.code] ?? (done: 0, total: 0)
        let pendingTotal: Int
        if let ids, !lock.withLock({ backfillAllowed }) {
            pendingTotal = ids.count
        } else {
            pendingTotal = (try? part.store.pendingCount()) ?? 0
        }
        soFar.total = max(soFar.total, soFar.done + pendingTotal)
        var doneThisRun = 0
        defer {
            pass[part.code] = (done: soFar.done + doneThisRun, total: soFar.total)
            committedSinceMaintain[part.code, default: 0] += doneThisRun
        }
        do {
            let states = try part.indexer.run(only: ids, shouldStop: { [self] in
                lock.withLock {
                    let canYield = Date() >= (yieldAt[part.code] ?? .distantPast)
                    return stopRequested || (!isNew && !backfillAllowed)
                        || retryFailedRequested || (part.code && retryCodeFailedRequested)
                        || (canYield && (syncRequested || (part.code && codeSyncRequested)))
                }
            }, onStart: { file in
                emit(["event": "reading", "path": file.path, "kind": file.kind.rawValue, "code": part.code])
            }, onEvent: { event in
                doneThisRun = event.done
                soFar.total = max(soFar.total, soFar.done + event.total)
                emit(["event": "file", "new": isNew, "done": soFar.done + event.done, "total": soFar.total,
                      "path": event.path, "kind": event.kind.rawValue, "state": event.state, "seconds": event.seconds,
                      "note": event.note ?? "", "code": part.code])
            })
            if !states.isEmpty {
                emit(["event": "summary", "new": isNew, "states": states, "code": part.code,
                      "ms": Int(Date().timeIntervalSince(started) * 1000)])
            }
            return true
        } catch {
            emit(["event": "error", "message": "\(error)", "fatal": true, "code": part.code])
            return false
        }
    }

    /// The rest of long files (`Indexer.finishLongFiles`), yielding as the backfill does. False when indexing has to
    /// stop.
    private func finishLongFiles() -> Bool {
        let started = Date()
        do {
            let states = try main.indexer.finishLongFiles(shouldStop: { [self] in
                lock.withLock {
                    let canYield = Date() >= (yieldAt[false] ?? .distantPast)
                    return stopRequested || !backfillAllowed
                        || retryFailedRequested || (code != nil && retryCodeFailedRequested)
                        || (canYield && (syncRequested || (codeSyncRequested && code != nil)))
                }
            }, onStart: { file in
                emit(["event": "reading", "path": file.path, "kind": file.kind.rawValue, "code": false])
            }, onStep: { step in
                emit(["event": "rest", "done": step.done, "total": step.total, "files": step.files, "path": step.path,
                      "kind": step.kind.rawValue, "state": step.state, "seconds": step.seconds, "note": step.note ?? ""])
            })
            let finishedCount = states.values.reduce(0, +)
            committedSinceMaintain[false, default: 0] += finishedCount
            if !states.isEmpty {
                emit(["event": "summary", "rest": true, "states": states,
                      "ms": Int(Date().timeIntervalSince(started) * 1000)])
            }
            return true
        } catch {
            emit(["event": "error", "message": "\(error)", "fatal": true])
            return false
        }
    }

    /// Waits up to `linger` seconds for something to do. False: time's up, or told to stop.
    private func waitForWork() -> Bool {
        let deadline = DispatchTime.now() + linger
        while wake.wait(timeout: deadline) == .success {
            let (sync, codeSync, retry, retryCode, stop, backfill) = lock.withLock {
                (syncRequested, codeSyncRequested, retryFailedRequested, retryCodeFailedRequested,
                 stopRequested, backfillAllowed)
            }
            if stop { return false }
            if sync || (codeSync && code != nil) || retry || (retryCode && code != nil) { return true }
            if backfill, parts.contains(where: { (try? $0.store.pendingCount()) ?? 0 > 0 })
                || (try? main.store.unfinishedCount().files) ?? 0 > 0 {
                return true
            }
        }
        return false
    }

    private func readCommands() {
        while let line = readLine() {
            lock.withLock {
                switch line.trimmingCharacters(in: .whitespaces) {
                case "sync": syncRequested = true
                case "sync code": codeSyncRequested = true
                case "retry failed": retryFailedRequested = true
                case "retry failed code": retryCodeFailedRequested = true
                case "stop": stopRequested = true
                case "backfill on": backfillAllowed = true
                case "backfill off": backfillAllowed = false
                default: break
                }
            }
            wake.signal()
        }
        lock.withLock { stopRequested = true }   // the app went away
        wake.signal()
    }

    /// An event with both indexes' counts: the main one's as they are, the code index's prefixed "code_".
    private func emitCounts(_ event: String, _ extra: [String: Any] = [:]) {
        var fields = extra
        fields["event"] = event
        for part in parts {
            guard let counts = try? part.store.counts() else { continue }
            let prefix = part.code ? "code_" : ""
            var files = 0, searchable = 0, pending = 0
            for states in counts.byKindAndState.values {
                for (state, count) in states {
                    files += count
                    if state == "done" || state == "partial" { searchable += count }
                    if state == "pending" { pending += count }
                }
            }
            fields[prefix + "files"] = files
            fields[prefix + "searchable"] = searchable
            fields[prefix + "pending"] = pending
            fields[prefix + "vectors"] = counts.vectors
            if !part.code { fields["unfinished"] = counts.unfinished }   // long files with pages or chunks left to read
        }
        emit(fields)
    }
}

/// One model for both indexes, started when the first file needs it and closed when the helper is done. The indexers
/// get it as an `Embedder` whose `close` leaves it be, since the other may be using it; when an indexer recovers from
/// a `WorkerError`, `reset(ifMatching:)` closes and drops the dead worker so the next `embedder()` starts a fresh one.
final class SharedEmbedder: @unchecked Sendable {
    /// Per-indexer handle tracking the last `Embedder` issued to that indexer so `onWorkerFailure` resets only the
    /// failed underlying worker instance.
    final class Lease: @unchecked Sendable {
        private let shared: SharedEmbedder
        private let lock = NSLock()
        private var issued: (any Embedder)?

        init(_ shared: SharedEmbedder) {
            self.shared = shared
        }

        func acquire() throws -> any Embedder {
            let kept = try shared.embedder()
            lock.withLock { issued = kept }
            return kept
        }

        func invalidate() {
            let failed = lock.withLock { () -> (any Embedder)? in
                defer { issued = nil }
                return issued
            }
            shared.reset(ifMatching: failed)
        }
    }

    private let lock = NSLock()
    private let make: () throws -> any Embedder
    private var model: (any Embedder)?

    init(_ make: @escaping () throws -> any Embedder) {
        self.make = make
    }

    var isRunning: Bool { lock.withLock { model != nil } }

    func embedder() throws -> any Embedder {
        let current: any Embedder = try lock.withLock {
            if let existing = model { return existing }
            let created = try make()
            model = created
            return created
        }
        return Kept(current)
    }

    /// Discards and closes the shared worker if it still matches `failed` (or unconditionally when `failed == nil`),
    /// preventing a dead `EmbeddingWorker` from being handed back out on recovery retries.
    func reset(ifMatching failed: (any Embedder)? = nil) {
        let toClose: (any Embedder)? = lock.withLock {
            guard let current = model else { return nil }
            if let failed {
                let target = (failed as? Kept)?.model ?? failed
                guard ObjectIdentifier(current) == ObjectIdentifier(target) else { return nil }
            }
            model = nil
            return current
        }
        toClose?.close()
    }

    func close() {
        let toClose: (any Embedder)? = lock.withLock {
            defer { model = nil }
            return model
        }
        toClose?.close()
    }

    private final class Kept: Embedder {
        let model: any Embedder
        init(_ model: any Embedder) { self.model = model }
        var info: WorkerInfo { model.info }
        func embedTexts(_ texts: [String]) throws -> [[Float]] { try model.embedTexts(texts) }
        func embedImages(_ paths: [String], budget: Int) throws -> [Embedding] {
            try model.embedImages(paths, budget: budget)
        }
        func embedAudio(_ paths: [String]) throws -> [Embedding] { try model.embedAudio(paths) }
        func close() {}
    }
}

/// One JSON object per line on stdout via `ProtocolOutput` (isolated from native library stdout chatter and written
/// straight to the file descriptor). A closed pipe is ignored rather than throwing.
func emit(_ fields: [String: Any]) {
    ProtocolOutput.writeJSON(fields)
}
