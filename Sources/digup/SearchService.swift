import DigUpKit
import Foundation

/// `digup search-service`: the app's searcher as a process, for shells that can't link DigUpKit (the Windows and Linux
/// shell). It keeps the index open and the query encoder warm, so a search while typing costs what it costs
/// in the Mac app (tens of milliseconds), not a process start.
///
/// Protocol: one JSON request per line on stdin, one JSON response per line on stdout, carrying the request's `id`.
///   {"op":"search","q":…,"code":bool,"kinds":[…],"limit":n,"meaning":bool,"prefix_last":bool}
///       → {"hits":[…], "strong":n, "meaning":bool, "ms":{"embed":…,"search":…}}
///         `meaning` false: keyword-only (while typing, or while the encoder isn't ready); `strong`: the weaker-matches
///         fold (`Searcher.strongCount`); each hit has the fields of `digup search --json` plus segment_id, modified,
///         size and info.
///   {"op":"embed_ahead","q":…,"code":bool}   → {"ok":true}: embeds and caches the text (the panel sends what's typed so
///                                               far on every keystroke, so the pause's vector is usually ready)
///   {"op":"text","segment":id,"code":bool}    → {"text":…}: the part of a file a hit points at, for the preview
///   {"op":"render","path":…,"kind":"pdf|video|image","loc":n,"pixels":n} → {"image":path}: a JPEG for a preview or a
///                                               thumbnail (a PDF's page `loc`, a video's frame at `loc` seconds, or a
///                                               picture a web view can't show, such as HEIC), made beside the requests
///                                               (typing never waits on one) and kept in <index>/previews until the
///                                               next start
///   {"op":"reload"}                           → {"ok":true,"vectors":n,"code_vectors":n}: after indexing changed the index
///   {"op":"summaries","code":bool}            → {"roots":[{"path","missing","unreadable","files","indexed","pending",
///                                               "failed","skipped","unfinished","kinds":{kind: n}}]}: what's indexed
///                                               under each chosen folder (each code folder, with `code`)
///   {"op":"folders","roots":[…],"skipped":[…],"types":[…],"code_roots":[…],"code_skipped":[…]} → {"ok":true}: each
///                                               optional; no code folders closes the code index
///   {"op":"prewarm"}                          → {"ok":true}: starts the encoder and loads the vectors (the panel opening)
///   {"op":"status"}                           → {"encoder":"stopped|starting|ready|unavailable","vectors":n,"files":n,
///                                               "searchable":n,"pending":n,"unfinished":n,…}
///   {"op":"quit"}                             → {"ok":true}, then exit
/// The encoder exits after `--encoder-idle` seconds without a query and the vectors are released (as in the app);
/// keyword search keeps working and the next query brings both back. After twice that time the process itself exits
/// (its memory back to the system; a shell starts it again on the next request).
final class SearchService: @unchecked Sendable {
    private struct QueryVec: Sendable {
        let values: [Float]
        let source: String
    }

    private struct RenderEntry: Sendable {
        let path: String
        let baseKey: String
        var usedAt: UInt64
    }

    private static let maxRenderedPreviews = 500
    private static let encoderRetryBackoff: TimeInterval = 30

    private let directory: URL
    // Owned strictly by `searchQueue`.
    private var store: IndexStore
    private var searcher: Searcher
    private var codeStore: IndexStore?
    private var codeSearcher: Searcher?
    private var roots: [String], skipped: [String], types: Set<String>, codeRoots: [String], codeSkipped: [String]
    private var warnedAboutSource = false

    private let idleSeconds: Double
    private let log: URL

    // Separate serial lanes: keyword search never waits behind cold encoder startup or stale `embed_ahead`.
    private let searchQueue = DispatchQueue(label: "DigUp.search", qos: .userInitiated)
    private let encoderQueue = DispatchQueue(label: "DigUp.encoder", qos: .userInitiated)

    // Owned strictly by `encoderQueue`.
    private var encoder: (any Embedder)?

    // Lightweight shared coordination state (leaf lock: never held across I/O, queue sync, or model work).
    private let stateLock = NSLock()
    private var encoderState = "stopped"
    private var encoderRunning = false
    private var encoderFailedAt: Date?
    private var vectorsResident = false
    private var hasCodeRoots: Bool
    private var vectorCache: [String: QueryVec] = [:]
    private var newestTyped: String?
    private var lastQuery = Date()
    private var activeRequests = 0
    private var activeRenders = 0
    private var shuttingDown = false

