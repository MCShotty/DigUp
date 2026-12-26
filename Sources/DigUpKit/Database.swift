import Foundation
#if canImport(SQLite3)
import SQLite3   // the system's (3.51 on macOS 26, FTS5 built in)
#else
import CSQLite   // the amalgamation in Vendor/sqlite, with FTS5 (scripts/fetch-vendor.sh)
#endif

/// A thin wrapper over SQLite. One connection, used from one thread.
public final class Database {
    public struct Failure: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    let handle: OpaquePointer
    public let isReadOnly: Bool
    private var statementCache: [String: (statement: Statement, lastUsed: UInt64)] = [:]
    private var statementCacheClock: UInt64 = 0
    private static let statementCacheLimit = 64
    private var busyTimeoutMs: Int32 = 5000

    public init(path: String, readOnly: Bool = false) throws {
        self.isReadOnly = readOnly
        var db: OpaquePointer?
        let flags: Int32 = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open \(path)"
            sqlite3_close(db)
            throw Failure(message: message)
        }
        handle = db
        sqlite3_busy_timeout(db, busyTimeoutMs)
        if readOnly {
            try execute("PRAGMA query_only = ON; PRAGMA temp_store = MEMORY;")
        } else {
            // Two processes opening a new index at once (a shell starts its search and index helpers together): the switch
            // to WAL can fail at once with "database is locked" rather than wait (SQLite's rule against deadlocks), so it's
            // tried again for up to five seconds.
            var tries = 0
            while true {
                do {
                    try execute("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;")
                    break
                } catch where sqlite3_errcode(db) == SQLITE_BUSY && tries < 50 {
                    tries += 1
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
            // Keyword search (bm25 over FTS5) spends most of its time pinning purgeable page-cache pages on macOS.
            // Mapping the file skips that path; on a 64k-vector index keystroke search is ~2× faster (issue #93).
            // A 32 MB page cache, in-memory temp store, and 64 MB WAL journal size limit keep bulk syncs fast and bound
            // post-checkpoint `-wal` disk usage.
            try execute("""
                PRAGMA mmap_size = 1073741824; PRAGMA cache_size = -32768; PRAGMA temp_store = MEMORY;
                PRAGMA journal_size_limit = 67108864;
                """)
        }
    }

    deinit {
        statementCache.removeAll()
        sqlite3_close_v2(handle)
    }

    /// Runs `body` with at least `milliseconds` of SQLite busy wait, restoring the prior timeout afterward without
    /// invalidating cached prepared statements.
    func withBusyTimeout<T>(_ milliseconds: Int32, _ body: () throws -> T) rethrows -> T {
        let previous = busyTimeoutMs
        let target = max(previous, milliseconds)
        if target != previous {
            busyTimeoutMs = target
            sqlite3_busy_timeout(handle, target)
        }
        defer {
            if busyTimeoutMs != previous {
                busyTimeoutMs = previous
                sqlite3_busy_timeout(handle, previous)
            }
        }
        return try body()
    }

    public func execute(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? errorMessage
            sqlite3_free(error)
            throw Failure(message: "\(message) (in: \(sql.prefix(120)))")
        }
        // DDL can invalidate cached prepared statements (e.g. DROP/ALTER TABLE during migrations).
        let trimmed = sql.drop { $0.isWhitespace }
        if !trimmed.hasPrefix("BEGIN"), !trimmed.hasPrefix("COMMIT"), !trimmed.hasPrefix("ROLLBACK"),
           !trimmed.hasPrefix("SAVEPOINT"), !trimmed.hasPrefix("RELEASE") {
            statementCache.removeAll()
        }
    }

    private static func shouldCache(_ sql: String) -> Bool {
        // Dynamic IN (...) lists produce unique SQL strings per query and would churn the cache.
        !sql.contains(" IN (")
    }

    var cachedStatementCount: Int { statementCache.count }
    func hasCachedStatement(_ sql: String) -> Bool { statementCache[sql] != nil }

    /// Runs `sql` with `values` bound and calls `row` for each result row.
    public func query(_ sql: String, _ values: [SQLValue] = [], row: (Statement) throws -> Void = { _ in }) throws {
        try queryStopping(sql, values) { statement in
            try row(statement)
            return true
        }
    }

