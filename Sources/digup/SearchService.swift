import DigUpKit
import Foundation

/// `digup search-service`: the app's searcher as a process, for shells that can't link DigUpKit (the Windows and Linux
/// shell). It keeps the index open and the query encoder warm, so a search while typing costs what it costs
/// in the Mac app (tens of milliseconds), not a process start.
///
/// Protocol: one JSON request per line on stdin, one JSON response per line on stdout, carrying the request's `id`.
///   {"op":"search","q":…,"code":bool,"kinds":[…],"ext":[…],"folder":…,"modified_after":n,"modified_before":n,
///    "min_size":n,"max_size":n,"sort":"relevance|newest|oldest|largest|smallest|name","limit":n,"meaning":bool,
///    "prefix_last":bool,"pinned_paths":[…],"fold_duplicates":bool}
///       → {"hits":[…], "strong":n, "total_matches":n, "counts_by_kind":{…}, "meaning":bool, "sort":…,
///          "parsed":{"text":…,"code":bool,"phrases"?:[…],"excluded"?:[…]}, "ms":{"embed":…,"search":…}}
///          (hits may include "duplicate_count":n and "duplicate_paths":[…] when > 0 / non-empty)
///   {"op":"similar","path":…,"segment_id":id,"code":bool,"kinds":[…],"ext":[…],"folder":…,"modified_after":n,
///    "modified_before":n,"sort":…,"limit":n,"exclude_self":bool}
///       → {"hits":[…], "strong":n, "total_matches":n, "counts_by_kind":{…},
///          "source":{"path":…,"kind":…,"segment_id":id}, "meaning":true, "ms":{"embed":0,"search":…}}
///   {"op":"record_open","path":…}              → {"ok":true}: records a user open for ranking boost
///   {"op":"file_info","path":…,"code":bool}
///       → {"path":…,"kind":…,"size":n,"modified":n,"indexed_at":n|null,"state":…,"detail":…|null,
///          "info":{…},"segments":n,"vectors":n,"locs":[{"segment_id":id,"kind":…,"loc":n,"loc_end":n}]}
///   {"op":"failed_files"|"skipped_files","code":bool,"root":…,"kind":…,"limit":n,"offset":n}
///       → {"total":n,"by_reason":{…},"files":[{"id":id,"path":…,"name":…,"kind":…,"detail":…,"size":n,
///          "modified":n,"indexed_at":n}]}
///   {"op":"breakdown","include_code":bool}
///       → {"index_bytes":n,"code_bytes":n,"total_files":n,"total_vectors":n,
///          "storage":{"db_bytes":n,"wal_bytes":n,"shm_bytes":n,"reclaimable_bytes":n},"kinds":[…]}
///   {"op":"embed_ahead","q":…,"code":bool}   → {"ok":true}: embeds and caches the cleaned text
///   {"op":"text","segment":id,"code":bool}    → {"text":…}: the part of a file a hit points at, for the preview
///   {"op":"render","path":…,"kind":"pdf|video|image","loc":n,"pixels":n} → {"image":path}
///   {"op":"reload"}                           → {"ok":true,"vectors":n,"code_vectors":n}
///   {"op":"summaries","code":bool}            → {"roots":[…]}
///   {"op":"folders","roots":[…],"skipped":[…],"types":[…],"code_roots":[…],"code_skipped":[…]} → {"ok":true}
///   {"op":"prewarm"}                          → {"ok":true,"encoder":…,"vectors":n}
///   {"op":"status"}                           → {"encoder":…,"vectors":n,"vectors_loaded":bool,"code_vectors":n,
///                                               "code_vectors_loaded":bool,"files":n,"searchable":n,"pending":n,…}
///   {"op":"quit"}                             → {"ok":true}, then exit
final class SearchService: @unchecked Sendable {
    private struct QueryVec: Sendable {
        let values: [Float]
        let source: String
        var lastUsed: UInt64
    }

    private struct RenderEntry: Sendable {
        let path: String
        let baseKey: String
        let modified: Double
        var usedAt: UInt64
    }

    private static let maxRenderedPreviews = 500
    private static let renderEvictionGrace: TimeInterval = 5.0
    private static let maxCachedVectors = 256
    private static let maxSearchLimit = 1000
    private static let encoderRetryBackoff: TimeInterval = 30

    private let directory: URL
    private let usageStore: UsageStore
    // Owned strictly by `searchQueue`.
    private var store: IndexStore
    private var searcher: Searcher
    private var codeStore: IndexStore?
    private var codeSearcher: Searcher?
    private var roots: [String], skipped: [String], types: Set<String>, codeRoots: [String], codeSkipped: [String]
    private var mainMatcher: FolderSelection.Matcher
    private var codeMatcher: FolderSelection.Matcher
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
    private var encoderFailedAt: TimeInterval?
    private var encoderCrashCount = 0
    private var vectorsResident = false
    private var hasCodeRoots: Bool
    private var vectorCache: [String: QueryVec] = [:]
    private var vectorCacheTick: UInt64 = 0
    private var newestTyped: String?
    private var lastQuery: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var activeRequests = 0
    private var activeRenders = 0
    private var shuttingDown = false
    private let idleExitDone = DispatchSemaphore(value: 0)

