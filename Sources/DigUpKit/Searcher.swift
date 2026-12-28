import Foundation

public struct SearchHit: Sendable {
    public let path: String
    public let kind: FileKind
    public let score: Double          // fused rank score, for ordering only
    public let z: Double?             // how far the best segment stands out for this query (`Searcher.meaning`)
    public let cosine: Double?
    public let keywordRank: Int?      // 1-based rank among keyword matches
    public let segment: SegmentKind
    /// The segment the hit points at (its text is `Searcher.text(ofSegment:)`).
    public let segmentID: Int64
    public let loc: Double?           // PDF page, or seconds into audio/video
    public let locEnd: Double?
    public let excerpt: String?
    /// The file's modification date (seconds since 1970), and what indexing learned about it: "width", "height",
    /// "taken", "pages", "duration"… (see `Indexer`).
    public let modified: Double
    public let size: Int64
    public let info: [String: String]
    /// Code: the line to open at, in the stretch (`loc`…`locEnd`): where the name looked up is defined, or the first
    /// line with the query's words. Nil: the stretch's first line.
    public var focus: Double? = nil
    /// Number of near-duplicate or burst-photo hits folded behind this representative hit.
    public let duplicateCount: Int
    /// File paths of near-duplicate or burst-photo hits folded behind this representative hit.
    public let duplicatePaths: [String]

    public init(path: String, kind: FileKind, score: Double, z: Double?, cosine: Double?, keywordRank: Int?,
                segment: SegmentKind, segmentID: Int64, loc: Double?, locEnd: Double?, excerpt: String?,
                modified: Double, size: Int64, info: [String: String], focus: Double? = nil,
                duplicateCount: Int = 0, duplicatePaths: [String] = []) {
        self.path = path
        self.kind = kind
        self.score = score
        self.z = z
        self.cosine = cosine
        self.keywordRank = keywordRank
        self.segment = segment
        self.segmentID = segmentID
        self.loc = loc
        self.locEnd = locEnd
        self.excerpt = excerpt
        self.modified = modified
        self.size = size
        self.info = info
        self.focus = focus
        self.duplicateCount = duplicateCount
        self.duplicatePaths = duplicatePaths
    }
}

/// Ordering for search results and filter-only browsing.
public enum SearchSort: String, Sendable, Codable, CaseIterable {
    case relevance, newest, oldest, largest, smallest, name
}

/// Structured filters applied to search results, filter-only browsing, and semantic neighbor search.
public struct SearchFilter: Sendable, Equatable {
    public var kinds: Set<FileKind>?
    public var excludedKinds: Set<FileKind>
    public var extensions: Set<String> {          // lowercase, no leading dot
        didSet { hasDisjointExtensions = false }
    }
    public var excludedExtensions: Set<String>
    public var folders: [String] {                // normalized prefix or folder name match
        didSet { mergedFolderGroups = [] }
    }
    public var excludedFolders: [String]
    public var modifiedAfter: Double?           // Unix epoch seconds, inclusive
    public var modifiedBefore: Double?          // Unix epoch seconds, exclusive
    public var minSize: Int64?                  // bytes, inclusive
    public var maxSize: Int64?                  // bytes, inclusive

    /// True when merging two non-empty `extensions` constraints produced an empty intersection (matches zero files).
    private var hasDisjointExtensions: Bool = false
    /// When merging two filters that both specify `folders`, stores the AND-of-ORs folder groups so each merged
    /// filter's folder constraint must be satisfied rather than OR-widening.
    private var mergedFolderGroups: [[String]] = []

    public init(
        kinds: Set<FileKind>? = nil,
        excludedKinds: Set<FileKind> = [],
        extensions: Set<String> = [],
        excludedExtensions: Set<String> = [],
        folders: [String] = [],
        excludedFolders: [String] = [],
        modifiedAfter: Double? = nil,
        modifiedBefore: Double? = nil,
        minSize: Int64? = nil,
        maxSize: Int64? = nil
    ) {
        self.kinds = kinds
        self.excludedKinds = excludedKinds
        self.extensions = Self.normalizeExtensions(extensions)
        self.excludedExtensions = Self.normalizeExtensions(excludedExtensions)
        self.folders = Self.uniqueStrings(folders.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        self.excludedFolders = Self.uniqueStrings(excludedFolders.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        self.modifiedAfter = modifiedAfter
        self.modifiedBefore = modifiedBefore
        self.minSize = minSize
        self.maxSize = maxSize
    }

    /// Conjunction (AND) of disjunction (OR) folder groups: a file must match at least one folder in every group.
    var effectiveFolderGroups: [[String]] {
        if !mergedFolderGroups.isEmpty {
            return mergedFolderGroups
        }
        let clean = Self.uniqueStrings(folders.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        return clean.isEmpty ? [] : [clean]
    }

    /// True when no file can satisfy this filter (e.g. disjoint kind or extension intersections).
    var isUnsatisfiable: Bool {
        hasDisjointExtensions || kinds?.isEmpty == true
    }

    public var isEmpty: Bool {
        kinds == nil
            && excludedKinds.isEmpty
            && extensions.isEmpty
            && !hasDisjointExtensions
            && excludedExtensions.isEmpty
            && folders.isEmpty
            && mergedFolderGroups.isEmpty
            && excludedFolders.isEmpty
            && modifiedAfter == nil
            && modifiedBefore == nil
            && minSize == nil
            && maxSize == nil
    }

    /// Combines two filters (e.g., inline query operators merged with explicit UI/CLI filter controls), strictly
    /// narrowing every constraint via logical AND.
    public func merged(with other: SearchFilter) -> SearchFilter {
        let mergedKinds: Set<FileKind>?
        if let a = kinds, let b = other.kinds {
            mergedKinds = a.intersection(b)
        } else {
            mergedKinds = kinds ?? other.kinds
        }
        let aExts = Self.normalizeExtensions(extensions)
        let bExts = Self.normalizeExtensions(other.extensions)
        let mergedExtensions: Set<String>
        let mergedDisjointExtensions: Bool
        if hasDisjointExtensions || other.hasDisjointExtensions {
            mergedExtensions = []
            mergedDisjointExtensions = true
        } else if !aExts.isEmpty && !bExts.isEmpty {
            let intersection = aExts.intersection(bExts)
            mergedExtensions = intersection
            mergedDisjointExtensions = intersection.isEmpty
        } else {
            mergedExtensions = aExts.isEmpty ? bExts : aExts
            mergedDisjointExtensions = false
        }
        var combinedGroups: [[String]] = []
        for group in effectiveFolderGroups + other.effectiveFolderGroups where !group.isEmpty {
            if !combinedGroups.contains(group) {
                combinedGroups.append(group)
            }
        }
        let mergedAfter: Double? = switch (modifiedAfter, other.modifiedAfter) {
        case let (a?, b?): max(a, b)
        case let (a?, nil): a
        case let (nil, b?): b
        case (nil, nil): nil
        }
        let mergedBefore: Double? = switch (modifiedBefore, other.modifiedBefore) {
        case let (a?, b?): min(a, b)
        case let (a?, nil): a
        case let (nil, b?): b
        case (nil, nil): nil
        }
        let mergedMinSize: Int64? = switch (minSize, other.minSize) {
        case let (a?, b?): max(a, b)
        case let (a?, nil): a
        case let (nil, b?): b
        case (nil, nil): nil
        }
        let mergedMaxSize: Int64? = switch (maxSize, other.maxSize) {
        case let (a?, b?): min(a, b)
        case let (a?, nil): a
        case let (nil, b?): b
        case (nil, nil): nil
        }
        var merged = SearchFilter(
            kinds: mergedKinds,
            excludedKinds: excludedKinds.union(other.excludedKinds),
            extensions: mergedExtensions,
            excludedExtensions: excludedExtensions.union(other.excludedExtensions),
            folders: Self.uniqueStrings(combinedGroups.flatMap { $0 }),
            excludedFolders: Self.uniqueStrings(excludedFolders + other.excludedFolders),
            modifiedAfter: mergedAfter,
            modifiedBefore: mergedBefore,
            minSize: mergedMinSize,
            maxSize: mergedMaxSize
        )
        merged.hasDisjointExtensions = mergedDisjointExtensions
        if combinedGroups.count > 1 {
            merged.mergedFolderGroups = combinedGroups
        }
        return merged
    }

    /// Evaluates whether a file matches every active constraint in this filter.
    public func matches(path: String, kind: FileKind, modified: Double, size: Int64) -> Bool {
        let prepared = Prepared(self)
        let ext = Self.pathExtension(of: path)
        return prepared.matches(path: path, kind: kind, ext: ext, modified: modified, size: size, includeKinds: true)
    }

    /// Pre-normalized matcher so `realpath()` and case-folding run once per query instead of once per file.
    struct Prepared {
        struct FolderRule {
            let isAbsolute: Bool
            let exacts: [String]
            let prefixes: [String]
            let componentNeedle: String   // "/lowercased/subpath/"
        }

        let kinds: Set<FileKind>?
        let excludedKinds: Set<FileKind>
        let extensions: Set<String>
        let hasDisjointExtensions: Bool
        let excludedExtensions: Set<String>
        let folderGroups: [[FolderRule]]
        let excludedFolders: [FolderRule]
        let modifiedAfter: Double?
        let modifiedBefore: Double?
        let minSize: Int64?
        let maxSize: Int64?

        init(_ filter: SearchFilter) {
            kinds = filter.kinds
            excludedKinds = filter.excludedKinds
            extensions = SearchFilter.normalizeExtensions(filter.extensions)
            hasDisjointExtensions = filter.hasDisjointExtensions
            excludedExtensions = SearchFilter.normalizeExtensions(filter.excludedExtensions)
            folderGroups = filter.effectiveFolderGroups.compactMap { group in
                let compiled = group.compactMap(Self.compileFolder)
                return compiled.isEmpty ? nil : compiled
            }
            excludedFolders = filter.excludedFolders.compactMap(Self.compileFolder)
            modifiedAfter = filter.modifiedAfter
            modifiedBefore = filter.modifiedBefore
            minSize = filter.minSize
            maxSize = filter.maxSize
        }

        func matches(path: String, kind: FileKind, ext: String, modified: Double, size: Int64,
                     includeKinds: Bool) -> Bool {
            if includeKinds, let kinds, !kinds.contains(kind) { return false }
            if excludedKinds.contains(kind) { return false }
            if hasDisjointExtensions { return false }
            if !extensions.isEmpty, !extensions.contains(ext) { return false }
            if !excludedExtensions.isEmpty, excludedExtensions.contains(ext) { return false }
            if let after = modifiedAfter, !(modified >= after) { return false }
            if let before = modifiedBefore, !(modified < before) { return false }
            if let minS = minSize, size < minS { return false }
            if let maxS = maxSize, size > maxS { return false }
            if !folderGroups.isEmpty || !excludedFolders.isEmpty {
                let normPath = SearchFilter.normalizedSlashPath(path)
                for group in folderGroups {
                    if !group.contains(where: { Self.matchesFolder($0, normPath: normPath) }) {
                        return false
                    }
                }
                if !excludedFolders.isEmpty, excludedFolders.contains(where: { Self.matchesFolder($0, normPath: normPath) }) {
                    return false
                }
            }
            return true
        }

        private static func compileFolder(_ raw: String) -> FolderRule? {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("\"") { s.removeFirst() }
            if s.hasSuffix("\"") { s.removeLast() }
            guard !s.isEmpty else { return nil }
            if s == "~" || s.hasPrefix("~/") || s.hasPrefix("~\\") {
                s = (s as NSString).expandingTildeInPath
            }
            let norm = SearchFilter.normalizedSlashPath(s)
            guard !norm.isEmpty else { return nil }

            let isWindowsDrive = norm.count >= 2 && norm[norm.startIndex].isASCII && norm[norm.startIndex].isLetter
                && norm[norm.index(after: norm.startIndex)] == ":"
            if norm.hasPrefix("/") || isWindowsDrive {
                let absNorm = (isWindowsDrive && norm.count == 2) ? (norm + "/") : norm
                var forms = [absNorm]
                let real = SearchFilter.normalizedSlashPath(FolderSelection.realPath(absNorm))
                if !real.isEmpty, !SearchFilter.sameNormalizedPath(absNorm, real) {
                    forms.append(real)
                }
                #if os(Windows)
                let exacts = forms.map { $0.lowercased() }
                #else
                let exacts = forms
                #endif
                let prefixes = exacts.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
                return FolderRule(isAbsolute: true, exacts: exacts, prefixes: prefixes, componentNeedle: "")
            }

            var rel = norm
            while rel.hasPrefix("./") { rel.removeFirst(2) }
            while rel.hasPrefix("/") { rel.removeFirst() }
            while rel.hasSuffix("/") { rel.removeLast() }
            guard !rel.isEmpty else { return nil }
            return FolderRule(isAbsolute: false, exacts: [], prefixes: [], componentNeedle: "/" + rel.lowercased() + "/")
        }

        private static func matchesFolder(_ rule: FolderRule, normPath: String) -> Bool {
            if rule.isAbsolute {
                #if os(Windows)
                let candidate = normPath.lowercased()
                #else
                let candidate = normPath
                #endif
                for (exact, prefix) in zip(rule.exacts, rule.prefixes) {
                    if candidate == exact || candidate.hasPrefix(prefix) { return true }
                }
                return false
            }
            // Match against directory components (never against the file basename itself).
            guard let lastSlash = normPath.lastIndex(of: "/") else { return false }
            let dir = normPath[..<lastSlash]
            guard !dir.isEmpty else { return false }
            let lower = dir.lowercased()
            let bounded = lower.hasPrefix("/") ? (lower + "/") : ("/" + lower + "/")
            return bounded.contains(rule.componentNeedle)
        }
    }

    static func normalizeExtension(_ raw: String) -> String {
        String(raw.trimmingCharacters(in: .whitespacesAndNewlines).drop { $0 == "*" || $0 == "." }).lowercased()
    }

    static func normalizeExtensions(_ exts: Set<String>) -> Set<String> {
        Set(exts.map(normalizeExtension).filter { !$0.isEmpty })
    }

    static func pathExtension(of path: String) -> String {
        let name = lastPathComponent(of: path)
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return "" }
        let afterDot = name.index(after: dot)
        guard afterDot < name.endIndex else { return "" }
        return name[afterDot...].lowercased()
    }

    static func lastPathComponent(of path: String) -> String {
        let norm = normalizedSlashPath(path)
        if let slash = norm.lastIndex(of: "/") {
            let after = norm.index(after: slash)
            if after < norm.endIndex { return String(norm[after...]) }
        }
        return norm
    }

    static func normalizedSlashPath(_ path: String) -> String {
        var p = path.replacingOccurrences(of: "\\", with: "/")
        // Handle Windows URL.path form "/C:/..." → "C:/..."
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

    static func sameNormalizedPath(_ a: String, _ b: String) -> Bool {
        #if os(Windows)
        return a.caseInsensitiveCompare(b) == .orderedSame
        #else
        return a == b
        #endif
    }

    private static func uniqueStrings(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }
}

/// Structured query parsed from a raw search string, separating inline filter/sort operators from semantic/keyword text.
public struct ParsedQuery: Sendable, Equatable {
    public let raw: String
    public let isCode: Bool
    public let text: String              // cleaned semantic/keyword text (operators stripped before embed)
    public let filter: SearchFilter
    public let sort: SearchSort?         // optional inline `sort:newest|oldest|largest|smallest|name`
    public var phrases: [String] = []
    public var excludedTerms: [String] = []
    public var excludedPhrases: [String] = []

    public var hasExclusions: Bool {
        !excludedTerms.isEmpty || !excludedPhrases.isEmpty
            || !filter.excludedKinds.isEmpty
            || !filter.excludedExtensions.isEmpty
            || !filter.excludedFolders.isEmpty
    }

    public init(raw: String, isCode: Bool, text: String, filter: SearchFilter, sort: SearchSort?,
                phrases: [String] = [], excludedTerms: [String] = [], excludedPhrases: [String] = []) {
        self.raw = raw
        self.isCode = isCode
        self.text = text
        self.filter = filter
        self.sort = sort
        self.phrases = phrases
        self.excludedTerms = excludedTerms
        self.excludedPhrases = excludedPhrases
    }

    static func phraseTokens(_ phrase: String) -> [String] {
        SearchText.normalized(phrase).lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && SearchText.hasBaseScalar($0) }
    }

    /// Parses `code:`, `kind:`/`type:`, `ext:`, `in:`/`folder:`, `after:`/`before:` (ISO + today/yesterday/7d/30d/1y),
    /// `larger:`/`smaller:`/`size:>10mb`, `sort:`, `"exact phrase"`, `-word`, `-"excluded phrase"`, plus
    /// `-ext:`/`-in:`/`-kind:` negations. Preserves Windows `C:\` paths and times like `9:41`.
    public static func parse(_ raw: String, now: Date = Date()) -> ParsedQuery {
        var tokens = splitTokens(raw)
        var isCode = false
        var filter = SearchFilter()
        var sort: SearchSort?
        var phrases: [String] = []
        var excludedTerms: [String] = []
        var excludedPhrases: [String] = []
        var remaining: [String] = []

        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            index += 1

            // Bare "code:" token toggles code index mode.
            if token.lowercased() == "code:" {
                isCode = true
                continue
            }

            // Positive quoted phrase `"exact phrase"`: preserve internal stopwords and embed clean unquoted prose.
            if token.hasPrefix("\"") {
                let inner = unquote(token)
                if !inner.isEmpty {
                    if !phraseTokens(inner).isEmpty && !phrases.contains(inner) {
                        phrases.append(inner)
                    }
                    remaining.append(inner)
                }
                continue
            }

            // Negated quoted phrase `-"excluded phrase"`: exclude at file level and omit from embedding text.
            if token.hasPrefix("-\"") {
                let inner = unquote(String(token.dropFirst()))
                if !inner.isEmpty {
                    if !phraseTokens(inner).isEmpty {
                        if !excludedPhrases.contains(inner) {
                            excludedPhrases.append(inner)
                        }
                    } else {
                        remaining.append(token)
                    }
                }
                continue
            }

            // Bare negated word `-word` (single leading `-`, not `--`, no `:`, body has a letter so `-5`/`->`/`-` stay literal).
            if !token.contains(":") {
                if token.hasPrefix("-"), !token.hasPrefix("--") {
                    let body = String(token.dropFirst())
                    if body.contains(where: \.isLetter) {
                        let normWords = phraseTokens(body)
                        if normWords.count == 1 {
                            if !excludedTerms.contains(normWords[0]) {
                                excludedTerms.append(normWords[0])
                            }
                            continue
                        } else if normWords.count > 1 {
                            let phrase = normWords.joined(separator: " ")
                            if !excludedPhrases.contains(phrase) {
                                excludedPhrases.append(phrase)
                            }
                            continue
                        }
                    }
                }
                remaining.append(token)
                continue
            }

            // A quoted phrase like `"foo:bar"` or `-"foo:bar"` is already handled above, never an operator.
            guard !token.hasPrefix("\""), !token.hasPrefix("-\""), let colon = token.firstIndex(of: ":") else {
                remaining.append(token)
                continue
            }

            var rawKey = String(token[..<colon])
            let negated = rawKey.hasPrefix("-")
            if negated { rawKey.removeFirst() }
            let key = rawKey.lowercased()
            let rawValue = String(token[token.index(after: colon)...])

            // `code:<rest>` sets code mode and re-parses `<rest>` (unless `<rest>` is a boolean flag).
            if !negated && key == "code" {
                let lowVal = rawValue.lowercased()
                if lowVal == "true" || lowVal == "1" || lowVal == "yes" {
                    isCode = true
                    continue
                } else if lowVal == "false" || lowVal == "0" || lowVal == "no" {
                    isCode = false
                    continue
                } else if !rawValue.isEmpty {
                    isCode = true
                    tokens.insert(rawValue, at: index)
                    continue
                }
            }

            guard !rawValue.isEmpty else {
                remaining.append(token)
                continue
            }

            switch key {
            case "kind", "type":
                if let parsedKinds = parseKinds(rawValue) {
                    if negated {
                        filter.excludedKinds.formUnion(parsedKinds)
                    } else {
                        var current = filter.kinds ?? []
                        current.formUnion(parsedKinds)
                        filter.kinds = current
                    }
                } else {
                    remaining.append(token)
                }

            case "ext":
                if let parsedExts = parseExtensions(rawValue) {
                    if negated {
                        filter.excludedExtensions.formUnion(parsedExts)
                    } else {
                        filter.extensions.formUnion(parsedExts)
                    }
                } else {
                    remaining.append(token)
                }

            case "in", "folder":
                let folder = unquote(rawValue)
                if !folder.isEmpty {
                    if negated {
                        if !filter.excludedFolders.contains(folder) { filter.excludedFolders.append(folder) }
                    } else {
                        if !filter.folders.contains(folder) { filter.folders.append(folder) }
                    }
                } else {
                    remaining.append(token)
                }

            case "after" where !negated, "since" where !negated:
                if let ts = parseDate(unquote(rawValue), now: now) {
                    filter.modifiedAfter = filter.modifiedAfter.map { max($0, ts) } ?? ts
                } else {
                    remaining.append(token)
                }

            case "before" where !negated, "until" where !negated:
                if let ts = parseDate(unquote(rawValue), now: now) {
                    filter.modifiedBefore = filter.modifiedBefore.map { min($0, ts) } ?? ts
                } else {
                    remaining.append(token)
                }

            case "larger" where !negated:
                if let bytes = parseSize(unquote(rawValue)) {
                    filter.minSize = filter.minSize.map { max($0, bytes) } ?? bytes
                } else {
                    remaining.append(token)
                }

            case "smaller" where !negated:
                if let bytes = parseSize(unquote(rawValue)) {
                    filter.maxSize = filter.maxSize.map { min($0, bytes) } ?? bytes
                } else {
                    remaining.append(token)
                }

            case "size" where !negated:
                if applySizeOperator(unquote(rawValue), to: &filter) {
                    break
                } else {
                    remaining.append(token)
                }

            case "sort" where !negated:
                if let parsedSort = parseSort(unquote(rawValue)) {
                    sort = parsedSort
                } else {
                    remaining.append(token)
                }

            default:
                remaining.append(token)
            }
        }

        let cleanText = remaining.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return ParsedQuery(raw: raw, isCode: isCode, text: cleanText, filter: filter, sort: sort,
                           phrases: phrases, excludedTerms: excludedTerms, excludedPhrases: excludedPhrases)
    }

    private static func splitTokens(_ raw: String) -> [String] {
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
        return tokens
    }

    private static func unquote(_ value: String) -> String {
        var s = value
        if s.hasPrefix("\"") {
            s.removeFirst()
            if s.hasSuffix("\"") { s.removeLast() }
        } else if s.hasPrefix("'") {
            s.removeFirst()
            if s.hasSuffix("'") { s.removeLast() }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseKinds(_ value: String) -> Set<FileKind>? {
        let parts = unquote(value).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard !parts.isEmpty else { return nil }
        var out = Set<FileKind>()
        for part in parts {
            switch part {
            case "screenshot", "screenshots", "shot", "shots": out.insert(.screenshot)
            case "image", "images", "photo", "photos", "pic", "picture", "pictures": out.insert(.image)
            case "pdf", "pdfs": out.insert(.pdf)
            case "doc", "docs", "document", "documents", "note", "notes", "text": out.insert(.doc)
            case "audio", "sound", "music", "voice", "podcast": out.insert(.audio)
            case "video", "videos", "movie", "clip": out.insert(.video)
            case "code", "source", "src": out.insert(.code)
            default: return nil
            }
        }
        return out.isEmpty ? nil : out
    }

    private static func parseExtensions(_ value: String) -> Set<String>? {
        let parts = unquote(value).split(separator: ",").map { SearchFilter.normalizeExtension(String($0)) }
        guard !parts.isEmpty, parts.allSatisfy({ ext in
            !ext.isEmpty && ext.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || "+#_-".unicodeScalars.contains($0)
            }
        }) else { return nil }
        return Set(parts)
    }

    private static func parseSort(_ value: String) -> SearchSort? {
        switch value.lowercased() {
        case "relevance", "best", "match": .relevance
        case "newest", "recent", "date", "latest": .newest
        case "oldest": .oldest
        case "largest", "biggest", "size": .largest
        case "smallest": .smallest
        case "name", "az", "alpha": .name
        default: SearchSort(rawValue: value.lowercased())
        }
    }

    private static func parseDate(_ value: String, now: Date) -> Double? {
        let low = value.lowercased()
        let cal = Calendar.current
        if low == "today" {
            return cal.startOfDay(for: now).timeIntervalSince1970
        }
        if low == "yesterday" {
            return cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: now))?.timeIntervalSince1970
        }
        // Relative durations: e.g. 24h, 7d, 2w, 3m, 1y
        if let firstNonDigit = low.firstIndex(where: { !$0.isNumber }), firstNonDigit > low.startIndex {
            let numStr = low[..<firstNonDigit]
            let unit = String(low[firstNonDigit...])
            if let n = Int(numStr), n > 0, n <= 10_000 {
                switch unit {
                case "h", "hr", "hrs", "hour", "hours":
                    return now.timeIntervalSince1970 - Double(n) * 3600
                case "d", "day", "days":
                    return now.timeIntervalSince1970 - Double(n) * 86_400
                case "w", "wk", "wks", "week", "weeks":
                    return now.timeIntervalSince1970 - Double(n) * 7 * 86_400
                case "m", "mo", "mos", "month", "months":
                    return cal.date(byAdding: .month, value: -n, to: now)?.timeIntervalSince1970
                        ?? (now.timeIntervalSince1970 - Double(n) * 30 * 86_400)
                case "y", "yr", "yrs", "year", "years":
                    return cal.date(byAdding: .year, value: -n, to: now)?.timeIntervalSince1970
                        ?? (now.timeIntervalSince1970 - Double(n) * 365 * 86_400)
                default:
                    break
                }
            }
        }
        // Full ISO-8601 timestamp with time component (`2026-01-15T10:30:00Z`).
        if value.contains("T") || value.contains("t") {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = iso.date(from: value) { return d.timeIntervalSince1970 }
            iso.formatOptions = [.withInternetDateTime]
            if let d = iso.date(from: value) { return d.timeIntervalSince1970 }
        }
        // Calendar dates: YYYY-MM-DD, YYYY-MM, or YYYY
        let parts = value.split(separator: "-")
        if parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
           let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
           (1970...2100).contains(y), (1...12).contains(m), (1...31).contains(d),
           let date = cal.date(from: DateComponents(year: y, month: m, day: d)) {
            let check = cal.dateComponents([.year, .month, .day], from: date)
            if check.year == y && check.month == m && check.day == d {
                return date.timeIntervalSince1970
            }
        } else if parts.count == 2, parts[0].count == 4, parts[1].count == 2,
                  let y = Int(parts[0]), let m = Int(parts[1]),
                  (1970...2100).contains(y), (1...12).contains(m),
                  let date = cal.date(from: DateComponents(year: y, month: m, day: 1)) {
            return date.timeIntervalSince1970
        } else if parts.count == 1, value.count == 4,
                  let y = Int(value), (1970...2100).contains(y),
                  let date = cal.date(from: DateComponents(year: y, month: 1, day: 1)) {
            return date.timeIntervalSince1970
        }
        return nil
    }

