import DigUpKit
import Foundation
import LlamaRuntime

// DigUp's developer CLI. Every command works on an explicit index folder, so tests never touch the real one.

#if !os(Windows)
signal(SIGPIPE, SIG_IGN)   // a dead worker must surface as an error, not kill us (Windows has no SIGPIPE)
#endif

let usage = """
    digup: search your files by meaning (DigUp developer CLI)

      digup estimate <folder>... [--json]     what would be indexed, and how long the first pass takes
      digup index <folder>... [--limit N]     sync the index with these folders, embed what's new, then the rest
                                              of long PDFs and documents
      digup search <words>... [--code] [--kind K,K] [--ext E,E] [--in DIR] [--after T] [--before T]
                              [--min-size S] [--max-size S] [--sort S] [-n 10] [--json]
                                              hybrid search (supports "exact phrase", -exclude, ext:, -ext:, in:, after:, kind:, sort:, code:)
      digup similar <path> [--segment ID] [--code] [--kind K,K] [--ext E,E] [--in DIR] [--after T]
                           [--before T] [--min-size S] [--max-size S] [--sort S] [-n 20] [--json]
                                              find files semantically similar to an indexed file or segment
      digup status [--code] [--json]          what's in the index (counts, breakdown, storage, device)
      digup failed [--under DIR] [--kind K] [--limit 50] [--offset 0] [--code] [--json]
                                              list files that failed indexing, grouped by error reason
      digup skipped [--under DIR] [--kind K] [--limit 50] [--offset 0] [--code] [--json]
                                              list files skipped during indexing, grouped by reason
      digup retry-failed [--root DIR]... [--path P]... [--under DIR] [--kind K] [--code] [--json]
                                              re-queue failed files back to pending for the next indexing pass
      digup check [--deep] [--code] [--json]  check SQLite integrity, orphans, and storage health
      digup compact [--no-vacuum] [--code] [--json]
                                              optimize FTS5, checkpoint WAL, and optionally VACUUM the index
      digup preview <path> [--segment ID] [--page N] [--code] [--json]
                                              inspect indexed metadata, segments, and extracted text for a file
      digup doctor [--json] [--fast] [--models DIR] [--logs DIR]
                                              one-shot diagnostics and performance report (NPU probe, models, cache,
                                              failed files, benchmarks, measured speeds, health checks, and logs)
      digup speed [--model [--if-needed] [--when-quiet S] [--tries N]] [--json]
                                              this machine's speed next to the M4 Pro behind the estimates, and
                                              what indexing has measured here (costs.json in the index folder);
                                              --model times the model itself (Linux and Windows) and keeps it
      digup eval <queries.json> [-n 10] [--json] [--save FILE] [--diff BASELINE]
                                [--fail-on-regression] [--max-drop X] [--no-fold-duplicates]
                                              recall and ranking metrics (see evals/; "code: …" queries search code)
      digup index-service <folder>... [--code-root DIR]... [--code-exclude DIR]... [--backfill] [--prune]
                          [--memory-limit MB] [--time-limit S]
                                              the app's indexing helper (JSON lines; see IndexService); it stops
                                              on a file whose reading passes the limits (see Watchdog)
      digup worker [--text-only]              the model as a process (JSON lines; the app's query encoder)
      digup search-service <folder>... [--code-root DIR]... [--encoder-idle S]
                                              the searcher as a process, index open and encoder warm (JSON lines;
                                              see SearchService): for shells that can't link DigUpKit
      digup download-model [--to DIR] [--openvino|--no-openvino|--openvino-only]
                                              the model files, from the Hugging Face cache or downloaded with
                                              resume, checked (JSON lines: see DownloadModel)

    Options:
      --index DIR          index folder (default: DigUp's Application Support folder; see `digup status`)
      --code               use the code index (code.sqlite in the index folder)
      --kind K,K           screenshot, image, pdf, doc, audio, video, code
      --ext E,E            filter by file extension (repeatable or comma-separated)
      --in DIR             filter by folder path or name (repeatable)
      --after / --before   modified date filter (YYYY-MM-DD, YYYY, today, yesterday, 7d, 30d, 1y, or Unix seconds)
      --min-size / --max-size  file size filter (e.g. 100kb, 10mb, 1gb, or bytes)
      --sort S             relevance, newest, oldest, largest, smallest, name
      --include-code       also index loose source code and data files as documents (outside code projects)
      --include-datasets   don't skip folders that look like datasets
      --exclude DIR        don't index this folder (repeatable)
      --exclude-ext EXT    don't index files with this extension (repeatable, or comma/semicolon-separated)
      --reindex            drop vectors and embed everything again (after changing settings or model)
      --zgate Z            how far a meaning match must stand out (default 2.0; 1.5 for similar)
      --word-weight W      bonus for containing all of the query's words (default 2.0, and for code see Searcher)
      --shot-tokens N      vision tokens per screenshot (default 280; one of 70, 140, 280, 560, 1120)
      --code-stretch N     characters a stretch of code holds at most (default 1800)

    The model: EmbeddingGemma 2 on llama.cpp, from $DIGUP_MODELS (only there, when set), else
    ~/Library/Application Support/DigUp/Models or the Hugging Face cache. On Windows and Linux with an Intel NPU
    or Intel GPU and the native OpenVINO worker (`scripts/setup-intel-npu.sh`), `digup speed --model` benchmarks
    OpenVINO (NPU / Intel GPU) against Vulkan GPU (NVIDIA/AMD) and CPU (or force it with
    DIGUP_DEVICE=npu|intel-gpu|gpu|cpu|auto). DIGUP_WORKER_DIR=worker uses the mlx-vlm reference worker instead (evals).
    """

struct CLIError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Invalid CLI syntax, unknown option, or out-of-range flag argument (exits with status 2).
struct UsageError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct Arguments {
    var positional: [String] = []
    var values: [String: String] = [:]
    var lists: [String: [String]] = [:]
    var flags: Set<String> = []
    var seenOptions: [String] = []

    static let valued: Set<String> = [
        "--index", "--models", "--logs", "--limit", "--kind", "-n", "--zgate",
        "--word-weight", "--new-limit", "--linger", "--shot-tokens", "--code-stretch",
        "--encoder-idle", "--to", "--memory-limit", "--time-limit", "--tries",
        "--when-quiet", "--rival",
        "--after", "--before", "--min-size", "--max-size", "--sort",
        "--segment", "--page", "--under", "--offset",
        "--save", "--diff", "--max-drop",
    ]
    static let repeated: Set<String> = [
        "--exclude", "--exclude-ext", "--code-root", "--code-exclude",
        "--root", "--path", "--ext", "--in", "--folder",
    ]
    static let booleanFlags: Set<String> = [
        "-h", "--help", "--json", "--code", "--include-code", "--include-datasets",
        "--reindex", "--backfill", "--prune", "--text-only", "--fast",
        "--model", "--if-needed", "--measure-only",
        "--npu", "--no-npu", "--npu-only",
        "--openvino", "--no-openvino", "--openvino-only",
        "--deep", "--no-vacuum", "--no-fts", "--include-self",
        "--fail-on-regression", "--no-fold-duplicates",
    ]

    init(_ raw: ArraySlice<String>, command: String = "") throws {
        let isSearchCommand = (command == "search")
        var index = raw.startIndex
        var afterSentinel = false
        while index < raw.endIndex {
            let argument = raw[index]
            if afterSentinel {
                positional.append(argument)
                index += 1
                continue
            }
            if argument == "--" {
                afterSentinel = true
                index += 1
                continue
            }
            // Support `--key=value` and `-n=value` splitting on first `=`.
            if (argument.hasPrefix("--") || argument.hasPrefix("-n=")),
               let eq = argument.firstIndex(of: "=") {
                let key = String(argument[..<eq])
                let val = String(argument[argument.index(after: eq)...])
                seenOptions.append(key)
                if Self.repeated.contains(key) {
                    lists[key, default: []].append(val)
                } else if Self.valued.contains(key) {
                    values[key] = val
                } else if Self.booleanFlags.contains(key) {
                    throw UsageError("\(key) does not take a value")
                } else {
                    throw UsageError("unknown option '\(key)' (use --help)")
                }
                index += 1
                continue
            }
            if Self.valued.contains(argument) || Self.repeated.contains(argument) {
                guard index + 1 < raw.endIndex else { throw UsageError("\(argument) needs a value") }
                seenOptions.append(argument)
                if Self.repeated.contains(argument) {
                    lists[argument, default: []].append(raw[index + 1])
                } else {
                    values[argument] = raw[index + 1]
                }
                index += 2
            } else if argument.hasPrefix("--") || argument == "-h" {
                seenOptions.append(argument)
                flags.insert(argument)
                index += 1
            } else if argument.hasPrefix("-"), !argument.hasPrefix("--"), argument.contains(":") {
                // Inline search negation operators such as `-ext:pdf`, `-in:archive`, `-kind:video`, `-folder:tmp`.
                positional.append(argument)
                index += 1
            } else if isSearchCommand,
                      argument.hasPrefix("-"),
                      !argument.hasPrefix("--"),
                      argument.count >= 3,
                      (argument.dropFirst().hasPrefix("\"") || argument.dropFirst().contains(where: \.isLetter)) {
                // Inline negated search terms/phrases such as `-draft` or `-"old version"`.
                // Single-letter unknown flags (e.g. `-z`) still fall through and fail validation (exit 2).
                positional.append(argument)
                index += 1
            } else if argument.hasPrefix("-"), argument.count >= 2,
                      let second = argument.dropFirst().first, second.isASCII && second.isLetter {
                seenOptions.append(argument)
                flags.insert(argument)
                index += 1
            } else {
                positional.append(argument)
                index += 1
            }
        }
    }

    var wantsHelp: Bool { flags.contains("-h") || flags.contains("--help") }

    static func allowedOptions(for command: String) -> Set<String> {
        let base: Set<String> = ["--index", "-h", "--help"]
        let indexOpts: Set<String> = ["--code", "--include-code", "--include-datasets", "--exclude", "--exclude-ext",
                                      "--shot-tokens", "--code-stretch"]
        let searchFilterOpts: Set<String> = ["--code", "--kind", "--ext", "--in", "--folder", "--after", "--before",
                                             "--min-size", "--max-size", "--sort", "-n", "--limit", "--zgate", "--json"]
        switch command {
        case "estimate":
            return base.union(indexOpts).union(["--json"])
        case "index":
            return base.union(indexOpts).union(["--limit", "--reindex"])
        case "search":
            return base.union(searchFilterOpts).union(["--word-weight"])
        case "similar":
            return base.union(searchFilterOpts).union(["--segment", "--include-self"])
        case "status":
            return base.union(["--code", "--json"])
        case "failed", "skipped":
            return base.union(["--code", "--under", "--kind", "--limit", "-n", "--offset", "--json"])
        case "retry-failed":
            return base.union(["--code", "--root", "--path", "--under", "--kind", "--json"])
        case "check":
            return base.union(["--code", "--deep", "--json"])
        case "compact":
            return base.union(["--code", "--no-vacuum", "--no-fts", "--json"])
        case "preview":
            return base.union(["--code", "--segment", "--page", "--json"])
        case "doctor":
            return base.union(["--models", "--logs", "--json", "--fast"])
        case "speed":
            return base.union(["--model", "--if-needed", "--measure-only", "--when-quiet", "--tries", "--rival", "--json"])
        case "eval":
            return base.union([
                "-n", "--limit", "--zgate", "--word-weight",
                "--json", "--save", "--diff", "--fail-on-regression", "--max-drop", "--no-fold-duplicates",
            ])
        case "index-service":
            return base.union(indexOpts).union([
                "--code-root", "--code-exclude", "--backfill", "--prune",
                "--new-limit", "--linger", "--memory-limit", "--time-limit",
            ])
        case "worker":
            return base.union(["--text-only"])
        case "search-service":
            return base.union([
                "--code", "--exclude", "--exclude-ext", "--code-root", "--code-exclude",
                "--encoder-idle", "--include-code", "--include-datasets",
            ])
        case "download-model":
            return base.union(["--to", "--npu", "--no-npu", "--npu-only", "--openvino", "--no-openvino", "--openvino-only"])
        default:
            return base
        }
    }