    /// Renders for previews: two at a time off the stdin loop, deduplicated in-flight, bounded LRU with disk eviction.
    private let previews: URL
    private var rendered: [String: RenderEntry] = [:]
    private var renderTick: UInt64 = 0
    private var inFlightRenders: [String: [@Sendable (Result<String, any Error>) -> Void]] = [:]
    private let renderLock = NSLock()
    private let renderLookupQueue = DispatchQueue(label: "DigUp.render.lookup", qos: .userInitiated)
    private let renderDispatchQueue = DispatchQueue(label: "DigUp.render.dispatch", qos: .userInitiated)
    private let renderWorkQueue = DispatchQueue(label: "DigUp.render.work", qos: .userInitiated, attributes: .concurrent)
    private let renderSlots = DispatchSemaphore(value: 2)

    init(index: URL, roots: [String], skipped: [String], types: Set<String>, codeRoots: [String],
         codeSkipped: [String], idleSeconds: Double) throws {
        directory = index
        store = try IndexStore(directory: index, file: IndexStore.mainFile)
        searcher = try Searcher(store: store, loadVectors: false)
        self.roots = roots
        self.skipped = skipped
        self.types = types
        self.codeRoots = codeRoots
        self.codeSkipped = codeSkipped
        hasCodeRoots = !codeRoots.isEmpty
        self.idleSeconds = idleSeconds
        log = index.appendingPathComponent("worker-query.log")
        previews = index.appendingPathComponent("previews")
        try? FileManager.default.removeItem(at: previews)
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        try openCode()
    }

    /// The code index is open while there are code folders: without any, a shell can delete it (Windows won't delete an
    /// open file).
    private func openCode() throws {
        guard !codeRoots.isEmpty else { return }
        let store = try IndexStore(directory: directory, file: IndexStore.codeFile)
        codeStore = store
        codeSearcher = try Searcher(store: store, loadVectors: false)
    }