    private static func parseSize(_ value: String) -> Int64? {
        let low = value.lowercased().trimmingCharacters(in: .whitespaces)
        guard !low.isEmpty else { return nil }
        let unitStart = low.firstIndex(where: { !($0.isNumber || $0 == ".") }) ?? low.endIndex
        let numPart = String(low[..<unitStart])
        let unitPart = String(low[unitStart...])
        guard !numPart.isEmpty, let number = Double(numPart), number.isFinite, number >= 0 else { return nil }
        let multiplier: Double
        switch unitPart {
        case "", "b": multiplier = 1
        case "k", "kb", "kib": multiplier = 1024
        case "m", "mb", "mib": multiplier = 1024 * 1024
        case "g", "gb", "gib": multiplier = 1024 * 1024 * 1024
        case "t", "tb", "tib": multiplier = 1024 * 1024 * 1024 * 1024
        default: return nil
        }
        let bytes = number * multiplier
        guard bytes.isFinite, bytes <= Double(Int64.max / 2) else { return nil }
        return Int64(bytes.rounded())
    }

    private static func applySizeOperator(_ value: String, to filter: inout SearchFilter) -> Bool {
        if let dots = value.range(of: "..") {
            let loStr = String(value[..<dots.lowerBound])
            let hiStr = String(value[dots.upperBound...])
            let lo = loStr.isEmpty ? nil : parseSize(loStr)
            let hi = hiStr.isEmpty ? nil : parseSize(hiStr)
            guard lo != nil || hi != nil else { return false }
            if !loStr.isEmpty && lo == nil { return false }
            if !hiStr.isEmpty && hi == nil { return false }
            if let lo { filter.minSize = filter.minSize.map { max($0, lo) } ?? lo }
            if let hi { filter.maxSize = filter.maxSize.map { min($0, hi) } ?? hi }
            return true
        }
        if value.hasPrefix(">=") {
            guard let bytes = parseSize(String(value.dropFirst(2))) else { return false }
            filter.minSize = filter.minSize.map { max($0, bytes) } ?? bytes
            return true
        }
        if value.hasPrefix(">") {
            guard let bytes = parseSize(String(value.dropFirst(1))) else { return false }
            let bound = bytes < Int64.max ? bytes + 1 : bytes
            filter.minSize = filter.minSize.map { max($0, bound) } ?? bound
            return true
        }
        if value.hasPrefix("<=") {
            guard let bytes = parseSize(String(value.dropFirst(2))) else { return false }
            filter.maxSize = filter.maxSize.map { min($0, bytes) } ?? bytes
            return true
        }
        if value.hasPrefix("<") {
            guard let bytes = parseSize(String(value.dropFirst(1))) else { return false }
            let bound = max(0, bytes - 1)
            filter.maxSize = filter.maxSize.map { min($0, bound) } ?? bound
            return true
        }
        if let bytes = parseSize(value) {
            filter.minSize = filter.minSize.map { max($0, bytes) } ?? bytes
            return true
        }
        return false
    }
}

/// Detailed search result including facet counts by kind, total gated match count, parsed query, and meaning status.
public struct SearchResponse: Sendable {
    public let hits: [SearchHit]
    public let strongCount: Int
    public let totalMatches: Int                     // total gated & filtered files before `limit`
    public let countsByKind: [FileKind: Int]         // strong counts per kind ignoring ONLY `filter.kinds`
    public let parsedQuery: ParsedQuery
    public let usedMeaning: Bool

    public init(hits: [SearchHit], strongCount: Int, totalMatches: Int, countsByKind: [FileKind: Int],
                parsedQuery: ParsedQuery, usedMeaning: Bool) {
        self.hits = hits
        self.strongCount = strongCount
        self.totalMatches = totalMatches
        self.countsByKind = countsByKind
        self.parsedQuery = parsedQuery
        self.usedMeaning = usedMeaning
    }
}

/// Hybrid search: meaning (EmbeddingGemma's vectors) + words (FTS5).
///
/// Meaning is the model's cosine similarity, put on one scale per query (`meaning`): every vector is scored anyway, so
/// the distribution comes for free, and only segments that stand out (`zGate`) count as meaning matches. That also
/// gives an honest "nothing found". Words rescue what a vector can't hold exactly: codes, IDs and names.
public final class Searcher {
    private struct FileMeta {
        let path: String
        let kind: FileKind
        let ext: String
        let modified: Double
        let size: Int64
        let state: String
    }

    private struct DBVersion: Equatable {
        let dataVersion: Int64
        let totalChanges: Int64
    }

    private struct FileRow {
        let path: String
        let kind: FileKind
        let modified: Double
        let size: Int64
        let info: [String: String]
    }

    private struct SegmentRow {
        let kind: SegmentKind
        let loc: Double?
        let locEnd: Double?
        let excerpt: String?
    }

    private struct WordMatch {
        let file: Int64
        let segment: Int64
        let bm25: Double
        let segKind: SegmentKind
        let matchedAllInOneSegment: Bool
    }

    private struct SemanticBest {
        var z: Double
        var z2: Double
        var z3: Double
        var cosine: Double
        var row: Int
        var segCount: Int
    }

    private struct ScaleStats {
        let effectiveScaleCount: Int
        let loc0: Double
        let loc1: Double
        let loc2: Double
        let loc3: Double
        let center: Double
        let deviation: Double

        @inline(__always)
        func z(score raw: Float, modality: Modality) -> Double {
            guard raw.isFinite else { return -.infinity }
            let loc: Double = switch modality {
            case .none: loc0
            case .text: loc1
            case .image: loc2
            case .audio: loc3
            }
            let diff = Double(raw) - loc
            guard diff.isFinite else { return -.infinity }
            let val = (diff - center) / deviation
            return val.isFinite ? val : -.infinity
        }
    }

    let store: IndexStore
    private var matrix: VectorStorage?   // rows × 768 float16, row-major
    private var rowFile: [Int64] = []
    private var rowSegment: [Int64] = []
    private var rowModality: [Modality] = []
    private var rowFileKind: [FileKind] = []
    /// False for the vectors the later pass adds (`Indexer.finishLongFiles`): scored, but they don't set the scale.
    private var rowSetsScale: [Bool] = []
    private var segmentToRow: [Int64: Int] = [:]
    private var fileMeta: [Int64: FileMeta] = [:]
    private var scoreBuffer: [Float] = []
    private var scratchBuffer: [Float] = []
    private var loadedFilesVersion: DBVersion?
    private var loadedVectorsVersion: DBVersion?
    public private(set) var vectorSource: String?
    /// False after `releaseVectors()` (or `loadVectors: false`): keyword search still works, and the next search with
    /// a query vector loads them again.
    public private(set) var vectorsLoaded = false

    public var vectorCount: Int { rowFile.count }

    /// This is the code index's searcher (`IndexStore.codeFile`): names are looked up as names (`CodeLookup`).
    public var isCode: Bool { store.file.lastPathComponent == IndexStore.codeFile }

    /// With `loadVectors: false` only keyword search is ready; vectors load on the first meaning search. The app
    /// uses that to stay small while idle: 20k vectors are ~30 MB.
    public init(store: IndexStore, loadVectors: Bool = true) throws {
        self.store = store
        if loadVectors { try reload() } else { try reloadFiles() }
    }

    private func currentDBVersion() throws -> DBVersion {
        var dv: Int64 = 0
        var tc: Int64 = 0
        try store.db.query("PRAGMA data_version") { dv = $0.int(0) }
        try store.db.query("SELECT total_changes()") { tc = $0.int(0) }
        return DBVersion(dataVersion: dv, totalChanges: tc)
    }