    func validate(for command: String) throws {
        let allowed = Self.allowedOptions(for: command)
        for opt in seenOptions where !allowed.contains(opt) {
            throw UsageError("unknown option '\(opt)' for 'digup \(command)' (use --help)")
        }
        // Validate numeric options up front so typos never silently fall back to defaults.
        if let raw = values["--shot-tokens"] {
            guard let n = Int(raw), LlamaEmbedder.budgets.contains(n) else {
                throw UsageError("--shot-tokens must be one of \(LlamaEmbedder.budgets) (got '\(raw)')")
            }
        }
        if let raw = values["--code-stretch"] {
            guard let n = Int(raw), n >= 100 else {
                throw UsageError("--code-stretch must be an integer >= 100 (got '\(raw)')")
            }
        }
        if let raw = values["--limit"] {
            let minVal = (command == "failed" || command == "skipped") ? 0 : 1
            guard let n = Int(raw), n >= minVal else {
                throw UsageError("--limit must be an integer >= \(minVal) (got '\(raw)')")
            }
        }
        if let raw = values["-n"] {
            let minVal = (command == "failed" || command == "skipped") ? 0 : 1
            guard let n = Int(raw), n >= minVal else {
                throw UsageError("-n must be an integer >= \(minVal) (got '\(raw)')")
            }
        }
        if let raw = values["--offset"] {
            guard let n = Int(raw), n >= 0 else {
                throw UsageError("--offset must be a non-negative integer (got '\(raw)')")
            }
        }
        if let raw = values["--segment"] {
            guard let n = Int64(raw), n > 0 else {
                throw UsageError("--segment must be a positive integer ID (got '\(raw)')")
            }
        }
        if let raw = values["--page"] {
            guard let n = Int(raw), n > 0 else {
                throw UsageError("--page must be a positive page number (got '\(raw)')")
            }
        }
        if let raw = values["--tries"] {
            guard let n = Int(raw), n >= 1 else {
                throw UsageError("--tries must be a positive integer (got '\(raw)')")
            }
        }
        if let raw = values["--new-limit"] {
            guard let n = Int(raw), n >= 1 else {
                throw UsageError("--new-limit must be a positive integer (got '\(raw)')")
            }
        }
        if let raw = values["--memory-limit"] {
            guard let mb = UInt64(raw), mb >= 1, mb <= (UInt64.max >> 20) else {
                throw UsageError("--memory-limit must be a positive megabyte value (got '\(raw)')")
            }
        }
        if let raw = values["--time-limit"] {
            guard let s = Double(raw), s.isFinite, s >= 0 else {
                throw UsageError("--time-limit must be a non-negative number of seconds (got '\(raw)')")
            }
        }
        if let raw = values["--when-quiet"] {
            guard let s = Double(raw), s.isFinite, s >= 0 else {
                throw UsageError("--when-quiet must be a non-negative number of seconds (got '\(raw)')")
            }
        }
        if let raw = values["--linger"] {
            guard let s = Double(raw), s.isFinite, s >= 0 else {
                throw UsageError("--linger must be a non-negative number of seconds (got '\(raw)')")
            }
        }
        if let raw = values["--encoder-idle"] {
            guard let s = Double(raw), s.isFinite, s > 0 else {
                throw UsageError("--encoder-idle must be a positive number of seconds (got '\(raw)')")
            }
        }
        if let raw = values["--rival"] {
            guard let s = Double(raw), s.isFinite, s > 0 else {
                throw UsageError("--rival must be a positive number (got '\(raw)')")
            }
        }
        if let raw = values["--zgate"] {
            guard let v = Double(raw), v.isFinite else {
                throw UsageError("--zgate must be a finite number (got '\(raw)')")
            }
        }
        if let raw = values["--word-weight"] {
            guard let v = Double(raw), v.isFinite, v >= 0 else {
                throw UsageError("--word-weight must be a non-negative finite number (got '\(raw)')")
            }
        }
        if let raw = values["--max-drop"] {
            guard let v = Double(raw), v.isFinite, v >= 0, v <= 1 else {
                throw UsageError("--max-drop must be a finite number between 0 and 1 (got '\(raw)')")
            }
        }
        if command == "eval", flags.contains("--fail-on-regression"), values["--diff"] == nil {
            throw UsageError("--fail-on-regression requires --diff <baseline.json>")
        }
        if let save = values["--save"], save.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw UsageError("--save needs a non-empty file path")
        }
        if let diff = values["--diff"], diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw UsageError("--diff needs a non-empty file path")
        }
        if let raw = values["--sort"] {
            guard SearchSort(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) != nil else {
                let valid = SearchSort.allCases.map(\.rawValue).joined(separator: ", ")
                throw UsageError("unknown --sort '\(raw)'; use one of: \(valid)")
            }
        }
    }

    var indexFolder: URL {
        guard let chosen = values["--index"] else { return AppPaths.defaultIndex.standardizedFileURL }
        return URL(fileURLWithPath: (chosen as NSString).expandingTildeInPath).standardizedFileURL
    }

    /// `--code`: the code index, not the main one.
    var code: Bool { flags.contains("--code") }

    func store() throws -> IndexStore {
        try IndexStore(directory: indexFolder, file: code ? IndexStore.codeFile : IndexStore.mainFile)
    }

    var options: IndexOptions {
        var options = IndexOptions()
        options.code = code
        options.includeCode = flags.contains("--include-code")
        options.includeDatasets = flags.contains("--include-datasets")
        options.excludedFolders = (lists["--exclude"] ?? []).map { Self.folderURL($0).path }
        options.excludedExtensions = IndexOptions.extensions((lists["--exclude-ext"] ?? []).joined(separator: ","))
        if let tokens = values["--shot-tokens"].flatMap(Int.init) { options.screenshotBudget = tokens }
        if let characters = values["--code-stretch"].flatMap(Int.init) { options.codeStretch = characters }
        return options
    }

    func folders() throws -> [URL] {
        guard !positional.isEmpty else { throw CLIError("which folders? e.g. digup index ~/DigUpTestbed") }
        return try positional.map {
            let url = Self.folderURL($0)
            guard Self.isFolder(url) else { throw CLIError("not a folder: \($0)") }
            guard Self.isReadable(url) else { throw CLIError("can't read \($0) (macOS privacy settings?)") }
            return url
        }
    }

    static func folderURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    }

    static func isFolder(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// The folder can be opened for listing. One that macOS won't let us read (Files and Folders privacy) looks empty
    /// to a crawl, which must never be mistaken for "everything in it was deleted". (The first look may bring up
    /// macOS's prompt.) Opening, not listing: a cloud folder's top level can take a while to list, at every sync.
    static func isReadable(_ url: URL) -> Bool { Crawler.canList(url) }

    /// Dev knobs for A/B runs in evals/.
    var zGate: Double { values["--zgate"].flatMap(Double.init) ?? 2.0 }
    var zGateOptional: Double? { values["--zgate"].flatMap(Double.init) }
    var wordWeight: Double? { values["--word-weight"].flatMap(Double.init) }   // nil: the index's own (`Searcher`)

    func kinds() throws -> Set<FileKind>? {
        guard let list = values["--kind"] else { return nil }
        return Set(try list.split(separator: ",").map {
            let name = $0.trimmingCharacters(in: .whitespaces).lowercased()
            guard let kind = FileKind(rawValue: name) else {
                throw UsageError("unknown kind '\($0)'; use screenshot, image, pdf, doc, audio, video, code")
            }
            return kind
        })
    }

    func singleKind() throws -> FileKind? {
        guard let raw = values["--kind"] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let kind = FileKind(rawValue: trimmed) else {
            throw UsageError("unknown kind '\(raw)'; use screenshot, image, pdf, doc, audio, video, code")
        }
        return kind
    }

    func sortOption() throws -> SearchSort? {
        guard let raw = values["--sort"] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let sort = SearchSort(rawValue: trimmed) else {
            let valid = SearchSort.allCases.map(\.rawValue).joined(separator: ", ")
            throw UsageError("unknown --sort '\(raw)'; use one of: \(valid)")
        }
        return sort
    }

    static func parseDateFlag(_ raw: String, flag: String) throws -> Double {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else {
            throw UsageError("invalid \(flag) date '\(raw)' (use YYYY-MM-DD, YYYY, today, yesterday, 7d, 30d, 1y, or epoch seconds)")
        }
        // Parse calendar dates (including 4-digit years 1970...2100) and relative durations BEFORE raw Unix epoch
        // fallback so `--after 2026` / `--before 2026` mean 2026-01-01 rather than 2026 seconds after 1970-01-01.
        let parsed = ParsedQuery.parse("after:\(trimmed)")
        if parsed.text.isEmpty, let ts = parsed.filter.modifiedAfter {
            return ts
        }
        if let epoch = Double(trimmed), epoch.isFinite, epoch > 0 {
            return epoch
        }
        throw UsageError("invalid \(flag) date '\(raw)' (use YYYY-MM-DD, YYYY, today, yesterday, 7d, 30d, 1y, or epoch seconds)")
    }

    static func parseSizeFlag(_ raw: String, flag: String) throws -> Int64 {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else {
            throw UsageError("invalid \(flag) size '\(raw)' (use e.g. 100kb, 10mb, 1gb, or bytes)")
        }
        if let bytes = Int64(trimmed), bytes >= 0 {
            return bytes
        }
        let parsed = ParsedQuery.parse("larger:\(trimmed)")
        if parsed.text.isEmpty, let bytes = parsed.filter.minSize {
            return bytes
        }
        throw UsageError("invalid \(flag) size '\(raw)' (use e.g. 100kb, 10mb, 1gb, or bytes)")
    }

    func searchFilter() throws -> SearchFilter {
        let kindsSet = try kinds()
        let exts = IndexOptions.extensions((lists["--ext"] ?? []).joined(separator: ","))
        let folders = (lists["--in"] ?? []) + (lists["--folder"] ?? [])
        let after = try values["--after"].map { try Self.parseDateFlag($0, flag: "--after") }
        let before = try values["--before"].map { try Self.parseDateFlag($0, flag: "--before") }
        let minSize = try values["--min-size"].map { try Self.parseSizeFlag($0, flag: "--min-size") }
        let maxSize = try values["--max-size"].map { try Self.parseSizeFlag($0, flag: "--max-size") }
        return SearchFilter(
            kinds: kindsSet,
            extensions: exts,
            folders: folders,
            modifiedAfter: after,
            modifiedBefore: before,
            minSize: minSize,
            maxSize: maxSize
        )
    }
}

// MARK: Formatting

let home: String = {
    var h = FileManager.default.homeDirectoryForCurrentUser.path
    while h.count > 1 && (h.hasSuffix("/") || h.hasSuffix("\\")) { h.removeLast() }
    return h
}()

func tilde(_ path: String) -> String {
    guard !home.isEmpty else { return path }
    if path == home { return "~" }
    if path.hasPrefix(home) {
        let next = path[path.index(path.startIndex, offsetBy: home.count)]
        if next == "/" || next == "\\" {
            return "~" + path.dropFirst(home.count)
        }
    }
    return path
}

func normalizedCLIPath(_ path: String) -> String {
    var p = path.replacingOccurrences(of: "\\", with: "/")
    if p.count >= 3, p[p.startIndex] == "/" {
        let i1 = p.index(after: p.startIndex)
        let i2 = p.index(after: i1)
        if p[i1].isASCII && p[i1].isLetter && p[i2] == ":" {
            p.removeFirst()
        }
    }
    while p.count > 1 && p.hasSuffix("/") {
        if p.count == 3 {
            let i1 = p.index(after: p.startIndex)
            if p[p.startIndex].isASCII && p[p.startIndex].isLetter && p[i1] == ":" { break }
        }
        p.removeLast()
    }
    return p
}

func sameCLIPath(_ a: String, _ b: String) -> Bool {
    let na = normalizedCLIPath(a)
    let nb = normalizedCLIPath(b)
    #if os(Windows)
    return na.caseInsensitiveCompare(nb) == .orderedSame
    #else
    return na == nb
    #endif
}

func pad(_ text: String, _ width: Int) -> String { text.count >= width ? text : text + String(repeating: " ", count: width - text.count) }
func lpad(_ text: String, _ width: Int) -> String { text.count >= width ? text : String(repeating: " ", count: width - text.count) + text }
func number(_ value: Int) -> String { value.formatted(.number) }

func duration(_ seconds: Double) -> String {
    switch seconds {
    case ..<90: "\(Int(seconds.rounded())) s"
    case ..<5400: "\(Int((seconds / 60).rounded())) min"
    default: String(format: "%.1f h", seconds / 3600)
    }
}

func clock(_ seconds: Double) -> String {
    let total = Int(seconds)
    return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
                         : String(format: "%d:%02d", total / 60, total % 60)
}

func location(_ hit: SearchHit) -> String {
    switch hit.segment {
    case .page, .pageImage: hit.loc.map { "p. \(Int($0))" } ?? ""
    case .audio, .frame: hit.loc.map { "at \(clock($0))" + (hit.segment == .audio ? " (sound)" : "") } ?? ""
    case .chunk: hit.loc.map { "part \(Int($0))" } ?? ""
    case .lines: hit.loc.map { "lines \(Int($0))–\(Int(hit.locEnd ?? $0))" + (hit.focus.map { ", opens at \(Int($0))" } ?? "") } ?? ""
    case .cells: hit.loc.map { $0 == hit.locEnd ? "cell \(Int($0))" : "cells \(Int($0))–\(Int(hit.locEnd ?? $0))" } ?? ""
    case .ocr: "text in image"
    default: ""
    }
}

func skippedLine(_ skipped: [String: Int]) -> String {
    skipped.sorted { $0.value > $1.value }.map { "\(number($0.value)) \($0.key)" }.joined(separator: " · ")
}

func storageStatsJSON(_ stats: IndexStore.StorageStats) -> [String: Any] {
    [
        "db_bytes": stats.dbBytes,
        "wal_bytes": stats.walBytes,
        "shm_bytes": stats.shmBytes,
        "page_size": stats.pageSize,
        "page_count": stats.pageCount,
        "freelist_count": stats.freelistCount,
        "reclaimable_bytes": stats.reclaimableBytes,
    ]
}

func kindBreakdownJSON(_ rows: [IndexStore.KindBreakdown]) -> [[String: Any]] {
    rows.map { row in
        [
            "kind": row.kind.rawValue,
            "files": row.files,
            "searchable": row.searchable,
            "pending": row.pending,
            "partial": row.partial,
            "failed": row.failed,
            "skipped": row.skipped,
            "source_bytes": row.sourceBytes,
            "segments": row.segments,
            "vectors": row.vectors,
            "vector_bytes": row.vectorBytes,
        ]
    }
}

/// Validates and trims `DIGUP_DEVICE`: returns `"cpu"`, `"gpu"`, `"intel-gpu"`, `"npu"`, or `nil` for unset / `"auto"` / invalid.
func validatedForcedDevice(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    warnOnInvalid: Bool = false
) -> String? {
    guard let raw = IntelNPUBootstrap.envValue("DIGUP_DEVICE", in: environment)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased(),
          !raw.isEmpty else {
        return nil
    }
    switch raw {
    case "cpu", "gpu", "intel-gpu", "npu":
        return raw
    case "intel_gpu", "igpu", "openvino-gpu", "ov-gpu":
        return "intel-gpu"
    case "auto":
        return nil
    default:
        if warnOnInvalid {
            try? FileHandle.standardError.write(
                contentsOf: Data("warning: ignoring invalid DIGUP_DEVICE=\(raw) (expected cpu, gpu, intel-gpu, npu, or auto)\n".utf8)
            )
        }
        return nil
    }
}

func customWorkerDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    guard let raw = IntelNPUBootstrap.envValue("DIGUP_WORKER_DIR", in: environment)?
        .trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty else {
        return nil
    }
    return raw
}

// MARK: Commands

