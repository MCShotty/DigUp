import Foundation

/// A file as the index knows it.
public struct FileRecord: Sendable {
    public let id: Int64
    public let path: String
    public let kind: FileKind
    public let size: Int64
    public let mtime: Double
    public let inode: UInt64
    public let device: UInt64
    public let state: String
    /// Why it was skipped or failed, or how far a long file has been read.
    public let detail: String?
}

/// The on-disk index: one SQLite file with files, their segments (with fp16 vectors), and an FTS5 table.
///
/// Vectors live in the same database as everything else, so a crash can never leave them out of step with the
/// rows that describe them. At this scale (~20k vectors, ~30 MB) brute-force search over an in-memory copy is a
/// few milliseconds; no vector database needed.
public final class IndexStore {
    public let directory: URL
    public let db: Database
    static let schemaVersion: Int64 = 6

    /// Keyword search's tokenizer. Marks (M*) count as letters, so Bengali vowel signs and Arabic harakat stay inside
    /// their words: by default SQLite splits on them ("কলকাতায়" became "কলক", "ত", "য").
    static let tokenizer = "porter unicode61 remove_diacritics 2 categories 'L* N* Co M*'"
    /// Keyword search's table: exact normalized words live in `name` and `body`; derived subwords, Arabic variants,
    /// and unspaced-script bigrams live in `extra` (never seen by `snippet(fts, 1, ...)`); `original` keeps the text
    /// as it's written when normalizing changed it (Arabic with hamza or harakat, Bengali with joiners), for showing it.
    static let ftsColumns = "name, body, extra, original UNINDEXED, tokenize = \"\(tokenizer)\""

    /// When set, `pending`, `pendingCount` and `counts` see only files under these folders: the app's helper sets the
    /// folders that are connected right now, so files on an unplugged drive neither fail nor count as waiting.
    public var scope: [String]? {
        didSet {
            guard let scope else { (scopeSQL, scopeValues) = ("", []); return }
            (scopeSQL, scopeValues) = Self.pathRangeClause(under: scope)
        }
    }
    private var scopeSQL = ""
    private var scopeValues: [SQLValue] = []

    /// Folds only ASCII `A...Z` to `a...z`, matching SQLite's built-in `LOWER()` (without ICU) byte-for-byte so path
    /// range bounds never break on Windows paths containing non-ASCII uppercase characters (e.g. `Ä`, `Ö`, `Ü`, `Ñ`).
    static func asciiLowercased(_ string: String) -> String {
        var bytes = Array(string.utf8)
        var changed = false
        for i in bytes.indices {
            let b = bytes[i]
            if b >= 0x41 && b <= 0x5A {
                bytes[i] = b + 32
                changed = true
            }
        }
        return changed ? String(decoding: bytes, as: UTF8.self) : string
    }

    static func pathRangeClause(under roots: [String], column: String = "path") -> (sql: String, values: [SQLValue]) {
        let ranges = mergedPathRanges(under: roots)
        guard !ranges.isEmpty else { return (" AND 0", []) }
        #if os(Windows)
        let expr = "LOWER(replace(\(column), '\\', '/'))"
        let sql = " AND (" + ranges.map { _ in "(\(expr) >= ? AND \(expr) < ?)" }.joined(separator: " OR ") + ")"
        let values = ranges.flatMap { [SQLValue.text(asciiLowercased($0.from)), .text(asciiLowercased($0.to))] }
        return (sql, values)
        #else
        let sql = " AND (" + ranges.map { _ in "(\(column) >= ? AND \(column) < ?)" }.joined(separator: " OR ") + ")"
        let values = ranges.flatMap { [SQLValue.text($0.from), .text($0.to)] }
        return (sql, values)
        #endif
    }

    /// Collects `pathRanges(under:)` across all `roots`, deduplicating exact matches and dropping ranges strictly
    /// covered by a parent prefix (in SQLite's exact UTF-8 byte order on POSIX, or ASCII-lowercased on Windows).
    /// Preserves symlinked sub-roots whose `realPath` points outside their lexical parent root.
    static func mergedPathRanges(under roots: [String]) -> [(from: String, to: String)] {
        var unique: [(bytes: [UInt8], range: (from: String, to: String))] = []
        var seenKeys = Set<[UInt8]>()
        for root in roots {
            for range in pathRanges(under: root) {
                #if os(Windows)
                let bytes = Array(asciiLowercased(range.from).utf8)
                #else
                let bytes = Array(range.from.utf8)
                #endif
                if seenKeys.insert(bytes).inserted {
                    unique.append((bytes, range))
                }
            }
        }
        return unique.compactMap { entry in
            let covered = unique.contains { other in
                other.bytes.count < entry.bytes.count && entry.bytes.starts(with: other.bytes)
            }
            return covered ? nil : entry.range
        }
    }

    /// The ranges of the UNIQUE path index that hold the files under `folder`. Paths are stored as a walk reports them,
    /// which isn't always how the folder is spelled here: `standardizedFileURL` says /var where the walk says
    /// /private/var, and decomposes a name with accents or Hangul that the disk keeps precomposed ("Café", Google
    /// Drive's "내 드라이브"). Swift's `==` takes those for the same folder; SQLite compares bytes. So: a range for the
    /// folder as given, and one for its real path when that's spelled differently.
    static func pathRanges(under folder: String) -> [(from: String, to: String)] {
        let normalized = FolderSelection.normalizedPath(folder)
        var spellings = [normalized]
        let real = FolderSelection.normalizedPath(FolderSelection.realPath(normalized))
        if !real.utf8.elementsEqual(normalized.utf8) { spellings.append(real) }
        return spellings.map { path in
            let prefix = path.hasSuffix("/") ? path : path + "/"
            return (prefix, prefix + "\u{10FFFF}")
        }
    }

    /// The main index's file in the index folder.
    public static let mainFile = "index.sqlite"
    /// The code index (`IndexOptions.code`) is a file of its own beside it: code search never moves the rest (its
    /// meaning scale, its keyword results, the vectors search keeps in memory), and turning it off deletes one file.
    public static let codeFile = "code.sqlite"

    public let file: URL

    public init(directory: URL, file name: String = IndexStore.mainFile, readOnly: Bool = false) throws {
        if !readOnly {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        self.directory = directory
        file = directory.appendingPathComponent(name)
        db = try Database(path: file.path, readOnly: readOnly)
        if !readOnly {
            try migrate()
            try ensureIndexes()
        } else {
            try validateReadOnly()
        }
    }

    /// Forces SQLite to read page 1 and verifies the DigUp schema is present so corrupt, truncated, or non-SQLite
    /// files fail immediately on read-only open instead of appearing as an empty index.
    private func validateReadOnly() throws {
        var version: Int64 = 0
        try db.query("PRAGMA user_version") { version = $0.int(0) }
        guard version <= Self.schemaVersion else {
            throw Database.Failure(message: "this index was made by a newer DigUp (schema \(version))")
        }
        var tables = 0
        try db.query("""
            SELECT COUNT(*) FROM sqlite_master
            WHERE type = 'table' AND name IN ('meta', 'files', 'segments', 'fts')
            """) { tables = Int($0.int(0)) }
        guard version >= 1, tables == 4 else {
            throw Database.Failure(message: "index database is corrupt or uninitialized (schema \(version), tables \(tables)/4)")
        }
    }

    /// Bytes on disk: the database and its write-ahead log.
    public static func size(of file: URL) -> Int64 {
        [file.path, file.path + "-wal"].reduce(0) { total, path in
            total + Self.fileSize(atPath: path)
        }
    }

    private static func fileSize(atPath path: String) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let raw = attrs[.size] else { return 0 }
        if let value = raw as? Int64 { return value }
        if let number = raw as? NSNumber { return number.int64Value }
        return 0
    }