    func serve() -> Int32 {
        Thread.detachNewThread { [self] in idleWatch() }
        while let line = readLine() {
            guard let data = line.data(using: .utf8),
                  let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let id: Any = request["id"] ?? NSNull()
            guard let op = request["op"] as? String else {
                write(["id": id, "ok": false, "error": "no op"])
                continue
            }
            if op == "quit" {
                stateLock.withLock { shuttingDown = true }
                write(["id": id, "ok": true])
                shutdown()
                return 0
            }
            stateLock.withLock { lastQuery = Date() }
            let sendableID = UncheckedSendable(id)

            switch op {
            case "render":
                let sendableRequest = UncheckedSendable(request)
                let token = beginRender()
                renderLookupQueue.async { [self] in
                    handleRender(id: sendableID, request: sendableRequest, token: token)
                }

            case "embed_ahead":
                let text = request["q"] as? String ?? ""
                let code = request["code"] as? Bool ?? false
                let key = Self.cacheKey(text, code: code)
                stateLock.withLock { newestTyped = key }
                let token = beginRequest()
                encoderQueue.async { [self] in
                    _ = token
                    if !text.isEmpty, stateLock.withLock({ newestTyped == key && !shuttingDown }) {
                        _ = embedVector(for: text, code: code)
                    }
                    write(["id": sendableID.value, "ok": true])
                }

            case "search":
                let text = request["q"] as? String ?? ""
                let code = request["code"] as? Bool ?? false
                let kinds = (request["kinds"] as? [String]).map { Set($0.compactMap(FileKind.init(rawValue:))) }
                let limit = max(0, request["limit"] as? Int ?? 40)
                let wantMeaning = request["meaning"] as? Bool ?? true
                let prefixLast = request["prefix_last"] as? Bool ?? false
                let started = Date()

                if code && !stateLock.withLock({ hasCodeRoots }) {
                    write(["id": id, "hits": [], "strong": 0, "meaning": false, "ms": ["embed": 0, "search": 0]])
                    continue
                }

                let token = beginRequest()
                let runSearch: @Sendable (QueryVec?, Date) -> Void = { [self] qvec, embedded in
                    searchQueue.async { [self] in
                        _ = token
                        var reply: [String: Any]
                        do {
                            reply = try executeSearch(text: text, code: code, kinds: kinds, limit: limit,
                                                      prefixLast: prefixLast, qvec: qvec, started: started,
                                                      embedded: embedded)
                        } catch {
                            reply = ["ok": false, "error": String("\(error)".prefix(500))]
                        }
                        reply["id"] = sendableID.value
                        write(reply)
                    }
                }

                if wantMeaning && !text.isEmpty {
                    let key = Self.cacheKey(text, code: code)
                    if let cached = stateLock.withLock({ vectorCache[key] }) {
                        runSearch(cached, Date())
                    } else {
                        encoderQueue.async { [self] in
                            _ = token
                            let qvec = stateLock.withLock({ shuttingDown }) ? nil : embedVector(for: text, code: code)
                            runSearch(qvec, Date())
                        }
                    }
                } else {
                    runSearch(nil, started)
                }

            case "prewarm":
                stateLock.withLock {
                    encoderFailedAt = nil
                    if encoderState == "unavailable" { encoderState = "stopped" }
                }
                let token = beginRequest()
                let group = DispatchGroup()
                let box = ErrorBox()
                group.enter()
                encoderQueue.async { [self] in
                    defer { group.leave() }
                    if !stateLock.withLock({ shuttingDown }) {
                        _ = runningEncoder()
                    }
                }
                group.enter()
                searchQueue.async { [self] in
                    defer { group.leave() }
                    if !stateLock.withLock({ shuttingDown }), !searcher.vectorsLoaded {
                        do {
                            try searcher.reload()
                            updateVectorsResident()
                        } catch {
                            box.error = error
                        }
                    }
                }
                group.notify(queue: searchQueue) { [self] in
                    _ = token
                    if let error = box.error {
                        write(["id": sendableID.value, "ok": false, "error": String("\(error)".prefix(500))])
                    } else {
                        let encState = stateLock.withLock { encoderState }
                        write(["id": sendableID.value, "ok": true, "encoder": encState, "vectors": searcher.vectorCount])
                    }
                }

            case "reload":
                stateLock.withLock {
                    encoderFailedAt = nil
                    if encoderState == "unavailable" { encoderState = "stopped" }
                }
                let token = beginRequest()
                searchQueue.async { [self] in
                    _ = token
                    var reply: [String: Any]
                    do {
                        reply = try handleReload()
                    } catch {
                        reply = ["ok": false, "error": String("\(error)".prefix(500))]
                    }
                    reply["id"] = sendableID.value
                    write(reply)
                }

            case "folders":
                if let value = request["code_roots"] as? [String] {
                    stateLock.withLock { hasCodeRoots = !value.isEmpty }
                }
                let sendableRequest = UncheckedSendable(request)
                let token = beginRequest()
                searchQueue.async { [self] in
                    _ = token
                    var reply: [String: Any]
                    do {
                        reply = try handleFolders(sendableRequest.value)
                    } catch {
                        reply = ["ok": false, "error": String("\(error)".prefix(500))]
                    }
                    reply["id"] = sendableID.value
                    write(reply)
                }

            case "text", "summaries", "status":
                let sendableRequest = UncheckedSendable(request)
                let token = beginRequest()
                searchQueue.async { [self] in
                    _ = token
                    var reply: [String: Any]
                    do {
                        reply = try handleSearchQueueOp(op, sendableRequest.value)
                    } catch {
                        reply = ["ok": false, "error": String("\(error)".prefix(500))]
                    }
                    reply["id"] = sendableID.value
                    write(reply)
                }

            default:
                write(["id": id, "ok": false, "error": "unknown op \(op)"])
            }
        }
        stateLock.withLock { shuttingDown = true }
        shutdown()
        return 0
    }

    private func shutdown() {
        encoderQueue.sync { stopEncoder() }
        MediaExtractorControl.terminateActive()
        EmbeddingWorker.terminateActive()
        try? FileManager.default.removeItem(at: previews)
    }

    private func beginRequest() -> ActivityToken {
        ActivityToken(
            onBegin: { stateLock.withLock { activeRequests += 1 } },
            onEnd: { [self] in stateLock.withLock { activeRequests -= 1 } }
        )
    }