/// Target OpenVINO accelerator when running EmbeddingGemma 2 via `digup_npu_worker.py`.
enum OpenVINOTarget: String {
    case npu = "NPU"
    case gpu = "GPU"
}

/// Active OpenVINO device (`nil` when running on llama.cpp or a custom worker).
nonisolated(unsafe) var openVINOTarget: OpenVINOTarget? = {
    switch validatedForcedDevice() {
    case "npu": return .npu
    case "intel-gpu": return .gpu
    default: return nil
    }
}()

/// True when this process is running EmbeddingGemma 2 on an Intel NPU via the OpenVINO worker.
nonisolated var useIntelNPU: Bool { openVINOTarget == .npu }

/// True when this process is running EmbeddingGemma 2 on an Intel NPU or Intel GPU via the OpenVINO worker.
nonisolated var useOpenVINO: Bool { openVINOTarget != nil }

/// Whether the OpenVINO ONNX models and worker environment are present on disk.
func intelNPUReady(textOnly: Bool = false) -> Bool {
    guard let folder = IntelNPU.workerDirectory(), IntelNPU.pythonExecutable(in: folder) != nil else { return false }
    return ModelFiles.IntelNPU.locate(in: LlamaModels.folders, textOnly: textOnly) != nil
}

/// Whether the query encoder's model files are present on disk (without loading the model).
func queryEncoderFilesReady() -> Bool {
    if customWorkerDirectory() != nil { return true }
    if useOpenVINO { return intelNPUReady(textOnly: true) }
    return (try? LlamaModels.locate()) != nil
}

/// Starts the OpenVINO Intel NPU/GPU worker process.
func makeIntelNPUEmbedder(textOnly: Bool, log: URL?, cacheFolder: URL? = nil, qos: QualityOfService) throws -> any Embedder {
    let targetLabel = openVINOTarget == .gpu ? "Intel GPU" : "Intel NPU"
    guard let workerDir = IntelNPU.workerDirectory() else {
        throw WorkerError.notFound("\(targetLabel) OpenVINO worker not found (set DIGUP_NPU_WORKER_DIR or run scripts/setup-intel-npu.sh)")
    }
    guard let modelDir = ModelFiles.IntelNPU.locate(in: LlamaModels.folders, textOnly: textOnly) else {
        throw WorkerError.notFound("\(targetLabel) OpenVINO models aren't downloaded yet; run: digup download-model --openvino")
    }
    let cacheRoot = cacheFolder ?? log?.deletingLastPathComponent() ?? AppPaths.defaultIndex
    var config = try WorkerConfig.intelNPU(
        workerDir,
        model: modelDir,
        cacheDir: IntelNPU.cacheDirectory(in: cacheRoot),
        device: openVINOTarget?.rawValue
    )
    config.log = log
    config.qos = qos
    if textOnly && qos == .userInitiated {
        config.startupTimeout = 300
        config.rpcTimeout = 30
    }
    return try EmbeddingWorker(config, textOnly: textOnly)
}

/// The embedding runtime: mlx-vlm worker in $DIGUP_WORKER_DIR, OpenVINO worker when `useOpenVINO` is set
/// (Intel NPU or Intel GPU), or llama.cpp in this process.
func makeEmbedder(textOnly: Bool, log: URL?, cacheFolder: URL? = nil, qos: QualityOfService = .default) throws -> any Embedder {
    if var config = try WorkerConfig.fromEnvironment() {
        config.log = log
        config.qos = qos
        if textOnly && qos == .userInitiated {
            config.startupTimeout = 300
            config.rpcTimeout = 30
        }
        return try EmbeddingWorker(config, textOnly: textOnly)
    }
    if useOpenVINO {
        return try makeIntelNPUEmbedder(textOnly: textOnly, log: log, cacheFolder: cacheFolder, qos: qos)
    }
    return try LlamaEmbedder(models: try LlamaModels.locate(), textOnly: textOnly, log: log)
}

/// `makeEmbedder`'s vector source when it's known without starting it.
func embedderSource() -> String? {
    guard customWorkerDirectory() == nil else { return nil }
    return useOpenVINO ? IntelNPU.modelInfo.vectorSource : LlamaEmbedder.modelInfo.vectorSource
}

func estimate(_ args: Arguments) throws {
    guard !args.positional.isEmpty else { throw CLIError("which folders? e.g. digup estimate ~/Documents") }
    let jsonMode = args.flags.contains("--json")
    if jsonMode { ProtocolOutput.isolate() }
    let options = args.options
    // What indexing costs on this machine: as measured by indexing here, kind by kind, once there's enough of it;
    // until then the M4 Pro's fixed costs, scaled by a second's speed check (done once and kept beside the index).
    var measured = MeasuredCosts.load(from: args.indexFolder)
    if measured.speed == nil, let speed = MeasuredCosts.Speed.measure() {
        measured.speed = speed
        MeasuredCosts.setSpeed(speed, in: args.indexFolder)
    }
    let costs = measured.costs
    // The times are this machine's (a speed check or indexing measured it); off the Mac, before `digup speed --model`
    // has run, they're the M4 Pro's, far too short for most PCs.
    let calibrated = measured.speed != nil || !measured.tallies.isEmpty
    var total = 0.0
    for folder in args.positional.map(Arguments.folderURL) {
        // One folder that isn't there or can't be read (a denied privacy prompt) mustn't sink the others.
        guard Arguments.isFolder(folder), Arguments.isReadable(folder) else {
            if jsonMode {
                ProtocolOutput.writeJSON(["folder": folder.path, "readable": false, "seconds": 0, "files": [String: Int](),
                                          "pdf_pages": 0, "audio_seconds": 0, "video_seconds": 0])
            } else {
                print("\(tilde(folder.path))    can't read it (not there, or not allowed in macOS privacy settings)")
            }
            continue
        }
        let started = ProcessInfo.processInfo.systemUptime
        let crawl = Crawler.crawl([folder], options: options)
        let parts = Estimator.estimates(bySubfolder: crawl.candidates, of: folder.path, options: options, costs: costs)
        let estimate = parts.values.reduce(Estimate(), +)
        // Biggest first; normalize separators/slashes so Windows backslash roots don't self-duplicate.
        let rootNorm = normalizedCLIPath(folder.path)
        let filteredParts = parts.filter { !sameCLIPath($0.key, rootNorm) }
        let subfolders = filteredParts.sorted {
            $0.value.seconds != $1.value.seconds ? $0.value.seconds > $1.value.seconds : $0.key < $1.key
        }
        total += estimate.seconds
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - started)
        if jsonMode {
            func files(_ estimate: Estimate) -> [String: Int] {
                Dictionary(uniqueKeysWithValues: estimate.files.map { ($0.key.rawValue, $0.value) })
            }
            // One line per folder, as soon as it's done (the app's onboarding shows them as they come).
            ProtocolOutput.writeJSON([
                "folder": folder.path, "seconds": estimate.seconds, "readable": true, "files": files(estimate),
                "kind_seconds": Dictionary(uniqueKeysWithValues: estimate.kindSeconds.map { ($0.key.rawValue, $0.value) }),
                "calibrated": calibrated,
                "pdf_pages": estimate.pdfPages, "pdf_pages_total": estimate.pdfPagesTotal,
                "audio_seconds": estimate.audioSeconds, "video_seconds": estimate.videoSeconds,
                "long_files": estimate.longFiles, "later_seconds": estimate.laterSeconds,
                "code_stretches": estimate.codeStretches, "bytes": estimate.bytes,
                "subfolders": subfolders.prefix(500).map {
                    ["folder": $0.key, "seconds": $0.value.seconds, "files": files($0.value),
                     "kind_seconds": Dictionary(uniqueKeysWithValues: $0.value.kindSeconds.map { ($0.key.rawValue, $0.value) }),
                     "long_files": $0.value.longFiles, "later_seconds": $0.value.laterSeconds,
                     "bytes": $0.value.bytes] as [String: Any]
                },
                "skipped": crawl.skipped.values.reduce(0, +), "left_out": crawl.skipped, "datasets": crawl.datasets.count,
                "ms": Int(elapsed * 1000),
            ])
            continue
        }
        var kinds: [String] = []
        for kind in FileKind.allCases {
            guard let count = estimate.files[kind], count > 0 else { continue }
            switch kind {
            case .pdf: kinds.append("\(number(count)) PDFs (\(number(estimate.pdfPagesTotal)) pages; \(number(estimate.pdfPages)) in the first pass)")
            case .audio: kinds.append("\(number(count)) audio (\(duration(estimate.audioSeconds)))")
            case .video: kinds.append("\(number(count)) video (\(duration(estimate.videoSeconds)))")
            case .code: kinds.append("\(number(count)) code \(count == 1 ? "file" : "files") "
                                     + "(\(number(estimate.codeStretches)) stretches)")
            default: kinds.append("\(number(count)) \(kind.rawValue)\(count == 1 ? "" : "s")")
            }
        }
        print("\(tilde(folder.path))    first index ≈ \(duration(estimate.seconds))"
              + (args.code ? ", index ≈ \(ByteCountFormatter.string(fromByteCount: Int64(estimate.bytes), countStyle: .file))" : ""))
        print("  " + (kinds.isEmpty ? "nothing to index" : kinds.joined(separator: " · ")))
        if estimate.longFiles > 0 {
            print("  then the rest of \(number(estimate.longFiles)) long \(estimate.longFiles == 1 ? "file" : "files") "
                  + "≈ \(duration(estimate.laterSeconds))")
        }
        if !subfolders.isEmpty {
            print("  biggest subfolders: " + subfolders.prefix(5).map {
                "\(($0.key as NSString).lastPathComponent) ≈ \(duration($0.value.seconds))"
            }.joined(separator: " · ") + (subfolders.count > 5 ? " · \(subfolders.count - 5) more" : ""))
        }
        if !crawl.skipped.isEmpty { print("  skipped: " + skippedLine(crawl.skipped)) }
        if !crawl.skippedFolders.isEmpty { print("  folders not walked: " + skippedLine(crawl.skippedFolders)) }
        for (folder, count) in crawl.datasets.sorted(by: { $0.value > $1.value }) {
            print("  looks like a dataset (skipped): \(tilde(folder)) (\(number(count)) files)")
        }
        print(String(format: "  (looked at it in %.2f s)", elapsed))
    }
    if args.positional.count > 1, !jsonMode { print("all together ≈ \(duration(total))") }
}

func index(_ args: Arguments) throws {
    let store = try args.store()
    if args.flags.contains("--reindex") { try store.resetAll() }
    let indexer = try Indexer(store: store, options: args.options, makeEmbedder: {
        try makeEmbedder(textOnly: false, log: store.directory.appendingPathComponent("worker.log"))
    })
    indexer.embedderSource = embedderSource()
    indexer.costsFolder = store.directory
    try store.readAgainOnce()   // what older indexes couldn't read: scanned pages' words, SVGs
    try indexer.checkModel()
    let folders = try args.folders()
    let sync = try indexer.sync(folders)
    print("index: \(tilde(store.file.path))")
    print("sync: \(sync.added) new · \(sync.changed) changed · \(sync.moved) moved · \(sync.removed) removed · \(sync.unchanged) unchanged")
    if !sync.crawl.skipped.isEmpty { print("skipped: " + skippedLine(sync.crawl.skipped)) }
    for (folder, count) in sync.crawl.datasets { print("looks like a dataset (skipped): \(tilde(folder)) (\(number(count)) files)") }

    let limit = args.values["--limit"].flatMap(Int.init)
    var started = ProcessInfo.processInfo.systemUptime
    let states = try indexer.run(limit: limit, onEvent: { event in
        let name = (event.path as NSString).lastPathComponent
        let note = event.note.map { "  (\($0))" } ?? ""
        print("[\(lpad("\(event.done)", 4))/\(event.total)] \(pad(event.kind.rawValue, 10)) \(pad(event.state, 7)) "
              + String(format: "%5.2fs  ", event.seconds) + name + note)
    })
    if states.isEmpty {
        print("nothing pending")
    } else {
        print("done in \(duration(max(0, ProcessInfo.processInfo.systemUptime - started))): " + statesLine(states))
    }
    // The rest of long files, as the app does once nothing is pending (not after a --limit run: things still are).
    guard limit == nil, try store.unfinishedCount().files > 0 else { return }
    started = ProcessInfo.processInfo.systemUptime
    let finished = try indexer.finishLongFiles(onStep: { step in
        let name = (step.path as NSString).lastPathComponent
        let note = step.note.map { "  (\($0))" } ?? ""
        print("[rest \(lpad("\(step.done)", 5))/\(step.total)] \(pad(step.kind.rawValue, 4)) \(pad(step.state, 7)) "
              + String(format: "%5.2fs  ", step.seconds) + name + note)
    })
    print("the rest of long files in \(duration(max(0, ProcessInfo.processInfo.systemUptime - started))): "
          + (finished.isEmpty ? "none finished" : statesLine(finished)))
}

func statesLine(_ states: [String: Int]) -> String {
    states.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: " · ")
}

/// Embeds queries with the text model alone (0.3B params, ~0.25 GB): the query encoder. `prompt`: the search's
/// (`Prompts.query`, or `Prompts.codeQuery` for the code index).
func queryVectors(_ queries: [String], store: IndexStore, searcher: Searcher,
                  prompt: (String) -> String = Prompts.query) throws -> [[Float]]? {
    guard searcher.vectorCount > 0, !queries.isEmpty else { return nil }
    let worker = try makeEmbedder(textOnly: true, log: store.directory.appendingPathComponent("worker-query.log"))
    defer { worker.close() }
    if let source = searcher.vectorSource, source != worker.info.vectorSource {
        throw CLIError("index vectors come from \(source) but the query encoder is \(worker.info.vectorSource)")
    }
    return try worker.embedTexts(queries.map(prompt))
}