    /// Schema changes ship as one migration each, and the layout below was designed to need as few as possible
    /// (every forced migration is paid for by every user).
    private func migrate() throws {
        var version: Int64 = 0
        try db.query("PRAGMA user_version") { version = $0.int(0) }
        guard version <= Self.schemaVersion else {
            throw Database.Failure(message: "this index was made by a newer DigUp (schema \(version))")
        }
        guard version < Self.schemaVersion else { return }
        // The app and its helper can open the index at the same moment: one migrates while the other waits for it (up
        // to a minute, not the usual 5 s), then sees it done.
        try db.withBusyTimeout(60000) {
            try db.transaction {
                try db.query("PRAGMA user_version") { version = $0.int(0) }
                guard version <= Self.schemaVersion else {
                    throw Database.Failure(message: "this index was made by a newer DigUp (schema \(version))")
                }
                guard version < Self.schemaVersion else { return }
                if version == 0 { try create() }
                if version == 1 { try migrateKeywordSearch() }
                if (1...2).contains(version) { try migrateScreenshotText() }
                if (1...3).contains(version) { try migrateVectorNames() }
                if (1...4).contains(version) { try migrateLongFiles() }
                if (2...5).contains(version) {
                    try migrateFTSv2()
                } else if version == 1 {
                    try db.execute("PRAGMA user_version = \(Self.schemaVersion);")
                }
            }
        }
    }

    /// Adds covering indexes for `counts()`, `failedFiles()` and Windows path range scans on indexes created before
    /// they existed, and drops the redundant `segments_file` index (strictly covered by `segments_counts`), without
    /// bumping `schemaVersion` so older builds remain compatible. Takes no write lock once up to date.
    private func ensureIndexes() throws {
        #if os(Windows)
        let expectedNames = "'segments_counts', 'segments_kind_modality', 'files_failed', 'files_path_win'"
        let expectedCount = 4
        #else
        let expectedNames = "'segments_counts', 'segments_kind_modality', 'files_failed'"
        let expectedCount = 3
        #endif
        func needsWork() throws -> (missingIndexes: Bool, hasRedundantSegmentsFile: Bool) {
            var present = 0
            try db.query("""
                SELECT COUNT(*) FROM sqlite_master WHERE type = 'index'
                AND name IN (\(expectedNames))
                """) { present = Int($0.int(0)) }
            var hasOld = false
            try db.query("SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = 'segments_file' LIMIT 1") { _ in
                hasOld = true
            }
            return (present < expectedCount, hasOld)
        }
        let initial = try needsWork()
        guard initial.missingIndexes || initial.hasRedundantSegmentsFile else { return }
        try db.withBusyTimeout(60000) {
            try db.transaction {
                let recheck = try needsWork()
                guard recheck.missingIndexes || recheck.hasRedundantSegmentsFile else { return }
                var hasCountsIndex = false
                try db.query("SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = 'segments_counts' LIMIT 1") { _ in
                    hasCountsIndex = true
                }
                if !hasCountsIndex {
                    try db.execute("UPDATE segments SET modality = 'none' WHERE vec IS NULL AND modality != 'none';")
                }
                var sql = """
                    CREATE INDEX IF NOT EXISTS segments_counts ON segments(file, kind, modality);
                    CREATE INDEX IF NOT EXISTS segments_kind_modality ON segments(kind, modality);
                    CREATE INDEX IF NOT EXISTS files_failed ON files(state, indexed_at) WHERE state = 'failed';
                    DROP INDEX IF EXISTS segments_file;
                    """
                #if os(Windows)
                sql += "\nCREATE INDEX IF NOT EXISTS files_path_win ON files(LOWER(replace(path, '\\', '/')));"
                #endif
                try db.execute(sql)
            }
        }
    }

    private func create() throws {
        var extraIndexes = ""
        #if os(Windows)
        extraIndexes = "CREATE INDEX IF NOT EXISTS files_path_win ON files(LOWER(replace(path, '\\', '/')));"
        #endif
        try db.execute("""
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE files(
                id INTEGER PRIMARY KEY,
                path TEXT NOT NULL UNIQUE,
                kind TEXT NOT NULL,
                size INTEGER NOT NULL,
                mtime REAL NOT NULL,
                inode INTEGER NOT NULL,
                device INTEGER NOT NULL,
                state TEXT NOT NULL DEFAULT 'pending',   -- pending | done | partial | skipped | failed
                detail TEXT,                              -- why skipped/failed, or how far a long file has been read
                info TEXT,                                -- JSON: pixels, pages, duration, date taken; read_to/read_end
                indexed_at REAL
            );
            CREATE INDEX files_state ON files(state, kind);
            CREATE INDEX files_failed ON files(state, indexed_at) WHERE state = 'failed';
            \(extraIndexes)
            CREATE TABLE segments(
                id INTEGER PRIMARY KEY,
                file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                kind TEXT NOT NULL,       -- SegmentKind
                modality TEXT NOT NULL,   -- Modality of the vector ('none' when there is no vector)
                loc REAL,                 -- PDF page number, or start second for audio/video
                loc_end REAL,
                excerpt TEXT,
                vec BLOB                  -- 768 × float16, L2-normalized
            );
            CREATE INDEX segments_counts ON segments(file, kind, modality);
            CREATE INDEX segments_kind_modality ON segments(kind, modality);
            CREATE VIRTUAL TABLE fts USING fts5(\(Self.ftsColumns));
            INSERT INTO meta(key, value) VALUES('chunking_v2', '1');
            PRAGMA user_version = \(Self.schemaVersion);
            """)
    }

    /// Schema 1 → 2: keyword search with whole Bengali and Arabic words (`tokenizer`) over normalized text
    /// (`SearchText`). The words are rebuilt from what's stored, without reading any file. PDFs whose text layer came
    /// out garbled (`PageTextProblem`) are queued again, to be read as pictures or by OCR.
    private func migrateKeywordSearch() throws {
        try db.execute("CREATE VIRTUAL TABLE fts_new USING fts5(\(Self.ftsColumns))")
        // Row by row: an index can hold tens of megabytes of text, and the app may be the one migrating.
        try db.query("""
            SELECT fts.rowid, fts.name, fts.body, s.kind, f.path
            FROM fts
            LEFT JOIN segments s ON s.id = fts.rowid
            LEFT JOIN files f ON f.id = s.file
            """) { row in
            let rowID = row.int(0)
            let segKind = row.text(3)
            if segKind == "name", let path = row.text(4) {
                try db.run("INSERT INTO fts_new(rowid, name, body, extra, original) VALUES(?, ?, ?, ?, NULL)",
                           [.int(rowID)] + Self.nameKeywordValues(path))
            } else {
                let body = row.text(2) ?? ""
                let isCode = (segKind == "lines" || segKind == "cells")
                try db.run("INSERT INTO fts_new(rowid, name, body, extra, original) VALUES(?, ?, ?, ?, ?)",
                           [.int(rowID), .text(SearchText.normalized(row.text(1) ?? ""))]
                           + Self.keywordText(body, isCode: isCode))
            }
        }
        var garbled = Set<Int64>()
        try db.query("""
            SELECT s.file, fts.body FROM fts JOIN segments s ON s.id = fts.rowid JOIN files f ON f.id = s.file
            WHERE f.kind = 'pdf' AND s.kind IN ('page', 'page_image')
            """) { row in
            if PageTextProblem.check(row.text(1) ?? "") != nil { garbled.insert(row.int(0)) }
        }
        try db.execute("DROP TABLE fts; ALTER TABLE fts_new RENAME TO fts; PRAGMA user_version = 2;")
        for file in garbled { try requeue(file) }
    }

    /// Schema 2 → 3: a screenshot's OCR text is for keyword search only, and its meaning comes from the picture. The
    /// text vectors made screenshots outrank better matches in the evals; they go, nothing is read again.
    private func migrateScreenshotText() throws {
        try db.execute("UPDATE segments SET vec = NULL, modality = 'none' WHERE kind = 'ocr'; PRAGMA user_version = 3;")
    }