    private func beginRender() -> ActivityToken {
        ActivityToken(
            onBegin: { stateLock.withLock { activeRenders += 1 } },
            onEnd: { [self] in stateLock.withLock { activeRenders -= 1 } }
        )
    }

    private func updateVectorsResident() {
        let resident = searcher.vectorsLoaded || (codeSearcher?.vectorsLoaded == true)
        stateLock.withLock { vectorsResident = resident }
    }

    private static func cacheKey(_ text: String, code: Bool) -> String {
        (code ? "code\u{0}" : "") + text
    }

    // MARK: Search lane (strictly on `searchQueue`)

    private func executeSearch(text: String, code: Bool, kinds: Set<FileKind>?, limit: Int,
                               prefixLast: Bool, qvec: QueryVec?, started: Date, embedded: Date) throws -> [String: Any] {
        let activeSearcher: Searcher? = code ? codeSearcher : searcher
        guard let activeSearcher else {
            return ["hits": [], "strong": 0, "meaning": false,
                    "ms": ["embed": Int(embedded.timeIntervalSince(started) * 1000),
                           "search": Int(Date().timeIntervalSince(embedded) * 1000)]]
        }
        var values = qvec?.values
        var warning: String?
        if let qvec {
            if !activeSearcher.vectorsLoaded {
                try activeSearcher.reloadFiles()
            }
            // Vectors from another model or runtime must never meet: keyword-only then, and say so once.
            if let indexed = activeSearcher.vectorSource, indexed != qvec.source {
                values = nil
                if !warnedAboutSource {
                    warning = "meaning search is off: the index was built with \(indexed), the encoder is \(qvec.source)"
                    warnedAboutSource = true
                }
            }
        }
        let hits: [SearchHit]
        if code {
            hits = try activeSearcher.search(text, queryVector: values, limit: limit, prefixLast: prefixLast).filter {
                FolderSelection.isSearched($0.path, folders: codeRoots, skipped: codeSkipped)
                    && FileManager.default.fileExists(atPath: $0.path)
            }
        } else {
            hits = try activeSearcher.search(text, queryVector: values, kinds: kinds, limit: limit, prefixLast: prefixLast)
                .filter {
                    FolderSelection.isSearched($0.path, folders: roots, skipped: skipped)
                        && !types.contains(($0.path as NSString).pathExtension.lowercased())
                        && FileManager.default.fileExists(atPath: $0.path)
                }
        }
        updateVectorsResident()
        var reply: [String: Any] = [
            "hits": hits.map(hitFields), "strong": Searcher.strongCount(hits), "meaning": values != nil,
            "ms": ["embed": Int(embedded.timeIntervalSince(started) * 1000),
                   "search": Int(Date().timeIntervalSince(embedded) * 1000)],
        ]
        if let warning { reply["warning"] = warning }
        return reply
    }

    private func handleReload() throws -> [String: Any] {
        warnedAboutSource = false
        if searcher.vectorsLoaded {
            try searcher.reload()
        } else {
            try searcher.reloadFiles()
        }
        if let codeSearcher {
            if codeSearcher.vectorsLoaded {
                try codeSearcher.reload()
            } else {
                try codeSearcher.reloadFiles()
            }
        } else {
            try openCode()
        }
        updateVectorsResident()
        return ["ok": true, "vectors": searcher.vectorCount, "code_vectors": codeSearcher?.vectorCount ?? 0]
    }

    private func handleFolders(_ request: [String: Any]) throws -> [String: Any] {
        if let value = request["roots"] as? [String] { roots = value.map { Arguments.folderURL($0).path } }
        if let value = request["skipped"] as? [String] { skipped = value.map { Arguments.folderURL($0).path } }
        if let value = request["types"] as? [String] { types = IndexOptions.extensions(value.joined(separator: ",")) }
        if let value = request["code_roots"] as? [String] { codeRoots = value.map { Arguments.folderURL($0).path } }
        if let value = request["code_skipped"] as? [String] { codeSkipped = value.map { Arguments.folderURL($0).path } }
        if codeRoots.isEmpty {
            codeSearcher = nil
            codeStore = nil
        } else if codeSearcher == nil {
            try openCode()
        }
        stateLock.withLock { hasCodeRoots = !codeRoots.isEmpty }
        updateVectorsResident()
        return ["ok": true]
    }