func printSearchHits(_ hits: [SearchHit]) {
    if hits.isEmpty { print("no good matches") }
    for (rank, hit) in hits.enumerated() {
        let dup = hit.duplicateCount > 0 ? "+\(hit.duplicateCount) similar" : nil
        let why = [hit.z.map { String(format: "z %.1f", $0) }, hit.keywordRank.map { "words #\($0)" }, dup]
            .compactMap { $0 }.joined(separator: ", ")
        let place = location(hit)
        print("\(lpad("\(rank + 1)", 2)). \(pad(hit.kind.rawValue, 10)) \((hit.path as NSString).lastPathComponent)"
              + (place.isEmpty ? "" : "  [\(place)]") + (why.isEmpty ? "" : "   (\(why))"))
        print("      \(tilde((hit.path as NSString).deletingLastPathComponent))")
        if let excerpt = hit.excerpt, !excerpt.isEmpty { print("      “\(excerpt.prefix(160))”") }
    }
}

func search(_ args: Arguments) throws {
    let rawQuery = args.positional.joined(separator: " ")
    let parsed = ParsedQuery.parse(rawQuery)
    let isCode = args.code || parsed.isCode
    let cliFilter = try args.searchFilter()
    let filter = parsed.filter.merged(with: cliFilter)
    let explicitSort = try args.sortOption()
    let cliSort = explicitSort ?? .relevance
    let queryForSearch = (explicitSort == .relevance && parsed.sort != nil && parsed.sort != .relevance)
        ? withoutInlineSort(rawQuery)
        : rawQuery
    guard !parsed.text.isEmpty || !parsed.phrases.isEmpty || parsed.hasExclusions || !filter.isEmpty else {
        throw CLIError(isCode ? "search the code for what?" : "search for what?")
    }
    let jsonMode = args.flags.contains("--json")
    if jsonMode { ProtocolOutput.isolate() }

    let store = try IndexStore(directory: args.indexFolder, file: isCode ? IndexStore.codeFile : IndexStore.mainFile)
    let searcher = try Searcher(store: store, loadVectors: !parsed.text.isEmpty)
    let started = ProcessInfo.processInfo.systemUptime
    let vector: [Float]? = if !parsed.text.isEmpty {
        try queryVectors([parsed.text], store: store, searcher: searcher,
                         prompt: isCode ? Prompts.codeQuery : Prompts.query)?.first
    } else {
        nil
    }
    let encoded = ProcessInfo.processInfo.systemUptime
    let limit = (args.values["-n"] ?? args.values["--limit"]).flatMap(Int.init) ?? 10
    let response = try searcher.searchDetailed(
        queryForSearch,
        queryVector: vector,
        filter: cliFilter,
        sort: cliSort,
        limit: limit,
        zGate: args.zGate,
        wordWeight: args.wordWeight,
        parseInline: true
    )
    let searched = ProcessInfo.processInfo.systemUptime
    if jsonMode {
        ProtocolOutput.writeJSONObject(response.hits.map(hitFields), pretty: true)
        return
    }
    printSearchHits(response.hits)
    let totalNote = response.totalMatches > response.hits.count ? " · \(response.totalMatches) total" : ""
    print(String(format: "(%d vectors%@ · query encoder %.2f s incl. start-up · search %.0f ms)",
                 searcher.vectorCount, totalNote, max(0, encoded - started), max(0, searched - encoded) * 1000))
}

func similar(_ args: Arguments) throws {
    let segmentID = args.values["--segment"].flatMap(Int64.init)
    let rawPath = args.positional.first
    guard rawPath != nil || segmentID != nil else {
        throw UsageError("usage: digup similar <path> [--segment ID] [--kind K,K] [--ext E,E] [--in DIR] [-n 20] [--json]")
    }
    let jsonMode = args.flags.contains("--json")
    if jsonMode { ProtocolOutput.isolate() }

    let resolvedPath = rawPath.map { path -> String in
        let expanded = (path as NSString).expandingTildeInPath
        return FolderSelection.isAbsolutePath(expanded) ? expanded : Arguments.folderURL(path).path
    }
    let filter = try args.searchFilter()
    let sort = try args.sortOption() ?? .relevance
    let limit = (args.values["-n"] ?? args.values["--limit"]).flatMap(Int.init) ?? 20
    let zGate = args.zGateOptional ?? 1.5
    let excludeSelf = !args.flags.contains("--include-self")

    let store = try args.store()
    let searcher = try Searcher(store: store, loadVectors: true)
    let started = ProcessInfo.processInfo.systemUptime
    let (response, source) = try searcher.similar(
        toPath: resolvedPath,
        segmentID: segmentID,
        filter: filter,
        sort: sort,
        limit: limit,
        zGate: zGate,
        excludeSourceFile: excludeSelf
    )
    let elapsedMS = max(0, Int(((ProcessInfo.processInfo.systemUptime - started) * 1000).rounded()))
    if jsonMode {
        let countsByKind = Dictionary(uniqueKeysWithValues: response.countsByKind.map { ($0.key.rawValue, $0.value) })
        ProtocolOutput.writeJSON([
            "source": [
                "path": source.path,
                "kind": source.kind.rawValue,
                "segment_id": source.segmentID,
            ],
            "hits": response.hits.map(hitFields),
            "strong": response.strongCount,
            "total_matches": response.totalMatches,
            "counts_by_kind": countsByKind,
            "ms": ["search": elapsedMS],
        ], pretty: true)
        return
    }
    print("similar to: \(tilde(source.path)) [\(source.kind.rawValue), segment \(source.segmentID)]")
    printSearchHits(response.hits)
    print("(\(searcher.vectorCount) vectors · search \(elapsedMS) ms)")
}

func status(_ args: Arguments) throws {
    let jsonMode = args.flags.contains("--json")
    if jsonMode { ProtocolOutput.isolate() }
    let store = try args.store()
    let counts = try store.counts()
    let device = validatedForcedDevice() ?? MeasuredCosts.load(from: args.indexFolder).speed?.device
    if jsonMode {
        let breakdown = try store.breakdown()
        let storage = try store.storageStats()
        var schemaVersion: Int64 = 0
        try? store.db.query("PRAGMA user_version") { schemaVersion = $0.int(0) }
        var totalFiles = 0, searchable = 0, pending = 0, failed = 0, skipped = 0
        for states in counts.byKindAndState.values {
            for (state, count) in states {
                totalFiles += count
                if state == "done" || state == "partial" { searchable += count }
                else if state == "pending" { pending += count }
                else if state == "failed" { failed += count }
                else if state == "skipped" { skipped += count }
            }
        }
        var payload: [String: Any] = [
            "index": store.file.path,
            "code": args.code,
            "schema_version": schemaVersion,
            "fingerprint": (try? store.meta("fingerprint")) ?? "",
            "vector_source": (try? store.meta("vector_source")) ?? "",
            "device": device ?? (openVINOTarget == .npu ? "npu"
                : openVINOTarget == .gpu ? "intel-gpu"
                : (LlamaEmbedder.cpuOnly ? "cpu" : "gpu")),
            "files": totalFiles,
            "searchable": searchable,
            "pending": pending,
            "failed": failed,
            "skipped": skipped,
            "unfinished": counts.unfinished,
            "unfinished_units": counts.left,
            "segments": counts.segments,
            "vectors": counts.vectors,
            "storage": storageStatsJSON(storage),
            "kinds": kindBreakdownJSON(breakdown),
        ]
        if let stopped = StoppedFile.peek(from: args.indexFolder) {
            payload["stopped_file"] = ["path": stopped.path ?? "", "why": stopped.why]
        }
        ProtocolOutput.writeJSON(payload, pretty: true)
        return
    }
    print("index: \(tilde(store.file.path))")
    print("vectors: \(number(counts.vectors)) in \(number(counts.segments)) segments")
    for kind in FileKind.allCases {
        guard let states = counts.byKindAndState[kind.rawValue] else { continue }
        let total = states.values.reduce(0, +)
        print("  \(pad(kind.rawValue, 11)) \(lpad(number(total), 6))   " + statesLine(states))
    }
    if counts.unfinished > 0 {
        print("long files still being read: \(number(counts.unfinished)) (\(number(counts.left)) pages and chunks left)")
    }
    if let fingerprint = try store.meta("fingerprint") { print("built with: \(fingerprint)") }
    if openVINOTarget == .npu {
        let npu = IntelNPU.detect()?.name ?? "Intel NPU"
        print("this digup: \(IntelNPU.modelInfo.runtime) (\(npu))")
    } else if openVINOTarget == .gpu {
        let gpu = IntelNPU.detectGPU()?.name ?? "Intel GPU"
        print("this digup: \(IntelNPU.modelInfo.runtime) (\(gpu))")
    } else {
        let detected = [IntelNPU.detect()?.name, IntelNPU.detectGPU()?.name].compactMap { $0 }
        let accelNote = detected.isEmpty ? "" : ", \(detected.joined(separator: ", ")) detected"
        print("this digup: llama.cpp \(LlamaEmbedder.buildTag), vectors \(LlamaEmbedder.vectorVersion)\(accelNote)")
    }
    if let device {
        print("device: \(device)")
    }
    print("size: \(ByteCountFormatter.string(fromByteCount: IndexStore.size(of: store.file), countStyle: .file))")
}

func listIssues(_ args: Arguments, state: String) throws {
    let jsonMode = args.flags.contains("--json")
    if jsonMode { ProtocolOutput.isolate() }
    let limit = (args.values["--limit"] ?? args.values["-n"]).flatMap(Int.init) ?? 50
    let offset = args.values["--offset"].flatMap(Int.init) ?? 0
    let under = args.values["--under"].map { Arguments.folderURL($0).path }
    let kind = try args.singleKind()
    let store = try args.store()
    let result = state == "failed"
        ? try store.failedFilesDetailed(limit: limit, offset: offset, under: under, kind: kind)
        : try store.skippedFilesDetailed(limit: limit, offset: offset, under: under, kind: kind)

    if jsonMode {
        let files: [[String: Any]] = result.items.map { item in
            var row: [String: Any] = [
                "id": item.id,
                "path": item.path,
                "name": (item.path as NSString).lastPathComponent,
                "kind": item.kind.rawValue,
                "state": item.state,
                "detail": item.detail ?? "",
                "size": item.size,
                "modified": item.mtime.isFinite ? item.mtime : 0,
            ]
            if let indexedAt = item.indexedAt, indexedAt.isFinite {
                row["indexed_at"] = indexedAt
            } else {
                row["indexed_at"] = NSNull()
            }
            return row
        }
        ProtocolOutput.writeJSON([
            "total": result.total,
            "code": args.code,
            "by_reason": result.byReason,
            "files": files,
        ], pretty: true)
        return
    }
    print("\(state) files: \(number(result.total))\(args.code ? " (code index)" : "")")
    if !result.byReason.isEmpty {
        print("reasons: " + skippedLine(result.byReason))
    }
    for item in result.items {
        let detail = (item.detail?.isEmpty == false) ? item.detail! : "no detail"
        print("  [\(pad(item.kind.rawValue, 10))] \(tilde(item.path))")
        print("      \(detail)")
    }
    if result.total > offset + result.items.count {
        print("(\(result.items.count) shown starting at \(offset) of \(result.total); use --limit / --offset to see more)")
    }
}

func retryFailed(_ args: Arguments) throws {
    let jsonMode = args.flags.contains("--json")
    if jsonMode { ProtocolOutput.isolate() }
    let rawPaths = (args.lists["--path"] ?? []) + args.positional
    let paths: [String]? = rawPaths.isEmpty ? nil : rawPaths.map { path in
        let expanded = (path as NSString).expandingTildeInPath
        return FolderSelection.isAbsolutePath(expanded) ? expanded : Arguments.folderURL(path).path
    }
    let rawRoots = args.lists["--root"] ?? []
    var roots: [String] = []
    for raw in rawRoots {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw UsageError("--root needs a non-empty folder path")
        }
        roots.append(Arguments.folderURL(trimmed).path)
    }
    let under = args.values["--under"].map { Arguments.folderURL($0).path }
    let kind = try args.singleKind()

    let store = try args.store()
    let outcome = roots.isEmpty
        ? try store.requeueFailed(paths: paths, under: under, kind: kind)
        : try store.requeueFailed(paths: paths, roots: roots, under: under, kind: kind)

    // Clear StoppedFile if it matches a retried path/root (or if all failed files were retried).
    if let stopped = StoppedFile.peek(from: args.indexFolder) {
        let shouldClear: Bool
        if paths == nil && roots.isEmpty && under == nil {
            shouldClear = true
        } else if let stoppedPath = stopped.path {
            let matchesUnderOrUnfiltered = under.map {
                FolderSelection.isInside(stoppedPath, $0) || sameCLIPath(stoppedPath, $0)
            } ?? true
            let matchesPath = (paths?.contains { sameCLIPath($0, stoppedPath) } ?? false) && matchesUnderOrUnfiltered
            let matchesRoot = roots.contains {
                FolderSelection.isInside(stoppedPath, $0) || sameCLIPath(stoppedPath, $0)
            } && matchesUnderOrUnfiltered
            shouldClear = matchesPath || matchesRoot || (paths == nil && roots.isEmpty && matchesUnderOrUnfiltered)
        } else {
            shouldClear = false
        }
        if shouldClear {
            _ = StoppedFile.take(from: args.indexFolder)
        }
    }

    if jsonMode {
        // Single-line compact JSON required by Rust `retry_failed_files` line parser.
        ProtocolOutput.writeJSON([
            "ok": true,
            "requeued": outcome.requeued,
            "code": args.code,
        ], pretty: false)
        return
    }
    print("requeued \(number(outcome.requeued)) failed \(outcome.requeued == 1 ? "file" : "files")\(args.code ? " (code index)" : "")")
}