    /// Schema 3 → 4: indexes name their vectors by a vector version, not by the llama.cpp build that made them, so a
    /// llama.cpp update that leaves the vectors alone keeps the index (`LlamaEmbedder.vectorVersion`). Every index so
    /// far comes from b11461, which made version 1. Nothing is embedded again.
    private func migrateVectorNames() throws {
        try db.execute("""
            UPDATE meta SET value = replace(value, ' llama.cpp-b11461-metal ', ' llama.cpp-vectors1 ')
            WHERE key IN ('fingerprint', 'vector_source');
            PRAGMA user_version = 4;
            """)
    }

    /// Schema 4 → 5: long files are finished after the first pass (`Indexer.finishLongFiles`), from where they stopped,
    /// which until now was always page 30 of a PDF over 50 pages (already `partial`) and chunk 40 of a document (`done`,
    /// with 40 chunks). Those documents become `partial`; how many chunks they have is guessed from their length until
    /// the later pass counts them. And text that's mostly digits loses its vectors (`SearchText.hasWords`), as it
    /// would if it were indexed now. Nothing is read or embedded here.
    private func migrateLongFiles() throws {
        var digits: [Int64] = []
        try db.query("""
            SELECT s.id, coalesce(fts.original, fts.body) FROM segments s JOIN fts ON fts.rowid = s.id
            WHERE s.kind IN ('page', 'chunk') AND s.vec IS NOT NULL
            """) { row in
            if !SearchText.hasWords(row.text(1) ?? "") { digits.append(row.int(0)) }
        }
        for id in digits { try db.run("UPDATE segments SET vec = NULL, modality = 'none' WHERE id = ?", [.int(id)]) }
        let limits = IndexOptions()
        try db.execute("""
            UPDATE files SET detail = 'read to page 30', info = json_set(info, '$.read_to', '30', '$.read_end',
                CAST(MIN(COALESCE(CAST(json_extract(info, '$.pages') AS INTEGER), \(limits.pdfStep + 1)),
                         \(limits.maxPages)) AS TEXT))
            WHERE kind = 'pdf' AND state = 'partial' AND info IS NOT NULL;
            UPDATE files SET state = 'partial', detail = 'read to chunk 40', info = json_set(info, '$.read_to', '40',
                '$.read_end', CAST(MIN(MAX(41, (COALESCE(CAST(json_extract(info, '$.chars') AS INTEGER), 0) + 1599) / 1600),
                                       \(limits.maxChunks)) AS TEXT))
            WHERE kind = 'doc' AND state = 'done' AND json_extract(info, '$.chunks') = '40';
            PRAGMA user_version = 5;
            """)
    }

    /// Schema 5 → 6: adds the `extra` FTS5 column for CamelCase/alpha-digit subwords, Arabic orthographic and
    /// definite-prefix variants, and unspaced CJK/Japanese/Thai bigrams while leaving `segments.vec`,
    /// `segments.modality`, `files.state`, and `meta.fingerprint` completely untouched (zero vector loss).
    private func migrateFTSv2() throws {
        try db.execute("CREATE VIRTUAL TABLE fts_new USING fts5(\(Self.ftsColumns))")
        try db.query("""
            SELECT fts.rowid, fts.name, fts.body, fts.original, s.kind, f.path
            FROM fts
            LEFT JOIN segments s ON s.id = fts.rowid
            LEFT JOIN files f ON f.id = s.file
            """) { row in
            let rowID = row.int(0)
            let segKind = row.text(4)
            if segKind == "name", let path = row.text(5) {
                try db.run("INSERT INTO fts_new(rowid, name, body, extra, original) VALUES(?, ?, ?, ?, NULL)",
                           [.int(rowID)] + Self.nameKeywordValues(path))
            } else {
                let source = row.text(3) ?? row.text(2) ?? ""
                let isCode = (segKind == "lines" || segKind == "cells")
                try db.run("INSERT INTO fts_new(rowid, name, body, extra, original) VALUES(?, ?, ?, ?, ?)",
                           [.int(rowID), .text(SearchText.normalized(row.text(1) ?? ""))]
                           + Self.keywordText(source, isCode: isCode))
            }
        }
        try db.execute("DROP TABLE fts; ALTER TABLE fts_new RENAME TO fts; PRAGMA user_version = 6;")
    }
    // MARK: Meta

    public func meta(_ key: String) throws -> String? {
        var value: String?
        try db.query("SELECT value FROM meta WHERE key = ?", [.text(key)]) { value = $0.text(0) }
        return value
    }