    /// Reads the files and all vectors again (after indexing added some) in one read snapshot.
    /// Short-circuits in <0.1 ms when vectors are already loaded and the database has not changed.
    public func reload() throws {
        if vectorsLoaded, let loadedVectorsVersion {
            let ver = try currentDBVersion()
            if ver == loadedVectorsVersion { return }
        }
        // Release existing storage first so peak memory stays 1× during reload and any failure leaves vectors unloaded
        // (never half-populated with `matrix == nil`).
        releaseVectors()
        var newFileMeta: [Int64: FileMeta] = [:]
        var newVectorSource: String?
        var newMatrix: VectorStorage?
        var newRowFile: [Int64] = []
        var newRowSegment: [Int64] = []
        var newRowModality: [Modality] = []
        var newRowFileKind: [FileKind] = []
        var newRowSetsScale: [Bool] = []
        var newSegmentToRow: [Int64: Int] = [:]
        var snapshotVersion = DBVersion(dataVersion: 0, totalChanges: 0)

        try store.db.readTransaction {
            snapshotVersion = try currentDBVersion()
            let steps = IndexOptions()
            var bigPDFs = Set<Int64>()
            try store.db.query("""
                SELECT id, path, kind, mtime, size, state,
                       CASE WHEN kind = 'pdf' THEN CAST(json_extract(info, '$.pages') AS INTEGER) END
                FROM files
                """) { row in
                let id = row.int(0)
                let path = row.text(1) ?? ""
                let kind = FileKind(rawValue: row.text(2) ?? "") ?? .doc
                let mtime = row.double(3)
                let size = row.int(4)
                let state = row.text(5) ?? "pending"
                newFileMeta[id] = FileMeta(path: path, kind: kind, ext: SearchFilter.pathExtension(of: path),
                                           modified: mtime, size: size, state: state)
                if kind == .pdf, !row.isNull(6), Int(row.int(6)) > steps.bigPDFPages {
                    bigPDFs.insert(id)
                }
            }
            newVectorSource = try store.meta("vector_source")
            var rows = 0
            // Covering index `segments_kind_modality` counts vector rows without scanning 1.5 KB BLOB pages.
            try store.db.query("SELECT COUNT(*) FROM segments WHERE modality != 'none'") { rows = Int($0.int(0)) }
            guard rows > 0 else { return }
            guard let allocated = VectorStorage(rows: rows) else {
                throw Database.Failure(message: "out of memory allocating storage for \(rows) vectors")
            }
            newRowFile.reserveCapacity(rows)
            newRowSegment.reserveCapacity(rows)
            newRowModality.reserveCapacity(rows)
            newRowFileKind.reserveCapacity(rows)
            newRowSetsScale.reserveCapacity(rows)
            newSegmentToRow.reserveCapacity(rows)
            let rowBytes = Vectors.dimension * MemoryLayout<Float16>.stride
            let modalityLookup: [Modality] = [.none, .text, .image, .audio]
            var frameScaleCount: [Int64: Int] = [:]
            var audioScaleCount: [Int64: Int] = [:]
            try store.db.query("""
                SELECT id, file,
                       CASE modality WHEN 'text' THEN 1 WHEN 'image' THEN 2 WHEN 'audio' THEN 3 ELSE 0 END,
                       vec,
                       CASE kind WHEN 'chunk' THEN 1 WHEN 'frame' THEN 2 WHEN 'audio' THEN 3 ELSE 0 END,
                       loc
                FROM segments
                WHERE modality != 'none' AND vec IS NOT NULL
                ORDER BY id
                """) { row in
                let fileID = row.int(1)
                guard let meta = newFileMeta[fileID] else { return }
                let rowIndex = newRowFile.count
                guard rowIndex < rows,
                      row.copyBlob(3, to: allocated.halves + rowIndex * Vectors.dimension, bytes: rowBytes)
                else { return }
                let segID = row.int(0)
                let modCode = Int(row.int(2))
                let modality = (0..<modalityLookup.count).contains(modCode) ? modalityLookup[modCode] : .none
                newRowSegment.append(segID)
                newRowFile.append(fileID)
                newRowModality.append(modality)
                newRowFileKind.append(meta.kind)
                newSegmentToRow[segID] = rowIndex
                // Past the first step of a long PDF (its pages), document (its chunks), video frames (20), or audio (15).
                let kindCode = Int(row.int(4))
                let isChunk = kindCode == 1
                let rawLoc = row.isNull(5) ? 0.0 : row.double(5)
                let place: Int = if rawLoc.isFinite {
                    Int(min(Double(Int.max / 2), max(Double(Int.min / 2), rawLoc)))
                } else { 0 }
                let later: Bool
                if kindCode == 2 {
                    let seen = frameScaleCount[fileID, default: 0]
                    if seen >= 20 {
                        later = true
                    } else {
                        frameScaleCount[fileID] = seen + 1
                        later = false
                    }
                } else if kindCode == 3 {
                    let seen = audioScaleCount[fileID, default: 0]
                    if seen >= 15 {
                        later = true
                    } else {
                        audioScaleCount[fileID] = seen + 1
                        later = false
                    }
                } else if meta.kind == .pdf {
                    later = !isChunk && bigPDFs.contains(fileID) && place > steps.pdfStep
                } else {
                    later = isChunk && place > steps.docStep
                }
                newRowSetsScale.append(!later)
            }
            if !newRowFile.isEmpty {
                newMatrix = allocated
            }
        }

        fileMeta = newFileMeta
        vectorSource = newVectorSource
        matrix = newMatrix
        rowFile = newRowFile
        rowSegment = newRowSegment
        rowModality = newRowModality
        rowFileKind = newRowFileKind
        rowSetsScale = newRowSetsScale
        segmentToRow = newSegmentToRow
        loadedFilesVersion = snapshotVersion
        loadedVectorsVersion = snapshotVersion
        vectorsLoaded = true
    }

    /// Frees the vectors' memory; keyword search keeps working.
    public func releaseVectors() {
        matrix = nil
        rowFile = []
        rowSegment = []
        rowModality = []
        rowFileKind = []
        rowSetsScale = []
        segmentToRow = [:]
        scoreBuffer = []
        scratchBuffer = []
        loadedVectorsVersion = nil
        vectorsLoaded = false
    }

    /// Refreshes file metadata and `vectorSource` without loading vectors into memory.
    /// Short-circuits when the database has not changed since the last refresh.
    public func reloadFiles() throws {
        if let loadedFilesVersion {
            let ver = try currentDBVersion()
            if ver == loadedFilesVersion { return }
        }
        var newFileMeta: [Int64: FileMeta] = [:]
        var newVectorSource: String?
        var snapshotVersion = DBVersion(dataVersion: 0, totalChanges: 0)
        try store.db.readTransaction {
            snapshotVersion = try currentDBVersion()
            try store.db.query("SELECT id, path, kind, mtime, size, state FROM files") { row in
                let path = row.text(1) ?? ""
                let kind = FileKind(rawValue: row.text(2) ?? "") ?? .doc
                newFileMeta[row.int(0)] = FileMeta(path: path, kind: kind, ext: SearchFilter.pathExtension(of: path),
                                                   modified: row.double(3), size: row.int(4),
                                                   state: row.text(5) ?? "pending")
            }
            newVectorSource = try store.meta("vector_source")
        }
        fileMeta = newFileMeta
        vectorSource = newVectorSource
        loadedFilesVersion = snapshotVersion
    }

    /// How much finding the query's words counts against meaning (`search`). Code's words count for less: they're
    /// everywhere in code ("app", "running", "location"), and a stretch that shares a few of them beat the one that
    /// does what the query says (2026-10-09, the real-code eval of 27 queries over DigUp, Sparkle and llama.cpp: 18 → 20
    /// found first, the top 5 unchanged; the synthetic code eval 40 → 41 of 41; 1.5 changed nothing, 0.5 lost the top 5).
    public static let wordWeight = 2.0
    public static let codeWordWeight = 1.0

    public func search(_ text: String, queryVector: [Float]?, kinds: Set<FileKind>? = nil, limit: Int = 20,
                       zGate: Double = 2.0, wordWeight: Double? = nil, prefixLast: Bool = false,
                       queryVectorSource: String? = nil, usageBoosts: [String: Double] = [:],
                       foldDuplicates: Bool = true, reranker: (any SearchReranker)? = nil) throws -> [SearchHit] {
        try runSearch(text, queryVector: queryVector, filter: SearchFilter(kinds: kinds), sort: .relevance,
                      limit: limit, zGate: zGate, wordWeight: wordWeight, prefixLast: prefixLast,
                      queryVectorSource: queryVectorSource, pathFilter: nil, parseInline: false,
                      allowFilterBrowse: false, computeAllKindCounts: false, usageBoosts: usageBoosts,
                      foldDuplicates: foldDuplicates, reranker: reranker).hits
    }

    /// Structured hybrid search returning hits, strong count, total gated matches, per-kind facet counts
    /// (ignoring only `filter.kinds`), parsed inline operators, and whether semantic scoring ran.
    public func searchDetailed(
        _ text: String,
        queryVector: [Float]?,
        filter: SearchFilter = SearchFilter(),
        sort: SearchSort = .relevance,
        limit: Int = 20,
        zGate: Double = 2.0,
        wordWeight: Double? = nil,
        prefixLast: Bool = false,
        queryVectorSource: String? = nil,
        pathFilter: ((String) -> Bool)? = nil,
        parseInline: Bool = true,
        allowFilterBrowse: Bool = true,
        usageBoosts: [String: Double] = [:],
        foldDuplicates: Bool = true,
        reranker: (any SearchReranker)? = nil
    ) throws -> SearchResponse {
        try runSearch(text, queryVector: queryVector, filter: filter, sort: sort, limit: limit,
                      zGate: zGate, wordWeight: wordWeight, prefixLast: prefixLast,
                      queryVectorSource: queryVectorSource, pathFilter: pathFilter, parseInline: parseInline,
                      allowFilterBrowse: allowFilterBrowse, computeAllKindCounts: true, usageBoosts: usageBoosts,
                      foldDuplicates: foldDuplicates, reranker: reranker)
    }

    /// Dequantizes one segment's vector from resident `VectorStorage` (or SQLite fallback).
    public func vector(ofSegment segmentID: Int64) throws -> [Float]? {
        if vectorsLoaded, let matrix, let row = segmentToRow[segmentID], row < rowFile.count {
            let vec = Vectors.floatVector(fromHalf: matrix.halves + row * Vectors.dimension)
            return vec.allSatisfy(\.isFinite) ? vec : nil
        }
        var data: Data?
        try store.db.query("SELECT vec FROM segments WHERE id = ? AND vec IS NOT NULL", [.int(segmentID)]) { row in
            data = row.blob(0)
        }
        guard let data else { return nil }
        return Vectors.floatVector(fromHalfData: data)
    }

    /// Representative L2-normalized vector(s) for a file (1 for images/screenshots; up to `maxSegments` evenly-sampled
    /// segments for multi-segment documents/PDFs/videos).
    public func vectors(ofFile path: String, maxSegments: Int = 4) throws -> (fileID: Int64, segmentID: Int64, vectors: [[Float]])? {
        guard maxSegments > 0 else { return nil }
        var resolved: (fileID: Int64, segmentID: Int64, vectors: [[Float]])?
        try store.db.readTransaction {
            guard let file = try resolveFile(path: path) else { return }
            var segIDs: [Int64] = []
            var segBlobs: [Int64: Data] = [:]
            if vectorsLoaded {
                try store.db.query("""
                    SELECT id FROM segments WHERE file = ? AND modality != 'none' AND vec IS NOT NULL ORDER BY id
                    """, [.int(file.id)]) { row in
                    segIDs.append(row.int(0))
                }
            } else {
                try store.db.query("""
                    SELECT id, vec FROM segments WHERE file = ? AND modality != 'none' AND vec IS NOT NULL ORDER BY id
                    """, [.int(file.id)]) { row in
                    let id = row.int(0)
                    segIDs.append(id)
                    if let blob = row.blob(1) { segBlobs[id] = blob }
                }
            }
            guard !segIDs.isEmpty else { return }
            let chosenIDs = Self.sampleEvenly(segIDs, maxCount: maxSegments)
            var vecs: [[Float]] = []
            vecs.reserveCapacity(chosenIDs.count)
            var primarySegID: Int64?
            for segID in chosenIDs {
                let rawVec: [Float]?
                if vectorsLoaded, let matrix, let row = segmentToRow[segID], row < rowFile.count {
                    rawVec = Vectors.floatVector(fromHalf: matrix.halves + row * Vectors.dimension)
                } else if let blob = segBlobs[segID] {
                    rawVec = Vectors.floatVector(fromHalfData: blob)
                } else {
                    rawVec = try vector(ofSegment: segID)
                }
                if let rawVec, let normalized = Vectors.l2Normalized(rawVec) {
                    if primarySegID == nil { primarySegID = segID }
                    vecs.append(normalized)
                }
            }
            if let primarySegID, !vecs.isEmpty {
                resolved = (file.id, primarySegID, vecs)
            }
        }
        return resolved
    }

    /// Instant multimodal semantic neighbor search using the target file's or segment's already-indexed vectors.
    /// Auto-loads vectors if unloaded and never requires starting the query encoder.
    public func similar(
        toPath path: String? = nil,
        segmentID: Int64? = nil,
        filter: SearchFilter = SearchFilter(),
        sort: SearchSort = .relevance,
        limit: Int = 40,
        zGate: Double = 1.5,
        excludeSourceFile: Bool = true,
        pathFilter: ((String) -> Bool)? = nil
    ) throws -> (response: SearchResponse, source: (path: String, kind: FileKind, segmentID: Int64)) {
        if !vectorsLoaded {
            try reload()
        }

        // Resolve source file, primary segment, and 1..4 unit query vectors.
        var sourceFileID: Int64?
        var sourcePath: String?
        var sourceKind: FileKind?
        var sourceSegmentID: Int64?
        var queryVectors: [[Float]] = []

        try store.db.readTransaction {
            if let segID = segmentID {
                try store.db.query("""
                    SELECT s.file, f.path, f.kind FROM segments s JOIN files f ON f.id = s.file WHERE s.id = ?
                    """, [.int(segID)]) { row in
                    sourceFileID = row.int(0)
                    sourcePath = row.text(1)
                    sourceKind = FileKind(rawValue: row.text(2) ?? "") ?? .doc
                }
                if sourceFileID != nil {
                    if let rawVec = try vector(ofSegment: segID), let norm = Vectors.l2Normalized(rawVec) {
                        sourceSegmentID = segID
                        queryVectors = [norm]
                    }
                }
            }

            if queryVectors.isEmpty {
                let lookupPath = sourcePath ?? path
                guard let lookupPath, !lookupPath.isEmpty else {
                    if segmentID != nil {
                        throw Database.Failure(message: "segment \(segmentID!) not found or has no vector")
                    }
                    throw Database.Failure(message: "similar search requires a file path or segment ID")
                }
                if sourceFileID == nil {
                    guard let file = try resolveFile(path: lookupPath) else {
                        throw Database.Failure(message: "file not found in index: \(lookupPath)")
                    }
                    sourceFileID = file.id
                    sourcePath = file.path
                    sourceKind = file.kind
                }
                if let fileVecs = try vectors(ofFile: sourcePath!, maxSegments: 4) {
                    sourceSegmentID = fileVecs.segmentID
                    queryVectors = fileVecs.vectors
                }
            }
        }

        guard let finalFileID = sourceFileID,
              let finalPath = sourcePath,
              let finalKind = sourceKind,
              let finalSegmentID = sourceSegmentID,
              !queryVectors.isEmpty else {
            let label = sourcePath ?? path ?? (segmentID.map { "segment \($0)" } ?? "file")
            throw Database.Failure(message: "no semantic vectors indexed yet for \(label)")
        }

        let sourceInfo = (path: finalPath, kind: finalKind, segmentID: finalSegmentID)
        let parsed = ParsedQuery(raw: "", isCode: isCode, text: "", filter: filter, sort: sort == .relevance ? nil : sort)
        guard limit > 0 else {
            return (SearchResponse(hits: [], strongCount: 0, totalMatches: 0, countsByKind: [:],
                                   parsedQuery: parsed, usedMeaning: true), sourceInfo)
        }
        if filter.isUnsatisfiable {
            return (SearchResponse(hits: [], strongCount: 0, totalMatches: 0, countsByKind: [:],
                                   parsedQuery: parsed, usedMeaning: true), sourceInfo)
        }

        // Score all resident vectors against each source vector, keeping per-query best so z2/z3/segCount never mix.
        var best: [Int64: SemanticBest] = [:]
        var isSmallCorpus = false
        if !rowFile.isEmpty {
            if queryVectors.count == 1 {
                let stats = scoreAndAccumulateBest(query: queryVectors[0], into: &best,
                                                   excludingFile: excludeSourceFile ? finalFileID : nil,
                                                   kindsRestriction: nil)
                if stats.effectiveScaleCount < Self.smallCorpusVectors { isSmallCorpus = true }
            } else {
                var perQueryResults: [[Int64: SemanticBest]] = []
                perQueryResults.reserveCapacity(queryVectors.count)
                for qv in queryVectors {
                    var passBest: [Int64: SemanticBest] = [:]
                    let stats = scoreAndAccumulateBest(query: qv, into: &passBest,
                                                       excludingFile: excludeSourceFile ? finalFileID : nil,
                                                       kindsRestriction: nil)
                    if stats.effectiveScaleCount < Self.smallCorpusVectors { isSmallCorpus = true }
                    perQueryResults.append(passBest)
                }
                for passBest in perQueryResults {
                    for (file, candidate) in passBest {
                        if let existing = best[file] {
                            let candScore = Self.semanticContribution(candidate, isSmallCorpus: isSmallCorpus, zGate: zGate)
                            let existScore = Self.semanticContribution(existing, isSmallCorpus: isSmallCorpus, zGate: zGate)
                            if candScore > existScore || (candScore == existScore && candidate.z > existing.z) {
                                best[file] = candidate
                            }
                        } else {
                            best[file] = candidate
                        }
                    }
                }
            }
        }

        let meaningAdmitted = { (entry: SemanticBest) -> Bool in
            entry.z >= zGate || (isSmallCorpus && entry.cosine >= Self.smallCorpusFloor)
        }

        var scored: [Int64: Double] = [:]
        for (file, entry) in best where meaningAdmitted(entry) {
            let score = Self.semanticContribution(entry, isSmallCorpus: isSmallCorpus, zGate: zGate)
            guard score.isFinite else { continue }
            scored[file] = score
        }

        let response = try store.db.readTransaction {
            try finalizeCandidates(
                scored: scored,
                best: best,
                words: [],
                patterns: [],
                terms: [],
                snippetTerms: [],
                prefixTerms: [],
                identifier: nil,
                identifierPhrase: nil,
                searchText: "",
                meaningAdmitted: meaningAdmitted,
                filter: filter,
                sort: sort,
                limit: limit,
                parsed: parsed,
                usedMeaning: true,
                isFilterBrowse: false,
                computeAllKindCounts: true,
                isSmallCorpus: isSmallCorpus,
                scaleStats: nil,
                lookup: false,
                defCache: [:],
                defCheckedFiles: [],
                foldDuplicates: false,
                reranker: nil,
                pathFilter: pathFilter
            )
        }
        return (response, sourceInfo)
    }

    // MARK: Core Search Pipeline