func checkIndex(_ args: Arguments) throws -> Int32 {
    let jsonMode = args.flags.contains("--json")
    if jsonMode { ProtocolOutput.isolate() }
    let store = try args.store()
    let report = try store.healthCheck(deep: args.flags.contains("--deep"))
    if jsonMode {
        ProtocolOutput.writeJSON([
            "ok": report.ok,
            "code": args.code,
            "integrity": report.integrity,
            "schema_version": report.schemaVersion,
            "orphan_segments": report.orphanSegments,
            "orphan_fts": report.orphanFTS,
            "missing_name_segments": report.missingNameSegments,
            "stale_partials": report.stalePartials,
            "storage": storageStatsJSON(report.storage),
            "warnings": report.warnings,
        ], pretty: true)
        return report.ok ? 0 : 1
    }
    print("index check: \(report.ok ? "OK" : "ISSUES FOUND") (\(tilde(store.file.path)))")
    print("  integrity:   \(report.integrity) (schema v\(report.schemaVersion))")
    print("  consistency: \(report.orphanSegments) orphan segments · \(report.orphanFTS) orphan FTS · "
          + "\(report.missingNameSegments) missing names · \(report.stalePartials) stale partials")
    let totalBytes = report.storage.dbBytes + report.storage.walBytes + report.storage.shmBytes
    print("  storage:     \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))"
          + " (reclaimable \(ByteCountFormatter.string(fromByteCount: report.storage.reclaimableBytes, countStyle: .file)))")
    for warning in report.warnings {
        print("  warning:     \(warning)")
    }
    return report.ok ? 0 : 1
}

func compactIndex(_ args: Arguments) throws {
    let jsonMode = args.flags.contains("--json")
    if jsonMode { ProtocolOutput.isolate() }
    let store = try args.store()
    let report = try store.compact(
        vacuum: !args.flags.contains("--no-vacuum"),
        optimizeFTS: !args.flags.contains("--no-fts")
    )
    if jsonMode {
        ProtocolOutput.writeJSON([
            "ok": true,
            "code": args.code,
            "bytes_before": report.bytesBefore,
            "bytes_after": report.bytesAfter,
            "reclaimed_bytes": report.reclaimedBytes,
            "fts_optimized": report.ftsOptimized,
            "wal_checkpointed": report.walCheckpointed,
            "vacuumed": report.vacuumed,
            "ms": report.ms,
        ], pretty: true)
        return
    }
    print("compacted \(tilde(store.file.path)) in \(report.ms) ms")
    print("  size: \(ByteCountFormatter.string(fromByteCount: report.bytesBefore, countStyle: .file)) → "
          + "\(ByteCountFormatter.string(fromByteCount: report.bytesAfter, countStyle: .file)) "
          + "(reclaimed \(ByteCountFormatter.string(fromByteCount: report.reclaimedBytes, countStyle: .file)))")
    print("  steps: fts=\(report.ftsOptimized) · wal=\(report.walCheckpointed) · vacuum=\(report.vacuumed)")
}

func previewFile(_ args: Arguments) throws {
    guard let rawPath = args.positional.first, !rawPath.isEmpty else {
        throw UsageError("usage: digup preview <path> [--segment ID] [--page N] [--code] [--json]")
    }
    let jsonMode = args.flags.contains("--json")
    if jsonMode { ProtocolOutput.isolate() }
    let filterSegmentID = args.values["--segment"].flatMap(Int64.init)
    let filterPage = args.values["--page"].flatMap(Int.init)

    let expanded = (rawPath as NSString).expandingTildeInPath
    let absPath = FolderSelection.isAbsolutePath(expanded) ? expanded : Arguments.folderURL(rawPath).path

    let store = try args.store()
    var fileID: Int64?
    var filePath = absPath
    var kind = "doc"
    var size: Int64 = 0
    var modified: Double = 0
    var indexedAt: Double?
    var state = "pending"
    var detail: String?
    var info: [String: String] = [:]
    var totalSegments = 0
    var totalVectors = 0
    var items: [[String: Any]] = []

    try store.db.readTransaction {
        var spellings = [rawPath]
        if !spellings.contains(absPath) { spellings.append(absPath) }
        let norm = normalizedCLIPath(absPath)
        if !spellings.contains(norm) { spellings.append(norm) }
        let real = normalizedCLIPath(FolderSelection.realPath(norm))
        if !spellings.contains(real) { spellings.append(real) }

        func readFile(_ row: Statement) {
            fileID = row.int(0)
            filePath = row.text(1) ?? absPath
            kind = row.text(2) ?? "doc"
            size = row.int(3)
            modified = row.double(4)
            indexedAt = row.isNull(5) ? nil : row.double(5)
            state = row.text(6) ?? "pending"
            detail = row.text(7)
            if let json = row.text(8)?.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any] {
                info = obj.compactMapValues { val in
                    if let s = val as? String { return s }
                    if let n = val as? NSNumber { return n.stringValue }
                    return nil
                }
            }
        }

        for spelling in spellings where fileID == nil {
            try store.db.query("""
                SELECT id, path, kind, size, mtime, indexed_at, state, detail, info
                FROM files WHERE path = ? LIMIT 1
                """, [.text(spelling)], row: readFile)
        }
        #if os(Windows)
        if fileID == nil {
            let asciiLower = String(norm.unicodeScalars.map { scalar in
                (scalar.value >= 65 && scalar.value <= 90) ? Character(UnicodeScalar(scalar.value + 32)!) : Character(scalar)
            })
            try store.db.query("""
                SELECT id, path, kind, size, mtime, indexed_at, state, detail, info
                FROM files WHERE LOWER(replace(path, '\\', '/')) = ? LIMIT 1
                """, [.text(asciiLower)], row: readFile)
        }
        #endif
        guard let id = fileID else { return }

        try store.db.query("""
            SELECT s.id, s.kind, s.modality, s.loc, s.loc_end,
                   COALESCE(NULLIF(f.original, ''), f.body, '')
            FROM segments s
            LEFT JOIN fts f ON f.rowid = s.id
            WHERE s.file = ?
            ORDER BY s.id
            """, [.int(id)]) { row in
            let segID = row.int(0)
            let segKind = row.text(1) ?? "name"
            let modality = row.text(2) ?? "none"
            let loc = row.isNull(3) ? nil : row.double(3)
            let locEnd = row.isNull(4) ? nil : row.double(4)
            let text = row.text(5) ?? ""
            if segKind != SegmentKind.name.rawValue { totalSegments += 1 }
            if modality != Modality.none.rawValue { totalVectors += 1 }
            if let wantSeg = filterSegmentID, segID != wantSeg { return }
            if let wantPage = filterPage {
                guard let loc else { return }
                let target = Double(wantPage)
                let end = locEnd ?? loc
                if target < loc || target > end { return }
            }
            var entry: [String: Any] = [
                "segment_id": segID,
                "kind": segKind,
                "modality": modality,
                "has_vector": modality != Modality.none.rawValue,
                "text": text,
            ]
            if let loc, loc.isFinite { entry["loc"] = loc }
            if let locEnd, locEnd.isFinite { entry["loc_end"] = locEnd }
            items.append(entry)
        }
    }

    guard fileID != nil else {
        throw CLIError("file not found in \(args.code ? "code " : "")index: \(rawPath)")
    }

    if jsonMode {
        var payload: [String: Any] = [
            "path": filePath,
            "kind": kind,
            "size": size,
            "modified": modified.isFinite ? modified : 0,
            "state": state,
            "detail": detail ?? "",
            "info": info,
            "segments": totalSegments,
            "vectors": totalVectors,
            "items": items,
        ]
        if let indexedAt, indexedAt.isFinite {
            payload["indexed_at"] = indexedAt
        } else {
            payload["indexed_at"] = NSNull()
        }
        ProtocolOutput.writeJSON(payload, pretty: true)
        return
    }

    print("file:     \(tilde(filePath))")
    print("kind:     \(kind) · state: \(state)\(detail.map { " (\($0))" } ?? "")")
    print("size:     \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) · segments: \(totalSegments) · vectors: \(totalVectors)")
    if !info.isEmpty {
        let summary = info.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " · ")
        print("metadata: \(summary)")
    }
    for item in items {
        let segID = item["segment_id"] ?? 0
        let segKind = item["kind"] as? String ?? "?"
        let modality = item["modality"] as? String ?? "none"
        let locDesc: String
        if let loc = item["loc"] as? Double {
            if let locEnd = item["loc_end"] as? Double, locEnd != loc {
                locDesc = " [\(Int(loc))–\(Int(locEnd))]"
            } else {
                locDesc = " [\(Int(loc))]"
            }
        } else {
            locDesc = ""
        }
        print("--- segment #\(segID) (\(segKind), \(modality))\(locDesc) ---")
        if let text = item["text"] as? String, !text.isEmpty {
            print(text.prefix(1200))
            if text.count > 1200 { print("... (\(text.count - 1200) more chars)") }
        }
    }
}

/// The app's indexing helper: sync + index on request, JSON events out (IndexService.swift).
func indexService(_ args: Arguments) -> Int32 {
    ProtocolOutput.isolate()
    do {
        // One model for both indexes, started when the first file needs it (`SharedEmbedder`).
        let model = SharedEmbedder {
            try makeEmbedder(
                textOnly: false,
                log: args.indexFolder.appendingPathComponent("worker.log"),
                cacheFolder: args.indexFolder,
                qos: .utility
            )
        }
        func part(_ file: String, options: IndexOptions, roots: [URL]) throws -> IndexService.Part {
            let store = try IndexStore(directory: args.indexFolder, file: file)
            let lease = SharedEmbedder.Lease(model)
            let indexer = try Indexer(store: store, options: options, makeEmbedder: { try lease.acquire() })
            indexer.onWorkerFailure = { lease.invalidate() }
            indexer.costsFolder = args.indexFolder   // what indexing costs here, for later estimates
            // A new app version may bring a new model: the index starts over by itself (keyword search on names goes on).
            indexer.embedderSource = embedderSource()
            indexer.resetOnModelChange = { indexed, now in
                emit(["event": "reindex", "from": indexed, "to": now, "code": options.code])
            }
            // A chosen folder that isn't there now (an unplugged drive) is skipped, not an error, and its files stay
            // indexed. With --prune, files under none of the given folders leave the index (the app passes all its folders).
            return IndexService.Part(store: store, indexer: indexer, roots: roots,
                                     keepOnly: args.flags.contains("--prune") ? roots : nil)
        }
        var codeOptions = args.options
        codeOptions.code = true
        codeOptions.excludedFolders = (args.lists["--code-exclude"] ?? []).map { Arguments.folderURL($0).path }
        let codeRoots = (args.lists["--code-root"] ?? []).map(Arguments.folderURL)
        let service = IndexService(main: try part(IndexStore.mainFile, options: args.options,
                                                  roots: args.positional.map(Arguments.folderURL)),
                                   code: codeRoots.isEmpty ? nil : try part(IndexStore.codeFile, options: codeOptions,
                                                                            roots: codeRoots),
                                   folder: args.indexFolder,
                                   model: model,
                                   modelReady: {
                                       if embedderSource() == nil { return true }
                                       return useOpenVINO ? intelNPUReady() : LlamaModels.complete
                                   },
                                   backfill: args.flags.contains("--backfill"),
                                   newFilesLimit: args.values["--new-limit"].flatMap(Int.init) ?? 50,
                                   linger: args.values["--linger"].flatMap(Double.init) ?? 60)
        // A file whose reading runs away ends this helper, noted for the next one (`Watchdog`).
        Watchdog(folder: args.indexFolder,
                 memoryLimit: args.values["--memory-limit"].flatMap(UInt64.init).map { $0 << 20 } ?? Watchdog.defaultMemoryLimit,
                 timeLimit: args.values["--time-limit"].flatMap(Double.init) ?? Watchdog.defaultTimeLimit).start()
        return service.serve()
    } catch {
        emit(["event": "error", "message": "\(error)", "fatal": true])
        return 1
    }
}

/// `digup speed`: the speed check estimates start from, and what indexing has measured on this machine. `--model`
/// times the model itself instead (`ModelSpeed`: Linux and Windows) and keeps the result beside the index.
func speed(_ args: Arguments) throws {
    if args.flags.contains("--model") { return try modelSpeed(args) }
    let jsonMode = args.flags.contains("--json")
    if jsonMode { ProtocolOutput.isolate() }
    let metalSeconds = MeasuredCosts.Speed.measuredSeconds()
    let measured = MeasuredCosts.load(from: args.indexFolder)
    if jsonMode {
        var payload: [String: Any] = [
            "event": "speed",
            "measured": false,
            "file": MeasuredCosts.file(in: args.indexFolder).path,
            "device": validatedForcedDevice() ?? measured.speed?.device
                ?? (openVINOTarget == .npu ? "npu"
                    : openVINOTarget == .gpu ? "intel-gpu"
                    : (LlamaEmbedder.cpuOnly ? "cpu" : "gpu")),
            "checks": measured.speed?.checks ?? 0,
            "doubtful": measured.speed?.doubtful ?? false,
            "npu_checked": measured.speed?.npuChecked ?? false,
            "npu_runtime": measured.speed?.npuRuntime ?? "",
            "intel_gpu_checked": measured.speed?.intelGpuChecked ?? false,
            "intel_gpu_runtime": measured.speed?.intelGpuRuntime ?? "",
        ]
        if let kinds = measured.speed?.kinds { payload["kinds"] = kinds }
        if let pace = measured.pace, pace.isFinite { payload["pace"] = (pace * 100).rounded() / 100 }
        if let metalSeconds {
            let compared = MeasuredCosts.Speed.compared(metalSeconds)
            payload["metal"] = [
                "multiplies_s": metalSeconds.multiplies,
                "ocr_s": metalSeconds.ocr,
                "embedding": compared.embedding,
                "ocr": compared.ocr,
            ]
        }
        var tallies: [String: Any] = [:]
        for (name, tally) in measured.tallies where tally.units > 0 && tally.units.isFinite && tally.seconds.isFinite {
            tallies[name] = [
                "units": (tally.units * 10).rounded() / 10,
                "seconds": (tally.seconds * 100).rounded() / 100,
                "ms_per_unit": Int((tally.seconds / tally.units * 1000).rounded()),
            ]
        }
        payload["tallies"] = tallies
        ProtocolOutput.writeJSON(payload)
        return
    }
    if let seconds = metalSeconds {
        let speed = MeasuredCosts.Speed.compared(seconds)
        print(String(format: "20 float16 matrix multiplies (2048²) %.3f s · Vision on a made-up screenshot %.3f s",
                     seconds.multiplies, seconds.ocr))
        print(String(format: "next to the M4 Pro behind the fixed costs: the model's work ×%.2f, OCR ×%.2f (1 = as fast)",
                     speed.embedding, speed.ocr))
    } else {
        print("no speed check here (no Metal): the fixed costs stand in until indexing has measured this machine's")
    }
    print("measured by indexing (\(tilde(MeasuredCosts.file(in: args.indexFolder).path))):"
          + (measured.tallies.isEmpty ? " nothing yet" : ""))
    for (name, tally) in measured.tallies.sorted(by: { $0.key < $1.key })
        where tally.units > 0 && tally.units.isFinite && tally.seconds.isFinite {
        print(String(format: "  %@ %.4f s each, over %.0f", name, tally.seconds / tally.units, tally.units))
    }
}