    public func setMeta(_ key: String, _ value: String?) throws {
        if let value {
            try db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                       [.text(key), .text(value)])
        } else {
            try db.run("DELETE FROM meta WHERE key = ?", [.text(key)])
        }
    }

    // MARK: Files

    static let fileColumns = "id, path, kind, size, mtime, inode, device, state, detail"

    static func record(_ row: Statement) -> FileRecord {
        FileRecord(id: row.int(0), path: row.text(1) ?? "", kind: FileKind(rawValue: row.text(2) ?? "") ?? .doc,
                   size: row.int(3), mtime: row.double(4), inode: UInt64(bitPattern: row.int(5)),
                   device: UInt64(bitPattern: row.int(6)), state: row.text(7) ?? "pending", detail: row.text(8))
    }

    /// Every file under one of `roots`.
    public func files(under roots: [String]) throws -> [FileRecord] {
        var out: [FileRecord] = []
        var seen = Set<Int64>()   // each file once, also where two spellings of a folder meet
        for range in Self.mergedPathRanges(under: roots) {
            #if os(Windows)
            try db.query("""
                SELECT \(Self.fileColumns) FROM files
                WHERE LOWER(replace(path, '\\', '/')) >= ? AND LOWER(replace(path, '\\', '/')) < ?
                """, [.text(Self.asciiLowercased(range.from)), .text(Self.asciiLowercased(range.to))]) { row in
                let record = Self.record(row)
                if seen.insert(record.id).inserted { out.append(record) }
            }
            #else
            try db.query("SELECT \(Self.fileColumns) FROM files WHERE path >= ? AND path < ?",
                         [.text(range.from), .text(range.to)]) { row in
                let record = Self.record(row)
                if seen.insert(record.id).inserted { out.append(record) }
            }
            #endif
        }
        return out
    }

    /// Files that failed to index, most recently touched first, with their recorded error detail.
    public func failedFiles(limit: Int = 20) throws -> [(path: String, kind: FileKind, detail: String?)] {
        var out: [(path: String, kind: FileKind, detail: String?)] = []
        try db.query("""
            SELECT path, kind, detail FROM files WHERE state = 'failed'\(scopeSQL)
            ORDER BY COALESCE(indexed_at, mtime) DESC LIMIT ?
            """, scopeValues + [.int(Int64(max(1, limit)))]) { row in
            let path = row.text(0) ?? ""
            let kind = FileKind(rawValue: row.text(1) ?? "") ?? .doc
            out.append((path: path, kind: kind, detail: row.text(2)))
        }
        return out
    }

    /// Adds a file (pending) and returns its id.
    @discardableResult
    public func insert(_ file: Candidate) throws -> Int64 {
        try db.ensureTransaction {   // the row and its name entry together
            try db.run("INSERT INTO files(path, kind, size, mtime, inode, device) VALUES(?, ?, ?, ?, ?, ?)",
                       [.text(file.path), .text(file.kind.rawValue), .int(file.size), .double(file.mtime),
                        .int(Int64(bitPattern: file.inode)), .int(Int64(bitPattern: file.device))])
            let id = db.lastInsertID
            try addNameRow(file: id, path: file.path)
            return id
        }
    }

    /// The file changed on disk: drop what was extracted from it and queue it again.
    public func requeue(_ id: Int64, as file: Candidate) throws {
        try db.ensureTransaction {
            try deleteSegments(of: id, keepingName: true)
            try db.run("""
                UPDATE files SET kind = ?, size = ?, mtime = ?, inode = ?, device = ?, state = 'pending', detail = NULL,
                    info = NULL, indexed_at = NULL WHERE id = ?
                """, [.text(file.kind.rawValue), .int(file.size), .double(file.mtime),
                      .int(Int64(bitPattern: file.inode)), .int(Int64(bitPattern: file.device)), .int(id)])
        }
    }

    /// Extract and embed the file again, as it is (after a better way to read it arrived).
    func requeue(_ id: Int64) throws {
        try db.ensureTransaction {
            try deleteSegments(of: id, keepingName: true)
            try db.run("UPDATE files SET state = 'pending', detail = NULL, info = NULL, indexed_at = NULL WHERE id = ?",
                       [.int(id)])
        }
    }

    /// Same inode, size and date at a new path: a move or rename. Only the path changes; nothing is re-embedded.
    /// (Screenshot tools move screenshots into project folders all the time.)
    public func move(_ id: Int64, to path: String) throws {
        try db.ensureTransaction {   // the path and its name entry together
            try db.run("UPDATE files SET path = ? WHERE id = ?", [.text(path), .int(id)])
            try db.run("""
                UPDATE fts SET name = ?, body = ?, extra = ? WHERE rowid IN (SELECT id FROM segments WHERE file = ? AND kind = 'name')
                """, Self.nameKeywordValues(path) + [.int(id)])
        }
    }

    public func delete(_ id: Int64) throws {
        try db.ensureTransaction {
            try db.run("DELETE FROM fts WHERE rowid IN (SELECT id FROM segments WHERE file = ?)", [.int(id)])
            try db.run("DELETE FROM files WHERE id = ?", [.int(id)])
        }
    }

    /// Removes every file that isn't under one of `roots` (folders taken out of the app). Returns how many went.
    @discardableResult
    public func prune(keepingUnder roots: [String]) throws -> Int {
        let allowedRoots = roots.flatMap { root -> [String] in
            let norm = FolderSelection.normalizedPath(root)
            let real = FolderSelection.normalizedPath(FolderSelection.realPath(norm))
            return FolderSelection.samePath(norm, real) ? [norm] : [norm, real]
        }
        var gone: [Int64] = []
        try db.query("SELECT id, path FROM files") { row in
            let path = row.text(1) ?? ""
            if !allowedRoots.contains(where: { FolderSelection.isInside(path, $0) }) { gone.append(row.int(0)) }
        }
        guard !gone.isEmpty else { return 0 }
        try db.transaction {
            var start = 0
            while start < gone.count {
                let end = min(start + 500, gone.count)
                let list = gone[start..<end].map(String.init).joined(separator: ",")
                try db.run("DELETE FROM fts WHERE rowid IN (SELECT id FROM segments WHERE file IN (\(list)))")
                try db.run("DELETE FROM files WHERE id IN (\(list))")
                start = end
            }
        }
        return gone.count
    }

    /// Queues every file again and forgets the fingerprint (after the model or settings changed).
    public func resetAll() throws {
        try db.transaction {
            try db.run("DELETE FROM fts WHERE rowid IN (SELECT id FROM segments WHERE kind != 'name')")
            try db.run("DELETE FROM segments WHERE kind != 'name'")
            try db.run("UPDATE files SET state = 'pending', detail = NULL, info = NULL, indexed_at = NULL")
            try setMeta("fingerprint", nil)
        }
    }

    /// Files waiting to be embedded, in indexing order; `only` narrows it to some files (just-added ones).
    public func pending(limit: Int?, only ids: Set<Int64>? = nil) throws -> [FileRecord] {
        var out: [FileRecord] = []
        if let ids, ids.isEmpty { return out }
        let filter = ids.map { " AND id IN (\($0.map(String.init).joined(separator: ",")))" } ?? ""
        try db.query("""
            SELECT \(Self.fileColumns) FROM files WHERE state = 'pending'\(filter)\(scopeSQL)
            ORDER BY \(FileKind.indexingOrderSQL), mtime DESC LIMIT ?
            """, scopeValues + [.int(Int64(limit ?? -1))]) { out.append(Self.record($0)) }
        return out
    }

    public func pendingCount() throws -> Int {
        var count = 0
        try db.query("SELECT COUNT(*) FROM files WHERE state = 'pending'\(scopeSQL)", scopeValues) {
            count = Int($0.int(0))
        }
        return count
    }

    /// Long files with pages or chunks still to read after their first step, in indexing order (`pending`'s).
    public func unfinished() throws -> [FileRecord] {
        var out: [FileRecord] = []
        try db.query("""
            SELECT \(Self.fileColumns) FROM files WHERE state = 'partial'\(scopeSQL)
            ORDER BY \(FileKind.indexingOrderSQL), mtime DESC
            """, scopeValues) { out.append(Self.record($0)) }
        return out
    }

    /// How many long files are unfinished, and how many of their pages and chunks are left to read.
    public func unfinishedCount() throws -> (files: Int, left: Int) {
        var count = (files: 0, left: 0)
        try db.query("""
            SELECT COUNT(*), SUM(MAX(0, CAST(json_extract(info, '$.read_end') AS INTEGER)
                                      - CAST(json_extract(info, '$.read_to') AS INTEGER)))
            FROM files WHERE state = 'partial'\(scopeSQL)
            """, scopeValues) { count = (Int($0.int(0)), Int($0.int(1))) }
        return count
    }

    /// What indexing learned about a file (`finish`'s `info`).
    public func info(of id: Int64) throws -> [String: String] {
        var info: [String: String] = [:]
        try db.query("SELECT info FROM files WHERE id = ?", [.int(id)]) { row in
            if let json = row.text(0)?.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] {
                info = object.compactMapValues { $0 as? String }
            }
        }
        return info
    }

    /// The last page or chunk stored for a file (where a long file's reading got to, when its info doesn't say).
    func lastPlace(of id: Int64) throws -> Int? {
        var last: Int?
        try db.query("SELECT MAX(loc) FROM segments WHERE file = ? AND kind IN ('page', 'page_image', 'chunk')",
                     [.int(id)]) { last = $0.isNull(0) ? nil : Int($0.double(0)) }
        return last
    }

    public func finish(_ id: Int64, state: String, detail: String? = nil, info: [String: String] = [:]) throws {
        let json = info.isEmpty ? nil : (try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) }
        try db.run("UPDATE files SET state = ?, detail = ?, info = ?, indexed_at = ? WHERE id = ?",
                   [.text(state), .optional(detail), .optional(json), .double(Date().timeIntervalSince1970), .int(id)])
    }

    /// Files read once more because DigUp reads them better now, each kind once per index (the schema stays as it was,
    /// so an older DigUp still opens the index): PDFs with pages read as pictures, whose words come from OCR now
    /// (`meta` "scans_ocr"), pictures that couldn't be read at all, like SVGs, which AppKit draws now
    /// ("pictures_drawn"), and docs/dense PDFs upgraded to structure- and token-aware chunking ("chunking_v2").
    /// Only where this machine does each. Returns how many files.
    @discardableResult
    public func readAgainOnce() throws -> Int {
        let needScans = try (OCR.isAvailable && meta("scans_ocr") == nil)
        let needPictures = try (ImageExtractor.drawsVectorPictures && meta("pictures_drawn") == nil)
        let needChunkingV2 = try meta("chunking_v2") == nil
        guard needScans || needPictures || needChunkingV2 else { return 0 }
        return try db.transaction {
            var files = Set<Int64>(), flags: [String] = []
            if OCR.isAvailable, try meta("scans_ocr") == nil {
                try db.query("SELECT DISTINCT file FROM segments WHERE kind = 'page_image'") { files.insert($0.int(0)) }
                flags.append("scans_ocr")
            }
            if ImageExtractor.drawsVectorPictures, try meta("pictures_drawn") == nil {
                try db.query("SELECT id FROM files WHERE kind = 'image' AND state = 'skipped' AND detail = ?",
                             [.text(ExtractError.tooSmall(0, 0).description)]) { files.insert($0.int(0)) }
                flags.append("pictures_drawn")
            }
            if try meta("chunking_v2") == nil {
                try db.query("SELECT id FROM files WHERE kind = 'doc' AND state IN ('done', 'partial')") {
                    files.insert($0.int(0))
                }
                let vectorSource = try meta("vector_source") ?? ""
                let denseThreshold = vectorSource.contains("openvino-intel-npu") ? 900 : 1400
                try db.query("""
                    SELECT DISTINCT f.id
                    FROM files f
                    JOIN segments s ON s.file = f.id
                    JOIN fts ON fts.rowid = s.id
                    WHERE f.kind = 'pdf'
                      AND f.state IN ('done', 'partial')
                      AND s.kind = 'page'
                      AND length(COALESCE(fts.original, fts.body)) > ?
                    """, [.int(Int64(denseThreshold))]) {
                    files.insert($0.int(0))
                }
                flags.append("chunking_v2")
            }
            guard !flags.isEmpty else { return 0 }
            for file in files { try requeue(file) }
            for flag in flags { try setMeta(flag, "1") }
            return files.count
        }
    }

    /// A file the indexing helper had to stop on (reading it ran away): it isn't read again until it changes. A long
    /// file that was being finished keeps what was read of it (and its metadata). A file already `done` is never
    /// downgraded. False when no file has that path.
    @discardableResult
    public func markStopped(_ path: String, why: String) throws -> Bool {
        try markStopped(path, why: why, caseInsensitiveWindows: {
            #if os(Windows)
            return true
            #else
            return false
            #endif
        }())
    }

    @discardableResult
    func markStopped(_ path: String, why: String, caseInsensitiveWindows: Bool) throws -> Bool {
        var found: (id: Int64, state: String)?
        let norm = FolderSelection.normalizedPath(path)
        let real = FolderSelection.normalizedPath(FolderSelection.realPath(norm))
        var spellings: [String] = []
        var seen = Set<String>()
        for raw in [path, norm, real] {
            if seen.insert(raw).inserted { spellings.append(raw) }
        }
        for spelling in spellings where found == nil {
            try db.query("SELECT id, state FROM files WHERE path = ? LIMIT 1", [.text(spelling)]) {
                found = ($0.int(0), $0.text(1) ?? "")
            }
        }
        if found == nil && caseInsensitiveWindows {
            var folded: [String] = []
            var seenFolded = Set<String>()
            for raw in [path, norm, real] {
                let candidate = Self.asciiLowercased(FolderSelection.normalizeWindowsPath(raw))
                if seenFolded.insert(candidate).inserted { folded.append(candidate) }
            }
            for candidate in folded where found == nil {
                try db.query("SELECT id, state FROM files WHERE LOWER(replace(path, '\\', '/')) = ? LIMIT 1",
                             [.text(candidate)]) {
                    found = ($0.int(0), $0.text(1) ?? "")
                }
            }
        }
        guard let found else { return false }
        if found.state == "done" { return true }
        if found.state == "partial" {
            var existingInfo = try info(of: found.id)
            existingInfo["read_to"] = nil
            existingInfo["read_end"] = nil
            try finish(found.id, state: "done", detail: "The rest couldn't be read: it \(why)", info: existingInfo)
        } else {
            try finish(found.id, state: "failed", detail: "It \(why)")
        }
        return true
    }

    // MARK: Segments

    /// Adds a segment; `text` goes into keyword search (normalized, see `SearchText`), `vector` into meaning search.
    /// `isCode` overrides code-token handling for `extra` (defaults to `true` for `.lines` and `.cells`).
    public func addSegment(file: Int64, kind: SegmentKind, modality: Modality, loc: Double? = nil, locEnd: Double? = nil,
                           excerpt: String? = nil, text: String? = nil, vector: [Float]? = nil,
                           isCode: Bool? = nil) throws {
        let validVector = vector.flatMap { Vectors.isValid($0) ? $0 : nil }
        let codeText = isCode ?? (kind == .lines || kind == .cells)
        try db.ensureTransaction {   // the segment and its keyword text together
            try db.run("INSERT INTO segments(file, kind, modality, loc, loc_end, excerpt, vec) VALUES(?, ?, ?, ?, ?, ?, ?)",
                       [.int(file), .text(kind.rawValue),
                        .text(validVector == nil ? Modality.none.rawValue : modality.rawValue),
                        .optional(loc), .optional(locEnd), .optional(excerpt),
                        validVector.map { .blob(Vectors.half($0)) } ?? .null])
            if let text, !text.isEmpty {
                try db.run("INSERT INTO fts(rowid, name, body, extra, original) VALUES(?, '', ?, ?, ?)",
                           [.int(db.lastInsertID)] + Self.keywordText(text, isCode: codeText))
            }
        }
    }

    /// `body`, `extra` and `original` for keyword search: the normalized text, derived FTS tokens, and the text as
    /// written if normalizing changed it.
    static func keywordText(_ text: String, isCode: Bool = false) -> [SQLValue] {
        let normalized = SearchText.normalized(text)
        let extra = SearchText.ftsExtra(for: text, isCode: isCode)
        return [.text(normalized), .text(extra), normalized == text ? .null : .text(text)]
    }

    /// `name`, `body` (folder) and `extra` for a file's name FTS row.
    static func nameKeywordValues(_ path: String) -> [SQLValue] {
        let rawName = nameText(path)
        let rawFolder = folderText(path)
        return [
            .text(SearchText.normalized(rawName)),
            .text(SearchText.normalized(rawFolder)),
            .text(SearchText.ftsNameExtra(name: rawName, folder: rawFolder)),
        ]
    }

    private func addNameRow(file: Int64, path: String) throws {
        try db.run("INSERT INTO segments(file, kind, modality) VALUES(?, 'name', 'none')", [.int(file)])
        try db.run("INSERT INTO fts(rowid, name, body, extra) VALUES(?, ?, ?, ?)",
                   [.int(db.lastInsertID)] + Self.nameKeywordValues(path))
    }

    private func deleteSegments(of file: Int64, keepingName: Bool) throws {
        let filter = keepingName ? "AND kind != 'name'" : ""
        try db.run("DELETE FROM fts WHERE rowid IN (SELECT id FROM segments WHERE file = ? \(filter))", [.int(file)])
        try db.run("DELETE FROM segments WHERE file = ? \(filter)", [.int(file)])
    }

    /// "Screenshot 2026-10-01 at 9.41.07 PM.png" → searchable words.
    static func nameText(_ path: String) -> String {
        (FolderSelection.normalizedPath(path) as NSString).lastPathComponent
    }

    private static let cachedHome = FolderSelection.normalizedPath(FileManager.default.homeDirectoryForCurrentUser.path)

    /// The folders a file sits in, relative to the home folder ("Downloads Invoices"), as low-weight keywords.
    static func folderText(_ path: String, home: String = IndexStore.cachedHome) -> String {
        var folder = FolderSelection.normalizedPath((FolderSelection.normalizedPath(path) as NSString).deletingLastPathComponent)
        let normHome = FolderSelection.normalizedPath(home)
        if !normHome.isEmpty {
            if FolderSelection.samePath(folder, normHome) {
                folder = ""
            } else if FolderSelection.isInside(folder, normHome) {
                let drop = normHome.hasSuffix("/") ? normHome.count : normHome.count + 1
                folder = String(folder.dropFirst(drop))
            }
        }
        return folder.split(separator: "/").joined(separator: " ")
    }

    // MARK: Stats, Diagnostics & Maintenance

    public struct Counts: Sendable {
        public var byKindAndState: [String: [String: Int]] = [:]
        public var vectors = 0
        public var segments = 0
        /// Long files still being read (`unfinishedCount`), and their pages and chunks left.
        public var unfinished = 0
        public var left = 0
    }

    public struct FileIssueRecord: Sendable, Equatable {
        public let id: Int64
        public let path: String
        public let kind: FileKind
        public let state: String
        public let detail: String?
        public let size: Int64
        public let mtime: Double
        public let indexedAt: Double?

        public init(id: Int64, path: String, kind: FileKind, state: String, detail: String?,
                    size: Int64, mtime: Double, indexedAt: Double?) {
            self.id = id
            self.path = path
            self.kind = kind
            self.state = state
            self.detail = detail
            self.size = size
            self.mtime = mtime
            self.indexedAt = indexedAt
        }
    }

    public struct KindBreakdown: Sendable, Equatable {
        public let kind: FileKind
        public var files: Int
        public var searchable: Int
        public var pending: Int
        public var partial: Int
        public var failed: Int
        public var skipped: Int
        public var segments: Int
        public var vectors: Int
        public var sourceBytes: Int64
        public var vectorBytes: Int64

        public init(kind: FileKind, files: Int = 0, searchable: Int = 0, pending: Int = 0, partial: Int = 0,
                    failed: Int = 0, skipped: Int = 0, segments: Int = 0, vectors: Int = 0,
                    sourceBytes: Int64 = 0, vectorBytes: Int64 = 0) {
            self.kind = kind
            self.files = files
            self.searchable = searchable
            self.pending = pending
            self.partial = partial
            self.failed = failed
            self.skipped = skipped
            self.segments = segments
            self.vectors = vectors
            self.sourceBytes = sourceBytes
            self.vectorBytes = vectorBytes
        }
    }

    public struct StorageStats: Sendable, Equatable {
        public let dbBytes: Int64
        public let walBytes: Int64
        public let shmBytes: Int64
        public let pageSize: Int64
        public let pageCount: Int64
        public let freelistCount: Int64
        public var reclaimableBytes: Int64 { freelistCount * pageSize }

        public init(dbBytes: Int64, walBytes: Int64, shmBytes: Int64,
                    pageSize: Int64, pageCount: Int64, freelistCount: Int64) {
            self.dbBytes = dbBytes
            self.walBytes = walBytes
            self.shmBytes = shmBytes
            self.pageSize = pageSize
            self.pageCount = pageCount
            self.freelistCount = freelistCount
        }
    }

    public struct HealthReport: Sendable, Equatable {
        public let ok: Bool
        public let integrity: String
        public let schemaVersion: Int64
        public let orphanSegments: Int
        public let orphanFTS: Int
        public let missingNameSegments: Int
        public let stalePartials: Int
        public let storage: StorageStats
        public let warnings: [String]

        public init(ok: Bool, integrity: String, schemaVersion: Int64, orphanSegments: Int, orphanFTS: Int,
                    missingNameSegments: Int, stalePartials: Int, storage: StorageStats, warnings: [String]) {
            self.ok = ok
            self.integrity = integrity
            self.schemaVersion = schemaVersion
            self.orphanSegments = orphanSegments
            self.orphanFTS = orphanFTS
            self.missingNameSegments = missingNameSegments
            self.stalePartials = stalePartials
            self.storage = storage
            self.warnings = warnings
        }
    }

    public struct CompactReport: Sendable, Equatable {
        public let bytesBefore: Int64
        public let bytesAfter: Int64
        public let reclaimedBytes: Int64
        public let ftsOptimized: Bool
        public let walCheckpointed: Bool
        public let vacuumed: Bool
        public let ms: Int

        public init(bytesBefore: Int64, bytesAfter: Int64, reclaimedBytes: Int64,
                    ftsOptimized: Bool, walCheckpointed: Bool, vacuumed: Bool, ms: Int) {
            self.bytesBefore = bytesBefore
            self.bytesAfter = bytesAfter
            self.reclaimedBytes = reclaimedBytes
            self.ftsOptimized = ftsOptimized
            self.walCheckpointed = walCheckpointed
            self.vacuumed = vacuumed
            self.ms = ms
        }
    }

    public struct RootSummary: Sendable, Equatable {
        public var files: Int
        public var searchable: Int
        public var pending: Int
        public var unfinished: Int
        public var failed: Int
        public var skipped: Int
        public var kinds: [FileKind: Int]
        public var skippedReasons: [String: Int]

        public init(files: Int = 0, searchable: Int = 0, pending: Int = 0, unfinished: Int = 0,
                    failed: Int = 0, skipped: Int = 0, kinds: [FileKind: Int] = [:],
                    skippedReasons: [String: Int] = [:]) {
            self.files = files
            self.searchable = searchable
            self.pending = pending
            self.unfinished = unfinished
            self.failed = failed
            self.skipped = skipped
            self.kinds = kinds
            self.skippedReasons = skippedReasons
        }
    }

    public func counts() throws -> Counts {
        try db.readTransaction {
            var counts = Counts()
            try db.query("SELECT kind, state, COUNT(*) FROM files WHERE 1\(scopeSQL) GROUP BY kind, state", scopeValues) {
                counts.byKindAndState[$0.text(0) ?? "?", default: [:]][$0.text(1) ?? "?"] = Int($0.int(2))
            }
            (counts.unfinished, counts.left) = try unfinishedCount()
            // Counting via `modality != 'none'` lets SQLite satisfy the query from the covering index
            // `segments(file, kind, modality)` / `segments(kind, modality)` without scanning 1.5 KB vector BLOB pages.
            let inScope = scope == nil ? "" : " AND file IN (SELECT id FROM files WHERE 1\(scopeSQL))"
            try db.query("SELECT COUNT(*), COALESCE(SUM(modality != 'none'), 0) FROM segments WHERE kind != 'name'\(inScope)",
                         scopeValues) {
                counts.segments = Int($0.int(0))
                counts.vectors = Int($0.int(1))
            }
            return counts
        }
    }

    /// Paginated listing of files in `state` (typically `"failed"` or `"skipped"`), grouped by error/skip reason.
    public func filesWithState(_ state: String, limit: Int = 50, offset: Int = 0,
                               under root: String? = nil, kind: FileKind? = nil) throws
        -> (total: Int, byReason: [String: Int], items: [FileIssueRecord]) {
        let safeLimit = max(0, limit)
        let safeOffset = max(0, offset)
        var whereSQL = "state = ?\(scopeSQL)"
        var values: [SQLValue] = [.text(state)] + scopeValues
        if let root {
            let range = Self.pathRangeClause(under: [root])
            whereSQL += range.sql
            values += range.values
        }
        if let kind {
            whereSQL += " AND kind = ?"
            values.append(.text(kind.rawValue))
        }
        return try db.readTransaction {
            var total = 0
            var byReason: [String: Int] = [:]
            try db.query("""
                SELECT COALESCE(NULLIF(detail, ''), 'unknown'), COUNT(*) FROM files
                WHERE \(whereSQL) GROUP BY COALESCE(NULLIF(detail, ''), 'unknown')
                """, values) { row in
                let reason = row.text(0) ?? "unknown"
                let count = Int(row.int(1))
                total += count
                byReason[reason] = count
            }
            var items: [FileIssueRecord] = []
            if safeLimit > 0 {
                try db.query("""
                    SELECT id, path, kind, state, detail, size, mtime, indexed_at FROM files
                    WHERE \(whereSQL)
                    ORDER BY COALESCE(indexed_at, mtime) DESC, id DESC
                    LIMIT ? OFFSET ?
                    """, values + [.int(Int64(safeLimit)), .int(Int64(safeOffset))]) { row in
                    items.append(FileIssueRecord(
                        id: row.int(0),
                        path: row.text(1) ?? "",
                        kind: FileKind(rawValue: row.text(2) ?? "") ?? .doc,
                        state: row.text(3) ?? state,
                        detail: row.text(4),
                        size: row.int(5),
                        mtime: row.double(6),
                        indexedAt: row.isNull(7) ? nil : row.double(7)
                    ))
                }
            }
            return (total, byReason, items)
        }
    }

    public func failedFilesDetailed(limit: Int = 50, offset: Int = 0,
                                    under root: String? = nil, kind: FileKind? = nil) throws
        -> (total: Int, byReason: [String: Int], items: [FileIssueRecord]) {
        try filesWithState("failed", limit: limit, offset: offset, under: root, kind: kind)
    }

    public func skippedFilesDetailed(limit: Int = 50, offset: Int = 0,
                                     under root: String? = nil, kind: FileKind? = nil) throws
        -> (total: Int, byReason: [String: Int], items: [FileIssueRecord]) {
        try filesWithState("skipped", limit: limit, offset: offset, under: root, kind: kind)
    }

    /// Re-queues matching `state = 'failed'` files back to `'pending'`, dropping any non-name segments and clearing
    /// error metadata atomically inside a write transaction.
    @discardableResult
    public func requeueFailed(paths: [String]? = nil, under root: String? = nil,
                              kind: FileKind? = nil) throws -> (requeued: Int, ids: [Int64]) {
        try requeueFailedImpl(paths: paths, roots: [], under: root, kind: kind)
    }

    /// Re-queues all failed files under one or more `roots` (plus any explicit `paths`, deduplicated by file ID).
    /// When `roots` is non-empty and matches no files (and `paths` is nil/empty), returns `(0, [])` instead of
    /// requeuing all failed files.
    @discardableResult
    public func requeueFailed(paths: [String]? = nil, roots: [String], under: String? = nil,
                              kind: FileKind? = nil) throws -> (requeued: Int, ids: [Int64]) {
        try requeueFailedImpl(paths: paths, roots: roots, under: under, kind: kind)
    }

    private func requeueFailedImpl(paths: [String]?, roots: [String], under: String?,
                                  kind: FileKind?) throws -> (requeued: Int, ids: [Int64]) {
        let hasRoots = !roots.isEmpty
        if !hasRoots, let paths, paths.isEmpty { return (0, []) }
        let hasPaths = paths.map { !$0.isEmpty } ?? false
        return try db.withBusyTimeout(15000) {
            try db.transaction {
                var filterWhere = ""
                var filterValues: [SQLValue] = []
                if let under {
                    let range = Self.pathRangeClause(under: [under])
                    filterWhere += range.sql
                    filterValues += range.values
                }
                if let kind {
                    filterWhere += " AND kind = ?"
                    filterValues.append(.text(kind.rawValue))
                }

                var ids: [Int64] = []
                var seenIDs = Set<Int64>()

                func collectPaths(_ targetPaths: [String]) throws {
                    var spellings: [String] = []
                    var seenSpellings = Set<String>()
                    for path in targetPaths {
                        let norm = FolderSelection.normalizedPath(path)
                        let real = FolderSelection.normalizedPath(FolderSelection.realPath(norm))
                        for raw in [path, norm, real] {
                            #if os(Windows)
                            let candidate = Self.asciiLowercased(FolderSelection.normalizedPath(raw))
                            #else
                            let candidate = raw
                            #endif
                            if seenSpellings.insert(candidate).inserted {
                                spellings.append(candidate)
                            }
                        }
                    }
                    var start = 0
                    while start < spellings.count {
                        let end = min(start + 400, spellings.count)
                        let slice = Array(spellings[start..<end])
                        let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
                        #if os(Windows)
                        let pathCond = "LOWER(replace(path, '\\', '/')) IN (\(placeholders))"
                        #else
                        let pathCond = "path IN (\(placeholders))"
                        #endif
                        let sql = "SELECT id FROM files WHERE state = 'failed'\(filterWhere) AND \(pathCond)"
                        try db.query(sql, filterValues + slice.map(SQLValue.text)) { row in
                            let id = row.int(0)
                            if seenIDs.insert(id).inserted { ids.append(id) }
                        }
                        start = end
                    }
                }

                if hasRoots {
                    let range = Self.pathRangeClause(under: roots)
                    let sql = "SELECT id FROM files WHERE state = 'failed'\(scopeSQL)\(range.sql)\(filterWhere)"
                    try db.query(sql, scopeValues + range.values + filterValues) { row in
                        let id = row.int(0)
                        if seenIDs.insert(id).inserted { ids.append(id) }
                    }
                    if hasPaths, let paths {
                        try collectPaths(paths)
                    }
                } else if let paths {
                    try collectPaths(paths)
                } else {
                    try db.query("SELECT id FROM files WHERE state = 'failed'\(scopeSQL)\(filterWhere)",
                                 scopeValues + filterValues) { row in
                        let id = row.int(0)
                        if seenIDs.insert(id).inserted { ids.append(id) }
                    }
                }

                guard !ids.isEmpty else { return (0, []) }
                var start = 0
                while start < ids.count {
                    let end = min(start + 500, ids.count)
                    let list = ids[start..<end].map(String.init).joined(separator: ",")
                    try db.run("DELETE FROM fts WHERE rowid IN (SELECT id FROM segments WHERE file IN (\(list)) AND kind != 'name')")
                    try db.run("DELETE FROM segments WHERE file IN (\(list)) AND kind != 'name'")
                    try db.run("""
                        UPDATE files SET state = 'pending', detail = NULL, info = NULL, indexed_at = NULL
                        WHERE id IN (\(list))
                        """)
                    start = end
                }
                return (ids.count, ids)
            }
        }
    }

    /// Per-kind counts, source bytes, segments, and vector storage across the index (in one consistent read snapshot).
    public func breakdown() throws -> [KindBreakdown] {
        let bytesPerVector = Int64(Vectors.dimension * MemoryLayout<Float16>.stride)
        return try db.readTransaction {
            var map: [FileKind: KindBreakdown] = [:]
            try db.query("""
                SELECT kind, state, COUNT(*), COALESCE(SUM(size), 0)
                FROM files WHERE 1\(scopeSQL) GROUP BY kind, state
                """, scopeValues) { row in
                guard let kind = FileKind(rawValue: row.text(0) ?? "") else { return }
                let state = row.text(1) ?? ""
                let count = Int(row.int(2))
                let bytes = row.int(3)
                var entry = map[kind] ?? KindBreakdown(kind: kind)
                entry.files += count
                entry.sourceBytes += bytes
                switch state {
                case "done":
                    entry.searchable += count
                case "partial":
                    entry.searchable += count
                    entry.partial += count
                case "pending":
                    entry.pending += count
                case "failed":
                    entry.failed += count
                case "skipped":
                    entry.skipped += count
                default:
                    break
                }
                map[kind] = entry
            }

            let scopeJoin: (sql: String, values: [SQLValue]) = scope.map { Self.pathRangeClause(under: $0, column: "f.path") }
                ?? (sql: "", values: [])
            try db.query("""
                SELECT f.kind, COUNT(*), COALESCE(SUM(s.modality != 'none'), 0)
                FROM segments s JOIN files f ON f.id = s.file
                WHERE s.kind != 'name'\(scopeJoin.sql)
                GROUP BY f.kind
                """, scopeJoin.values) { row in
                guard let kind = FileKind(rawValue: row.text(0) ?? "") else { return }
                let segs = Int(row.int(1))
                let vecs = Int(row.int(2))
                var entry = map[kind] ?? KindBreakdown(kind: kind)
                entry.segments = segs
                entry.vectors = vecs
                entry.vectorBytes = Int64(vecs) * bytesPerVector
                map[kind] = entry
            }
            return FileKind.allCases.compactMap { map[$0] }
        }
    }

    /// On-disk database, WAL, SHM sizes and SQLite page/freelist metrics.
    public func storageStats() throws -> StorageStats {
        var pageSize: Int64 = 0
        var pageCount: Int64 = 0
        var freelistCount: Int64 = 0
        try db.readTransaction {
            try db.query("PRAGMA page_size") { pageSize = $0.int(0) }
            try db.query("PRAGMA page_count") { pageCount = $0.int(0) }
            try db.query("PRAGMA freelist_count") { freelistCount = $0.int(0) }
        }
        return StorageStats(
            dbBytes: Self.fileSize(atPath: file.path),
            walBytes: Self.fileSize(atPath: file.path + "-wal"),
            shmBytes: Self.fileSize(atPath: file.path + "-shm"),
            pageSize: pageSize,
            pageCount: pageCount,
            freelistCount: freelistCount
        )
    }

    /// Runs SQLite integrity and logical consistency checks in one read snapshot.
    public func healthCheck(deep: Bool = false) throws -> HealthReport {
        try db.readTransaction {
            var integrityLines: [String] = []
            try db.query(deep ? "PRAGMA integrity_check(10)" : "PRAGMA quick_check(1)") { row in
                if let line = row.text(0) { integrityLines.append(line) }
            }
            let integrity = integrityLines.first ?? "unknown"
            var schemaVersion: Int64 = 0
            try db.query("PRAGMA user_version") { schemaVersion = $0.int(0) }

            var orphanSegments = 0
            try db.query("SELECT COUNT(*) FROM segments s LEFT JOIN files f ON f.id = s.file WHERE f.id IS NULL") {
                orphanSegments = Int($0.int(0))
            }
            var orphanFTS = 0
            try db.query("SELECT COUNT(*) FROM fts LEFT JOIN segments s ON s.id = fts.rowid WHERE s.id IS NULL") {
                orphanFTS = Int($0.int(0))
            }
            var missingNameSegments = 0
            try db.query("""
                SELECT COUNT(*) FROM files f
                WHERE NOT EXISTS (SELECT 1 FROM segments s WHERE s.file = f.id AND s.kind = 'name')
                """) { missingNameSegments = Int($0.int(0)) }
            var stalePartials = 0
            try db.query("""
                SELECT COUNT(*) FROM files
                WHERE state = 'partial'
                  AND (info IS NULL OR json_extract(info, '$.read_to') IS NULL OR json_extract(info, '$.read_end') IS NULL)
                """) { stalePartials = Int($0.int(0)) }

            let storage = try storageStats()
            var warnings: [String] = []
            if integrity != "ok" {
                warnings.append("integrity check failed: \(integrity)")
                for extra in integrityLines.dropFirst() { warnings.append(extra) }
            }
            if orphanSegments > 0 { warnings.append("\(orphanSegments) orphan segment(s) without a file row") }
            if orphanFTS > 0 { warnings.append("\(orphanFTS) orphan FTS row(s) without a segment") }
            if missingNameSegments > 0 { warnings.append("\(missingNameSegments) file(s) missing filename search segment") }
            if stalePartials > 0 { warnings.append("\(stalePartials) partial file(s) missing read_to/read_end metadata") }
            if storage.walBytes > 64 * 1024 * 1024 {
                warnings.append("WAL file is large (\(storage.walBytes / (1024 * 1024)) MB); consider running compact")
            }
            if storage.reclaimableBytes > 16 * 1024 * 1024, storage.dbBytes > 0,
               Double(storage.reclaimableBytes) / Double(storage.dbBytes) > 0.2 {
                warnings.append("database has \(storage.reclaimableBytes / (1024 * 1024)) MB reclaimable; consider running compact")
            }
            let ok = integrity == "ok" && orphanSegments == 0 && orphanFTS == 0
                && missingNameSegments == 0 && stalePartials == 0
            return HealthReport(
                ok: ok,
                integrity: integrity,
                schemaVersion: schemaVersion,
                orphanSegments: orphanSegments,
                orphanFTS: orphanFTS,
                missingNameSegments: missingNameSegments,
                stalePartials: stalePartials,
                storage: storage,
                warnings: warnings
            )
        }
    }

    /// Optimizes FTS5, checkpoints the WAL, optionally runs `VACUUM`, and updates SQLite planner statistics.
    public func compact(vacuum: Bool = true, optimizeFTS: Bool = true) throws -> CompactReport {
        try compact(vacuum: vacuum, optimizeFTS: optimizeFTS, busyTimeoutMs: 60000)
    }

    func compact(vacuum: Bool, optimizeFTS: Bool, busyTimeoutMs: Int32?) throws -> CompactReport {
        let started = Date()
        let before = try storageStats()
        let bytesBefore = before.dbBytes + before.walBytes + before.shmBytes
        var ftsOptimized = false
        var walCheckpointed = false
        var vacuumed = false
        let work = {
            if optimizeFTS {
                try self.db.execute("INSERT INTO fts(fts) VALUES('optimize');")
                ftsOptimized = true
            }
            var busy: Int64 = 1
            try self.db.query("PRAGMA wal_checkpoint(TRUNCATE)") { busy = $0.int(0) }
            if busy == 0 { walCheckpointed = true }
            if vacuum {
                try self.db.execute("VACUUM;")
                vacuumed = true
            }
            try self.db.execute("PRAGMA optimize;")
            busy = 1
            try self.db.query("PRAGMA wal_checkpoint(TRUNCATE)") { busy = $0.int(0) }
            walCheckpointed = (busy == 0)
        }
        if let busyTimeoutMs {
            try db.withBusyTimeout(busyTimeoutMs, work)
        } else {
            try work()
        }
        let after = try storageStats()
        let bytesAfter = after.dbBytes + after.walBytes + after.shmBytes
        let reclaimedBytes = max(0, bytesBefore - bytesAfter)
        let ms = max(0, Int(Date().timeIntervalSince(started) * 1000))
        return CompactReport(
            bytesBefore: bytesBefore,
            bytesAfter: bytesAfter,
            reclaimedBytes: reclaimedBytes,
            ftsOptimized: ftsOptimized,
            walCheckpointed: walCheckpointed,
            vacuumed: vacuumed,
            ms: ms
        )
    }

    /// State counts, per-kind counts, and skip reasons for indexed files under `root`.
    public func rootSummary(under root: String) throws -> RootSummary {
        let range = Self.pathRangeClause(under: [root])
        return try db.readTransaction {
            var summary = RootSummary()
            try db.query("SELECT kind, state, COUNT(*) FROM files WHERE 1\(range.sql) GROUP BY kind, state", range.values) { row in
                let kind = FileKind(rawValue: row.text(0) ?? "")
                let state = row.text(1) ?? ""
                let count = Int(row.int(2))
                summary.files += count
                if let kind { summary.kinds[kind, default: 0] += count }
                switch state {
                case "done":
                    summary.searchable += count
                case "partial":
                    summary.searchable += count
                    summary.unfinished += count
                case "pending":
                    summary.pending += count
                case "failed":
                    summary.failed += count
                default:
                    summary.skipped += count
                }
            }
            if summary.skipped > 0 {
                try db.query("""
                    SELECT COALESCE(NULLIF(detail, ''), 'not read'), COUNT(*) FROM files
                    WHERE state NOT IN ('done', 'partial', 'pending', 'failed')\(range.sql)
                    GROUP BY COALESCE(NULLIF(detail, ''), 'not read')
                    """, range.values) { row in
                    let reason = row.text(0) ?? "not read"
                    summary.skippedReasons[reason, default: 0] += Int(row.int(1))
                }
            }
            return summary
        }
    }
}

public typealias FileIssueRecord = IndexStore.FileIssueRecord
public typealias KindBreakdown = IndexStore.KindBreakdown
public typealias StorageStats = IndexStore.StorageStats
public typealias HealthReport = IndexStore.HealthReport
public typealias CompactReport = IndexStore.CompactReport
public typealias RootSummary = IndexStore.RootSummary