    private func runSearch(
        _ rawText: String,
        queryVector: [Float]?,
        filter explicitFilter: SearchFilter,
        sort explicitSort: SearchSort,
        limit: Int,
        zGate: Double,
        wordWeight: Double?,
        prefixLast: Bool,
        queryVectorSource: String?,
        pathFilter: ((String) -> Bool)?,
        parseInline: Bool,
        allowFilterBrowse: Bool,
        computeAllKindCounts: Bool,
        usageBoosts: [String: Double],
        foldDuplicates: Bool,
        reranker: (any SearchReranker)?
    ) throws -> SearchResponse {
        let parsed = parseInline
            ? ParsedQuery.parse(rawText)
            : ParsedQuery(raw: rawText, isCode: isCode, text: rawText, filter: SearchFilter(), sort: nil)
        let effectiveFilter = parseInline ? parsed.filter.merged(with: explicitFilter) : explicitFilter
        let resolvedSort = explicitSort != .relevance ? explicitSort : (parsed.sort ?? .relevance)
        let searchText = parsed.text

        guard limit > 0 else {
            return SearchResponse(hits: [], strongCount: 0, totalMatches: 0, countsByKind: [:],
                                  parsedQuery: parsed, usedMeaning: false)
        }
        if effectiveFilter.isUnsatisfiable {
            return SearchResponse(hits: [], strongCount: 0, totalMatches: 0, countsByKind: [:],
                                  parsedQuery: parsed, usedMeaning: false)
        }

        // Filter-only (or exclusion-only) browse: empty query text, no query vector, and active filter or exclusions.
        if allowFilterBrowse && searchText.isEmpty && queryVector == nil && (!effectiveFilter.isEmpty || parsed.hasExclusions) {
            return try runFilterOnlyBrowse(filter: effectiveFilter, sort: resolvedSort, limit: limit,
                                           parsed: parsed, pathFilter: pathFilter)
        }

        let wordWeight = wordWeight ?? (isCode ? Self.codeWordWeight : Self.wordWeight)

        // Validate query vector before reloading so an empty/wrong-dim/non-finite vector never forces a reload or poisons scores.
        var validQuery = queryVector.flatMap {
            $0.count == Vectors.dimension && $0.allSatisfy(\.isFinite) ? $0 : nil
        }
        if validQuery != nil {
            if !vectorsLoaded {
                if let queryVectorSource {
                    let currentSource = try store.meta("vector_source")
                    vectorSource = currentSource
                    if let currentSource, currentSource != queryVectorSource {
                        validQuery = nil
                    } else {
                        try reload()
                        if let indexed = vectorSource, indexed != queryVectorSource { validQuery = nil }
                    }
                } else {
                    try reload()
                }
            } else if let queryVectorSource, let indexed = vectorSource, indexed != queryVectorSource {
                validQuery = nil
            }
        }

        let usedMeaning = validQuery != nil && !rowFile.isEmpty

        // Meaning: score every vector on this query's scale (`meaning`), keep each file's best segment.
        // When `computeAllKindCounts` is false (legacy `search`), skip disallowed kinds directly via flat `rowFileKind`.
        var best: [Int64: SemanticBest] = [:]
        var isSmallCorpus = false
        var scaleStats: ScaleStats?
        if let query = validQuery, !rowFile.isEmpty {
            let kindsRestriction = computeAllKindCounts ? nil : effectiveFilter.kinds
            let stats = scoreAndAccumulateBest(query: query, into: &best, excludingFile: nil,
                                               kindsRestriction: kindsRestriction)
            scaleStats = stats
            isSmallCorpus = stats.effectiveScaleCount < Self.smallCorpusVectors
        }

        let meaningAdmitted = { (entry: SemanticBest) -> Bool in
            entry.z >= zGate || (isSmallCorpus && entry.cosine >= Self.smallCorpusFloor)
        }

        // Execute the entire SQLite read section (FTS5, coverage, metadata, hydration, codePlace) in ONE snapshot.
        return try store.db.readTransaction {
            // File-level required quoted phrase intersection across ALL candidates (including semantic hits).
            let phrasePatterns = parsed.phrases.compactMap(Self.phraseSQLPattern(for:))
            var requiredPhraseFiles: Set<Int64>?
            if !phrasePatterns.isEmpty {
                var intersection: Set<Int64>?
                for phrasePattern in phrasePatterns {
                    var matching = Set<Int64>()
                    try store.db.query("""
                        SELECT DISTINCT s.file FROM fts JOIN segments s ON s.id = fts.rowid WHERE fts MATCH ?
                        """, [.text(phrasePattern)]) { row in
                        matching.insert(row.int(0))
                    }
                    if let current = intersection {
                        intersection = current.intersection(matching)
                    } else {
                        intersection = matching
                    }
                    if intersection?.isEmpty == true { break }
                }
                requiredPhraseFiles = intersection ?? []
                if requiredPhraseFiles?.isEmpty == true {
                    return SearchResponse(hits: [], strongCount: 0, totalMatches: 0, countsByKind: [:],
                                          parsedQuery: parsed, usedMeaning: usedMeaning)
                }
            }

            // File-level exclusions (`-word`, `-"excluded phrase"`): subtract from ALL candidates (including semantic).
            let excludedFiles = try collectExcludedFiles(terms: parsed.excludedTerms, phrases: parsed.excludedPhrases)

            let terms = Self.terms(searchText, isCode: isCode)
            let identifier = isCode ? CodeLookup.identifier(searchText).flatMap { $0.isEmpty ? nil : $0 } : nil
            var words: [WordMatch] = []
            var wordIndexByFile: [Int64: Int] = [:]
            var coverageCount: [Int64: Int] = [:]
            var sqlPatternItems: [(sql: String, isSimple: Bool)] = []
            var prefixTerms = Set<String>()
            var identifierPhrase: String?

            if let identifier {
                var phrase = CodeLookup.phrase(identifier)
                if prefixLast {
                    phrase += "*"
                } else if identifier.count > 1 || (identifier.last?.count ?? 0) >= 3, try !isIndexed(phrase) {
                    phrase += "*"
                }
                identifierPhrase = phrase
                sqlPatternItems = [(phrase, false)]
                if phrase.hasSuffix("*"), let last = identifier.last { prefixTerms.insert(last) }
            } else {
                let basePatterns = Self.patterns(terms, prefixLast: prefixLast)
                var termPrefixes = basePatterns.map { $0.hasSuffix("*") }
                // A word that's in no file's `name` or `body` as typed matches as the start of longer words, as the last
                // word does while it's being typed: "grok" finds "Grok4" and "Grokipedia". Checking `{name body}` keeps
                // auto-prefix active when a token only appeared in derived `extra`.
                let checkIndices = terms.indices.filter { terms[$0].count >= 3 && !termPrefixes[$0] }
                if !checkIndices.isEmpty {
                    let indexedSet = try indexedPatternIndices(checkIndices.map { basePatterns[$0] })
                    for (offset, termIdx) in checkIndices.enumerated() where !indexedSet.contains(offset) {
                        termPrefixes[termIdx] = true
                    }
                }
                sqlPatternItems.reserveCapacity(terms.count + phrasePatterns.count)
                var seenPatternSQL = Set<String>()
                for idx in terms.indices {
                    let item = Self.sqlPattern(for: terms[idx], prefix: termPrefixes[idx])
                    if seenPatternSQL.insert(item.sql).inserted {
                        sqlPatternItems.append(item)
                    }
                    if termPrefixes[idx] {
                        prefixTerms.insert(terms[idx])
                    }
                }
                for phrasePattern in phrasePatterns where seenPatternSQL.insert(phrasePattern).inserted {
                    sqlPatternItems.append((phrasePattern, false))
                }
            }

            let sqlPatterns = sqlPatternItems.map(\.sql)
            if !sqlPatterns.isEmpty {
                var seenFiles = Set<Int64>()
                var orOnlyFiles: [Int64] = []
                if !computeAllKindCounts || effectiveFilter.kinds == nil {
                    _ = try collectFTSMatches(patterns: sqlPatterns, kinds: effectiveFilter.kinds, cap: 100,
                                              words: &words, wordIndexByFile: &wordIndexByFile,
                                              seenFiles: &seenFiles, coverageCount: &coverageCount,
                                              orOnlyFiles: &orOnlyFiles)
                } else {
                    let unfilteredCount = try collectFTSMatches(patterns: sqlPatterns, kinds: nil, cap: 100,
                                                                words: &words, wordIndexByFile: &wordIndexByFile,
                                                                seenFiles: &seenFiles,
                                                                coverageCount: &coverageCount,
                                                                orOnlyFiles: &orOnlyFiles)
                    // Only run a second kind-filtered pass when the unfiltered top-100 saturated, so selected kinds
                    // can never be crowded out by common terms in other kinds.
                    if unfilteredCount >= 100 {
                        _ = try collectFTSMatches(patterns: sqlPatterns, kinds: effectiveFilter.kinds, cap: 100,
                                                  words: &words, wordIndexByFile: &wordIndexByFile,
                                                  seenFiles: &seenFiles, coverageCount: &coverageCount,
                                                  orOnlyFiles: &orOnlyFiles)
                    }
                }

                if sqlPatterns.count > 1 && !orOnlyFiles.isEmpty {
                    var seenOrOnly = Set<Int64>()
                    let pendingCoverage = orOnlyFiles.filter { coverageCount[$0] == nil && seenOrOnly.insert($0).inserted }
                    if !pendingCoverage.isEmpty {
                        try populateCoverage(patterns: sqlPatterns, files: pendingCoverage, into: &coverageCount)
                    }
                }
            }

            // Keep best keyword match ordering deterministic (all-in-one-segment first, then lowest/best BM25).
            if words.count > 1 {
                words.sort {
                    if $0.matchedAllInOneSegment != $1.matchedAllInOneSegment {
                        return $0.matchedAllInOneSegment
                    }
                    if $0.bm25 != $1.bm25 { return $0.bm25 < $1.bm25 }
                    return $0.file < $1.file
                }
            }
            let wordMatchByFile = Dictionary(words.map { ($0.file, $0) }, uniquingKeysWith: { first, _ in first })

            // A file qualifies by standing out in meaning, or by containing at least half of the query's words.
            // Score: meaning z + a bonus that grows with word coverage, + 1 for the kind the query asks for.
            // Natural-language year queries like "photo from 2026" drop stopwords before reaching `terms`, leaving
            // `["2026"]`: only treat pure-digit queries as exact lookups when no words were stripped.
            let rawWordCount = SearchText.normalized(searchText).lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }.count
            let allAlnumCodes = !terms.isEmpty && terms.allSatisfy {
                $0.contains(where: \.isNumber) && $0.contains(where: \.isLetter)
            }
            let lookup = allAlnumCodes || (rawWordCount == terms.count && Self.isLookup(terms)) || identifier != nil
            let (meaningWeight, wordsWeight) = lookup ? (0.5, wordWeight * 2) : (1.0, wordWeight)
            let hinted: Set<FileKind> = isCode ? [] : Self.kindHints(searchText)

            var candidates = Set<Int64>()
            for (file, entry) in best where meaningAdmitted(entry) {
                candidates.insert(file)
            }
            for (file, matched) in coverageCount where matched * 2 >= sqlPatterns.count {
                candidates.insert(file)
            }
            if !excludedFiles.isEmpty {
                candidates.subtract(excludedFiles)
            }
            if let requiredPhraseFiles {
                candidates.formIntersection(requiredPhraseFiles)
            }
            guard !candidates.isEmpty else {
                return SearchResponse(hits: [], strongCount: 0, totalMatches: 0, countsByKind: [:],
                                      parsedQuery: parsed, usedMeaning: usedMeaning)
            }

            // Proximity bonus: for top <= 40 matchedAllInOneSegment multi-term non-identifier files, run one NEAR query.
            var nearFiles = Set<Int64>()
            if identifier == nil && sqlPatterns.count > 1 {
                let simpleNearTerms = sqlPatternItems.filter(\.isSimple).map(\.sql)
                if simpleNearTerms.count >= 2 {
                    let nearCandidates = Array(words.lazy
                        .filter { $0.matchedAllInOneSegment && candidates.contains($0.file) }
                        .prefix(40)
                        .map(\.file))
                    if !nearCandidates.isEmpty {
                        let nearQuery = "NEAR(" + simpleNearTerms.prefix(12).joined(separator: " ") + ", 8)"
                        let fileList = nearCandidates.map(String.init).joined(separator: ",")
                        try store.db.query("""
                            SELECT DISTINCT s.file FROM fts JOIN segments s ON s.id = fts.rowid
                            WHERE fts MATCH ? AND s.file IN (\(fileList))
                            """, [.text(nearQuery)]) { row in
                            nearFiles.insert(row.int(0))
                        }
                    }
                }
            }

            // Code definition strength boost + cache (reused in `codeFindDefinition` so top 10 incur zero duplicate SQL).
            var defCache: [Int64: (segment: Int64, line: Int, strength: Int)] = [:]
            var defCheckedFiles = Set<Int64>()
            let applyCodeDef = isCode && resolvedSort == .relevance && identifier != nil
            if applyCodeDef, let identifier {
                let defFiles = Array(words.lazy.filter { candidates.contains($0.file) }.prefix(40).map(\.file))
                if !defFiles.isEmpty {
                    defCheckedFiles = Set(defFiles)
                    let matchPhrase = identifierPhrase ?? CodeLookup.phrase(identifier)
                    let idList = defFiles.map(String.init).joined(separator: ",")
                    let name = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "()", with: "")
                    try store.db.query("""
                        SELECT s.file, s.id, s.loc, coalesce(fts.original, fts.body)
                        FROM fts JOIN segments s ON s.id = fts.rowid
                        WHERE fts MATCH ? AND s.kind = 'lines' AND s.loc IS NOT NULL AND s.file IN (\(idList))
                        ORDER BY s.file, s.loc
                        """, [.text(matchPhrase)]) { row in
                        let fileID = row.int(0)
                        if let existing = defCache[fileID], existing.strength >= 2 { return }
                        let rawLoc = row.double(2)
                        guard rawLoc.isFinite, let text = row.text(3),
                              let found = CodeLookup.definition(of: name, in: text, first: Int(rawLoc)) else { return }
                        if found.strength > (defCache[fileID]?.strength ?? 0) {
                            defCache[fileID] = (row.int(1), found.line, found.strength)
                        }
                    }
                }
            }

            // Fetch metadata for any candidate added after `reloadFiles()` so newly indexed files are never missed.
            let missingMetaIDs = candidates.filter { fileMeta[$0] == nil }
            var extraMeta: [Int64: FileMeta] = [:]
            if !missingMetaIDs.isEmpty {
                let idList = missingMetaIDs.map(String.init).joined(separator: ",")
                try store.db.query("SELECT id, path, kind, mtime, size, state FROM files WHERE id IN (\(idList))") { row in
                    let path = row.text(1) ?? ""
                    let kind = FileKind(rawValue: row.text(2) ?? "") ?? .doc
                    extraMeta[row.int(0)] = FileMeta(path: path, kind: kind, ext: SearchFilter.pathExtension(of: path),
                                                     modified: row.double(3), size: row.int(4),
                                                     state: row.text(5) ?? "pending")
                }
            }

            let maxPos = words.reduce(0.0) { acc, wm in
                candidates.contains(wm.file) ? max(acc, max(0.0, -wm.bm25)) : acc
            }
            let bm25Weight = isCode ? 0.30 : 0.40
            let applyTestPenalty = isCode && resolvedSort == .relevance && !CodeLookup.queryHasTestIntent(terms)
            let applyRecency = resolvedSort == .relevance && !isSmallCorpus && !isCode
            let applyUsage = resolvedSort == .relevance && !usageBoosts.isEmpty
            let nowTS = applyRecency ? Date().timeIntervalSince1970 : 0.0

            var affinityTerms: [String] = []
            if !terms.isEmpty {
                affinityTerms = terms
            } else if !parsed.phrases.isEmpty {
                var seen = Set<String>()
                for phrase in parsed.phrases {
                    for token in ParsedQuery.phraseTokens(phrase) where seen.insert(token).inserted {
                        affinityTerms.append(token)
                    }
                }
            }

            var snippetTerms: [String] = []
            var seenSnippetTerm = Set<String>()
            for term in parsed.phrases + terms where !term.isEmpty && seenSnippetTerm.insert(term.lowercased()).inserted {
                snippetTerms.append(term)
            }
            let snippetOrQuery = sqlPatterns.isEmpty ? nil : sqlPatterns.joined(separator: " OR ")

            var scored: [Int64: Double] = [:]
            scored.reserveCapacity(candidates.count)
            for file in candidates {
                let share = sqlPatterns.isEmpty ? 0.0 : Double(coverageCount[file] ?? 0) / Double(sqlPatterns.count)
                let semPart = best[file].map { Self.semanticContribution($0, isSmallCorpus: isSmallCorpus, zGate: zGate) } ?? 0.0
                var score = meaningWeight * semPart + wordsWeight * pow(share, 1.5)
                if let wm = wordMatchByFile[file] {
                    let pos = max(0.0, -wm.bm25)
                    let bm25Q = (pos / max(1.0, maxPos)) * (pos / (pos + 2.0))
                    score += bm25Weight * bm25Q
                    if sqlPatterns.count > 1 && wm.matchedAllInOneSegment {
                        score += 0.35
                    }
                    if wm.segKind == .ocr && (wm.matchedAllInOneSegment || !parsed.phrases.isEmpty) {
                        score += 0.25
                    }
                    if nearFiles.contains(file) {
                        score += 0.25
                    }
                }
                if let meta = fileMeta[file] ?? extraMeta[file] {
                    if hinted.contains(meta.kind) { score += 1.0 }
                    if share > 0 && !affinityTerms.isEmpty {
                        let aff = Self.filenameFolderAffinity(path: meta.path, terms: affinityTerms,
                                                              prefixTerms: prefixTerms)
                        score += min(0.70, aff * share)
                    }
                    if applyCodeDef, let def = defCache[file] {
                        if def.strength >= 2 { score += 1.20 }
                        else if def.strength == 1 { score += 0.45 }
                    }
                    if applyTestPenalty && CodeLookup.isTestPath(meta.path) {
                        score -= 0.25
                    }
                    if applyRecency && meta.modified > 0 && meta.modified.isFinite {
                        let ageDays = max(0.0, (nowTS - meta.modified) / 86_400.0)
                        score += 0.12 / (1.0 + ageDays / 180.0)
                    }
                    if applyUsage {
                        let boost = usageBoosts[UsageStore.canonicalKey(meta.path)] ?? 0.0
                        if boost.isFinite && boost > 0 {
                            score += min(0.35, max(0.0, boost))
                        }
                    }
                }
                guard score.isFinite else { continue }
                scored[file] = score
            }