private final class SubprocessOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ value: Data) { lock.withLock { data = value } }
    func get() -> Data { lock.withLock { data } }
}

private struct SendableProcessBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

func jsonDouble(_ raw: Any?) -> Double? {
    guard let raw, !(raw is Bool), let num = raw as? NSNumber else { return nil }
    let value = num.doubleValue
    return value.isFinite ? value : nil
}

/// Times the model on a specific device (`"cpu"`, `"gpu"`, `"intel-gpu"`, or `"npu"`) in a child process (llama.cpp
/// loads its backends once per process, and isolating GPU/OpenVINO drivers prevents a driver failure from crashing
/// the parent speed check).
func measureInSubprocess(device: String, folder: URL, tries: Int,
                         rival: Double? = nil) throws -> (measured: ModelSpeed.Measurement, load: Double) {
    guard let program = IntelNPU.currentExecutableURL() else { throw CLIError("where is digup?") }
    let process = Process()
    process.executableURL = program
    var arguments = ["speed", "--model", "--measure-only", "--json", "--tries", String(tries), "--index", folder.path]
    if let rival, rival.isFinite, rival > 0 {
        arguments += ["--rival", String(rival)]
    }
    process.arguments = arguments
    var childEnv = ProcessInfo.processInfo.environment.filter {
        $0.key.caseInsensitiveCompare("DIGUP_DEVICE") != .orderedSame
    }
    childEnv["DIGUP_DEVICE"] = device
    process.environment = childEnv
    let output = Pipe()
    process.standardOutput = output
    #if os(Windows)
    // Use an immediately-closed anonymous pipe instead of `FileHandle.nullDevice` (non-inheritable on Windows).
    let stdinPipe = Pipe()
    process.standardInput = stdinPipe
    #else
    process.standardInput = FileHandle.nullDevice
    #endif
    do {
        try process.run()
    } catch {
        #if os(Windows)
        try? stdinPipe.fileHandleForReading.close()
        try? stdinPipe.fileHandleForWriting.close()
        #endif
        try? output.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        throw CLIError("the \(device) speed check failed to start: \(error.localizedDescription)")
    }
    #if os(Windows)
    try? stdinPipe.fileHandleForWriting.close()
    #endif

    let job = IntelNPU.ProcessJob(pid: process.processIdentifier)
    ParentWatch.registerChild(job)
    defer {
        ParentWatch.unregisterChild(job)
        job.close()
    }

    let outBox = SubprocessOutputBox()
    let readDone = DispatchSemaphore(value: 0)
    let exited = DispatchSemaphore(value: 0)
    let readerHandle = SendableProcessBox(output.fileHandleForReading)
    let procBox = SendableProcessBox(process)
    Thread.detachNewThread {
        defer {
            try? readerHandle.value.close()
            readDone.signal()
        }
        outBox.set(IntelNPU.readAllData(from: readerHandle.value, limit: 8 << 20))
    }
    Thread.detachNewThread {
        procBox.value.waitUntilExit()
        exited.signal()
    }

    let timeout: TimeInterval = (device == "npu" || device == "intel-gpu") ? 300.0 : 180.0
    if exited.wait(timeout: .now() + timeout) == .timedOut {
        job.terminate()
        _ = exited.wait(timeout: .now() + 2.0)
        _ = readDone.wait(timeout: .now() + 2.0)
        throw CLIError("the \(device) speed check timed out after \(Int(timeout))s")
    }
    _ = readDone.wait(timeout: .now() + 2.0)

    guard process.terminationStatus == 0 else {
        throw CLIError("the \(device) speed check failed (exit \(process.terminationStatus))")
    }
    let lines = String(decoding: outBox.get(), as: UTF8.self)
        .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
        .reversed()
    for rawLine in lines {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{"),
              let reply = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any],
              (reply["event"] as? String) == "speed",
              let rawSeconds = reply["seconds"] as? [String: Any],
              let load = jsonDouble(reply["load"]) else {
            continue
        }
        var seconds: [String: Double] = [:]
        seconds.reserveCapacity(rawSeconds.count)
        var validSeconds = true
        for (key, value) in rawSeconds {
            guard let d = jsonDouble(value) else {
                validSeconds = false
                break
            }
            seconds[key] = d
        }
        guard validSeconds, let times = ModelSpeed.Times(fields: seconds) else {
            continue
        }
        var vectors: [String: [Float]] = [:]
        if let rawVectors = reply["vectors"] as? [String: [Any]] {
            for (key, values) in rawVectors {
                let floats = values.compactMap { jsonDouble($0).map(Float.init) }
                if floats.count == values.count {
                    vectors[key] = floats
                }
            }
        }
        let triesList: [Double] = (reply["tries"] as? [Any])?.compactMap(jsonDouble) ?? []
        let others = jsonDouble(reply["others"]) ?? 0
        return (ModelSpeed.Measurement(times: times, vectors: vectors, tries: triesList,
                                       steady: reply["steady"] as? Bool ?? true, others: others),
                load)
    }
    throw CLIError("the \(device) speed check returned invalid output")
}