    private func handleSearchQueueOp(_ op: String, _ request: [String: Any]) throws -> [String: Any] {
        switch op {
        case "text":
            guard let segment = (request["segment"] as? NSNumber)?.int64Value else { throw CLIError("which segment?") }
            let code = request["code"] as? Bool ?? false
            return ["text": try (code ? codeSearcher : searcher)?.text(ofSegment: segment) ?? NSNull()]
        case "summaries":
            let code = request["code"] as? Bool ?? false
            return ["roots": (code ? codeRoots : roots).map { summary(of: $0, in: code ? codeStore : store) }]
        case "status":
            let encState = stateLock.withLock { encoderState }
            var reply: [String: Any] = ["encoder": encState, "vectors": searcher.vectorsLoaded ? searcher.vectorCount : 0,
                                        "code_vectors": codeSearcher?.vectorsLoaded == true ? codeSearcher!.vectorCount : 0,
                                        "index": store.file.path]
            // What's in the index, as the index helper counts it: a shell knows it before any indexing runs.
            if let counts = try? store.counts() {
                var files = 0, searchable = 0, pending = 0
                for states in counts.byKindAndState.values {
                    for (state, count) in states {
                        files += count
                        if state == "done" || state == "partial" { searchable += count }
                        if state == "pending" { pending += count }
                    }
                }
                reply.merge(["files": files, "searchable": searchable, "pending": pending, "unfinished": counts.unfinished]) { $1 }
            }
            return reply
        default:
            throw CLIError("unknown op \(op)")
        }
    }

    private func write(_ fields: [String: Any]) {
        emit(fields)
    }

    private static func normalizedPath(_ path: String) -> String {
        #if os(Windows)
        var p = path.replacingOccurrences(of: "\\", with: "/")
        while p.count > 1 && p.hasSuffix("/") {
            if p.count == 3, p[p.index(p.startIndex, offsetBy: 1)] == ":" { break }
            p.removeLast()
        }
        return p
        #else
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
        #endif
    }

    private static func pathRanges(under folder: String) -> [(from: String, to: String)] {
        let normalized = normalizedPath(folder)
        var spellings = [normalized]
        let real = normalizedPath(FolderSelection.realPath(normalized))
        if !real.utf8.elementsEqual(normalized.utf8) { spellings.append(real) }
        return spellings.map { path in
            let prefix = path.hasSuffix("/") ? path : path + "/"
            return (prefix, prefix + "\u{10FFFF}")
        }
    }

    /// What's indexed under one folder, as the Mac app's `Engine.rootSummaries` counts it: its files by state and kind,
    /// aggregated directly in SQLite via `GROUP BY` instead of materializing every row.
    private func summary(of root: String, in store: IndexStore?) -> [String: Any] {
        let folder = URL(fileURLWithPath: root)
        let missing = !Arguments.isFolder(folder)
        var fields: [String: Any] = ["path": root, "missing": missing, "unreadable": !missing && !Arguments.isReadable(folder)]
        var states = ["indexed": 0, "pending": 0, "failed": 0, "skipped": 0, "unfinished": 0]
        var kinds: [String: Int] = [:]
        var skippedReasons: [String: Int] = [:]   // why files were skipped once read ("no text", "silent or shorter than 2 s")
        var totalFiles = 0

        if let store {
            let ranges = Self.pathRanges(under: root)
            #if os(Windows)
            let rangeCond = "(" + ranges.map { _ in
                "(LOWER(replace(path, '\\', '/')) >= ? AND LOWER(replace(path, '\\', '/')) < ?)"
            }.joined(separator: " OR ") + ")"
            let rangeVals: [SQLValue] = ranges.flatMap { [.text($0.from.lowercased()), .text($0.to.lowercased())] }
            #else
            let rangeCond = "(" + ranges.map { _ in "(path >= ? AND path < ?)" }.joined(separator: " OR ") + ")"
            let rangeVals: [SQLValue] = ranges.flatMap { [.text($0.from), .text($0.to)] }
            #endif
            try? store.db.query("SELECT kind, state, COUNT(*) FROM files WHERE \(rangeCond) GROUP BY kind, state",
                                rangeVals) { row in
                let kind = FileKind(rawValue: row.text(0) ?? "") ?? .doc
                let state = row.text(1) ?? "pending"
                let count = Int(row.int(2))
                totalFiles += count
                kinds[kind.rawValue, default: 0] += count
                switch state {
                case "done":
                    states["indexed", default: 0] += count
                case "partial":
                    states["indexed", default: 0] += count
                    states["unfinished", default: 0] += count
                case "pending":
                    states["pending", default: 0] += count
                case "failed":
                    states["failed", default: 0] += count
                default:
                    states["skipped", default: 0] += count
                }
            }
            if (states["skipped"] ?? 0) > 0 {
                try? store.db.query("""
                    SELECT COALESCE(detail, 'not read'), COUNT(*) FROM files
                    WHERE \(rangeCond) AND state NOT IN ('done', 'partial', 'pending', 'failed')
                    GROUP BY COALESCE(detail, 'not read')
                    """, rangeVals) { row in
                    let reason = row.text(0) ?? "not read"
                    skippedReasons[reason, default: 0] += Int(row.int(1))
                }
            }
        }
        fields.merge(states) { $1 }
        fields["files"] = totalFiles
        fields["kinds"] = kinds
        fields["skipped_reasons"] = skippedReasons
        return fields
    }