            return try finalizeCandidates(
                scored: scored,
                best: best,
                words: words,
                patterns: sqlPatterns,
                terms: terms,
                snippetTerms: snippetTerms,
                prefixTerms: prefixTerms,
                identifier: identifier,
                identifierPhrase: identifierPhrase,
                searchText: searchText,
                meaningAdmitted: meaningAdmitted,
                filter: effectiveFilter,
                sort: resolvedSort,
                limit: limit,
                parsed: parsed,
                usedMeaning: usedMeaning,
                isFilterBrowse: false,
                computeAllKindCounts: computeAllKindCounts,
                isSmallCorpus: isSmallCorpus,
                scaleStats: scaleStats,
                lookup: lookup,
                defCache: defCache,
                defCheckedFiles: defCheckedFiles,
                foldDuplicates: foldDuplicates,
                reranker: reranker,
                snippetOrQuery: snippetOrQuery,
                extraMeta: extraMeta,
                pathFilter: pathFilter
            )
        }
    }

    /// Filter-only (or exclusion-only) browse (`text.isEmpty && (!filter.isEmpty || hasExclusions)`): returns matching
    /// files sorted by `sort` (defaulting `.relevance` → `.newest`) with `strongCount = hits.count`.
    private func runFilterOnlyBrowse(
        filter: SearchFilter,
        sort: SearchSort,
        limit: Int,
        parsed: ParsedQuery,
        pathFilter: ((String) -> Bool)?
    ) throws -> SearchResponse {
        try reloadFiles()
        let effectiveSort = sort == .relevance ? .newest : sort
        return try store.db.readTransaction {
            let excludedFiles = try collectExcludedFiles(terms: parsed.excludedTerms, phrases: parsed.excludedPhrases)
            let prepared = SearchFilter.Prepared(filter)
            var scored: [Int64: Double] = [:]
            for (file, meta) in fileMeta {
                guard meta.state != "failed" && meta.state != "skipped" else { continue }
                if excludedFiles.contains(file) { continue }
                if prepared.matches(path: meta.path, kind: meta.kind, ext: meta.ext,
                                    modified: meta.modified, size: meta.size, includeKinds: false) {
                    scored[file] = 1.0
                }
            }
            return try finalizeCandidates(
                scored: scored,
                best: [:],
                words: [],
                patterns: [],
                terms: [],
                snippetTerms: [],
                prefixTerms: [],
                identifier: nil,
                identifierPhrase: nil,
                searchText: "",
                meaningAdmitted: { _ in false },
                filter: filter,
                sort: effectiveSort,
                limit: limit,
                parsed: parsed,
                usedMeaning: false,
                isFilterBrowse: true,
                computeAllKindCounts: true,
                isSmallCorpus: false,
                scaleStats: nil,
                lookup: false,
                defCache: [:],
                defCheckedFiles: [],
                foldDuplicates: false,
                reranker: nil,
                snippetOrQuery: nil,
                pathFilter: pathFilter
            )
        }
    }

    private func finalizeCandidates(
        scored: [Int64: Double],
        best: [Int64: SemanticBest],
        words: [WordMatch],
        patterns: [String],
        terms: [String],
        snippetTerms: [String],
        prefixTerms: Set<String>,
        identifier: [String]?,
        identifierPhrase: String?,
        searchText: String,
        meaningAdmitted: (SemanticBest) -> Bool,
        filter: SearchFilter,
        sort: SearchSort,
        limit: Int,
        parsed: ParsedQuery,
        usedMeaning: Bool,
        isFilterBrowse: Bool,
        computeAllKindCounts: Bool,
        isSmallCorpus: Bool,
        scaleStats: ScaleStats?,
        lookup: Bool,
        defCache: [Int64: (segment: Int64, line: Int, strength: Int)],
        defCheckedFiles: Set<Int64>,
        foldDuplicates: Bool,
        reranker: (any SearchReranker)?,
        snippetOrQuery: String? = nil,
        extraMeta: [Int64: FileMeta] = [:],
        pathFilter: ((String) -> Bool)?
    ) throws -> SearchResponse {
        guard !scored.isEmpty else {
            return SearchResponse(hits: [], strongCount: 0, totalMatches: 0, countsByKind: [:],
                                  parsedQuery: parsed, usedMeaning: usedMeaning)
        }

        let prepared = SearchFilter.Prepared(filter)
        @inline(__always)
        func meta(for file: Int64) -> FileMeta? {
            fileMeta[file] ?? extraMeta[file]
        }

        // Cache `pathFilter` outcomes per file ID so we never stat or check the same path twice.
        var pathFilterCache: [Int64: Bool] = [:]
        func passesPathFilter(_ file: Int64, path: String) -> Bool {
            guard let pathFilter else { return true }
            if let cached = pathFilterCache[file] { return cached }
            let ok = pathFilter(path)
            pathFilterCache[file] = ok
            return ok
        }

        // Partition candidates against all non-kind filters first (so `countsByKind` covers every chip in 1 RPC).
        struct CandidateEntry {
            let file: Int64
            let score: Double
            let meta: FileMeta
        }
        var allKindCandidates: [CandidateEntry] = []
        allKindCandidates.reserveCapacity(scored.count)
        for (file, score) in scored {
            guard let m = meta(for: file) else { continue }
            guard prepared.matches(path: m.path, kind: m.kind, ext: m.ext,
                                   modified: m.modified, size: m.size, includeKinds: false) else { continue }
            allKindCandidates.append(CandidateEntry(file: file, score: score, meta: m))
        }

        // For normal searches (small gated candidate sets <= 500), evaluate `pathFilter` upfront for exact counts;
        // for large filter-only browse (> 500), defer `pathFilter` to the paginated hydration loop to avoid stat storms.
        let eagerPathFilter = pathFilter != nil && (!isFilterBrowse || allKindCandidates.count <= 500)
        if eagerPathFilter {
            allKindCandidates.removeAll { !passesPathFilter($0.file, path: $0.meta.path) }
        }

        // Compute `countsByKind` across strong matches ignoring ONLY `filter.kinds`.
        var countsByKind: [FileKind: Int] = [:]
        var strongCountedFiles = Set<Int64>()
        if computeAllKindCounts && !allKindCandidates.isEmpty {
            if sort == .relevance && !isFilterBrowse {
                let topScore = allKindCandidates.map(\.score).max() ?? 0
                let floor = Self.strongThreshold(top: topScore, isSmallCorpus: isSmallCorpus)
                for c in allKindCandidates where c.score >= floor {
                    countsByKind[c.meta.kind, default: 0] += 1
                    strongCountedFiles.insert(c.file)
                }
            } else {
                for c in allKindCandidates {
                    countsByKind[c.meta.kind, default: 0] += 1
                    strongCountedFiles.insert(c.file)
                }
            }
        }

        // Apply `filter.kinds` for the returned hit list.
        var filtered: [CandidateEntry]
        if let kinds = filter.kinds {
            filtered = allKindCandidates.filter { kinds.contains($0.meta.kind) }
        } else {
            filtered = allKindCandidates
        }
        var totalMatches = filtered.count

        // Sort candidates according to `sort`.
        switch sort {
        case .relevance:
            filtered.sort { $0.score > $1.score || ($0.score == $1.score && $0.file < $1.file) }
        case .newest:
            filtered.sort {
                if $0.meta.modified != $1.meta.modified { return $0.meta.modified > $1.meta.modified }
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.file < $1.file
            }
        case .oldest:
            filtered.sort {
                if $0.meta.modified != $1.meta.modified { return $0.meta.modified < $1.meta.modified }
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.file < $1.file
            }
        case .largest:
            filtered.sort {
                if $0.meta.size != $1.meta.size { return $0.meta.size > $1.meta.size }
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.file < $1.file
            }
        case .smallest:
            filtered.sort {
                if $0.meta.size != $1.meta.size { return $0.meta.size < $1.meta.size }
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.file < $1.file
            }
        case .name:
            filtered.sort {
                let aName = SearchFilter.lastPathComponent(of: $0.meta.path)
                let bName = SearchFilter.lastPathComponent(of: $1.meta.path)
                let cmp = aName.localizedCaseInsensitiveCompare(bName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.file < $1.file
            }
        }

        let wordRank = Dictionary(words.enumerated().map { ($0.element.file, ($0.offset + 1, $0.element)) },
                                  uniquingKeysWith: { first, _ in first })

        // Optional pluggable reranker over top <= min(maxCandidates, 30) relevance candidates.
        if let reranker, !isFilterBrowse, sort == .relevance, !filtered.isEmpty {
            let maxRerank = min(max(0, reranker.maxCandidates), 30, filtered.count)
            if maxRerank > 0 {
                let rerankSlice = filtered[0..<maxRerank]
                var segByFile: [Int64: Int64] = [:]
                for entry in rerankSlice {
                    let semSegID = best[entry.file].flatMap { rowSegment[$0.row] }
                    let kwSegID = wordRank[entry.file]?.1.segment
                    if let sem = best[entry.file], meaningAdmitted(sem), let semSegID {
                        segByFile[entry.file] = semSegID
                    } else if let kwSegID {
                        segByFile[entry.file] = kwSegID
                    } else if let semSegID {
                        segByFile[entry.file] = semSegID
                    }
                }
                var segMeta: [Int64: (kind: SegmentKind, text: String)] = [:]
                if !segByFile.isEmpty {
                    let segIDList = Set(segByFile.values).map(String.init).joined(separator: ",")
                    try store.db.query("""
                        SELECT s.id, s.kind, s.excerpt, coalesce(fts.original, fts.body)
                        FROM segments s
                        JOIN files f ON f.id = s.file
                        LEFT JOIN fts ON fts.rowid = s.id
                        WHERE s.id IN (\(segIDList))
                        """) { row in
                        let kind = SegmentKind(rawValue: row.text(1) ?? "") ?? .name
                        let body = row.text(3) ?? row.text(2) ?? ""
                        let trimmed = body.count > 1500 ? String(body.prefix(1500)) : body
                        segMeta[row.int(0)] = (kind, trimmed)
                    }
                }
                var rerankInputs: [RerankCandidate] = []
                rerankInputs.reserveCapacity(rerankSlice.count)
                for entry in rerankSlice {
                    guard let segID = segByFile[entry.file], let info = segMeta[segID] else { continue }
                    let text = info.text.isEmpty ? SearchFilter.lastPathComponent(of: entry.meta.path) : info.text
                    rerankInputs.append(RerankCandidate(
                        fileID: entry.file,
                        path: entry.meta.path,
                        kind: entry.meta.kind,
                        segmentKind: info.kind,
                        text: text,
                        baseScore: entry.score
                    ))
                }
                if !rerankInputs.isEmpty,
                   let returned = try? reranker.rerank(query: searchText, isCode: isCode, candidates: rerankInputs),
                   !returned.isEmpty {
                    let validIDs = Set(rerankInputs.map(\.fileID))
                    var finiteScores: [Int64: Double] = [:]
                    var lo = Double.infinity
                    var hi = -Double.infinity
                    for (fileID, raw) in returned where validIDs.contains(fileID) && raw.isFinite {
                        finiteScores[fileID] = raw
                        if raw < lo { lo = raw }
                        if raw > hi { hi = raw }
                    }
                    let span = hi - lo
                    if !finiteScores.isEmpty, span.isFinite, span > 1e-9 {
                        var boostByFile: [Int64: Double] = [:]
                        boostByFile.reserveCapacity(finiteScores.count)
                        for i in 0..<maxRerank {
                            if let raw = finiteScores[filtered[i].file] {
                                let norm = (raw - lo) / span
                                boostByFile[filtered[i].file] = norm
                                filtered[i] = CandidateEntry(file: filtered[i].file,
                                                             score: filtered[i].score + norm,
                                                             meta: filtered[i].meta)
                            }
                        }
                        filtered.sort { $0.score > $1.score || ($0.score == $1.score && $0.file < $1.file) }
                        if computeAllKindCounts && !boostByFile.isEmpty {
                            for i in allKindCandidates.indices {
                                if let boost = boostByFile[allKindCandidates[i].file] {
                                    allKindCandidates[i] = CandidateEntry(file: allKindCandidates[i].file,
                                                                          score: allKindCandidates[i].score + boost,
                                                                          meta: allKindCandidates[i].meta)
                                }
                            }
                            countsByKind.removeAll(keepingCapacity: true)
                            strongCountedFiles.removeAll(keepingCapacity: true)
                            let topScore = allKindCandidates.map(\.score).max() ?? 0
                            let floor = Self.strongThreshold(top: topScore, isSmallCorpus: isSmallCorpus)
                            for c in allKindCandidates where c.score >= floor {
                                countsByKind[c.meta.kind, default: 0] += 1
                                strongCountedFiles.insert(c.file)
                            }
                        }
                    }
                }
            }
        }

        let shouldFold = foldDuplicates && usedMeaning && vectorsLoaded && matrix != nil
            && sort == .relevance && !isFilterBrowse && !isCode && !isSmallCorpus
        let poolTarget = shouldFold ? min(filtered.count, max(limit * 3, 60), 120) : 0
        let fetchTarget = shouldFold ? max(limit, poolTarget) : limit

        struct PendingHit {
            let entry: CandidateEntry
            let fileRow: FileRow
            let semantic: SemanticBest?
            let keyword: (Int, WordMatch)?
            var segmentID: Int64
            var segmentRow: SegmentRow
            var focus: Double?
            var needsCodeLineFocus: Bool
            var forceOCRSnippetFrom: Int64?
            var duplicateCount: Int = 0
            var duplicatePaths: [String] = []
            var isFoldedDuplicate: Bool = false
        }

        func dropRejected(_ item: CandidateEntry) {
            totalMatches = max(0, totalMatches - 1)
            if strongCountedFiles.remove(item.file) != nil {
                let prev = countsByKind[item.meta.kind] ?? 0
                if prev > 1 { countsByKind[item.meta.kind] = prev - 1 }
                else { countsByKind.removeValue(forKey: item.meta.kind) }
            }
        }

        var segmentsByID: [Int64: SegmentRow] = [:]
        var pendingAll: [PendingHit] = []
        pendingAll.reserveCapacity(min(fetchTarget, filtered.count))
        let batchSize = min(max(fetchTarget, 40), 500)
        var offset = 0

        while offset < filtered.count, pendingAll.count < fetchTarget {
            let end = min(offset + batchSize, filtered.count)
            let slice = filtered[offset..<end]
            offset = end

            let fileIDList = slice.map { String($0.file) }.joined(separator: ",")
            var filesByID: [Int64: FileRow] = [:]
            try store.db.query("SELECT id, path, kind, mtime, size, info FROM files WHERE id IN (\(fileIDList))") { row in
                var info: [String: String] = [:]
                if let json = row.text(5)?.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] {
                    info = object.compactMapValues { $0 as? String }
                }
                filesByID[row.int(0)] = FileRow(
                    path: row.text(1) ?? "",
                    kind: FileKind(rawValue: row.text(2) ?? "") ?? .doc,
                    modified: row.double(3),
                    size: row.int(4),
                    info: info
                )
            }

            var browsePrimarySegment: [Int64: Int64] = [:]
            if isFilterBrowse {
                try store.db.query("""
                    SELECT file, id, kind, loc, loc_end, excerpt FROM segments
                    WHERE file IN (\(fileIDList))
                    ORDER BY file, CASE WHEN kind = 'name' THEN 1 ELSE 0 END, id
                    """) { row in
                    let fileID = row.int(0)
                    guard browsePrimarySegment[fileID] == nil else { return }
                    let segID = row.int(1)
                    browsePrimarySegment[fileID] = segID
                    segmentsByID[segID] = SegmentRow(
                        kind: SegmentKind(rawValue: row.text(2) ?? "") ?? .name,
                        loc: row.isNull(3) ? nil : row.double(3),
                        locEnd: row.isNull(4) ? nil : row.double(4),
                        excerpt: row.text(5)
                    )
                }
            } else {
                var segmentIDs = Set<Int64>()
                for item in slice {
                    if let semantic = best[item.file] {
                        let id = rowSegment[semantic.row]
                        if segmentsByID[id] == nil { segmentIDs.insert(id) }
                    }
                    if let keyword = wordRank[item.file] {
                        let id = keyword.1.segment
                        if segmentsByID[id] == nil { segmentIDs.insert(id) }
                    }
                }
                if !segmentIDs.isEmpty {
                    let segIDList = segmentIDs.map(String.init).joined(separator: ",")
                    try store.db.query("SELECT id, kind, loc, loc_end, excerpt FROM segments WHERE id IN (\(segIDList))") { row in
                        segmentsByID[row.int(0)] = SegmentRow(
                            kind: SegmentKind(rawValue: row.text(1) ?? "") ?? .name,
                            loc: row.isNull(2) ? nil : row.double(2),
                            locEnd: row.isNull(3) ? nil : row.double(3),
                            excerpt: row.text(4)
                        )
                    }
                }
            }

            // Validate live rows + `pathFilter`, resolve joint `segmentID` & `codePlace`.
            for item in slice {
                guard pendingAll.count < fetchTarget else { break }
                guard let fileRow = filesByID[item.file] else {
                    dropRejected(item)
                    continue
                }
                if let kinds = filter.kinds, !kinds.contains(fileRow.kind) {
                    dropRejected(item)
                    continue
                }
                if !eagerPathFilter && !passesPathFilter(item.file, path: fileRow.path) {
                    dropRejected(item)
                    continue
                }

                let semantic = best[item.file]
                let keyword = wordRank[item.file]
                var chosenID: Int64?
                var forceOCRSnippetFrom: Int64?
                if isFilterBrowse {
                    chosenID = browsePrimarySegment[item.file]
                } else {
                    let semID = semantic.flatMap { rowSegment[$0.row] }
                    let semSeg = semID.flatMap { segmentsByID[$0] }
                    let kwID = keyword?.1.segment
                    let kwSeg = kwID.flatMap { segmentsByID[$0] }

                    if let semID, let semSeg, let kwID, let kwSeg, let semantic, let kwMatch = keyword?.1 {
                        if semID == kwID {
                            chosenID = semID
                        } else if !meaningAdmitted(semantic) {
                            chosenID = kwID
                        } else if kwMatch.segKind == .name {
                            chosenID = semID
                        } else if fileRow.kind == .screenshot && semSeg.kind == .image && kwMatch.segKind == .ocr {
                            chosenID = semID
                            forceOCRSnippetFrom = kwID
                        } else {
                            let kwZ: Double
                            if let scaleStats,
                               let kwRow = segmentToRow[kwID],
                               kwRow >= 0, kwRow < scoreBuffer.count, kwRow < rowModality.count {
                                kwZ = scaleStats.z(score: scoreBuffer[kwRow], modality: rowModality[kwRow])
                            } else {
                                kwZ = -.infinity
                            }
                            let sameLoc: Bool = {
                                guard let sLoc = semSeg.loc, let kLoc = kwSeg.loc, sLoc.isFinite, kLoc.isFinite else {
                                    return false
                                }
                                return sLoc == kLoc
                            }()
                            let strongLexical = kwMatch.matchedAllInOneSegment || !parsed.phrases.isEmpty
                            let preferKeyword = lookup
                                || sameLoc
                                || (kwZ.isFinite && (semantic.z - kwZ) <= 0.75 && strongLexical)
                            chosenID = preferKeyword ? kwID : semID
                        }
                    } else if let semID, semSeg != nil {
                        chosenID = semID
                    } else if let kwID, kwSeg != nil {
                        chosenID = kwID
                    }
                }
                guard var segmentID = chosenID, var segmentRow = segmentsByID[segmentID] else {
                    dropRejected(item)
                    continue
                }

                var focus: Double?
                var needsCodeLineFocus = false
                if isCode && !isFilterBrowse {
                    let rank = pendingAll.count
                    let placed = try codeFindDefinition(
                        file: item.file, segment: segmentID, segmentRow: segmentRow,
                        identifier: identifier, identifierPhrase: identifierPhrase,
                        findDefinition: rank < 10, query: searchText,
                        wordsHere: keyword?.1.segment == segmentID || identifier != nil,
                        defCache: defCache, defCheckedFiles: defCheckedFiles
                    )
                    if placed.segment != segmentID {
                        segmentID = placed.segment
                        if let cached = segmentsByID[segmentID] {
                            segmentRow = cached
                        } else {
                            var fetched: SegmentRow?
                            try store.db.query("SELECT kind, loc, loc_end, excerpt FROM segments WHERE id = ?",
                                               [.int(segmentID)]) { row in
                                fetched = SegmentRow(
                                    kind: SegmentKind(rawValue: row.text(0) ?? "") ?? .name,
                                    loc: row.isNull(1) ? nil : row.double(1),
                                    locEnd: row.isNull(2) ? nil : row.double(2),
                                    excerpt: row.text(3)
                                )
                            }
                            guard let fetched else {
                                dropRejected(item)
                                continue
                            }
                            segmentRow = fetched
                            segmentsByID[segmentID] = fetched
                        }
                    }
                    focus = placed.focus
                    needsCodeLineFocus = placed.needsLineFocus
                }

                pendingAll.append(PendingHit(entry: item, fileRow: fileRow, semantic: semantic, keyword: keyword,
                                             segmentID: segmentID, segmentRow: segmentRow, focus: focus,
                                             needsCodeLineFocus: needsCodeLineFocus,
                                             forceOCRSnippetFrom: forceOCRSnippetFrom))
            }
        }

        // MMR near-duplicate / burst-photo folding AFTER live `filesByID` & `pathFilter` validation.
        if shouldFold, let activeMatrix = matrix, pendingAll.count > 1 {
            let poolCount = min(pendingAll.count, poolTarget)
            var reps: [(index: Int, normVec: [Float])] = []
            var primary: [PendingHit] = []
            var folded: [PendingHit] = []
            primary.reserveCapacity(poolCount)

            for i in 0..<poolCount {
                let cand = pendingAll[i]
                let candKind = cand.fileRow.kind
                let eligible = candKind == .image || candKind == .screenshot || candKind == .doc || candKind == .pdf
                var candNorm: [Float]?
                if eligible, let sem = cand.semantic, meaningAdmitted(sem),
                   sem.row >= 0, sem.row < rowFile.count {
                    candNorm = Vectors.l2Normalized(
                        Vectors.floatVector(fromHalf: activeMatrix.halves + sem.row * Vectors.dimension)
                    )
                }
                var matchedRep = false
                if let vec = candNorm {
                    for rep in reps {
                        let repHit = primary[rep.index]
                        let repKind = repHit.fileRow.kind
                        let isVisualPair = (repKind == candKind) && (candKind == .image || candKind == .screenshot)
                        let isDocPair = (repKind == .doc || repKind == .pdf) && (candKind == .doc || candKind == .pdf)
                        guard isVisualPair || isDocPair else { continue }
                        var dot = 0.0
                        for d in 0..<Vectors.dimension {
                            dot += Double(rep.normVec[d]) * Double(vec[d])
                        }
                        let isDup: Bool
                        if isVisualPair {
                            if dot >= 0.94 {
                                isDup = true
                            } else if dot >= 0.90,
                                      repHit.fileRow.modified > 0, cand.fileRow.modified > 0,
                                      repHit.fileRow.modified.isFinite, cand.fileRow.modified.isFinite,
                                      abs(repHit.fileRow.modified - cand.fileRow.modified) <= 300.0 {
                                isDup = true
                            } else {
                                isDup = false
                            }
                        } else {
                            isDup = dot >= 0.97
                        }
                        if isDup {
                            primary[rep.index].duplicateCount += 1
                            primary[rep.index].duplicatePaths.append(cand.fileRow.path)
                            var dupCand = cand
                            dupCand.isFoldedDuplicate = true
                            folded.append(dupCand)
                            matchedRep = true
                            break
                        }
                    }
                }
                if !matchedRep {
                    if let vec = candNorm {
                        reps.append((primary.count, vec))
                    }
                    primary.append(cand)
                }
            }
            if !folded.isEmpty {
                var reordered: [PendingHit] = []
                reordered.reserveCapacity(pendingAll.count)
                reordered.append(contentsOf: primary)
                if poolCount < pendingAll.count {
                    reordered.append(contentsOf: pendingAll[poolCount...])
                }
                reordered.append(contentsOf: folded)
                pendingAll = reordered
            }
        }

        var finalPending = pendingAll.count > limit ? Array(pendingAll.prefix(limit)) : pendingAll

        // Batch-fetch FTS texts for code line focus (eliminates N+1 `text(ofSegment:)` queries).
        if isCode {
            let codeFocusSegs = Set(finalPending.filter(\.needsCodeLineFocus).map(\.segmentID))
            if !codeFocusSegs.isEmpty {
                let segList = codeFocusSegs.map(String.init).joined(separator: ",")
                var textsBySeg: [Int64: String] = [:]
                try store.db.query("SELECT rowid, coalesce(original, body) FROM fts WHERE rowid IN (\(segList))") { row in
                    if let t = row.text(1) { textsBySeg[row.int(0)] = t }
                }
                let trimmedName = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "()", with: "")
                let focusWords = identifier == nil ? terms : [trimmedName.lowercased()]
                for idx in finalPending.indices where finalPending[idx].needsCodeLineFocus {
                    if let loc = finalPending[idx].segmentRow.loc, loc.isFinite,
                       let text = textsBySeg[finalPending[idx].segmentID] {
                        finalPending[idx].focus = CodeLookup.firstLine(with: focusWords, in: text, first: Int(loc))
                            .map(Double.init)
                    }
                }
            }
        }

        // Deferred FTS5 snippet hydration: run `snippet(fts, ...)` ONLY for the final returned hits, including
        // textual chosen semantic segments and `extra`-only fallback hydration via `coalesce(original, body)`.
        var deferredSnippets: [Int64: (ftsSnippet: String?, sourceText: String?)] = [:]
        let activeOrQuery = snippetOrQuery ?? (patterns.isEmpty ? nil : patterns.joined(separator: " OR "))
        if let activeOrQuery, !finalPending.isEmpty {
            var snippetSegIDs = Set<Int64>()
            for item in finalPending {
                if let ocrID = item.forceOCRSnippetFrom {
                    snippetSegIDs.insert(ocrID)
                }
                if let match = item.keyword?.1 {
                    if match.segment == item.segmentID {
                        snippetSegIDs.insert(match.segment)
                    } else if item.segmentRow.excerpt == nil, item.segmentRow.loc == nil,
                              segmentsByID[match.segment]?.kind != .name {
                        snippetSegIDs.insert(match.segment)
                    }
                }
                if Self.isTextualSegment(item.segmentRow.kind) {
                    snippetSegIDs.insert(item.segmentID)
                }
            }
            if !snippetSegIDs.isEmpty {
                let segList = snippetSegIDs.map(String.init).joined(separator: ",")
                try store.db.query("""
                    WITH sn AS (
                        SELECT rowid, snippet(fts, 1, '«', '»', '…', 12) AS snip, original, body
                        FROM fts
                        WHERE fts MATCH ? AND rowid IN (\(segList))
                    )
                    SELECT rowid, snip,
                           CASE WHEN original IS NOT NULL OR coalesce(instr(snip, '«'), 0) = 0
                                THEN coalesce(original, body) END
                    FROM sn
                    """, [.text(activeOrQuery)]) { row in
                    deferredSnippets[row.int(0)] = (row.text(1), row.text(2))
                }
            }
        }

        let highlightTerms = snippetTerms.isEmpty ? terms : snippetTerms
        func resolveSnippet(for segID: Int64) -> String? {
            guard let pair = deferredSnippets[segID] else { return nil }
            // Text that normalizing changed (or where `body` had no `«»` because the match hit `extra`) is quoted
            // as it's written with relaxed subword/Arabic/unspaced fallback so synthetic `extra` tokens never leak.
            return pair.sourceText.flatMap {
                SearchText.snippet($0, terms: highlightTerms, prefixTerms: prefixTerms, relaxedFallback: true)
            } ?? pair.ftsSnippet
        }

        var hits: [SearchHit] = []
        hits.reserveCapacity(finalPending.count)
        for item in finalPending {
            var snippet: String?
            if let ocrID = item.forceOCRSnippetFrom,
               let text = resolveSnippet(for: ocrID), text.contains("«") {
                snippet = excerpt(text, limit: 400)
            }
            if snippet == nil, let text = resolveSnippet(for: item.segmentID), text.contains("«") {
                snippet = excerpt(text, limit: 400)
            }
            if snippet == nil, item.segmentRow.excerpt == nil, item.segmentRow.loc == nil,
               let match = item.keyword?.1, segmentsByID[match.segment]?.kind != .name,
               let text = resolveSnippet(for: match.segment), text.contains("«") {
                snippet = excerpt(text, limit: 400)
            }
            hits.append(SearchHit(
                path: item.fileRow.path,
                kind: item.fileRow.kind,
                score: item.entry.score,
                z: item.semantic?.z,
                cosine: item.semantic?.cosine,
                keywordRank: item.keyword?.0,
                segment: item.segmentRow.kind,
                segmentID: item.segmentID,
                loc: item.segmentRow.loc,
                locEnd: item.segmentRow.locEnd,
                excerpt: snippet ?? item.segmentRow.excerpt,
                modified: item.fileRow.modified,
                size: item.fileRow.size,
                info: item.fileRow.info,
                focus: item.focus,
                duplicateCount: item.duplicateCount,
                duplicatePaths: item.duplicatePaths
            ))
        }

        let strong: Int
        if sort == .relevance && !isFilterBrowse {
            if let top = hits.first?.score {
                let threshold = Self.strongThreshold(top: top, isSmallCorpus: isSmallCorpus)
                strong = max(1, finalPending.prefix { !$0.isFoldedDuplicate && $0.entry.score >= threshold }.count)
            } else {
                strong = 0
            }
        } else {
            strong = hits.count
        }
        return SearchResponse(hits: hits, strongCount: strong, totalMatches: totalMatches,
                              countsByKind: countsByKind, parsedQuery: parsed, usedMeaning: usedMeaning)
    }

    // MARK: FTS5 Helpers

    private static func isTextualSegment(_ kind: SegmentKind) -> Bool {
        switch kind {
        case .page, .chunk, .ocr, .lines, .cells: true
        case .name, .image, .pageImage, .audio, .frame: false
        }
    }

    private static func escapeFTSToken(_ token: String) -> String {
        token.replacingOccurrences(of: "\"", with: "\"\"")
    }

    /// Builds an FTS5 pattern for a single normalized term, expanding unspaced CJK/Japanese/Thai terms of >= 3
    /// `Character`s into adjacent bigram phrases and Arabic terms with multiple variants into OR groups.
    /// Returns `isSimple: true` only for bare `"token"`/`"token"*` patterns safe inside `NEAR(...)`.
    private static func sqlPattern(for term: String, prefix: Bool) -> (sql: String, isSimple: Bool) {
        let escaped = escapeFTSToken(term)
        let suffix = prefix ? "*" : ""
        let exact = "\"\(escaped)\"\(suffix)"

        if term.count >= 3, term.unicodeScalars.contains(where: { Script.isUnspaced($0.value) }) {
            let bigrams = SearchText.unspacedBigrams(term)
            if bigrams.count >= 2 {
                let phrase = bigrams.map(escapeFTSToken).joined(separator: " ")
                return ("(\(exact) OR \"\(phrase)\"\(suffix))", false)
            }
        }

        if term.unicodeScalars.contains(where: { Script.arabic.contains($0.value) }) {
            let variants = SearchText.arabicQueryVariants(term)
            if variants.count > 1 {
                let expr = variants.map { "\"\(escapeFTSToken($0))\"\(suffix)" }.joined(separator: " OR ")
                return ("(\(expr))", false)
            }
        }

        return (exact, true)
    }

    /// Builds an FTS5 query expression for a quoted phrase preserving internal stopwords.
    /// Single unspaced CJK/Japanese/Thai runs of >= 3 `Character`s match either exact `body` or adjacent `extra` bigrams.
    private static func phraseSQLPattern(for phrase: String) -> String? {
        let tokens = ParsedQuery.phraseTokens(phrase)
        guard !tokens.isEmpty else { return nil }
        let exactBody = tokens.map(escapeFTSToken).joined(separator: " ")
        if tokens.count == 1, tokens[0].count >= 3,
           tokens[0].unicodeScalars.contains(where: { Script.isUnspaced($0.value) }) {
            let bigrams = SearchText.unspacedBigrams(tokens[0])
            if bigrams.count >= 2 {
                let bigramBody = bigrams.map(escapeFTSToken).joined(separator: " ")
                return "(\"\(exactBody)\" OR \"\(bigramBody)\")"
            }
        }
        return "\"\(exactBody)\""
    }

    private func collectExcludedFiles(terms: [String], phrases: [String]) throws -> Set<Int64> {
        var clauses: [String] = []
        clauses.reserveCapacity(terms.count + phrases.count)
        for term in terms {
            clauses.append(Self.sqlPattern(for: term, prefix: SearchText.inflects(term)).sql)
        }
        for phrase in phrases {
            if let pat = Self.phraseSQLPattern(for: phrase) {
                clauses.append(pat)
            }
        }
        guard !clauses.isEmpty else { return [] }
        var excluded = Set<Int64>()
        let chunkSize = 25
        var offset = 0
        while offset < clauses.count {
            let end = min(offset + chunkSize, clauses.count)
            let matchExpr = clauses[offset..<end].joined(separator: " OR ")
            try store.db.query("""
                SELECT DISTINCT s.file FROM fts JOIN segments s ON s.id = fts.rowid WHERE fts MATCH ?
                """, [.text(matchExpr)]) { row in
                excluded.insert(row.int(0))
            }
            offset = end
        }
        return excluded
    }

    private static func pathTokens(for text: String, includeSubwords: Bool) -> Set<String> {
        let norm = SearchText.normalized(text).lowercased()
        var tokens = Set<String>()
        for part in norm.components(separatedBy: CharacterSet.alphanumerics.inverted) where !part.isEmpty {
            tokens.insert(part)
        }
        if includeSubwords {
            let extra = SearchText.ftsExtra(for: text, isCode: true)
            if !extra.isEmpty {
                for part in extra.split(separator: " ") {
                    tokens.insert(String(part))
                }
            }
        }
        return tokens
    }

    private static func matchesPathToken(_ term: String, tokens: Set<String>, rawLower: String,
                                         allowPrefix: Bool) -> Bool {
        if term.unicodeScalars.contains(where: { Script.isUnspaced($0.value) }) {
            return rawLower.contains(term)
        }
        let variants = term.unicodeScalars.contains(where: { Script.arabic.contains($0.value) })
            ? SearchText.arabicQueryVariants(term)
            : [term]
        for variant in variants {
            if tokens.contains(variant) { return true }
            if allowPrefix, tokens.contains(where: { $0.hasPrefix(variant) }) { return true }
        }
        return false
    }

    private static func filenameFolderAffinity(path: String, terms: [String], prefixTerms: Set<String>) -> Double {
        guard !terms.isEmpty else { return 0.0 }
        let normPath = SearchFilter.normalizedSlashPath(path)
        let dirPart: String
        let filePart: String
        if let slash = normPath.lastIndex(of: "/") {
            dirPart = String(normPath[..<slash])
            let after = normPath.index(after: slash)
            filePart = after < normPath.endIndex ? String(normPath[after...]) : ""
        } else {
            dirPart = ""
            filePart = normPath
        }
        let nameTokens = pathTokens(for: filePart, includeSubwords: true)
        let dirTokens = dirPart.isEmpty ? Set<String>() : pathTokens(for: dirPart, includeSubwords: true)
        let nameLower = SearchText.normalized(filePart).lowercased()
        let dirLower = dirPart.isEmpty ? "" : SearchText.normalized(dirPart).lowercased()
        var nameHits = 0
        var dirHits = 0
        for term in terms {
            let allowPrefix = prefixTerms.contains(term) || SearchText.inflects(term)
            if matchesPathToken(term, tokens: nameTokens, rawLower: nameLower, allowPrefix: allowPrefix) {
                nameHits += 1
            }
            if !dirPart.isEmpty && matchesPathToken(term, tokens: dirTokens, rawLower: dirLower, allowPrefix: allowPrefix) {
                dirHits += 1
            }
        }
        let total = Double(terms.count)
        return 0.55 * (Double(nameHits) / total) + 0.25 * (Double(dirHits) / total)
    }

    /// Checks which patterns in `candidates` exist in `{name body}` (or all columns when `inNameOrBodyOnly` is false)
    /// using a single `UNION ALL` query.
    private func indexedPatternIndices(_ candidates: [String], inNameOrBodyOnly: Bool = true) throws -> Set<Int> {
        guard !candidates.isEmpty else { return [] }
        if candidates.count == 1 {
            return try isIndexed(candidates[0], inNameOrBodyOnly: inNameOrBodyOnly) ? [0] : []
        }
        var found = Set<Int>()
        // Keep SQL compact for very long queries.
        let chunkSize = 20
        var offset = 0
        while offset < candidates.count {
            let end = min(offset + chunkSize, candidates.count)
            let chunk = Array(candidates[offset..<end]).map { inNameOrBodyOnly ? "{name body} : \($0)" : $0 }
            let sql = chunk.indices.map { i in
                "SELECT \(offset + i) WHERE EXISTS(SELECT 1 FROM fts WHERE fts MATCH ?)"
            }.joined(separator: " UNION ALL ")
            try store.db.query(sql, chunk.map { .text($0) }) { row in
                found.insert(Int(row.int(0)))
            }
            offset = end
        }
        return found
    }

    /// Runs AND-first (for multi-term queries) followed by OR-backfill, deduplicating per file inside SQLite via a
    /// MATERIALIZED CTE so a single huge file can never flood the FTS limit.
    private func collectFTSMatches(
        patterns: [String],
        kinds: Set<FileKind>?,
        cap: Int,
        words: inout [WordMatch],
        wordIndexByFile: inout [Int64: Int],
        seenFiles: inout Set<Int64>,
        coverageCount: inout [Int64: Int],
        orOnlyFiles: inout [Int64]
    ) throws -> Int {
        let sortedKinds = kinds.map { $0.map(\.rawValue).sorted() }
        let kindSQL = sortedKinds.map { list in
            " AND f.kind IN (" + list.map { _ in "?" }.joined(separator: ",") + ")"
        } ?? ""
        let sql = """
            WITH m AS MATERIALIZED (
                SELECT s.file AS file, s.id AS id, s.kind AS kind, bm25(fts, 3.0, 1.0, 0.5, 0.0) AS r
                FROM fts
                JOIN segments s ON s.id = fts.rowid
                JOIN files f ON f.id = s.file
                WHERE fts MATCH ?\(kindSQL)
            )
            SELECT file, id, kind, MIN(r) AS best
            FROM m
            GROUP BY file
            ORDER BY best
            LIMIT ?
            """

        func run(match: String, limit: Int) throws -> [(file: Int64, segment: Int64, segKind: SegmentKind, bm25: Double)] {
            var values: [SQLValue] = [.text(match)]
            if let sortedKinds { values.append(contentsOf: sortedKinds.map { .text($0) }) }
            values.append(.int(Int64(limit)))
            var rows: [(Int64, Int64, SegmentKind, Double)] = []
            try store.db.query(sql, values) { row in
                let rawBM25 = row.double(3)
                rows.append((
                    row.int(0),
                    row.int(1),
                    SegmentKind(rawValue: row.text(2) ?? "") ?? .name,
                    rawBM25.isFinite ? rawBM25 : 0.0
                ))
            }
            return rows
        }

        func upsertWord(file: Int64, segment: Int64, segKind: SegmentKind, bm25: Double, matchedAll: Bool) {
            if let idx = wordIndexByFile[file] {
                let prev = words[idx]
                let upgrade = (matchedAll && !prev.matchedAllInOneSegment)
                    || (matchedAll == prev.matchedAllInOneSegment && bm25 < prev.bm25)
                if upgrade {
                    words[idx] = WordMatch(file: file, segment: segment, bm25: bm25, segKind: segKind,
                                           matchedAllInOneSegment: matchedAll)
                }
            } else {
                wordIndexByFile[file] = words.count
                words.append(WordMatch(file: file, segment: segment, bm25: bm25, segKind: segKind,
                                       matchedAllInOneSegment: matchedAll))
            }
        }

        var passSeen = Set<Int64>()
        if patterns.count > 1 {
            let andRows = try run(match: patterns.joined(separator: " AND "), limit: cap)
            for (file, segment, segKind, bm25) in andRows {
                passSeen.insert(file)
                seenFiles.insert(file)
                upsertWord(file: file, segment: segment, segKind: segKind, bm25: bm25, matchedAll: true)
                coverageCount[file] = max(coverageCount[file] ?? 0, patterns.count)
            }
        }

        if passSeen.count < cap {
            let orLimit = min(200, cap + passSeen.count)
            let orRows = try run(match: patterns.joined(separator: " OR "), limit: orLimit)
            let singleTerm = patterns.count == 1
            for (file, segment, segKind, bm25) in orRows {
                guard passSeen.count < cap else { break }
                passSeen.insert(file)
                if seenFiles.insert(file).inserted {
                    upsertWord(file: file, segment: segment, segKind: segKind, bm25: bm25, matchedAll: singleTerm)
                    if singleTerm {
                        coverageCount[file] = 1
                    } else {
                        orOnlyFiles.append(file)
                    }
                } else {
                    upsertWord(file: file, segment: segment, segKind: segKind, bm25: bm25, matchedAll: singleTerm)
                }
            }
        }
        return passSeen.count
    }

    private func populateCoverage(patterns: [String], files: [Int64], into coverageCount: inout [Int64: Int]) throws {
        guard !files.isEmpty else { return }
        let fileList = files.map(String.init).joined(separator: ",")
        if patterns.count <= 20 {
            let sql = patterns.indices.map { idx in
                "SELECT DISTINCT s.file, \(idx) FROM fts JOIN segments s ON s.id = fts.rowid WHERE fts MATCH ? AND s.file IN (\(fileList))"
            }.joined(separator: " UNION ALL ")
            try store.db.query(sql, patterns.map { .text($0) }) { row in
                coverageCount[row.int(0), default: 0] += 1
            }
        } else {
            for pattern in patterns {
                try store.db.query("""
                    SELECT DISTINCT s.file FROM fts JOIN segments s ON s.id = fts.rowid
                    WHERE fts MATCH ? AND s.file IN (\(fileList))
                    """, [.text(pattern)]) { row in
                    coverageCount[row.int(0), default: 0] += 1
                }
            }
        }
    }

    /// Code: finds the stretch that defines `identifier` (stopping as soon as a strength-2 definition is found),
    /// reusing `defCache`/`defCheckedFiles` when populated, or signals whether batch line-focus lookup is needed.
    private func codeFindDefinition(
        file: Int64,
        segment: Int64,
        segmentRow: SegmentRow,
        identifier: [String]?,
        identifierPhrase: String?,
        findDefinition: Bool,
        query: String,
        wordsHere: Bool,
        defCache: [Int64: (segment: Int64, line: Int, strength: Int)],
        defCheckedFiles: Set<Int64>
    ) throws -> (segment: Int64, focus: Double?, needsLineFocus: Bool) {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "()", with: "")
        if findDefinition, let identifier {
            if let cached = defCache[file] {
                return (cached.segment, Double(cached.line), false)
            }
            if !defCheckedFiles.contains(file) {
                let matchPhrase = identifierPhrase ?? CodeLookup.phrase(identifier)
                var best: (segment: Int64, line: Int, strength: Int)?
                try store.db.queryStopping("""
                    SELECT s.id, s.loc, coalesce(fts.original, fts.body) FROM fts JOIN segments s ON s.id = fts.rowid
                    WHERE fts MATCH ? AND s.file = ? AND s.kind = 'lines' AND s.loc IS NOT NULL
                    ORDER BY s.loc LIMIT 300
                    """, [.text(matchPhrase), .int(file)]) { row in
                    let rawLoc = row.double(1)
                    guard rawLoc.isFinite, let text = row.text(2),
                          let found = CodeLookup.definition(of: name, in: text, first: Int(rawLoc)) else { return true }
                    if found.strength > (best?.strength ?? 0) { best = (row.int(0), found.line, found.strength) }
                    return (best?.strength ?? 0) < 2
                }
                if let best { return (best.segment, Double(best.line), false) }
            }
        }
        guard wordsHere || identifier != nil else { return (segment, nil, false) }
        // Only `.lines` segments store 1-based line numbers in `loc`; `.cells` notebooks store cell numbers and
        // `.name` segments have no line numbers.
        let needsLineFocus = segmentRow.kind == .lines && segmentRow.loc != nil
        return (segment, nil, needsLineFocus)
    }

    // MARK: File Lookup Helpers

    private func resolveFile(path: String) throws -> (id: Int64, path: String, kind: FileKind)? {
        var candidates = [path]
        let norm = FolderSelection.normalizedPath(path)
        if !candidates.contains(norm) { candidates.append(norm) }
        let real = FolderSelection.normalizedPath(FolderSelection.realPath(norm))
        if !candidates.contains(real) { candidates.append(real) }
        for candidate in candidates {
            var found: (Int64, String, FileKind)?
            try store.db.query("SELECT id, path, kind FROM files WHERE path = ? LIMIT 1", [.text(candidate)]) { row in
                found = (row.int(0), row.text(1) ?? candidate, FileKind(rawValue: row.text(2) ?? "") ?? .doc)
            }
            if let found { return found }
        }
        #if os(Windows)
        let asciiLower = Self.asciiLowercased(SearchFilter.normalizedSlashPath(norm))
        var foundWin: (Int64, String, FileKind)?
        try store.db.query("""
            SELECT id, path, kind FROM files WHERE LOWER(replace(path, '\\', '/')) = ? LIMIT 1
            """, [.text(asciiLower)]) { row in
            foundWin = (row.int(0), row.text(1) ?? path, FileKind(rawValue: row.text(2) ?? "") ?? .doc)
        }
        return foundWin
        #else
        return nil
        #endif
    }

    private static func asciiLowercased(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(s.unicodeScalars.count)
        for scalar in s.unicodeScalars {
            if scalar.value >= 65 && scalar.value <= 90 {
                out.append(Unicode.Scalar(scalar.value + 32)!)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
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

    // MARK: Scoring & Standardization

    /// Codes and IDs ("K7Q2LM", "TRX50") and long numbers ("4815162342": an order, a phone number) mean nothing to an
    /// embedding but everything to keyword search: a query made of them weighs words double and meaning half. Numbers
    /// count since 2026-10-09, when text of digits lost its vectors (`SearchText.hasWords`): a number in a data dump fell
    /// below unrelated meaning matches.
    static func isLookup(_ terms: [String]) -> Bool {
        !terms.isEmpty && terms.allSatisfy {
            $0.contains(where: \.isNumber) && ($0.contains(where: \.isLetter) || $0.count >= 4)
        }
    }

    /// How many of `hits` (best first) are strong: scoring at least `ratio` × the top hit. The rest pass the gates but
    /// trail far behind, and the app folds them under "weaker matches". On both evals (2026-10-07), 0.5 cut the list
    /// from 26.2 to 5.7 results per query and never folded an expected answer.
    public static func strongCount(_ hits: [SearchHit], ratio: Double = 0.5) -> Int {
        guard let top = hits.first?.score, top > 0 else { return hits.count }
        return hits.prefix { $0.score >= top * ratio }.count
    }

    /// Bounded relevance cutoff used consistently by `countsByKind` and `finalizeCandidates`, capping `top * ratio`
    /// at `4.0` so outlier scores (e.g. `z = 12`) do not fold strong matches while keeping at least the top hit.
    public static func strongThreshold(top: Double, ratio: Double = 0.5, isSmallCorpus: Bool = false) -> Double {
        _ = isSmallCorpus
        guard top > 0, top.isFinite else { return -.infinity }
        return min(top, min(top * ratio, 4.0))
    }

    /// Semantic score contribution: raw top-1 `z` plus top-3 segment corroboration minus EV penalty (multi-segment
    /// max-order inflation), or cosine tie-break when admitted via `smallCorpusFloor`.
    @inline(__always)
    private static func semanticContribution(_ entry: SemanticBest, isSmallCorpus: Bool, zGate: Double = 2.0) -> Double {
        if isSmallCorpus {
            if entry.cosine >= Self.smallCorpusFloor {
                return max(entry.z, entry.cosine - Self.smallCorpusFloor + 0.01)
            }
            return max(entry.z, 0.0)
        }
        let corrobFloor = max(0.5, zGate * 0.5)
        let bonus2 = entry.z2.isFinite ? max(0.0, entry.z2 - corrobFloor) : 0.0
        let bonus3 = entry.z3.isFinite ? max(0.0, entry.z3 - corrobFloor) : 0.0
        let corrob = min(0.60, 0.15 * bonus2 + 0.08 * bonus3)
        let evPenalty = entry.segCount <= 8 ? 0.0 : min(0.65, 0.18 * log(Double(entry.segCount) / 8.0))
        return max(entry.z + corrob - evPenalty, 0.0)
    }

    /// In-place O(N) average quickselect with median-of-three pivot and 3-way Dutch National Flag partitioning
    /// (O(N) even on duplicate-heavy score arrays such as orthogonal unit vectors).
    private static func quickselect(_ array: inout [Float], count: Int, k: Int) {
        guard count > 1, k >= 0, k < count else { return }
        var lo = 0
        var hi = count - 1
        while lo < hi {
            let mid = lo + ((hi - lo) >> 1)
            let a = array[lo], b = array[mid], c = array[hi]
            let pivot: Float
            if (a <= b && b <= c) || (c <= b && b <= a) {
                pivot = b
            } else if (b <= a && a <= c) || (c <= a && a <= b) {
                pivot = a
            } else {
                pivot = c
            }
            var lt = lo
            var i = lo
            var gt = hi
            while i <= gt {
                let v = array[i]
                if v < pivot {
                    array.swapAt(lt, i)
                    lt += 1
                    i += 1
                } else if v > pivot {
                    array.swapAt(i, gt)
                    gt -= 1
                } else {
                    i += 1
                }
            }
            if k < lt {
                hi = lt - 1
            } else if k > gt {
                lo = gt + 1
            } else {
                return
            }
        }
    }

    /// Exact median of `array[0..<count]` (mutating `array[0..<count]` in place).
    private static func medianInPlace(_ array: inout [Float], count: Int) -> Double {
        guard count > 0 else { return 0.0 }
        let mid = count >> 1
        quickselect(&array, count: count, k: mid)
        let upper = Double(array[mid])
        if count & 1 == 1 { return upper }
        var lower = -Float.infinity
        for i in 0..<mid where array[i] > lower { lower = array[i] }
        return 0.5 * (Double(lower) + upper)
    }

    @inline(__always)
    private static func shrinkLocation(count n: Int, modalityLoc: Double, allLoc: Double) -> Double {
        if n <= 0 { return allLoc }
        if n >= 20 { return modalityLoc }
        let alpha = Double(n) / 20.0
        return alpha * modalityLoc + (1.0 - alpha) * allLoc
    }

    /// Cosine similarity of `query` with every stored vector into reusable `scoreBuffer` (zero per-query heap alloc).
    private func scoreIntoBuffer(_ query: [Float]) {
        let rows = rowFile.count
        if scoreBuffer.count != rows {
            scoreBuffer = [Float](repeating: 0, count: rows)
        }
        guard let matrix, rows > 0 else { return }
        query.withUnsafeBufferPointer { queryBuf in
            scoreBuffer.withUnsafeMutableBufferPointer { scoresBuf in
                #if canImport(Accelerate)
                Vectors.scores(ofHalf: matrix.halves, count: rows, query: queryBuf.baseAddress!,
                               into: scoresBuf.baseAddress!, stagingBlock: matrix.block, stagingRows: matrix.blockRows)
                #else
                Vectors.scores(ofHalf: matrix.halves, count: rows, query: queryBuf.baseAddress!,
                               into: scoresBuf.baseAddress!)
                #endif
            }
        }
    }

    /// Scores `query` against resident vectors and fuses robust median/MAD standardization (falling back cleanly to
    /// exact mean/population-SD when `1.4826 * MAD <= 0.005`) with smooth `< 20` EB shrinkage and top-3 per-file
    /// corroboration tracking.
    private func scoreAndAccumulateBest(
        query: [Float],
        into best: inout [Int64: SemanticBest],
        excludingFile: Int64?,
        kindsRestriction: Set<FileKind>?
    ) -> ScaleStats {
        let count = rowFile.count
        guard count > 0 else {
            return ScaleStats(effectiveScaleCount: 0, loc0: 0, loc1: 0, loc2: 0, loc3: 0, center: 0, deviation: 0.02)
        }
        scoreIntoBuffer(query)

        // Pass 1: accumulate scale-setting and all-finite sums/counts per modality.
        var scaleSums = (0.0, 0.0, 0.0, 0.0)
        var scaleCounts = (0, 0, 0, 0)
        var scaleTotalSum = 0.0
        var scaleTotalCount = 0

        var allSums = (0.0, 0.0, 0.0, 0.0)
        var allCounts = (0, 0, 0, 0)
        var allTotalSum = 0.0
        var allTotalCount = 0

        for row in 0..<count {
            let raw = scoreBuffer[row]
            guard raw.isFinite else { continue }
            let val = Double(raw)
            let m = rowModality[row]
            allTotalSum += val
            allTotalCount += 1
            switch m {
            case .none:  allSums.0 += val; allCounts.0 += 1
            case .text:  allSums.1 += val; allCounts.1 += 1
            case .image: allSums.2 += val; allCounts.2 += 1
            case .audio: allSums.3 += val; allCounts.3 += 1
            }
            if rowSetsScale[row] {
                scaleTotalSum += val
                scaleTotalCount += 1
                switch m {
                case .none:  scaleSums.0 += val; scaleCounts.0 += 1
                case .text:  scaleSums.1 += val; scaleCounts.1 += 1
                case .image: scaleSums.2 += val; scaleCounts.2 += 1
                case .audio: scaleSums.3 += val; scaleCounts.3 += 1
                }
            }
        }

        let useAllForScale = scaleTotalCount < 2
        let effectiveScaleCount = useAllForScale ? allTotalCount : scaleTotalCount
        guard effectiveScaleCount > 0 else {
            return ScaleStats(effectiveScaleCount: 0, loc0: 0, loc1: 0, loc2: 0, loc3: 0, center: 0, deviation: 0.02)
        }
        let chosenSums = useAllForScale ? allSums : scaleSums
        let chosenCounts = useAllForScale ? allCounts : scaleCounts
        let chosenTotalSum = useAllForScale ? allTotalSum : scaleTotalSum

        if scratchBuffer.count < effectiveScaleCount {
            scratchBuffer = [Float](repeating: 0, count: effectiveScaleCount)
        }

        // Compute global and per-modality medians with smooth `< 20` EB shrinkage, then MAD.
        var nWritten = 0
        for row in 0..<count where useAllForScale || rowSetsScale[row] {
            let raw = scoreBuffer[row]
            guard raw.isFinite else { continue }
            scratchBuffer[nWritten] = raw
            nWritten += 1
        }
        let allMed = Self.medianInPlace(&scratchBuffer, count: nWritten)
        var medLocs = (allMed, allMed, allMed, allMed)
        let modCountArr = [chosenCounts.0, chosenCounts.1, chosenCounts.2, chosenCounts.3]
        let modList: [Modality] = [.none, .text, .image, .audio]
        for idx in 0..<4 where modCountArr[idx] > 0 {
            var mWritten = 0
            let target = modList[idx]
            for row in 0..<count where (useAllForScale || rowSetsScale[row]) && rowModality[row] == target {
                let raw = scoreBuffer[row]
                guard raw.isFinite else { continue }
                scratchBuffer[mWritten] = raw
                mWritten += 1
            }
            let modMed = Self.medianInPlace(&scratchBuffer, count: mWritten)
            let shrunk = Self.shrinkLocation(count: mWritten, modalityLoc: modMed, allLoc: allMed)
            switch idx {
            case 0: medLocs.0 = shrunk
            case 1: medLocs.1 = shrunk
            case 2: medLocs.2 = shrunk
            default: medLocs.3 = shrunk
            }
        }

        @inline(__always)
        func locFor(_ mod: Modality, from locs: (Double, Double, Double, Double)) -> Double {
            switch mod {
            case .none: locs.0
            case .text: locs.1
            case .image: locs.2
            case .audio: locs.3
            }
        }

        var dWritten = 0
        for row in 0..<count where useAllForScale || rowSetsScale[row] {
            let raw = scoreBuffer[row]
            guard raw.isFinite else { continue }
            let diff = abs(Double(raw) - locFor(rowModality[row], from: medLocs))
            scratchBuffer[dWritten] = diff.isFinite
                ? Float(min(diff, Double(Float.greatestFiniteMagnitude)))
                : Float.greatestFiniteMagnitude
            dWritten += 1
        }
        let mad = Self.medianInPlace(&scratchBuffer, count: dWritten)
        let madSD = 1.4826 * mad

        let stats: ScaleStats
        if madSD.isFinite && madSD > 0.005 {
            stats = ScaleStats(effectiveScaleCount: effectiveScaleCount,
                               loc0: medLocs.0, loc1: medLocs.1, loc2: medLocs.2, loc3: medLocs.3,
                               center: 0.0, deviation: Double.maximum(madSD, 0.02))
        } else {
            // Exact mean + population SD fallback when MAD is tiny/zero (orthogonal/discrete test corpora).
            let allMean = chosenTotalSum / Double(effectiveScaleCount)
            let m0 = Self.shrinkLocation(count: chosenCounts.0,
                                         modalityLoc: chosenCounts.0 > 0 ? chosenSums.0 / Double(chosenCounts.0) : allMean,
                                         allLoc: allMean)
            let m1 = Self.shrinkLocation(count: chosenCounts.1,
                                         modalityLoc: chosenCounts.1 > 0 ? chosenSums.1 / Double(chosenCounts.1) : allMean,
                                         allLoc: allMean)
            let m2 = Self.shrinkLocation(count: chosenCounts.2,
                                         modalityLoc: chosenCounts.2 > 0 ? chosenSums.2 / Double(chosenCounts.2) : allMean,
                                         allLoc: allMean)
            let m3 = Self.shrinkLocation(count: chosenCounts.3,
                                         modalityLoc: chosenCounts.3 > 0 ? chosenSums.3 / Double(chosenCounts.3) : allMean,
                                         allLoc: allMean)
            let sumCentered = (chosenSums.0 - Double(chosenCounts.0) * m0)
                + (chosenSums.1 - Double(chosenCounts.1) * m1)
                + (chosenSums.2 - Double(chosenCounts.2) * m2)
                + (chosenSums.3 - Double(chosenCounts.3) * m3)
            let mean = sumCentered / Double(effectiveScaleCount)
            let meanLocs = (m0, m1, m2, m3)
            var squares = 0.0
            for row in 0..<count where useAllForScale || rowSetsScale[row] {
                let raw = scoreBuffer[row]
                guard raw.isFinite else { continue }
                let centered = Double(raw) - locFor(rowModality[row], from: meanLocs)
                guard centered.isFinite else { continue }
                let diff = centered - mean
                squares += diff * diff
            }
            let rawDeviation = (squares / Double(effectiveScaleCount)).squareRoot()
            let deviation = rawDeviation.isFinite ? Double.maximum(rawDeviation, 0.02) : 0.02
            stats = ScaleStats(effectiveScaleCount: effectiveScaleCount,
                               loc0: m0, loc1: m1, loc2: m2, loc3: m3,
                               center: mean, deviation: deviation)
        }

        // Pass 3: standardize and reduce to per-file top-3 scores + segment count with single-lookup updates.
        best.reserveCapacity(min(count, max(fileMeta.count, 16)))
        for row in 0..<count {
            let file = rowFile[row]
            if let excludingFile, file == excludingFile { continue }
            if let kindsRestriction, !kindsRestriction.contains(rowFileKind[row]) { continue }
            let raw = scoreBuffer[row]
            guard raw.isFinite else { continue }
            let z = stats.z(score: raw, modality: rowModality[row])
            guard z.isFinite else { continue }
            let cosine = Double(raw)
            if var entry = best[file] {
                entry.segCount += 1
                if z > entry.z {
                    entry.z3 = entry.z2
                    entry.z2 = entry.z
                    entry.z = z
                    entry.cosine = cosine
                    entry.row = row
                } else if z > entry.z2 {
                    entry.z3 = entry.z2
                    entry.z2 = z
                } else if z > entry.z3 {
                    entry.z3 = z
                }
                best[file] = entry
            } else {
                best[file] = SemanticBest(z: z, z2: -.infinity, z3: -.infinity, cosine: cosine, row: row, segCount: 1)
            }
        }
        return stats
    }

    @inline(__always)
    private static func modalityIndex(_ modality: Modality) -> Int {
        switch modality {
        case .none: 0
        case .text: 1
        case .image: 2
        case .audio: 3
        }
    }

    /// Computes per-modality mean scores into a 4-element array indexed by `modalityIndex`, excluding non-finite rows,
    /// applying smooth `< 20` EB shrinkage toward the global mean, and falling back to all finite rows when fewer than
    /// 2 rows are marked `setsScale == true`.
    private static func modalityMeanArray(_ scores: [Float], _ modality: [Modality],
                                          setsScale: [Bool]? = nil) -> (means: [Double], useAllForScale: Bool) {
        var finiteScaleCount = 0
        if let setsScale {
            for row in scores.indices where setsScale[row] && scores[row].isFinite {
                finiteScaleCount += 1
                if finiteScaleCount >= 2 { break }
            }
        }
        let useAllForScale = setsScale == nil || finiteScaleCount < 2

        var sums = [0.0, 0.0, 0.0, 0.0]
        var counts = [0, 0, 0, 0]
        var totalSum = 0.0
        var totalCount = 0
        for row in scores.indices where (useAllForScale || setsScale![row]) && scores[row].isFinite {
            let value = Double(scores[row])
            let idx = modalityIndex(modality[row])
            sums[idx] += value
            counts[idx] += 1
            totalSum += value
            totalCount += 1
        }
        let all = totalCount > 0 ? totalSum / Double(totalCount) : 0.0
        var means = [all, all, all, all]
        for idx in 0..<4 where counts[idx] > 0 {
            let modMean = sums[idx] / Double(counts[idx])
            means[idx] = shrinkLocation(count: counts[idx], modalityLoc: modMean, allLoc: all)
        }
        return (means, useAllForScale)
    }

    /// The z gate needs a corpus to stand out from, and a tiny one can't: with n scale-setting vectors the top z
    /// tops out near √(n−1) under the population deviation, so under 8 vectors a relevant match can't reach the
    /// default 2.0 at all (issue 151 on upstream: three files, cosine 0.73, z 1.41 → []; measured here: n ≤ 5 passes
    /// 0 of 3 relevant queries, n = 8 passes 3 of 3). A group that small admits by an absolute cosine floor instead
    /// — the same 0.600 the image layers call a weak match — and unrelated queries stay out (measured tops
    /// 0.48–0.55 on such corpora, adjacent-domain 0.59).
    static let smallCorpusVectors = 8
    static let smallCorpusFloor = 0.600

    /// This query's meaning scores: each vector's cosine similarity minus the robust location of its modality (text,
    /// image and audio vectors can sit at slightly different levels for the same query), in shared units across all of
    /// them (`1.4826 * MAD` when `> 0.005`, else exact mean and population SD fallback). Small groups (`0 < n < 20`)
    /// smoothly shrink toward the global location.
    ///
    /// The scale comes from the vectors in `setsScale` (all by default): `search` leaves out the later pages/chunks of
    /// long files and excess video/audio windows, which are scored on it without moving it.
    static func meaning(_ scores: [Float], _ modality: [Modality], setsScale: [Bool]? = nil) -> [Double] {
        let count = scores.count
        guard count > 0 else { return [] }
        var finiteScaleCount = 0
        if let setsScale {
            for row in 0..<count where setsScale[row] && scores[row].isFinite {
                finiteScaleCount += 1
                if finiteScaleCount >= 2 { break }
            }
        }
        let useAllForScale = setsScale == nil || finiteScaleCount < 2

        var scratch = [Float]()
        scratch.reserveCapacity(count)
        for row in 0..<count where (useAllForScale || setsScale![row]) && scores[row].isFinite {
            scratch.append(scores[row])
        }
        let effScaleCount = scratch.count
        var out = [Double](repeating: -.infinity, count: count)
        guard effScaleCount > 0 else { return out }

        let allMed = medianInPlace(&scratch, count: effScaleCount)
        var medLocs = [allMed, allMed, allMed, allMed]
        for idx in 0..<4 {
            var mCount = 0
            for row in 0..<count where (useAllForScale || setsScale![row]) && scores[row].isFinite && modalityIndex(modality[row]) == idx {
                scratch[mCount] = scores[row]
                mCount += 1
            }
            if mCount > 0 {
                let modMed = medianInPlace(&scratch, count: mCount)
                medLocs[idx] = shrinkLocation(count: mCount, modalityLoc: modMed, allLoc: allMed)
            }
        }
        var dCount = 0
        for row in 0..<count where (useAllForScale || setsScale![row]) && scores[row].isFinite {
            let diff = abs(Double(scores[row]) - medLocs[modalityIndex(modality[row])])
            scratch[dCount] = diff.isFinite
                ? Float(min(diff, Double(Float.greatestFiniteMagnitude)))
                : Float.greatestFiniteMagnitude
            dCount += 1
        }
        let madSD = 1.4826 * medianInPlace(&scratch, count: dCount)

        if madSD.isFinite && madSD > 0.005 {
            let deviation = Double.maximum(madSD, 0.02)
            for row in 0..<count {
                let raw = scores[row]
                guard raw.isFinite else { continue }
                let centered = Double(raw) - medLocs[modalityIndex(modality[row])]
                guard centered.isFinite else { continue }
                let z = centered / deviation
                out[row] = z.isFinite ? z : -.infinity
            }
            return out
        }

        let (means, _) = modalityMeanArray(scores, modality, setsScale: setsScale)
        var scaleCount = 0
        var sum = 0.0
        for row in 0..<count {
            let raw = scores[row]
            guard raw.isFinite else { continue }
            let centered = Double(raw) - means[modalityIndex(modality[row])]
            guard centered.isFinite else { continue }
            out[row] = centered
            if useAllForScale || setsScale![row] {
                scaleCount += 1
                sum += centered
            }
        }
        let mean = scaleCount > 0 ? sum / Double(scaleCount) : 0.0
        var squares = 0.0
        for row in 0..<count where (useAllForScale || setsScale![row]) && out[row].isFinite {
            let diff = out[row] - mean
            squares += diff * diff
        }
        let rawDeviation = scaleCount > 0 ? (squares / Double(scaleCount)).squareRoot() : 0.02
        let deviation = rawDeviation.isFinite ? Double.maximum(rawDeviation, 0.02) : 0.02
        for row in 0..<count where out[row].isFinite {
            let z = (out[row] - mean) / deviation
            out[row] = z.isFinite ? z : -.infinity
        }
        return out
    }

    /// The average score of each modality for this query, smoothly shrunk toward the global average for `0 < n < 20`.
    static func modalityMeans(_ scores: [Float], _ modality: [Modality], setsScale: [Bool]? = nil) -> [Modality: Double] {
        let (means, _) = modalityMeanArray(scores, modality, setsScale: setsScale)
        var out: [Modality: Double] = [:]
        for m in Modality.allCases { out[m] = means[modalityIndex(m)] }
        return out
    }

    /// The text of a page, a document's passage or a screenshot's OCR, as it's written: the preview shows the part of a
    /// document that matched.
    public func text(ofSegment id: Int64) throws -> String? {
        var text: String?
        try store.db.query("SELECT coalesce(original, body) FROM fts WHERE rowid = ?", [.int(id)]) { text = $0.text(0) }
        return text
    }

    /// Grammar stopwords shared by main and code search.
    private static let baseStopwords: Set<String> = [
        "a", "an", "the", "of", "in", "on", "at", "to", "for", "with", "and", "or", "my", "me", "that", "this",
        "these", "those", "from", "about", "where", "what", "which", "who", "when", "is", "was", "are", "were", "be",
        "it", "its", "some", "any",
        // Bengali and Arabic (normalized, as `terms` sees them)
        "এবং", "ও", "এই", "সেই", "একটি", "আমার", "থেকে", "জন্য", "সাথে", "মধ্যে", "কোথায়", "কোন", "কী", "কি", "যে",
        "في", "من", "على", "الى", "عن", "مع", "هذا", "هذه", "ذلك", "التي", "الذي", "اين", "ما",
    ]

    /// Media/kind words dropped in the main index (they describe what kind of file to look for, not its text), but kept
    /// in code search where "pdf", "image", "file", "video", "find", and "show" are real identifiers and concepts.
    private static let mediaStopwords: Set<String> = [
        "find", "show", "file", "files", "photo", "photos", "picture", "image", "images",
        "screenshot", "screenshots", "video", "videos", "pdf", "pdfs", "audio", "document", "documents", "recording",
        "ছবি", "স্ক্রিনশট", "ভিডিও", "ফাইল", "পিডিএফ",
        "صورة", "صور", "لقطة", "شاشة", "فيديو", "ملف", "مستند",
    ]

    /// (The Windows and Linux app's previews keep the same list in shell/ui/results.js.)
    static let stopwords: Set<String> = baseStopwords.union(mediaStopwords)
    static let codeStopwords: Set<String> = baseStopwords

    /// The content words of a query, normalized as keyword search keeps its text (`SearchText`). Kind words
    /// ("screenshot", "video") and stopwords are dropped in main search (`isCode == false`): they describe what to
    /// look for, not what's in it. Words of two scalars or more count (plus 1-scalar unspaced CJK/Japanese/Thai words
    /// like "猫"); a Bengali letter with its vowel sign ("মা") is two.
    public static func terms(_ text: String, isCode: Bool = false) -> [String] {
        let stops = isCode ? codeStopwords : stopwords
        var seen = Set<String>()
        return SearchText.normalized(text).lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { word in
                (word.unicodeScalars.count >= 2 || word.unicodeScalars.contains { Script.isUnspaced($0.value) })
                    && SearchText.hasBaseScalar(word)
                    && !stops.contains(word)
                    && seen.insert(word).inserted
            }
    }

    /// FTS5 patterns for the query's words: quoted, and as prefixes for the last word while it's being typed and for
    /// words of languages that attach endings (`SearchText.inflects`). `search` makes a word that's in no file a
    /// prefix too.
    static func patterns(_ terms: [String], prefixLast: Bool) -> [String] {
        terms.enumerated().map { index, term in
            let prefix = (prefixLast && index == terms.count - 1) || SearchText.inflects(term)
            return "\"\(term)\"" + (prefix ? "*" : "")
        }
    }

    /// Whether keyword search finds `pattern` in `{name body}` (or any indexed column when `inNameOrBodyOnly` is false).
    private func isIndexed(_ pattern: String, inNameOrBodyOnly: Bool = true) throws -> Bool {
        let query = inNameOrBodyOnly ? "{name body} : \(pattern)" : pattern
        var found = false
        try store.db.query("SELECT 1 FROM fts WHERE fts MATCH ? LIMIT 1", [.text(query)]) { _ in found = true }
        return found
    }

    /// The query's words as an FTS5 OR-query.
    public static func ftsQuery(_ text: String, prefixLast: Bool = false) -> String? {
        let words = terms(text)
        guard !words.isEmpty else { return nil }
        return patterns(words, prefixLast: prefixLast).joined(separator: " OR ")
    }

    static let kindWords: [String: FileKind] = [
        "screenshot": .screenshot, "screenshots": .screenshot, "photo": .image, "photos": .image, "picture": .image,
        "pictures": .image, "image": .image, "images": .image, "pdf": .pdf, "pdfs": .pdf, "paper": .pdf,
        "papers": .pdf, "document": .doc, "documents": .doc, "note": .doc, "notes": .doc,
        "spreadsheet": .doc, "spreadsheets": .doc, "csv": .doc, "slides": .doc, "deck": .doc, "presentation": .doc,
        "video": .video, "videos": .video, "clip": .video, "clips": .video, "movie": .video, "film": .video,
        "audio": .audio, "song": .audio, "podcast": .audio, "voice": .audio, "sound": .audio,
        "recording": .audio, "recordings": .audio, "track": .audio, "memo": .audio,
        "স্ক্রিনশট": .screenshot, "ছবি": .image, "পিডিএফ": .pdf, "নোট": .doc, "ভিডিও": .video, "অডিও": .audio,
        "গান": .audio, "রেকর্ডিং": .audio,
        "لقطة": .screenshot, "صورة": .image, "صور": .image, "مستند": .doc, "ملاحظات": .doc, "فيديو": .video,
        "مقطع": .video, "صوت": .audio, "تسجيل": .audio, "اغنية": .audio,
    ]

    /// Deterministic longest-first table for inflected-script kind prefixes (Bengali/Arabic).
    private static let inflectedKindPrefixes: [(prefix: String, kind: FileKind)] = kindWords
        .filter { SearchText.inflects($0.key) && $0.key.unicodeScalars.count >= 3 }
        .sorted {
            let lhsLen = $0.key.unicodeScalars.count
            let rhsLen = $1.key.unicodeScalars.count
            if lhsLen != rhsLen { return lhsLen > rhsLen }
            return $0.key < $1.key
        }
        .map { ($0.key, $0.value) }

    /// Kinds the query asks for ("…in a video", "screenshot of…", "ভিডিওতে"): a soft boost, not a filter. Bengali
    /// attaches case endings, so a Bengali kind word also counts at the start of a longer word.
    static func kindHints(_ text: String) -> Set<FileKind> {
        Set(SearchText.normalized(text).lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .compactMap { word in
                kindWords[word] ?? inflectedKindPrefixes.first { word.hasPrefix($0.prefix) }?.kind
            })
    }
}