/// `digup speed --model [--if-needed] [--when-quiet S] [--tries N] [--json]`: the model timed on this machine, kept in
/// costs.json beside the index for estimates. Where there's an NVIDIA/AMD Vulkan GPU, an Intel GPU (OpenVINO), or an
/// Intel NPU (OpenVINO), each candidate is timed against CPU and the fastest valid device is kept (`device`: `"npu"`,
/// `"intel-gpu"`, `"gpu"`, or `"cpu"`) for every helper. A weak integrated GPU can be slower than its processor.
/// Vulkan GPU is kept only if its vectors match CPU (cosine ≥ 0.999, same Q8_0 GGUF). OpenVINO Intel GPU and NPU run
/// EmbeddingGemma 2's INT8/FP32 static ONNX models and are kept if their vectors are finite unit vectors that cross-check
/// against CPU (cosine ≥ 0.95).
///
/// One check was timed at a bad moment (an RTX 4050 laptop taken for 30 times slower than its indexing went), so
/// `--when-quiet` waits up to S seconds for other programs to settle, each input's time is the best of up to `--tries`
/// (3), and a check with reason for doubt (its best try wasn't seen twice, or indexing went four times faster than it
/// said) is timed again by the next `--if-needed`, up to three checks. A machine that never settled isn't a reason by
/// itself: the same laptop kept 1.3 processors busy with other work through a whole minute, and its check came out
/// right (steady tries, the GPU's times as timed by hand). `--if-needed` otherwise leaves one measured before alone,
/// unless it predates the device choice. The shell runs it once the model is in. `--measure-only`: the times, nothing kept.
func modelSpeed(_ args: Arguments) throws {
    let folder = args.indexFolder
    let json = args.flags.contains("--json")
    let measureOnly = args.flags.contains("--measure-only")
    if json || measureOnly { ProtocolOutput.isolate() }
    let tries = args.values["--tries"].flatMap(Int.init) ?? 3
    let log = folder.appendingPathComponent("worker.log")
    if measureOnly {
        let rival = args.values["--rival"].flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let started = ProcessInfo.processInfo.systemUptime
        let model = try makeEmbedder(textOnly: false, log: log, cacheFolder: folder)
        defer { model.close() }
        let load = max(0, ProcessInfo.processInfo.systemUptime - started)
        let measured = try ModelSpeed.measure(model, tries: tries, rival: rival)
        guard measured.vectors.values.allSatisfy({ $0.allSatisfy(\.isFinite) }),
              measured.times.fields.values.allSatisfy({ $0.isFinite && $0 > 0 }),
              load.isFinite,
              measured.tries.allSatisfy(\.isFinite),
              measured.others.isFinite else {
            throw CLIError("speed check produced non-finite values")
        }
        ProtocolOutput.writeJSON(["event": "speed", "seconds": measured.times.fields, "load": load, "vectors": measured.vectors,
                                  "tries": measured.tries, "steady": measured.steady, "others": measured.others])
        return
    }
    let env = ProcessInfo.processInfo.environment
    let forcedDevice = validatedForcedDevice(environment: env)
    let hasCustomWorker = customWorkerDirectory(environment: env) != nil
    let saved = MeasuredCosts.load(from: folder)
    var speed = saved.speed ?? MeasuredCosts.Speed(embedding: 1, ocr: 1)
    let checks = speed.kinds == nil ? 0 : speed.checks ?? 1
    let again = checks < 3 && (speed.doubtful == true || saved.pace.map { $0 < 0.25 } == true)
    let forcedMismatch = (forcedDevice != nil && speed.device != forcedDevice)
        || (forcedDevice == nil && speed.forced == true)
    let openVINOReady = intelNPUReady()
    let npuDetectedAndReady = forcedDevice == nil && !hasCustomWorker
        && IntelNPU.detect(environment: env) != nil && openVINOReady
    let intelGpuDetectedAndReady = forcedDevice == nil && !hasCustomWorker
        && IntelNPU.detectGPU(environment: env) != nil && openVINOReady
    let npuAlreadyChecked = speed.npuChecked == true && speed.npuRuntime == IntelNPU.modelInfo.runtime
    let intelGpuAlreadyChecked = speed.intelGpuChecked == true && speed.intelGpuRuntime == IntelNPU.modelInfo.runtime
    #if os(macOS)
    let staleVulkanDevice = false
    #else
    let staleVulkanDevice = forcedDevice == nil && !hasCustomWorker
        && speed.device == "gpu" && !IntelNPU.hasVulkanGPUHardware(environment: env)
    #endif

    // Fast-path `--if-needed` BEFORE running expensive Python `IntelNPU.probe()` or loading Vulkan backends.
    if args.flags.contains("--if-needed"), let kinds = speed.kinds,
       speed.device != nil, !again, !forcedMismatch, !staleVulkanDevice,
       (!npuDetectedAndReady || npuAlreadyChecked),
       (!intelGpuDetectedAndReady || intelGpuAlreadyChecked) {
        if json { ProtocolOutput.writeJSON(["event": "speed", "kinds": kinds, "measured": false]) }
        return
    }

    let hasGGUF = LlamaModels.complete
    let openVINOProbe: IntelNPU.ProbeResult? = (npuDetectedAndReady || intelGpuDetectedAndReady)
        ? IntelNPU.probe(environment: env, timeout: 60, device: "AUTO")
        : nil
    let npuCandidate = npuDetectedAndReady && (openVINOProbe?.npuAvailable == true)
    let intelGpuCandidate = intelGpuDetectedAndReady && (openVINOProbe?.gpuAvailable == true)
    let gpuCandidate = forcedDevice == nil && !LlamaEmbedder.cpuOnly && !hasCustomWorker
        && hasGGUF && LlamaEmbedder.hasGPU
    let compares = hasGGUF && (gpuCandidate || intelGpuCandidate || npuCandidate)
    let needsNPUCheck = npuCandidate && !npuAlreadyChecked
    let needsIntelGpuCheck = intelGpuCandidate && !intelGpuAlreadyChecked
    if args.flags.contains("--if-needed"), let kinds = speed.kinds,
       (speed.device != nil || !compares), !again, !forcedMismatch, !staleVulkanDevice,
       !needsNPUCheck, !needsIntelGpuCheck {
        if json { ProtocolOutput.writeJSON(["event": "speed", "kinds": kinds, "measured": false]) }
        return
    }
    let quiet = args.values["--when-quiet"].flatMap(Double.init).map { SystemLoad.waitForQuiet(limit: $0) }
        ?? (waited: 0, settled: true, calmest: nil)
    let started = ProcessInfo.processInfo.systemUptime

    func fields(_ run: ModelSpeed.Measurement, load: Double) -> [String: Any] {
        ["seconds": run.times.fields, "load": load, "tries": run.tries, "steady": run.steady, "others": run.others]
    }

    func deviceBenchmark(_ run: ModelSpeed.Measurement, load: Double) -> MeasuredCosts.DeviceBenchmark {
        MeasuredCosts.DeviceBenchmark(
            text: run.times.text,
            picture: run.times.picture,
            frame: run.times.frame,
            screen: run.times.screen,
            sound: run.times.sound,
            load: load
        )
    }

    var kept: ModelSpeed.Measurement
    var runnersUp: [ModelSpeed.Measurement] = []
    var load: Double
    var compared: [String: Any] = [:]
    var benchmark = (compares || forcedDevice == nil)
        ? MeasuredCosts.Benchmark(measuredAt: Date().timeIntervalSince1970)
        : (saved.speed?.benchmark ?? MeasuredCosts.Benchmark())
    benchmark.measuredAt = Date().timeIntervalSince1970

    if compares {
        let cpu = try measureInSubprocess(device: "cpu", folder: folder, tries: tries)
        compared["cpu"] = fields(cpu.measured, load: cpu.load)
        benchmark.cpu = deviceBenchmark(cpu.measured, load: cpu.load)
        var bestDevice = "cpu"
        kept = cpu.measured
        load = cpu.load

        if gpuCandidate {
            do {
                let gpu = try measureInSubprocess(device: "gpu", folder: folder, tries: tries, rival: cpu.measured.total)
                let agreement = ModelSpeed.agreement(gpu.measured.vectors, cpu.measured.vectors)
                let valid = ModelSpeed.vectorsValid(gpu.measured.vectors) && agreement >= 0.999
                compared["gpu"] = fields(gpu.measured, load: gpu.load)
                compared["agreement"] = agreement
                benchmark.gpu = deviceBenchmark(gpu.measured, load: gpu.load)
                benchmark.gpuAgreement = agreement
                if valid && gpu.measured.total <= kept.total {
                    runnersUp.append(kept)
                    bestDevice = "gpu"
                    kept = gpu.measured
                    load = gpu.load
                } else {
                    runnersUp.append(gpu.measured)
                }
            } catch {
                compared["gpu_error"] = "\(error)"
            }
        }

        if intelGpuCandidate {
            do {
                let intelGpu = try measureInSubprocess(device: "intel-gpu", folder: folder, tries: tries, rival: kept.total)
                let intelGpuAgreement = ModelSpeed.agreement(intelGpu.measured.vectors, cpu.measured.vectors)
                // Cross-runtime comparison (OpenVINO INT8/FP32 on Intel GPU vs llama.cpp Q8_0 on CPU).
                let valid = ModelSpeed.vectorsValid(intelGpu.measured.vectors) && intelGpuAgreement >= 0.95
                speed.intelGpuChecked = true
                speed.intelGpuRuntime = IntelNPU.modelInfo.runtime
                compared["intel_gpu_checked"] = true
                compared["intel_gpu_runtime"] = IntelNPU.modelInfo.runtime
                compared["intel_gpu"] = fields(intelGpu.measured, load: intelGpu.load)
                compared["intel_gpu_agreement"] = intelGpuAgreement
                benchmark.intelGpu = deviceBenchmark(intelGpu.measured, load: intelGpu.load)
                benchmark.intelGpuAgreement = intelGpuAgreement
                if valid && intelGpu.measured.total <= kept.total {
                    runnersUp.append(kept)
                    bestDevice = "intel-gpu"
                    kept = intelGpu.measured
                    load = intelGpu.load
                } else {
                    runnersUp.append(intelGpu.measured)
                }
            } catch {
                compared["intel_gpu_checked"] = false
                compared["intel_gpu_error"] = "\(error)"
            }
        }

        if npuCandidate {
            do {
                let npu = try measureInSubprocess(device: "npu", folder: folder, tries: tries)
                let npuAgreement = ModelSpeed.agreement(npu.measured.vectors, cpu.measured.vectors)
                // Cross-runtime comparison (OpenVINO INT8/FP32 on NPU vs llama.cpp Q8_0 on CPU):
                // both implement EmbeddingGemma 2 in the same vector space (typical cosine >= 0.99).
                let valid = ModelSpeed.vectorsValid(npu.measured.vectors) && npuAgreement >= 0.95
                speed.npuChecked = true
                speed.npuRuntime = IntelNPU.modelInfo.runtime
                compared["npu_checked"] = true
                compared["npu_runtime"] = IntelNPU.modelInfo.runtime
                compared["npu"] = fields(npu.measured, load: npu.load)
                compared["npu_agreement"] = npuAgreement
                benchmark.npu = deviceBenchmark(npu.measured, load: npu.load)
                benchmark.npuAgreement = npuAgreement
                // Prefer the dedicated Intel NPU when it beats CPU and is competitive with (within 1.5x of) Intel GPU,
                // keeping the Intel GPU free and saving power; strictly faster discrete NVIDIA/AMD Vulkan GPUs win outright.
                let beatsRival: Bool
                switch bestDevice {
                case "intel-gpu":
                    beatsRival = npu.measured.total <= cpu.measured.total && npu.measured.total <= kept.total * 1.5
                default:
                    beatsRival = npu.measured.total <= kept.total
                }
                if valid && beatsRival {
                    runnersUp.append(kept)
                    bestDevice = "npu"
                    kept = npu.measured
                    load = npu.load
                } else {
                    runnersUp.append(npu.measured)
                }
            } catch {
                compared["npu_checked"] = false
                compared["npu_error"] = "\(error)"
            }
        }
        speed.device = bestDevice
    } else if !hasGGUF && (npuCandidate || intelGpuCandidate) {
        // OpenVINO-only installation (`download-model --openvino-only` without GGUF files): benchmark available Intel OpenVINO devices.
        var bestDevice: String?
        var bestMeasured: ModelSpeed.Measurement?
        var bestLoad = 0.0

        if intelGpuCandidate {
            do {
                let intelGpu = try measureInSubprocess(device: "intel-gpu", folder: folder, tries: tries)
                guard ModelSpeed.vectorsValid(intelGpu.measured.vectors) else {
                    throw CLIError("Intel GPU speed check produced invalid vectors")
                }
                speed.intelGpuChecked = true
                speed.intelGpuRuntime = IntelNPU.modelInfo.runtime
                compared["intel_gpu_checked"] = true
                compared["intel_gpu_runtime"] = IntelNPU.modelInfo.runtime
                compared["intel_gpu"] = fields(intelGpu.measured, load: intelGpu.load)
                benchmark.intelGpu = deviceBenchmark(intelGpu.measured, load: intelGpu.load)
                bestDevice = "intel-gpu"
                bestMeasured = intelGpu.measured
                bestLoad = intelGpu.load
            } catch {
                compared["intel_gpu_checked"] = false
                compared["intel_gpu_error"] = "\(error)"
                if !npuCandidate { throw error }
            }
        }

        if npuCandidate {
            do {
                let npu = try measureInSubprocess(device: "npu", folder: folder, tries: tries)
                guard ModelSpeed.vectorsValid(npu.measured.vectors) else {
                    throw CLIError("Intel NPU speed check produced invalid vectors")
                }
                speed.npuChecked = true
                speed.npuRuntime = IntelNPU.modelInfo.runtime
                compared["npu_checked"] = true
                compared["npu_runtime"] = IntelNPU.modelInfo.runtime
                compared["npu"] = fields(npu.measured, load: npu.load)
                benchmark.npu = deviceBenchmark(npu.measured, load: npu.load)
                if let existing = bestMeasured {
                    if npu.measured.total <= existing.total * 1.5 {
                        runnersUp.append(existing)
                        bestDevice = "npu"
                        bestMeasured = npu.measured
                        bestLoad = npu.load
                    } else {
                        runnersUp.append(npu.measured)
                    }
                } else {
                    bestDevice = "npu"
                    bestMeasured = npu.measured
                    bestLoad = npu.load
                }
            } catch {
                compared["npu_checked"] = false
                compared["npu_error"] = "\(error)"
                if bestMeasured == nil { throw error }
            }
        }

        guard let chosenDevice = bestDevice, let chosenMeasured = bestMeasured else {
            throw CLIError("OpenVINO speed check failed for all detected Intel devices")
        }
        kept = chosenMeasured
        load = bestLoad
        speed.device = chosenDevice
    } else {
        let loading = ProcessInfo.processInfo.systemUptime
        let model = try makeEmbedder(textOnly: false, log: log, cacheFolder: folder)
        defer { model.close() }
        load = max(0, ProcessInfo.processInfo.systemUptime - loading)
        kept = try ModelSpeed.measure(model, tries: tries)
        if let forced = forcedDevice, ["cpu", "gpu", "intel-gpu", "npu"].contains(forced) {
            speed.device = forced
            if forced == "npu" {
                speed.npuChecked = true
                speed.npuRuntime = IntelNPU.modelInfo.runtime
                compared["npu_checked"] = true
                compared["npu_runtime"] = IntelNPU.modelInfo.runtime
                benchmark.npu = deviceBenchmark(kept, load: load)
            } else if forced == "intel-gpu" {
                speed.intelGpuChecked = true
                speed.intelGpuRuntime = IntelNPU.modelInfo.runtime
                compared["intel_gpu_checked"] = true
                compared["intel_gpu_runtime"] = IntelNPU.modelInfo.runtime
                benchmark.intelGpu = deviceBenchmark(kept, load: load)
            } else if forced == "gpu" {
                benchmark.gpu = deviceBenchmark(kept, load: load)
            } else {
                benchmark.cpu = deviceBenchmark(kept, load: load)
            }
        } else if openVINOTarget == .npu {
            speed.device = "npu"
            benchmark.npu = deviceBenchmark(kept, load: load)
        } else if openVINOTarget == .gpu {
            speed.device = "intel-gpu"
            benchmark.intelGpu = deviceBenchmark(kept, load: load)
        } else if LlamaEmbedder.cpuOnly || !LlamaEmbedder.hasGPU {
            speed.device = "cpu"
            benchmark.cpu = deviceBenchmark(kept, load: load)
        } else {
            speed.device = "gpu"
            benchmark.gpu = deviceBenchmark(kept, load: load)
        }
    }

    // Close times from a run whose best wasn't seen twice could have gone the other way. (Other programs' work while it
    // timed isn't a reason: with every processor busy, the system's count and this process's differ by more than they
    // do, and a busy machine shows as tries that don't match.)
    let close = runnersUp.contains { !$0.steady && $0.total < kept.total * 1.3 }
    speed.kinds = ModelSpeed.factors(kept.times)
    speed.checks = checks + 1
    speed.doubtful = !kept.steady || close ? true : nil
    speed.forced = forcedDevice != nil
    speed.benchmark = benchmark
    // What indexing measured on the other device doesn't hold on this one.
    MeasuredCosts.setSpeed(speed, in: folder, forgetTallies: saved.speed?.device.map { $0 != speed.device } ?? false)
    let total = max(0, ProcessInfo.processInfo.systemUptime - started)
    if json {
        var fields: [String: Any] = ["event": "speed", "kinds": speed.kinds ?? [:], "seconds": kept.times.fields,
                                     "load": load, "total": total, "measured": true, "tries": kept.tries,
                                     "others": kept.others, "waited": quiet.waited, "settled": quiet.settled,
                                     "doubtful": speed.doubtful ?? false, "checks": checks + 1]
        if let calmest = quiet.calmest { fields["calmest"] = calmest }
        if let device = speed.device { fields["device"] = device }
        if let checked = speed.npuChecked { fields["npu_checked"] = checked }
        if let runtime = speed.npuRuntime { fields["npu_runtime"] = runtime }
        if let checked = speed.intelGpuChecked { fields["intel_gpu_checked"] = checked }
        if let runtime = speed.intelGpuRuntime { fields["intel_gpu_runtime"] = runtime }
        fields.merge(compared) { $1 }
        ProtocolOutput.writeJSON(fields)
        return
    }
    if quiet.waited > 0 {
        print(String(format: "waited %.0f s for other programs to settle%@", quiet.waited, quiet.settled ? "" : " (they didn't)"))
    }
    if let device = speed.device {
        let label = switch device {
        case "npu": "Intel NPU (OpenVINO)"
        case "intel-gpu": "Intel GPU (OpenVINO)"
        case "gpu": "GPU"
        default: compares ? "processor (faster here than the accelerator)" : "processor"
        }
        print("runs on the \(label)")
    }
    print(String(format: "the model loaded in %.2f s; the check took %.1f s; tries %@", load, total,
                 kept.tries.map { String(format: "%.2f s", $0) }.joined(separator: ", ")))
    for (name, seconds) in kept.times.fields.sorted(by: { $0.key < $1.key }) {
        let base = ModelSpeed.baseline.fields[name] ?? seconds
        print(String(format: "  %@ %.3f s (M4 Pro %.3f s, ×%.1f)", name, seconds, base, seconds / base))
    }
    if speed.doubtful == true { print("in doubt (a busy moment): timed again at the next --if-needed") }
    print("kept in \(tilde(MeasuredCosts.file(in: folder).path)): " + (speed.kinds ?? [:]).sorted { $0.key < $1.key }
        .map { String(format: "%@ ×%.1f", $0.key, $0.value) }.joined(separator: " · "))
}

// MARK: Eval

struct EvalFile: Decodable {
    struct Query: Decodable {
        let q: String
        let expect: [String]   // paths relative to `base`; "path@6-12" also requires the hit to start in [6, 12) s
        let tag: String?
        let kind: String?
    }
    let base: String
    let queries: [Query]
}

func printEvalText(_ report: EvalReport) {
    for outcome in report.queries {
        let status: String
        if outcome.isNegative {
            status = outcome.hitCount == 0 ? "PASS" : "FP:\(outcome.hitCount)"
        } else {
            status = outcome.firstRank.map { "#\($0)" } ?? "miss"
        }
        let top: String
        if let topPath = outcome.topPath {
            let name = (topPath as NSString).lastPathComponent
            top = outcome.topLoc.map { "\(name) [\($0)]" } ?? name
        } else {
            top = "-"
        }
        print("\(lpad(status, 5))  \(pad(outcome.tag, 11)) \(pad("“\(outcome.q)”", 42)) top: \(top)")
    }
    if report.positive.count > 0 {
        print("")
        print("\(pad("tag", 12)) \(lpad("n", 3))  \(lpad("R@1", 5))  \(lpad("R@5", 5))  \(lpad("R@10", 5))  \(lpad("MultiR@5", 8))  \(lpad("MRR", 5))  \(lpad("NDCG@5", 6))  \(lpad("NDCG@10", 7))")
        var rows = report.byTag.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        rows.append(("ALL", report.positive))
        for (tag, agg) in rows {
            print("\(pad(tag, 12)) \(lpad("\(agg.count)", 3))  " + String(
                format: "%5.2f  %5.2f  %5.2f  %8.2f  %5.2f  %6.2f  %7.2f",
                agg.rAt1, agg.rAt5, agg.rAt10, agg.multiRAt5, agg.mrr, agg.ndcgAt5, agg.ndcgAt10
            ))
        }
    }
    if let neg = report.negative {
        print("")
        print(String(
            format: "negative (n=%d): zero_result_acc=%.2f · FPR=%.2f · strong_FPR=%.2f · avg_fp_hits=%.2f",
            neg.count, neg.zeroResultAcc, neg.fpr, neg.strongFpr, neg.avgFpHits
        ))
    }
    if report.positive.count > 0 {
        let pos = report.positive
        print(String(
            format: "fold: avg_shown=%.1f · avg_listed=%.1f · primary_fold_loss=%.2f · target_fold_loss=%.2f",
            pos.avgShown, pos.avgListed, pos.primaryFoldLoss, pos.targetFoldLoss
        ))
    }
    let lat = report.latency
    print(String(
        format: "latency: p50=%.1f ms · p95=%.1f ms · max=%.1f ms · embed=%.0f ms (%.1f ms/q)",
        lat.p50Ms, lat.p95Ms, lat.maxMs, lat.embedTotalMs, lat.embedPerQueryMs
    ))
}