    // MARK: Previews

    private func handleRender(id: UncheckedSendable<Any>, request: UncheckedSendable<[String: Any]>, token: ActivityToken) {
        guard let path = request.value["path"] as? String, !path.isEmpty else {
            write(["id": id.value, "ok": false, "error": "which file?"])
            return
        }
        let kind = request.value["kind"] as? String ?? "image"
        let rawLoc = (request.value["loc"] as? NSNumber)?.doubleValue
        let loc = rawLoc.flatMap { $0.isFinite ? $0 : nil }
        let pixels = min(max(request.value["pixels"] as? Int ?? 1024, 32), 2048)
        let modified = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let locKey = loc.map { String($0) } ?? "-1"
        let baseKey = "\(path)|\(kind)|\(locKey)|\(pixels)"
        let key = "\(path)|\(modified)|\(kind)|\(locKey)|\(pixels)"

        let deliver: @Sendable (Result<String, any Error>) -> Void = { [self] result in
            _ = token
            switch result {
            case .success(let image):
                write(["id": id.value, "image": image])
            case .failure(let error):
                write(["id": id.value, "ok": false, "error": String("\(error)".prefix(500))])
            }
        }

        enum Action { case hit(String), joined, start }
        let action: Action = renderLock.withLock {
            if var entry = rendered[key] {
                if FileFetcher.size(of: URL(fileURLWithPath: entry.path)) > 0 {
                    renderTick += 1
                    entry.usedAt = renderTick
                    rendered[key] = entry
                    return .hit(entry.path)
                }
                rendered.removeValue(forKey: key)
            }
            if inFlightRenders[key] != nil {
                inFlightRenders[key]?.append(deliver)
                return .joined
            }
            inFlightRenders[key] = [deliver]
            return .start
        }

        switch action {
        case .hit(let image):
            deliver(.success(image))
        case .joined:
            return
        case .start:
            renderDispatchQueue.async { [self] in
                if stateLock.withLock({ shuttingDown }) {
                    finishRender(key: key, baseKey: baseKey, result: .failure(CLIError("shutting down")))
                    return
                }
                renderSlots.wait()
                renderWorkQueue.async { [self] in
                    defer { renderSlots.signal() }
                    if stateLock.withLock({ shuttingDown }) {
                        finishRender(key: key, baseKey: baseKey, result: .failure(CLIError("shutting down")))
                        return
                    }
                    let result: Result<String, any Error>
                    do {
                        let image = try PreviewImages.make(PreviewImages.Kind(rawValue: kind) ?? .image,
                                                           of: path, at: loc, pixels: pixels, in: previews)
                        guard FileFetcher.size(of: URL(fileURLWithPath: image)) > 0 else {
                            try? FileManager.default.removeItem(atPath: image)
                            throw CLIError("preview render produced empty file")
                        }
                        result = .success(image)
                    } catch {
                        result = .failure(error)
                    }
                    finishRender(key: key, baseKey: baseKey, result: result)
                }
            }
        }
    }