    /// Runs `sql` with `values` bound and calls `row` for each result row until `row` returns `false` or rows end.
    func queryStopping(_ sql: String, _ values: [SQLValue] = [], row: (Statement) throws -> Bool) throws {
        let cacheable = Self.shouldCache(sql)
        let statement = try (cacheable ? statementCache.removeValue(forKey: sql)?.statement : nil) ?? Statement(self, sql)
        defer {
            statement.reset()
            if cacheable {
                statementCacheClock &+= 1
                if statementCache[sql] == nil, statementCache.count >= Self.statementCacheLimit {
                    if let oldest = statementCache.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
                        statementCache.removeValue(forKey: oldest)
                    }
                }
                statementCache[sql] = (statement, statementCacheClock)
            }
        }
        try statement.bind(values)
        while try statement.step() {
            if try !row(statement) { break }
        }
    }

    public func run(_ sql: String, _ values: [SQLValue] = []) throws { try query(sql, values) }

    /// Inside another transaction, a savepoint: its failure undoes only its own writes, and the outer one goes on.
    private var transactionDepth = 0
    /// True while a `BEGIN DEFERRED` read snapshot is active; write transactions inside it would upgrade a reader to a
    /// writer under WAL and fail immediately with `SQLITE_BUSY` ignoring `busy_timeout`.
    private var inReadTransaction = false

    @discardableResult
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        if isReadOnly {
            throw Failure(message: "cannot start a write transaction on a read-only database")
        }
        if inReadTransaction {
            throw Failure(message: "cannot start a write transaction inside a readTransaction")
        }
        let depth = transactionDepth
        transactionDepth += 1
        defer { transactionDepth -= 1 }
        let savepoint = "digup\(depth)"
        try execute(depth == 0 ? "BEGIN IMMEDIATE" : "SAVEPOINT \(savepoint)")
        do {
            let result = try body()
            try execute(depth == 0 ? "COMMIT" : "RELEASE \(savepoint)")
            return result
        } catch {
            if depth == 0 {
                try? execute("ROLLBACK")
            } else {
                try? execute("ROLLBACK TO \(savepoint)")
                try? execute("RELEASE \(savepoint)")
            }
            throw error
        }
    }

    /// Runs `body` in a write transaction when none is active, avoiding nested `SAVEPOINT` overhead when an outer
    /// batch transaction already wraps the work.
    @discardableResult
    public func ensureTransaction<T>(_ body: () throws -> T) throws -> T {
        if isReadOnly {
            throw Failure(message: "cannot start a write transaction on a read-only database")
        }
        if inReadTransaction {
            throw Failure(message: "cannot start a write transaction inside a readTransaction")
        }
        if transactionDepth > 0 { return try body() }
        return try transaction(body)
    }

    /// Runs `body` inside a single `BEGIN DEFERRED` read snapshot when no transaction is active, so multiple SELECTs
    /// observe a consistent point-in-time view under concurrent WAL writes without blocking writers.
    @discardableResult
    public func readTransaction<T>(_ body: () throws -> T) throws -> T {
        if transactionDepth > 0 { return try body() }
        transactionDepth += 1
        inReadTransaction = true
        defer {
            inReadTransaction = false
            transactionDepth -= 1
        }
        try execute("BEGIN DEFERRED")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public var lastInsertID: Int64 { sqlite3_last_insert_rowid(handle) }
    var errorMessage: String { String(cString: sqlite3_errmsg(handle)) }
}

public enum SQLValue {
    case int(Int64), double(Double), text(String), blob(Data), null

    static func optional(_ text: String?) -> SQLValue { text.map { .text($0) } ?? .null }
    static func optional(_ number: Double?) -> SQLValue { number.map { .double($0) } ?? .null }
}

public final class Statement {
    private let statement: OpaquePointer
    private let dbHandle: OpaquePointer

    init(_ db: Database, _ sql: String) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db.handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Database.Failure(message: "\(db.errorMessage) (in: \(sql.prefix(160)))")
        }
        self.statement = statement
        self.dbHandle = db.handle
    }

    deinit { sqlite3_finalize(statement) }

    private var errorMessage: String { String(cString: sqlite3_errmsg(dbHandle)) }

    func reset() {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
    }

    func bind(_ values: [SQLValue]) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32
            switch value {
            case .int(let number): status = sqlite3_bind_int64(statement, index, number)
            case .double(let number): status = sqlite3_bind_double(statement, index, number)
            case .text(let text):
                var copy = text
                status = copy.withUTF8 { buffer in
                    if buffer.isEmpty {
                        var zero: CChar = 0
                        return sqlite3_bind_text(statement, index, &zero, 0, transient)
                    }
                    return buffer.withMemoryRebound(to: CChar.self) { chars in
                        sqlite3_bind_text(statement, index, chars.baseAddress, Int32(chars.count), transient)
                    }
                }
            case .blob(let data):
                if data.isEmpty {
                    var zero: UInt8 = 0
                    status = sqlite3_bind_blob(statement, index, &zero, 0, transient)
                } else {
                    status = data.withUnsafeBytes {
                        sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transient)
                    }
                }
            case .null: status = sqlite3_bind_null(statement, index)
            }
            guard status == SQLITE_OK else { throw Database.Failure(message: errorMessage) }
        }
    }

    func step() throws -> Bool {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw Database.Failure(message: errorMessage)
        }
    }

    public func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
    public func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
    public func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }

    public func text(_ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        guard let bytes = sqlite3_column_text(statement, column) else { return "" }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    public func blob(_ column: Int32) -> Data? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    /// Copies the blob at `column` into `destination` when its length is exactly `bytes` (loading vectors into the
    /// matrix without a `Data` intermediate; ~17% faster on a 64k-vector index, issue #93).
    public func copyBlob(_ column: Int32, to destination: UnsafeMutableRawPointer, bytes: Int) -> Bool {
        guard let source = sqlite3_column_blob(statement, column),
              Int(sqlite3_column_bytes(statement, column)) == bytes else { return false }
        destination.copyMemory(from: source, byteCount: bytes)
        return true
    }
}

/// SQLITE_TRANSIENT: SQLite copies bound text/blobs, so Swift's temporary buffers are safe to pass.
private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