func evaluate(_ args: Arguments) throws -> Int32 {
    guard let file = args.positional.first else { throw CLIError("which eval file?") }
    let evalURL = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
    let eval = try JSONDecoder().decode(EvalFile.self, from: Data(contentsOf: evalURL))
    var base = (eval.base as NSString).expandingTildeInPath
    // The testbed kept elsewhere (another drive on Windows, wherever CI puts it): DIGUP_TESTBED stands for
    // ~/DigUpTestbed in the eval's base.
    if let testbed = IntelNPUBootstrap.envValue("DIGUP_TESTBED"), eval.base.hasPrefix("~/DigUpTestbed") {
        base = testbed + eval.base.dropFirst("~/DigUpTestbed".count)
    }
    let normBase = normalizedCLIPath(base)

    // "code: …" queries search the code index (with its prompt), the others the main one.
    let codeTexts = eval.queries.map { CodeQuery.text(of: $0.q) }
    let rawTexts = eval.queries.indices.map { codeTexts[$0] ?? eval.queries[$0].q }
    let parsedQueries = rawTexts.map { ParsedQuery.parse($0) }
    let isCode = eval.queries.indices.map { codeTexts[$0] != nil || parsedQueries[$0].isCode }

    var searchers: [Bool: Searcher] = [:]
    var vectorSources: [String: String] = [:]
    var vectors = [[Float]?](repeating: nil, count: rawTexts.count)
    var embedTotalMs = 0.0
    for code in Set(isCode) {
        let store = try IndexStore(directory: args.indexFolder, file: code ? IndexStore.codeFile : IndexStore.mainFile)
        let searcher = try Searcher(store: store)
        searchers[code] = searcher
        if let source = searcher.vectorSource, !source.isEmpty {
            vectorSources[code ? "code" : "main"] = source
        }
        let embedIndices = parsedQueries.indices.filter { isCode[$0] == code && !parsedQueries[$0].text.isEmpty }
        if !embedIndices.isEmpty {
            let embedStart = ProcessInfo.processInfo.systemUptime
            let embedded = try queryVectors(embedIndices.map { parsedQueries[$0].text }, store: store, searcher: searcher,
                                            prompt: code ? Prompts.codeQuery : Prompts.query)
            embedTotalMs += max(0, (ProcessInfo.processInfo.systemUptime - embedStart) * 1000)
            if let embedded {
                for (index, vector) in zip(embedIndices, embedded) { vectors[index] = vector }
            }
        }
    }

    let depth = (args.values["-n"] ?? args.values["--limit"]).flatMap(Int.init) ?? 10
    let foldDuplicates = !args.flags.contains("--no-fold-duplicates")
    let jsonMode = args.flags.contains("--json")
    let maxDrop = args.values["--max-drop"].flatMap(Double.init) ?? 0.0
    let failOnRegression = args.flags.contains("--fail-on-regression")
    let defaultWordWeight = (Set(isCode) == [true]) ? Searcher.codeWordWeight : Searcher.wordWeight
    let reportWordWeight = args.wordWeight ?? defaultWordWeight

    var outcomes: [EvalQueryOutcome] = []
    outcomes.reserveCapacity(eval.queries.count)
    for (index, query) in eval.queries.enumerated() {
        let kinds = query.kind.flatMap { FileKind(rawValue: $0) }.map { Set([$0]) }
        let filter = SearchFilter(kinds: kinds)
        let activeSearcher = searchers[isCode[index]]!
        let rawText = rawTexts[index]
        let parsed = parsedQueries[index]
        let hasQuerySignal = !parsed.text.isEmpty || !parsed.phrases.isEmpty || parsed.hasExclusions || !parsed.filter.isEmpty

        let searchStart = ProcessInfo.processInfo.systemUptime
        let response: SearchResponse
        if hasQuerySignal {
            response = try activeSearcher.searchDetailed(
                rawText,
                queryVector: vectors[index],
                filter: filter,
                sort: .relevance,
                limit: depth,
                zGate: args.zGate,
                wordWeight: args.wordWeight,
                parseInline: true,
                allowFilterBrowse: false,
                foldDuplicates: foldDuplicates
            )
        } else {
            response = SearchResponse(
                hits: [], strongCount: 0, totalMatches: 0, countsByKind: [:],
                parsedQuery: parsed, usedMeaning: false
            )
        }
        let latencyMs = max(0, (ProcessInfo.processInfo.systemUptime - searchStart) * 1000)
        let hits = response.hits
        let strong = response.strongCount

        let targets: [(path: String, range: ClosedRange<Double>?)] = query.expect.map { entry in
            let parts = entry.split(separator: "@", maxSplits: 1)
            let range = parts.count == 2 ? parts[1].split(separator: "-").compactMap { Double($0) } : []
            let rawRel = String(parts[0])
            let rel = rawRel.hasPrefix("/") ? String(rawRel.dropFirst()) : rawRel
            let full = normalizedCLIPath(normBase == "/" ? "/\(rel)" : "\(normBase)/\(rel)")
            return (full, range.count == 2 ? range[0]...range[1] : nil)
        }
        // A place to be at: a page or moment starts in the range; a stretch of code overlaps it (its lines or cells).
        func at(_ hit: SearchHit, _ range: ClosedRange<Double>) -> Bool {
            guard let loc = hit.loc else { return false }
            if hit.segment == .lines || hit.segment == .cells {
                return loc <= range.upperBound && (hit.locEnd ?? loc) >= range.lowerBound
            }
            return range.contains(loc)
        }

        let isNegative = targets.isEmpty
        var matchedRanks: [Int] = []
        var foldedTargets = 0
        if !isNegative {
            var matchedTargets = Set<Int>()
            for (hitIndex, hit) in hits.enumerated() {
                let rank = hitIndex + 1
                for (targetIndex, target) in targets.enumerated() where !matchedTargets.contains(targetIndex) {
                    let directMatch = sameCLIPath(hit.path, target.path) && (target.range.map { at(hit, $0) } ?? true)
                    let duplicateMatch = foldDuplicates && target.range == nil
                        && hit.duplicatePaths.contains { sameCLIPath($0, target.path) }
                    if directMatch || duplicateMatch {
                        matchedTargets.insert(targetIndex)
                        matchedRanks.append(rank)
                        if rank > strong { foldedTargets += 1 }
                    }
                }
            }
            matchedRanks.sort()
        }

        let tag = query.tag ?? (isNegative ? "negative" : "all")
        let topHit = hits.first
        let topLoc: String? = topHit.flatMap {
            let loc = location($0)
            return loc.isEmpty ? nil : loc
        }
        outcomes.append(EvalQueryOutcome(
            q: query.q,
            tag: tag,
            isNegative: isNegative,
            expectedCount: targets.count,
            ranks: matchedRanks,
            firstRank: matchedRanks.first,
            strongCount: strong,
            hitCount: hits.count,
            topPath: topHit?.path,
            topLoc: topLoc,
            ndcg5: isNegative ? 0.0 : EvalMetrics.ndcg(matchedRanks: matchedRanks, expectedCount: targets.count, k: 5),
            ndcg10: isNegative ? 0.0 : EvalMetrics.ndcg(matchedRanks: matchedRanks, expectedCount: targets.count, k: 10),
            multiR5: isNegative ? 0.0 : EvalMetrics.multiRecall(matchedRanks: matchedRanks, expectedCount: targets.count, k: 5),
            multiR10: isNegative ? 0.0 : EvalMetrics.multiRecall(matchedRanks: matchedRanks, expectedCount: targets.count, k: 10),
            foldedTargets: foldedTargets,
            latencyMs: latencyMs
        ))
    }

    let report = EvalMetrics.evaluateOutcomes(
        outcomes,
        evalFile: file,
        depth: depth,
        zGate: args.zGate,
        wordWeight: reportWordWeight,
        vectorSources: vectorSources,
        embedTotalMs: embedTotalMs
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let reportData = try encoder.encode(report)

    if let savePath = args.values["--save"] {
        let saveURL = URL(fileURLWithPath: (savePath as NSString).expandingTildeInPath).standardizedFileURL
        try FileManager.default.createDirectory(at: saveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try reportData.writeReplacing(saveURL)
    }

    if jsonMode {
        ProtocolOutput.writeData(reportData + Data([0x0A]))
    } else {
        printEvalText(report)
    }

    if let diffPath = args.values["--diff"] {
        let diffURL = URL(fileURLWithPath: (diffPath as NSString).expandingTildeInPath)
        let baseline = try JSONDecoder().decode(EvalReport.self, from: Data(contentsOf: diffURL))
        let diff = EvalMetrics.compare(baseline: baseline, current: report, maxDrop: maxDrop)
        if jsonMode {
            try? FileHandle.standardError.write(contentsOf: Data((diff.formatSummary() + "\n").utf8))
        } else {
            print("")
            print(diff.formatSummary())
        }
        if failOnRegression && diff.hasRegression {
            return 1
        }
    }
    return 0
}

// MARK: Main

let knownCommands: Set<String> = [
    "estimate", "index", "search", "similar", "status", "failed", "skipped",
    "retry-failed", "check", "compact", "preview", "doctor", "speed", "eval",
    "index-service", "worker", "search-service", "download-model",
]

var activeCommand = ""
var jsonOutputActive = false

do {
    let raw = CommandLine.arguments.dropFirst()
    guard let command = raw.first, command != "-h", command != "--help", command != "help" else {
        print(usage)
        exit(0)
    }
    activeCommand = command
    guard knownCommands.contains(command) else {
        throw UsageError("unknown command '\(command)' (use --help)")
    }
    let args = try Arguments(raw.dropFirst(), command: command)
    if args.wantsHelp {
        print(usage)
        exit(0)
    }
    jsonOutputActive = args.flags.contains("--json") || args.flags.contains("--measure-only")
    if jsonOutputActive || command == "index-service" || command == "search-service" {
        ProtocolOutput.isolate()
    }
    try args.validate(for: command)

    if ["index-service", "worker", "search-service", "download-model"].contains(command)
        || (command == "estimate" && args.flags.contains("--json"))
        || (command == "speed" && (args.flags.contains("--json") || args.flags.contains("--measure-only")))
        || (command == "doctor" && args.flags.contains("--json")) {
        ParentWatch.start()   // an app's helper goes when the app does
    }
    // Apply the chosen device from DIGUP_DEVICE or this machine's speed check (`costs.json`).
    let forcedDevice = validatedForcedDevice(warnOnInvalid: true)
    if command != "speed" {
        let chosen = forcedDevice ?? MeasuredCosts.load(from: args.indexFolder).speed?.device
        switch chosen {
        case "cpu":
            LlamaEmbedder.cpuOnly = true
            openVINOTarget = nil
        case "npu":
            openVINOTarget = .npu
        case "intel-gpu":
            openVINOTarget = .gpu
        default:
            openVINOTarget = nil
        }
    } else if forcedDevice == "cpu" {
        LlamaEmbedder.cpuOnly = true
        openVINOTarget = nil
    } else if forcedDevice == "npu" {
        openVINOTarget = .npu
    } else if forcedDevice == "intel-gpu" {
        openVINOTarget = .gpu
    }
    #if !os(macOS)
    // Queries are a few words: the processor encodes one in hundredths of a second, and starts sooner than a GPU (an RTX
    // 4050 laptop: a search from scratch 1.8 s on its i7, 3.0 s on the GPU under Vulkan). Indexing keeps the GPU.
    // When running on OpenVINO (Intel NPU or Intel GPU) or when DIGUP_DEVICE=gpu is explicitly forced, honor that device.
    if command == "search-service", !useOpenVINO, forcedDevice != "gpu" {
        LlamaEmbedder.cpuOnly = true
    }
    #endif
    switch command {
    case "estimate": try estimate(args)
    case "index": try index(args)
    case "search": try search(args)
    case "similar": try similar(args)
    case "status": try status(args)
    case "failed": try listIssues(args, state: "failed")
    case "skipped": try listIssues(args, state: "skipped")
    case "retry-failed": try retryFailed(args)
    case "check": exit(try checkIndex(args))
    case "compact": try compactIndex(args)
    case "preview": try previewFile(args)
    case "doctor": try doctor(args)
    case "speed": try speed(args)
    case "eval": exit(try evaluate(args))
    case "index-service":
        let status = indexService(args)
        #if os(Linux) || os(Windows)
        // glibc's and Windows UCRT's exit() flush C streams under stdin's lock, which the command reader holds in
        // readLine(): the helper can hang or crash on exit. Its events went straight to the file descriptor; nothing
        // is left to flush.
        _exit(status)
        #else
        exit(status)
        #endif
    case "worker": exit(workerService(args))
    case "search-service": exit(try searchService(args))
    case "download-model": exit(downloadModel(args))
    default:
        print(usage)
        exit(2)
    }
} catch let error as UsageError {
    if jsonOutputActive {
        ProtocolOutput.writeJSON(["ok": false, "error": "\(error)"])
    }
    try? FileHandle.standardError.write(contentsOf: Data("error: \(error)\n".utf8))
    exit(2)
} catch {
    if jsonOutputActive {
        if activeCommand == "doctor" {
            ProtocolOutput.writeJSON(["event": "doctor", "ok": false, "error": "\(error)"])
        } else if activeCommand == "speed" {
            ProtocolOutput.writeJSON(["event": "speed", "ok": false, "error": "\(error)"])
        } else {
            ProtocolOutput.writeJSON(["ok": false, "error": "\(error)"])
        }
    }
    try? FileHandle.standardError.write(contentsOf: Data("error: \(error)\n".utf8))
    exit(1)
}