    /// Renders for previews: two at a time off the stdin loop, deduplicated in-flight, bounded LRU with disk eviction.
    private let previews: URL
    private var rendered: [String: RenderEntry] = [:]
    private var pendingDeletes: [(path: String, deleteAfter: TimeInterval)] = []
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
        usageStore = UsageStore(directory: index)
        store = try IndexStore(directory: index, file: IndexStore.mainFile)
        searcher = try Searcher(store: store, loadVectors: false)
        self.roots = roots
        self.skipped = skipped
        self.types = types
        self.codeRoots = codeRoots
        self.codeSkipped = codeSkipped
        mainMatcher = FolderSelection.Matcher(folders: roots, skipped: skipped)
        codeMatcher = FolderSelection.Matcher(folders: codeRoots, skipped: codeSkipped)
        hasCodeRoots = !codeRoots.isEmpty
        self.idleSeconds = idleSeconds
        log = index.appendingPathComponent("worker-query.log")
        previews = index.appendingPathComponent("previews")
        try? FileManager.default.removeItem(at: previews)
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        try openCode()
    }

    private static func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    /// The code index is open while there are code folders: without any, a shell can delete it (Windows won't delete an
    /// open file).
    private func openCode() throws {
        guard !codeRoots.isEmpty else { return }
        let store = try IndexStore(directory: directory, file: IndexStore.codeFile)
        let searcher = try Searcher(store: store, loadVectors: false)
        codeStore = store
        codeSearcher = searcher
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
                let claimed = stateLock.withLock { () -> Bool in
                    if shuttingDown { return false }
                    shuttingDown = true
                    return true
                }
                guard claimed else { return waitForIdleExit() }
                write(["id": id, "ok": true])
                shutdown()
                return 0
            }
            // Atomically verify not shutting down, bump monotonic `lastQuery`, and hold an activity token before
            // dispatching so `idleWatch` can never race stdin and exit mid-request.
            let token: ActivityToken? = stateLock.withLock {
                if shuttingDown { return nil }
                lastQuery = Self.now()
                activeRequests += 1
                return ActivityToken { [self] in
                    stateLock.withLock { activeRequests -= 1 }
                }
            }
            guard let token else { return waitForIdleExit() }
            let sendableID = UncheckedSendable(id)

            switch op {
            case "render":
                let sendableRequest = UncheckedSendable(request)
                let renderToken = beginRender()
                renderLookupQueue.async { [self] in
                    handleRender(id: sendableID, request: sendableRequest, token: token, renderToken: renderToken)
                }

            case "embed_ahead":
                let rawText = request["q"] as? String ?? ""
                let parsed = ParsedQuery.parse(rawText)
                let effectiveCode = (request["code"] as? Bool ?? false) || parsed.isCode
                let cleanText = parsed.text
                let key = Self.cacheKey(cleanText, code: effectiveCode)
                stateLock.withLock { newestTyped = key }
                encoderQueue.async { [self] in
                    _ = token
                    if !cleanText.isEmpty, stateLock.withLock({ newestTyped == key && !shuttingDown }) {
                        _ = embedVector(for: cleanText, code: effectiveCode)
                    }
                    write(["id": sendableID.value, "ok": true])
                }

            case "search":
                let rawText = request["q"] as? String ?? ""
                let parsed = ParsedQuery.parse(rawText)
                let explicitCode = request["code"] as? Bool ?? false
                let effectiveCode = explicitCode || parsed.isCode
                let cleanText = parsed.text
                let requestFilter = Self.parseFilter(from: request)
                let explicitSort = Self.optionalSort(from: request)
                let requestedSort = explicitSort ?? .relevance
                let effectiveSort = explicitSort ?? parsed.sort ?? .relevance
                let queryText = (explicitSort == .relevance && parsed.sort != nil && parsed.sort != .relevance)
                    ? withoutInlineSort(rawText)
                    : rawText
                let limit = min(max(0, Self.intField(request, "limit") ?? 40), Self.maxSearchLimit)
                let wantMeaning = request["meaning"] as? Bool ?? true
                let prefixLast = request["prefix_last"] as? Bool ?? false
                let pinnedPaths: [String] = (request["pinned_paths"] as? [Any])?.compactMap { entry in
                    guard let path = entry as? String, !path.isEmpty else { return nil }
                    return path
                } ?? []
                let foldDuplicates = request["fold_duplicates"] as? Bool ?? true
                let started = Self.now()

                if effectiveCode && !stateLock.withLock({ hasCodeRoots }) {
                    write([
                        "id": id, "hits": [], "strong": 0, "total_matches": 0, "counts_by_kind": [String: Int](),
                        "meaning": false, "sort": effectiveSort.rawValue,
                        "parsed": Self.parsedFields(parsed, code: effectiveCode),
                        "ms": ["embed": 0, "search": 0],
                    ])
                    continue
                }

                let runSearch: @Sendable (QueryVec?, TimeInterval) -> Void = { [self] qvec, embedded in
                    searchQueue.async { [self] in
                        _ = token
                        var reply: [String: Any]
                        do {
                            reply = try executeSearch(
                                rawText: queryText, parsed: parsed, code: effectiveCode,
                                filter: requestFilter, sort: requestedSort, limit: limit,
                                prefixLast: prefixLast, pinnedPaths: pinnedPaths,
                                foldDuplicates: foldDuplicates, qvec: qvec,
                                started: started, embedded: embedded
                            )
                        } catch {
                            reply = ["ok": false, "error": String("\(error)".prefix(500))]
                        }
                        reply["id"] = sendableID.value
                        write(reply)
                    }
                }

                if wantMeaning && !cleanText.isEmpty {
                    let key = Self.cacheKey(cleanText, code: effectiveCode)
                    let cached: QueryVec? = stateLock.withLock {
                        newestTyped = key
                        return touchCachedVectorLocked(forKey: key)
                    }
                    if let cached {
                        runSearch(cached, Self.now())
                    } else {
                        encoderQueue.async { [self] in
                            _ = token
                            let qvec = stateLock.withLock({ shuttingDown })
                                ? nil
                                : embedVector(for: cleanText, code: effectiveCode)
                            runSearch(qvec, Self.now())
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
                let sendableRequest = UncheckedSendable(request)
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

            case "text", "summaries", "status", "similar", "record_open", "file_info", "failed_files", "skipped_files", "breakdown":
                let sendableRequest = UncheckedSendable(request)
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
        let claimed = stateLock.withLock { () -> Bool in
            if shuttingDown { return false }
            shuttingDown = true
            return true
        }
        guard claimed else { return waitForIdleExit() }
        shutdown()
        return 0
    }

    private func waitForIdleExit() -> Int32 {
        // `idleWatch` already claimed shutdown and is running teardown + `_exit(0)`. Park here so we never
        // return into `exit(0)` and run C/C++ destructors concurrently with active teardown.
        idleExitDone.wait()
        return 0
    }

    private func shutdown() {
        // Unblock any active external worker/media subprocesses first, then drain all work queues before removing previews.
        MediaExtractorControl.terminateActive()
        EmbeddingWorker.terminateActive()
        encoderQueue.sync { stopEncoder(clearCache: false) }
        searchQueue.sync {}
        renderLookupQueue.sync {}
        renderDispatchQueue.sync {}
        renderSlots.wait()
        renderSlots.wait()
        defer {
            renderSlots.signal()
            renderSlots.signal()
        }
        try? FileManager.default.removeItem(at: previews)
    }

    private func beginRender() -> ActivityToken {
        stateLock.withLock { activeRenders += 1 }
        return ActivityToken { [self] in
            stateLock.withLock { activeRenders -= 1 }
        }
    }

    private func updateVectorsResident() {
        let resident = searcher.vectorsLoaded || (codeSearcher?.vectorsLoaded == true)
        stateLock.withLock { vectorsResident = resident }
    }

    private static func cacheKey(_ text: String, code: Bool) -> String {
        (code ? "code\u{0}" : "") + text
    }

    /// Must be called while holding `stateLock`.
    private func touchCachedVectorLocked(forKey key: String) -> QueryVec? {
        guard var entry = vectorCache[key] else { return nil }
        vectorCacheTick &+= 1
        entry.lastUsed = vectorCacheTick
        vectorCache[key] = entry
        return entry
    }

    /// Inserts into the bounded 256-entry LRU cache, evicting only the single least-recently-used entry.
    private func storeCachedVector(_ values: [Float], source: String, forKey key: String) -> QueryVec {
        stateLock.withLock {
            if let existingSource = vectorCache.values.first?.source, existingSource != source {
                vectorCache.removeAll(keepingCapacity: true)
            }
            vectorCacheTick &+= 1
            if vectorCache[key] == nil, vectorCache.count >= Self.maxCachedVectors,
               let oldest = vectorCache.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
                vectorCache.removeValue(forKey: oldest.key)
            }
            let entry = QueryVec(values: values, source: source, lastUsed: vectorCacheTick)
            vectorCache[key] = entry
            return entry
        }
    }

    // MARK: Request Parsing Helpers

    private static func intField(_ request: [String: Any], _ key: String) -> Int? {
        guard let raw = request[key], !(raw is Bool), let num = raw as? NSNumber else { return nil }
        return num.intValue
    }

    private static func int64Field(_ request: [String: Any], _ key: String) -> Int64? {
        guard let raw = request[key], !(raw is Bool), let num = raw as? NSNumber else { return nil }
        return num.int64Value
    }

    private static func doubleField(_ request: [String: Any], _ key: String) -> Double? {
        guard let raw = request[key], !(raw is Bool), let num = raw as? NSNumber else { return nil }
        let val = num.doubleValue
        return val.isFinite ? val : nil
    }

    private static func parseFilter(from request: [String: Any]) -> SearchFilter {
        let kinds = (request["kinds"] as? [String]).map { Set($0.compactMap(FileKind.init(rawValue:))) }
        let excludedKinds = Set((request["excluded_kinds"] as? [String] ?? []).compactMap(FileKind.init(rawValue:)))
        var exts = Set<String>()
        if let list = request["ext"] as? [String] {
            exts.formUnion(list)
        } else if let str = request["ext"] as? String {
            exts.formUnion(IndexOptions.extensions(str))
        }
        let excludedExts = Set(request["excluded_ext"] as? [String] ?? [])
        var folders: [String] = []
        if let single = request["folder"] as? String, !single.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            folders.append(single)
        }
        if let list = request["folders"] as? [String] {
            folders.append(contentsOf: list)
        }
        let excludedFolders = request["excluded_folders"] as? [String] ?? []
        return SearchFilter(
            kinds: kinds,
            excludedKinds: excludedKinds,
            extensions: exts,
            excludedExtensions: excludedExts,
            folders: folders,
            excludedFolders: excludedFolders,
            modifiedAfter: doubleField(request, "modified_after"),
            modifiedBefore: doubleField(request, "modified_before"),
            minSize: int64Field(request, "min_size"),
            maxSize: int64Field(request, "max_size")
        )
    }

    private static func optionalSort(from request: [String: Any]) -> SearchSort? {
        guard let raw = request["sort"] as? String else { return nil }
        return SearchSort(rawValue: raw.lowercased())
    }

    private static func parseSort(from request: [String: Any]) -> SearchSort {
        optionalSort(from: request) ?? .relevance
    }

    private static func countsByKindJSON(_ counts: [FileKind: Int]) -> [String: Int] {
        var out: [String: Int] = [:]
        out.reserveCapacity(counts.count)
        for (kind, count) in counts {
            out[kind.rawValue] = count
        }
        return out
    }

    private static func pathExtension(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return (name as NSString).pathExtension.lowercased()
    }

    private static func parsedFields(_ parsed: ParsedQuery, code: Bool) -> [String: Any] {
        var fields: [String: Any] = ["text": parsed.text, "code": code]
        if !parsed.phrases.isEmpty {
            fields["phrases"] = parsed.phrases
        }
        let excluded = parsed.excludedTerms + parsed.excludedPhrases
        if !excluded.isEmpty {
            fields["excluded"] = excluded
        }
        return fields
    }

    // MARK: Search lane (strictly on `searchQueue`)

    private func makePathFilter(code: Bool) -> (String) -> Bool {
        if code {
            let matcher = codeMatcher
            return { path in
                matcher.isSearched(path, isFile: true) && FileManager.default.fileExists(atPath: path)
            }
        }
        let matcher = mainMatcher
        let excludedTypes = types
        return { path in
            matcher.isSearched(path, isFile: true)
                && !excludedTypes.contains(Self.pathExtension(path))
                && FileManager.default.fileExists(atPath: path)
        }
    }

    private func executeSearch(
        rawText: String,
        parsed: ParsedQuery,
        code: Bool,
        filter: SearchFilter,
        sort: SearchSort,
        limit: Int,
        prefixLast: Bool,
        pinnedPaths: [String],
        foldDuplicates: Bool,
        qvec: QueryVec?,
        started: TimeInterval,
        embedded: TimeInterval
    ) throws -> [String: Any] {
        let activeSearcher: Searcher? = code ? codeSearcher : searcher
        let embedMs = max(0, Int((embedded - started) * 1000))
        guard let activeSearcher else {
            return [
                "hits": [], "strong": 0, "total_matches": 0, "counts_by_kind": [String: Int](),
                "meaning": false, "sort": sort.rawValue,
                "parsed": Self.parsedFields(parsed, code: code),
                "ms": ["embed": embedMs, "search": max(0, Int((Self.now() - embedded) * 1000))],
            ]
        }

        let pathFilter = makePathFilter(code: code)
        let boosts = usageStore.boosts(extraPinnedPaths: pinnedPaths)
        let response = try activeSearcher.searchDetailed(
            rawText,
            queryVector: qvec?.values,
            filter: filter,
            sort: sort,
            limit: limit,
            prefixLast: prefixLast,
            queryVectorSource: qvec?.source,
            pathFilter: pathFilter,
            usageBoosts: boosts,
            foldDuplicates: foldDuplicates
        )
        updateVectorsResident()

        // Vectors from another model or runtime never mix (`searchDetailed` skips meaning on source mismatch).
        var warning: String?
        if let qvec, !response.usedMeaning, let indexed = activeSearcher.vectorSource, indexed != qvec.source {
            stateLock.withLock {
                vectorCache = vectorCache.filter { $0.value.source != qvec.source }
            }
            if !warnedAboutSource {
                warning = "meaning search is off: the index was built with \(indexed), the encoder is \(qvec.source)"
                warnedAboutSource = true
            }
        }

        let effectiveSort = sort != .relevance ? sort : (response.parsedQuery.sort ?? .relevance)
        var reply: [String: Any] = [
            "hits": response.hits.map(hitFields),
            "strong": response.strongCount,
            "total_matches": response.totalMatches,
            "counts_by_kind": Self.countsByKindJSON(response.countsByKind),
            "meaning": response.usedMeaning,
            "sort": effectiveSort.rawValue,
            "parsed": Self.parsedFields(response.parsedQuery, code: code),
            "ms": ["embed": embedMs, "search": max(0, Int((Self.now() - embedded) * 1000))],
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
        let newRoots = (request["roots"] as? [String]).map { $0.map { Arguments.folderURL($0).path } } ?? roots
        let newSkipped = (request["skipped"] as? [String]).map { $0.map { Arguments.folderURL($0).path } } ?? skipped
        let newTypes = (request["types"] as? [String]).map { IndexOptions.extensions($0.joined(separator: ",")) } ?? types
        let newCodeRoots = (request["code_roots"] as? [String]).map { $0.map { Arguments.folderURL($0).path } } ?? codeRoots
        let newCodeSkipped = (request["code_skipped"] as? [String]).map { $0.map { Arguments.folderURL($0).path } } ?? codeSkipped

        // Open code store into locals first so any failure leaves service state completely intact.
        var nextCodeStore = codeStore
        var nextCodeSearcher = codeSearcher
        if newCodeRoots.isEmpty {
            nextCodeStore = nil
            nextCodeSearcher = nil
        } else if nextCodeSearcher == nil {
            let openedStore = try IndexStore(directory: directory, file: IndexStore.codeFile)
            let openedSearcher = try Searcher(store: openedStore, loadVectors: false)
            nextCodeStore = openedStore
            nextCodeSearcher = openedSearcher
        }

        roots = newRoots
        skipped = newSkipped
        types = newTypes
        codeRoots = newCodeRoots
        codeSkipped = newCodeSkipped
        codeStore = nextCodeStore
        codeSearcher = nextCodeSearcher
        mainMatcher = FolderSelection.Matcher(folders: roots, skipped: skipped)
        codeMatcher = FolderSelection.Matcher(folders: codeRoots, skipped: codeSkipped)
        stateLock.withLock { hasCodeRoots = !codeRoots.isEmpty }
        updateVectorsResident()
        return ["ok": true]
    }

    private func handleSearchQueueOp(_ op: String, _ request: [String: Any]) throws -> [String: Any] {
        switch op {
        case "text":
            guard let segment = Self.int64Field(request, "segment") else { throw CLIError("which segment?") }
            let code = request["code"] as? Bool ?? false
            return ["text": try (code ? codeSearcher : searcher)?.text(ofSegment: segment) ?? NSNull()]

        case "summaries":
            let code = request["code"] as? Bool ?? false
            return ["roots": (code ? codeRoots : roots).map { summary(of: $0, in: code ? codeStore : store) }]

        case "status":
            let encState = stateLock.withLock { encoderState }
            let mainCounts = try? store.counts()
            let codeCounts = try? codeStore?.counts()
            let mainVectors = searcher.vectorsLoaded ? searcher.vectorCount : (mainCounts?.vectors ?? 0)
            let codeVectors = codeSearcher?.vectorsLoaded == true ? codeSearcher!.vectorCount : (codeCounts?.vectors ?? 0)
            var reply: [String: Any] = [
                "encoder": encState,
                "vectors": mainVectors,
                "vectors_loaded": searcher.vectorsLoaded,
                "code_vectors": codeVectors,
                "code_vectors_loaded": codeSearcher?.vectorsLoaded ?? false,
                "index": store.file.path,
            ]
            // What's in the index, as the index helper counts it: a shell knows it before any indexing runs.
            if let counts = mainCounts {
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

        case "similar":
            return try handleSimilar(request)

        case "record_open":
            guard let path = request["path"] as? String,
                  !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLIError("which file?")
            }
            usageStore.recordOpen(path: path)
            return ["ok": true]

        case "file_info":
            return try handleFileInfo(request)

        case "failed_files":
            return try handleIssueFiles(request, failed: true)

        case "skipped_files":
            return try handleIssueFiles(request, failed: false)

        case "breakdown":
            return try handleBreakdown(request)

        default:
            throw CLIError("unknown op \(op)")
        }
    }

    private func handleSimilar(_ request: [String: Any]) throws -> [String: Any] {
        let started = Self.now()
        let code = request["code"] as? Bool ?? false
        guard let activeSearcher = code ? codeSearcher : searcher else {
            throw CLIError("code index is not enabled")
        }
        let path = (request["path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let segmentID = Self.int64Field(request, "segment_id")
        let filter = Self.parseFilter(from: request)
        let sort = Self.parseSort(from: request)
        let limit = min(max(0, Self.intField(request, "limit") ?? 40), Self.maxSearchLimit)
        let excludeSelf = request["exclude_self"] as? Bool ?? true
        let pathFilter = makePathFilter(code: code)

        let (response, source) = try activeSearcher.similar(
            toPath: path,
            segmentID: segmentID,
            filter: filter,
            sort: sort,
            limit: limit,
            excludeSourceFile: excludeSelf,
            pathFilter: pathFilter
        )
        updateVectorsResident()
        return [
            "hits": response.hits.map(hitFields),
            "strong": response.strongCount,
            "total_matches": response.totalMatches,
            "counts_by_kind": Self.countsByKindJSON(response.countsByKind),
            "source": [
                "path": source.path,
                "kind": source.kind.rawValue,
                "segment_id": source.segmentID,
            ],
            "meaning": true,
            "ms": ["embed": 0, "search": max(0, Int((Self.now() - started) * 1000))],
        ]
    }

    private func handleFileInfo(_ request: [String: Any]) throws -> [String: Any] {
        guard let rawPath = request["path"] as? String, !rawPath.isEmpty else {
            throw CLIError("which file?")
        }
        let code = request["code"] as? Bool ?? false
        guard let targetStore = code ? codeStore : store else {
            throw CLIError("code index is not enabled")
        }

        var result: [String: Any]?
        try targetStore.db.readTransaction {
            var fileID: Int64?
            var filePath = rawPath
            var kind = "doc"
            var size: Int64 = 0
            var modified: Double = 0
            var indexedAt: Double?
            var state = "pending"
            var detail: String?
            var info: [String: String] = [:]

            var spellings = [rawPath]
            let norm = Self.normalizedPath(rawPath)
            if !spellings.contains(norm) { spellings.append(norm) }
            let real = Self.normalizedPath(FolderSelection.realPath(norm))
            if !spellings.contains(real) { spellings.append(real) }

            func readFileRow(_ row: Statement) {
                fileID = row.int(0)
                filePath = row.text(1) ?? rawPath
                kind = row.text(2) ?? "doc"
                size = row.int(3)
                modified = row.double(4)
                indexedAt = row.isNull(5) ? nil : row.double(5)
                state = row.text(6) ?? "pending"
                detail = row.text(7)
                if let json = row.text(8)?.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] {
                    info = object.compactMapValues { $0 as? String }
                }
            }

            for spelling in spellings where fileID == nil {
                try targetStore.db.query("""
                    SELECT id, path, kind, size, mtime, indexed_at, state, detail, info
                    FROM files WHERE path = ? LIMIT 1
                    """, [.text(spelling)], row: readFileRow)
            }
            #if os(Windows)
            if fileID == nil {
                var folded: [String] = []
                for candidate in [Self.asciiLowercased(norm), Self.asciiLowercased(real)]
                    where !folded.contains(candidate) {
                    folded.append(candidate)
                }
                for candidate in folded where fileID == nil {
                    try targetStore.db.query("""
                        SELECT id, path, kind, size, mtime, indexed_at, state, detail, info
                        FROM files WHERE LOWER(replace(path, '\\', '/')) = ? LIMIT 1
                        """, [.text(candidate)], row: readFileRow)
                }
            }
            #endif
            guard let id = fileID else { return }

            var nonNameSegments: [(id: Int64, kind: String, loc: Double?, locEnd: Double?)] = []
            var vectorCount = 0
            try targetStore.db.query("""
                SELECT id, kind, modality, loc, loc_end FROM segments WHERE file = ? ORDER BY id
                """, [.int(id)]) { row in
                let segKind = row.text(1) ?? "name"
                let modality = row.text(2) ?? "none"
                if modality != "none" { vectorCount += 1 }
                if segKind != SegmentKind.name.rawValue {
                    let loc = row.isNull(3) ? nil : row.double(3)
                    let locEnd = row.isNull(4) ? nil : row.double(4)
                    nonNameSegments.append((row.int(0), segKind, loc.flatMap { $0.isFinite ? $0 : nil },
                                            locEnd.flatMap { $0.isFinite ? $0 : nil }))
                }
            }

            let sampled = Self.sampleEvenly(nonNameSegments, maxCount: 64)
            let locs: [[String: Any]] = sampled.map { seg in
                [
                    "segment_id": seg.id,
                    "kind": seg.kind,
                    "loc": seg.loc ?? NSNull(),
                    "loc_end": seg.locEnd ?? NSNull(),
                ]
            }

            result = [
                "path": filePath,
                "kind": kind,
                "size": size,
                "modified": modified.isFinite ? modified : 0,
                "indexed_at": indexedAt.flatMap { $0.isFinite ? $0 : nil } ?? NSNull(),
                "state": state,
                "detail": detail ?? NSNull(),
                "info": info,
                "segments": nonNameSegments.count,
                "vectors": vectorCount,
                "locs": locs,
            ]
        }
        guard let result else {
            throw CLIError("file not found in index: \(rawPath)")
        }
        return result
    }

    private func handleIssueFiles(_ request: [String: Any], failed: Bool) throws -> [String: Any] {
        let code = request["code"] as? Bool ?? false
        guard let targetStore = code ? codeStore : store else {
            return ["total": 0, "by_reason": [String: Int](), "files": []]
        }
        let root = (request["root"] as? String).flatMap {
            $0.isEmpty ? nil : Arguments.folderURL($0).path
        }
        let kind = (request["kind"] as? String).flatMap(FileKind.init(rawValue:))
        let limit = min(max(1, Self.intField(request, "limit") ?? 50), 500)
        let offset = max(0, Self.intField(request, "offset") ?? 0)
        let result = failed
            ? try targetStore.failedFilesDetailed(limit: limit, offset: offset, under: root, kind: kind)
            : try targetStore.skippedFilesDetailed(limit: limit, offset: offset, under: root, kind: kind)
        let files: [[String: Any]] = result.items.map { item in
            [
                "id": item.id,
                "path": item.path,
                "name": (item.path as NSString).lastPathComponent,
                "kind": item.kind.rawValue,
                "detail": item.detail ?? NSNull(),
                "size": item.size,
                "modified": item.mtime.isFinite ? item.mtime : 0,
                "indexed_at": item.indexedAt.flatMap { $0.isFinite ? $0 : nil } ?? NSNull(),
            ]
        }
        return [
            "total": result.total,
            "by_reason": result.byReason,
            "files": files,
        ]
    }

    private func handleBreakdown(_ request: [String: Any]) throws -> [String: Any] {
        let includeCode = request["include_code"] as? Bool ?? true
        var merged = try store.breakdown()
        let storage = try store.storageStats()
        let indexBytes = IndexStore.size(of: store.file)
        var codeBytes: Int64 = 0
        if includeCode {
            if let codeStore {
                codeBytes = IndexStore.size(of: codeStore.file)
                let codeBreakdown = try codeStore.breakdown()
                var indexByKind: [FileKind: Int] = [:]
                for (i, item) in merged.enumerated() { indexByKind[item.kind] = i }
                for item in codeBreakdown {
                    if let idx = indexByKind[item.kind] {
                        merged[idx].files += item.files
                        merged[idx].searchable += item.searchable
                        merged[idx].pending += item.pending
                        merged[idx].partial += item.partial
                        merged[idx].failed += item.failed
                        merged[idx].skipped += item.skipped
                        merged[idx].segments += item.segments
                        merged[idx].vectors += item.vectors
                        merged[idx].sourceBytes += item.sourceBytes
                        merged[idx].vectorBytes += item.vectorBytes
                    } else {
                        indexByKind[item.kind] = merged.count
                        merged.append(item)
                    }
                }
            } else {
                codeBytes = IndexStore.size(of: directory.appendingPathComponent(IndexStore.codeFile))
            }
        }
        let totalFiles = merged.reduce(0) { $0 + $1.files }
        let totalVectors = merged.reduce(0) { $0 + $1.vectors }
        let kindsJSON: [[String: Any]] = merged.map { item in
            [
                "kind": item.kind.rawValue,
                "files": item.files,
                "searchable": item.searchable,
                "pending": item.pending,
                "partial": item.partial,
                "failed": item.failed,
                "skipped": item.skipped,
                "source_bytes": item.sourceBytes,
                "segments": item.segments,
                "vectors": item.vectors,
                "vector_bytes": item.vectorBytes,
            ]
        }
        return [
            "index_bytes": indexBytes,
            "code_bytes": codeBytes,
            "total_files": totalFiles,
            "total_vectors": totalVectors,
            "storage": [
                "db_bytes": storage.dbBytes,
                "wal_bytes": storage.walBytes,
                "shm_bytes": storage.shmBytes,
                "reclaimable_bytes": storage.reclaimableBytes,
            ],
            "kinds": kindsJSON,
        ]
    }

    private func write(_ fields: [String: Any]) {
        ProtocolOutput.writeJSON(fields)
    }

    private static func sampleEvenly<T>(_ items: [T], maxCount: Int) -> [T] {
        guard items.count > maxCount else { return items }
        guard maxCount > 1 else { return items.first.map { [$0] } ?? [] }
        var out: [T] = []
        out.reserveCapacity(maxCount)
        let last = items.count - 1
        for i in 0..<maxCount {
            out.append(items[(i * last) / (maxCount - 1)])
        }
        return out
    }

    /// ASCII-only lowercase matching SQLite's built-in `LOWER()` (which leaves non-ASCII UTF-8 untouched).
    private static func asciiLowercased(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            if scalar.value >= 65 && scalar.value <= 90 {
                out.append(Unicode.Scalar(scalar.value + 32)!)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    private static func normalizedPath(_ path: String) -> String {
        #if os(Windows)
        var p = path.replacingOccurrences(of: "\\", with: "/")
        if p.count >= 3, p[p.startIndex] == "/" {
            let i1 = p.index(after: p.startIndex)
            let i2 = p.index(after: i1)
            if p[i1].isASCII && p[i1].isLetter && p[i2] == ":" {
                p.removeFirst()
            }
        }
        if p.count == 2 {
            let i1 = p.index(after: p.startIndex)
            if p[p.startIndex].isASCII && p[p.startIndex].isLetter && p[i1] == ":" {
                return p + "/"
            }
        }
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
            // SQLite `LOWER()` is ASCII-only; non-ASCII characters (e.g. É, İ, Cyrillic) must stay verbatim.
            let rangeVals: [SQLValue] = ranges.flatMap { [.text(Self.asciiLowercased($0.from)), .text(Self.asciiLowercased($0.to))] }
            #else
            let rangeCond = "(" + ranges.map { _ in "(path >= ? AND path < ?)" }.joined(separator: " OR ") + ")"
            let rangeVals: [SQLValue] = ranges.flatMap { [.text($0.from), .text($0.to)] }
            #endif
            try? store.db.readTransaction {
                try store.db.query("SELECT kind, state, COUNT(*) FROM files WHERE \(rangeCond) GROUP BY kind, state",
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
                    try store.db.query("""
                        SELECT COALESCE(detail, 'not read'), COUNT(*) FROM files
                        WHERE \(rangeCond) AND state NOT IN ('done', 'partial', 'pending', 'failed')
                        GROUP BY COALESCE(detail, 'not read')
                        """, rangeVals) { row in
                        let reason = row.text(0) ?? "not read"
                        skippedReasons[reason, default: 0] += Int(row.int(1))
                    }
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

    private func handleRender(id: UncheckedSendable<Any>, request: UncheckedSendable<[String: Any]>,
                              token: ActivityToken, renderToken: ActivityToken) {
        guard let path = request.value["path"] as? String, !path.isEmpty else {
            write(["id": id.value, "ok": false, "error": "which file?"])
            return
        }
        let kindRaw = request.value["kind"] as? String ?? "image"
        guard let renderKind = PreviewImages.Kind(rawValue: kindRaw) else {
            write(["id": id.value, "ok": false, "error": "unknown render kind \(kindRaw)"])
            return
        }
        let loc = Self.doubleField(request.value, "loc")
        let pixels = min(max(Self.intField(request.value, "pixels") ?? 1024, 32), 2048)
        let modified = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let locKey = loc.map { String($0) } ?? "-1"
        let baseKey = "\(path)|\(kindRaw)|\(locKey)|\(pixels)"
        let key = "\(path)|\(modified)|\(kindRaw)|\(locKey)|\(pixels)"

        let deliver: @Sendable (Result<String, any Error>) -> Void = { [self] result in
            _ = token
            _ = renderToken
            switch result {
            case .success(let image):
                write(["id": id.value, "image": image])
            case .failure(let error):
                write(["id": id.value, "ok": false, "error": String("\(error)".prefix(500))])
            }
        }

        // Check render cache under `renderLock`, then verify file presence on disk OUTSIDE `renderLock`.
        let cachedPath: String? = renderLock.withLock {
            guard var entry = rendered[key] else { return nil }
            renderTick += 1
            entry.usedAt = renderTick
            rendered[key] = entry
            return entry.path
        }
        if let cachedPath {
            if FileFetcher.size(of: URL(fileURLWithPath: cachedPath)) > 0 {
                deliver(.success(cachedPath))
                return
            }
            renderLock.withLock {
                if rendered[key]?.path == cachedPath { rendered.removeValue(forKey: key) }
            }
        }

        enum Action { case joined, start }
        let action: Action = renderLock.withLock {
            if inFlightRenders[key] != nil {
                inFlightRenders[key]?.append(deliver)
                return .joined
            }
            inFlightRenders[key] = [deliver]
            return .start
        }

        switch action {
        case .joined:
            return
        case .start:
            renderDispatchQueue.async { [self] in
                if stateLock.withLock({ shuttingDown }) {
                    finishRender(key: key, baseKey: baseKey, modified: modified, result: .failure(CLIError("shutting down")))
                    return
                }
                renderSlots.wait()
                renderWorkQueue.async { [self] in
                    defer { renderSlots.signal() }
                    if stateLock.withLock({ shuttingDown }) {
                        finishRender(key: key, baseKey: baseKey, modified: modified, result: .failure(CLIError("shutting down")))
                        return
                    }
                    let result: Result<String, any Error>
                    do {
                        let image = try PreviewImages.make(renderKind, of: path, at: loc, pixels: pixels, in: previews)
                        guard FileFetcher.size(of: URL(fileURLWithPath: image)) > 0 else {
                            try? FileManager.default.removeItem(atPath: image)
                            throw CLIError("preview render produced empty file")
                        }
                        result = .success(image)
                    } catch {
                        result = .failure(error)
                    }
                    finishRender(key: key, baseKey: baseKey, modified: modified, result: result)
                }
            }
        }
    }

    private func finishRender(key: String, baseKey: String, modified: Double, result: Result<String, any Error>) {
        var immediateDeletes: [String] = []
        var readyDeletes: [String] = []
        let now = Self.now()
        var deliveryResult = result
        let waiters: [@Sendable (Result<String, any Error>) -> Void] = renderLock.withLock {
            let callbacks = inFlightRenders.removeValue(forKey: key) ?? []
            if case .success(let image) = result {
                // If a render for a newer modification time of the same file/loc/pixels already finished first,
                // keep the newer cached preview instead of letting a stale render overwrite or delete it.
                if let newerPair = rendered.first(where: { $0.value.baseKey == baseKey && $0.value.modified > modified }) {
                    var newerEntry = newerPair.value
                    renderTick += 1
                    newerEntry.usedAt = renderTick
                    rendered[newerPair.key] = newerEntry
                    if image != newerEntry.path { immediateDeletes.append(image) }
                    deliveryResult = .success(newerEntry.path)
                } else {
                    for (oldKey, entry) in rendered where entry.baseKey == baseKey && oldKey != key {
                        if entry.path != image {
                            pendingDeletes.append((entry.path, now + Self.renderEvictionGrace))
                        }
                        rendered.removeValue(forKey: oldKey)
                    }
                    renderTick += 1
                    rendered[key] = RenderEntry(path: image, baseKey: baseKey, modified: modified, usedAt: renderTick)
                    while rendered.count > Self.maxRenderedPreviews,
                          let oldest = rendered.min(by: { $0.value.usedAt < $1.value.usedAt }) {
                        rendered.removeValue(forKey: oldest.key)
                        if oldest.value.path != image {
                            pendingDeletes.append((oldest.value.path, now + Self.renderEvictionGrace))
                        }
                    }
                }
            }
            if pendingDeletes.contains(where: { $0.deleteAfter <= now }) {
                let livePaths = Set(rendered.values.map(\.path))
                var remaining: [(path: String, deleteAfter: TimeInterval)] = []
                remaining.reserveCapacity(pendingDeletes.count)
                var expired: [String] = []
                for item in pendingDeletes {
                    if livePaths.contains(item.path) { continue }
                    if item.deleteAfter <= now {
                        expired.append(item.path)
                    } else {
                        remaining.append(item)
                    }
                }
                let deferredPaths = Set(remaining.map(\.path))
                readyDeletes = Array(Set(expired.filter { !deferredPaths.contains($0) }))
                pendingDeletes = remaining
            }
            return callbacks
        }
        for path in immediateDeletes + readyDeletes {
            try? FileManager.default.removeItem(atPath: path)
        }
        for waiter in waiters {
            waiter(deliveryResult)
        }
    }

    // MARK: The query encoder (strictly on `encoderQueue`)

    /// The query's vector (cached in a 256-entry LRU), or nil when the encoder can't run: keyword results still work.
    private func embedVector(for text: String, code: Bool) -> QueryVec? {
        let key = Self.cacheKey(text, code: code)
        if let cached = stateLock.withLock({ touchCachedVectorLocked(forKey: key) }) { return cached }
        guard let encoder = runningEncoder() else { return nil }
        let source = encoder.info.vectorSource
        let expectedDim = encoder.info.dim > 0 ? encoder.info.dim : IntelNPU.modelInfo.dim
        do {
            let values = try encoder.embedTexts([code ? Prompts.codeQuery(text) : Prompts.query(text)]).first ?? []
            guard values.count == expectedDim, values.allSatisfy(\.isFinite) else { return nil }
            stateLock.withLock { encoderCrashCount = 0 }
            return storeCachedVector(values, source: source, forKey: key)
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("encoder: \(error)\n".utf8))
            let shouldBackoff: Bool = stateLock.withLock {
                encoderCrashCount += 1
                if encoderCrashCount >= 2 {
                    encoderState = "unavailable"
                    encoderFailedAt = Self.now()
                    return true
                }
                return false
            }
            stopEncoder(clearCache: true)   // encoder crashed; clear cache & start fresh next query (with backoff if repeated)
            if shouldBackoff {
                write(["event": "encoder", "state": "unavailable", "error": String("\(error)".prefix(900))])
            }
            return nil
        }
    }

    private func runningEncoder() -> (any Embedder)? {
        if let encoder { return encoder }
        let canAttempt: Bool = stateLock.withLock {
            if encoderState == "unavailable" {
                if let failedAt = encoderFailedAt, Self.now() - failedAt < Self.encoderRetryBackoff {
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
            let started = Self.now()
            let worker = try makeEmbedder(textOnly: true, log: log, cacheFolder: directory, qos: .userInitiated)
            encoder = worker
            let source = worker.info.vectorSource
            stateLock.withLock {
                encoderState = "ready"
                encoderRunning = true
                encoderFailedAt = nil
            }
            write(["event": "encoder", "state": "ready", "seconds": ((Self.now() - started) * 100).rounded() / 100,
                   "source": source])
            return worker
        } catch {
            stateLock.withLock {
                encoderState = "unavailable"
                encoderRunning = false
                encoderFailedAt = Self.now()
            }
            write(["event": "encoder", "state": "unavailable", "error": String("\(error)".prefix(900))])
            return nil
        }
    }

    private func stopEncoder(clearCache: Bool = false) {
        encoder?.close()
        encoder = nil
        stateLock.withLock {
            if clearCache { vectorCache.removeAll() }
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
            let now = Self.now()
            let snapshot = stateLock.withLock {
                (shuttingDown: shuttingDown,
                 idle: now - lastQuery,
                 busy: activeRequests > 0 || activeRenders > 0,
                 hasResources: encoderRunning || vectorsResident)
            }
            if snapshot.shuttingDown { return }
            if snapshot.busy { continue }
            if snapshot.idle > 2 * idleSeconds {
                let shouldExit = stateLock.withLock { () -> Bool in
                    guard !shuttingDown, activeRequests == 0, activeRenders == 0,
                          Self.now() - lastQuery > 2 * idleSeconds else { return false }
                    shuttingDown = true
                    return true
                }
                guard shouldExit else { continue }
                MediaExtractorControl.terminateActive()
                EmbeddingWorker.terminateActive()
                encoderQueue.sync { stopEncoder(clearCache: false) }
                searchQueue.sync {}
                renderLookupQueue.sync {}
                renderDispatchQueue.sync {}
                try? FileManager.default.removeItem(at: previews)
                write(["event": "exit", "reason": "idle"])
                // Not exit(): on Linux/Windows it waits for stdin's lock, which the main thread holds in readLine, for ever.
                // Events go straight to the file descriptor, so there's nothing to flush.
                _exit(0)
            }
            guard snapshot.hasResources, snapshot.idle > idleSeconds else { continue }
            var encoderStopped = false
            var vectorsReleased = false
            encoderQueue.sync { [self] in
                let stillIdle = stateLock.withLock {
                    !shuttingDown && activeRequests == 0 && activeRenders == 0
                        && Self.now() - lastQuery > idleSeconds
                }
                guard stillIdle, encoder != nil else { return }
                stopEncoder(clearCache: false)
                encoderStopped = true
            }
            searchQueue.sync { [self] in
                let stillIdle = stateLock.withLock {
                    !shuttingDown && activeRequests == 0 && activeRenders == 0
                        && Self.now() - lastQuery > idleSeconds
                }
                guard stillIdle, searcher.vectorsLoaded || codeSearcher?.vectorsLoaded == true else { return }
                searcher.releaseVectors()
                codeSearcher?.releaseVectors()
                updateVectorsResident()
                vectorsReleased = true
            }
            // Do not emit `"state": "stopped"` if the encoder is `"unavailable"` and only vectors were released.
            if encoderStopped || (vectorsReleased && stateLock.withLock({ encoderState != "unavailable" })) {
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
    init(onEnd: @escaping () -> Void) {
        self.onEnd = onEnd
    }
    deinit { onEnd() }
}

private final class ErrorBox: @unchecked Sendable {
    var error: (any Error)?
}

/// Removes unquoted valid `sort:<mode>` inline operators (mirroring `ParsedQuery.splitTokens` and `unquote`) so an
/// explicit `--sort relevance` or `"sort": "relevance"` overrides inline `sort:newest` without dropping phrases,
/// exclusions, `code:`, or other inline operators.
func withoutInlineSort(_ raw: String) -> String {
    var tokens: [String] = []
    var current = ""
    var quoteChar: Character?
    for ch in raw {
        if let active = quoteChar {
            current.append(ch)
            if ch == active { quoteChar = nil }
        } else if ch == "\"" || (ch == "'" && current.contains(":")) {
            quoteChar = ch
            current.append(ch)
        } else if ch.isWhitespace {
            if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        } else {
            current.append(ch)
        }
    }
    if !current.isEmpty { tokens.append(current) }

    func isValidInlineSortToken(_ token: String) -> Bool {
        guard !token.hasPrefix("\""), !token.hasPrefix("-\""),
              token.lowercased().hasPrefix("sort:") else { return false }
        var val = String(token.dropFirst("sort:".count))
        if val.hasPrefix("\"") {
            val.removeFirst()
            if val.hasSuffix("\"") { val.removeLast() }
        } else if val.hasPrefix("'") {
            val.removeFirst()
            if val.hasSuffix("'") { val.removeLast() }
        }
        guard !val.isEmpty else { return false }
        switch val.lowercased() {
        case "relevance", "best", "match", "newest", "recent", "date", "latest",
             "oldest", "largest", "biggest", "size", "smallest", "name", "az", "alpha":
            return true
        default:
            return SearchSort(rawValue: val.lowercased()) != nil
        }
    }

    var kept: [String] = []
    kept.reserveCapacity(tokens.count)
    for token in tokens {
        if isValidInlineSortToken(token) { continue }
        var cursor = token
        var sawCodePrefix = false
        while cursor.lowercased().hasPrefix("code:") {
            let rest = String(cursor.dropFirst("code:".count))
            let lowRest = rest.lowercased()
            if rest.isEmpty || lowRest == "true" || lowRest == "1" || lowRest == "yes"
                || lowRest == "false" || lowRest == "0" || lowRest == "no" {
                break
            }
            sawCodePrefix = true
            cursor = rest
        }
        if sawCodePrefix && isValidInlineSortToken(cursor) {
            kept.append("code:")
        } else {
            kept.append(token)
        }
    }
    return kept.joined(separator: " ")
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
    if hit.duplicateCount > 0 { row["duplicate_count"] = hit.duplicateCount }
    if !hit.duplicatePaths.isEmpty { row["duplicate_paths"] = hit.duplicatePaths }
    return row
}

func searchService(_ args: Arguments) throws -> Int32 {
    ProtocolOutput.isolate()
    let service = try SearchService(
        index: args.indexFolder,
        roots: args.positional.map { Arguments.folderURL($0).path },
        skipped: (args.lists["--exclude"] ?? []).map { Arguments.folderURL($0).path },
        types: IndexOptions.extensions((args.lists["--exclude-ext"] ?? []).joined(separator: ",")),
        codeRoots: (args.lists["--code-root"] ?? []).map { Arguments.folderURL($0).path },
        codeSkipped: (args.lists["--code-exclude"] ?? []).map { Arguments.folderURL($0).path },
        idleSeconds: args.values["--encoder-idle"].flatMap(Double.init) ?? 300)
    ProtocolOutput.writeJSON(["event": "ready", "index": args.indexFolder.path])
    return service.serve()
}