    private func finishRender(key: String, baseKey: String, result: Result<String, any Error>) {
        var evicted: [String] = []
        let waiters: [@Sendable (Result<String, any Error>) -> Void] = renderLock.withLock {
            let callbacks = inFlightRenders.removeValue(forKey: key) ?? []
            if case .success(let image) = result {
                for (oldKey, entry) in rendered where entry.baseKey == baseKey && oldKey != key {
                    if entry.path != image { evicted.append(entry.path) }
                    rendered.removeValue(forKey: oldKey)
                }
                renderTick += 1
                rendered[key] = RenderEntry(path: image, baseKey: baseKey, usedAt: renderTick)
                while rendered.count > Self.maxRenderedPreviews,
                      let oldest = rendered.min(by: { $0.value.usedAt < $1.value.usedAt }) {
                    rendered.removeValue(forKey: oldest.key)
                    if oldest.value.path != image { evicted.append(oldest.value.path) }
                }
            }
            return callbacks
        }
        for path in evicted {
            try? FileManager.default.removeItem(atPath: path)
        }
        for waiter in waiters {
            waiter(result)
        }
    }

    // MARK: The query encoder (strictly on `encoderQueue`)

    /// The query's vector (cached), or nil when the encoder can't run: keyword results still work.
    private func embedVector(for text: String, code: Bool) -> QueryVec? {
        let key = Self.cacheKey(text, code: code)
        if let cached = stateLock.withLock({ vectorCache[key] }) { return cached }
        guard let encoder = runningEncoder() else { return nil }
        let source = encoder.info.vectorSource
        let expectedDim = encoder.info.dim > 0 ? encoder.info.dim : IntelNPU.modelInfo.dim
        do {
            let values = try encoder.embedTexts([code ? Prompts.codeQuery(text) : Prompts.query(text)]).first ?? []
            guard values.count == expectedDim, values.allSatisfy(\.isFinite) else { return nil }
            let entry = QueryVec(values: values, source: source)
            stateLock.withLock {
                if vectorCache.count >= 256 { vectorCache.removeAll() }
                vectorCache[key] = entry
            }
            return entry
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("encoder: \(error)\n".utf8))
            stopEncoder()   // the next query starts a new one
            return nil
        }
    }

    private func runningEncoder() -> (any Embedder)? {
        if let encoder { return encoder }
        let canAttempt: Bool = stateLock.withLock {
            if encoderState == "unavailable" {
                if let failedAt = encoderFailedAt, Date().timeIntervalSince(failedAt) < Self.encoderRetryBackoff {
                    return false
                }
                encoderState = "stopped"
                encoderFailedAt = nil
            }
            return true
        }
        guard canAttempt else { return nil }
        // Still downloading: no meaning search yet, which isn't a permanent failure.
        guard queryEncoderFilesReady() else { return nil }

        stateLock.withLock { encoderState = "starting" }
        write(["event": "encoder", "state": "starting"])
        do {
            let started = Date()
            let worker = try makeEmbedder(textOnly: true, log: log, qos: .userInitiated)
            encoder = worker
            let source = worker.info.vectorSource
            stateLock.withLock {
                encoderState = "ready"
                encoderRunning = true
                encoderFailedAt = nil
            }
            write(["event": "encoder", "state": "ready", "seconds": (Date().timeIntervalSince(started) * 100).rounded() / 100,
                   "source": source])
            return worker
        } catch {
            stateLock.withLock {
                encoderState = "unavailable"
                encoderRunning = false
                encoderFailedAt = Date()
            }
            write(["event": "encoder", "state": "unavailable", "error": String("\(error)".prefix(300))])
            return nil
        }
    }

    private func stopEncoder() {
        encoder?.close()
        encoder = nil
        stateLock.withLock {
            vectorCache.removeAll()
            encoderRunning = false
            if encoderState != "unavailable" { encoderState = "stopped" }
        }
    }

    /// After `idleSeconds` without activity the model and the vectors go (their memory back to the system); after twice
    /// that, the process goes too: what a Swift process keeps after freeing its big buffers is still tens of MB, and a
    /// shell restarts it on the next request (the first search then pays the start).
    private func idleWatch() {
        while true {
            Thread.sleep(forTimeInterval: 1)
            let snapshot = stateLock.withLock {
                (shuttingDown: shuttingDown,
                 idle: Date().timeIntervalSince(lastQuery),
                 busy: activeRequests > 0 || activeRenders > 0,
                 hasResources: encoderRunning || vectorsResident)
            }
            if snapshot.shuttingDown { return }
            if snapshot.busy { continue }
            if snapshot.idle > 2 * idleSeconds {
                let shouldExit = stateLock.withLock { () -> Bool in
                    guard !shuttingDown, activeRequests == 0, activeRenders == 0,
                          Date().timeIntervalSince(lastQuery) > 2 * idleSeconds else { return false }
                    shuttingDown = true
                    return true
                }
                guard shouldExit else { continue }
                encoderQueue.sync { stopEncoder() }
                MediaExtractorControl.terminateActive()
                EmbeddingWorker.terminateActive()
                try? FileManager.default.removeItem(at: previews)
                write(["event": "exit", "reason": "idle"])
                // Not exit(): on Linux/Windows it waits for stdin's lock, which the main thread holds in readLine, for ever.
                // Events go straight to the file descriptor, so there's nothing to flush.
                _exit(0)
            }
            guard snapshot.hasResources, snapshot.idle > idleSeconds else { continue }
            var released = false
            encoderQueue.sync { [self] in
                let stillIdle = stateLock.withLock {
                    !shuttingDown && activeRequests == 0 && activeRenders == 0
                        && Date().timeIntervalSince(lastQuery) > idleSeconds
                }
                guard stillIdle, encoder != nil else { return }
                stopEncoder()
                released = true
            }
            searchQueue.sync { [self] in
                let stillIdle = stateLock.withLock {
                    !shuttingDown && activeRequests == 0 && activeRenders == 0
                        && Date().timeIntervalSince(lastQuery) > idleSeconds
                }
                guard stillIdle, searcher.vectorsLoaded || codeSearcher?.vectorsLoaded == true else { return }
                searcher.releaseVectors()
                codeSearcher?.releaseVectors()
                updateVectorsResident()
                released = true
            }
            if released {
                write(["event": "encoder", "state": "stopped", "reason": "idle"])
            }
        }
    }
}

/// A value handed to another thread that only that thread uses from then on.
private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private final class ActivityToken: @unchecked Sendable {
    private let onEnd: () -> Void
    init(onBegin: () -> Void, onEnd: @escaping () -> Void) {
        self.onEnd = onEnd
        onBegin()
    }
    deinit { onEnd() }
}

private final class ErrorBox: @unchecked Sendable {
    var error: (any Error)?
}

/// A hit as JSON: what `digup search --json` prints, plus what a shell's preview needs.
func hitFields(_ hit: SearchHit) -> [String: Any] {
    var row: [String: Any] = ["path": hit.path, "kind": hit.kind.rawValue, "segment": hit.segment.rawValue,
                              "segment_id": hit.segmentID, "score": hit.score.isFinite ? hit.score : 0,
                              "modified": hit.modified.isFinite ? hit.modified : 0,
                              "size": hit.size, "info": hit.info]
    if let z = hit.z, z.isFinite { row["z"] = z }
    if let cosine = hit.cosine, cosine.isFinite { row["cosine"] = cosine }
    if let rank = hit.keywordRank { row["keyword_rank"] = rank }
    if let loc = hit.loc, loc.isFinite { row["loc"] = loc }
    if let end = hit.locEnd, end.isFinite { row["loc_end"] = end }
    if let focus = hit.focus, focus.isFinite { row["focus"] = focus }
    if let excerpt = hit.excerpt { row["excerpt"] = excerpt }
    return row
}

func searchService(_ args: Arguments) throws -> Int32 {
    let service = try SearchService(
        index: args.indexFolder,
        roots: args.positional.map { Arguments.folderURL($0).path },
        skipped: (args.lists["--exclude"] ?? []).map { Arguments.folderURL($0).path },
        types: IndexOptions.extensions((args.lists["--exclude-ext"] ?? []).joined(separator: ",")),
        codeRoots: (args.lists["--code-root"] ?? []).map { Arguments.folderURL($0).path },
        codeSkipped: (args.lists["--code-exclude"] ?? []).map { Arguments.folderURL($0).path },
        idleSeconds: args.values["--encoder-idle"].flatMap(Double.init) ?? 300)
    emit(["event": "ready", "index": args.indexFolder.path])
    return service.serve()
}
