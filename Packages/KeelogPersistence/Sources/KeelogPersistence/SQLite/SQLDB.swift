import Foundation
import os
import SQLite3

/// Actor-based wrapper over the system libsqlite3 (ADR-002: no vendored copy).
///
/// Design notes / contract for later lanes (WI-004 repos, pipelines, UI):
///
/// - One connection per `SQLDB` instance. All access is serialized by actor
///   isolation, so the handle is never touched concurrently; strict-Sendable
///   is preserved without `@unchecked` hacks by keeping the `OpaquePointer`
///   as a plain (non-Sendable) actor-isolated stored property.
/// - Connection pragmas applied on every open: `journal_mode=WAL` (persists
///   on file DBs; a `:memory:` DB reports `memory`), `foreign_keys=ON` (this
///   one is per-connection, so it must be set on open — architecture §5),
///   `busy_timeout=5000`, extended result codes.
/// - `transaction { … }` nests via SAVEPOINTs. *Caveat:* Swift actors are
///   reentrant at `await` points, so an unrelated task calling `run` while a
///   transaction body is suspended could interleave writes into the open
///   transaction. Repos must therefore funnel *all* writes for a logical
///   unit through one `transaction` body and not spawn sibling writes.
/// - Prepared statements are cached by SQL text (`sqlite3_prepare_v2` once,
///   reset-and-rebind per execution); see `debugCachedStatementCount`.
public actor SQLDB {
    /// SQLite's own result codes plus a mapped constraint subtype, so callers
    /// can branch on FK vs UNIQUE without string-matching.
    public struct Failure: Error, Sendable, CustomStringConvertible, Equatable {
        /// `sqlite3_errcode`. With extended result codes enabled (which this
        /// wrapper always does), sqlite returns the *extended* value here;
        /// the primary class is `primaryCode`.
        public let code: Int32
        /// `sqlite3_extended_errcode`, e.g. `SQLITE_CONSTRAINT_FOREIGNKEY`.
        public let extendedCode: Int32
        /// Primary result class (`code & 0xFF`), e.g. `SQLITE_CONSTRAINT`.
        public var primaryCode: Int32 { code & 0xFF }
        /// `sqlite3_errmsg` at failure time.
        public let message: String
        /// The SQL that failed (never contains interpolated user data under
        /// the bind discipline above — safe for logs).
        public let sql: String

        public var isConstraintViolation: Bool { primaryCode == SQLITE_CONSTRAINT }
        public var isForeignKeyViolation: Bool { extendedCode == sqliteConstraintForeignKey }
        public var isUniqueViolation: Bool { extendedCode == sqliteConstraintUnique }
        public var isBusy: Bool { primaryCode == SQLITE_BUSY || primaryCode == SQLITE_LOCKED }

        public var description: String {
            "SQLDB.Failure(code: \(code), extended: \(extendedCode), message: \(message), sql: \(sql))"
        }
    }

    /// Upper bound on the prepared-statement cache; oldest entries finalize
    /// first when exceeded.
    static let statementCacheLimit = 256

    public nonisolated let path: String

    private var db: OpaquePointer?
    private var cache: [String: OpaquePointer] = [:]
    private var cacheOrder: [String] = []
    private var txDepth = 0
    private nonisolated static let log = Logger(subsystem: "com.keelog.app", category: "SQLDB")

    /// Connection-level sqlite setup, run from `init` (which is
    /// nonisolated): busy timeout, extended result codes, §5 pragmas.
    /// Takes the raw handle directly because no actor method is callable
    /// from a synchronous actor `init`.
    private nonisolated static func configure(handle: OpaquePointer) throws {
        _ = sqlite3_busy_timeout(handle, 5_000)
        _ = sqlite3_extended_result_codes(handle, 1)
        // §5 line 114: journal_mode persists on file DBs; foreign_keys is
        // per-connection, so it must be set on every open.
        for pragma in ["PRAGMA journal_mode=WAL", "PRAGMA foreign_keys=ON"] {
            var errmsg: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(handle, pragma, nil, nil, &errmsg)
            if rc != SQLITE_OK {
                let msg = errmsg.map { String(cString: $0) } ?? "pragma failed"
                sqlite3_free(errmsg)
                throw Failure(code: rc, extendedCode: rc, message: msg, sql: pragma)
            }
        }
    }

    /// Open (or create) a database at `path`; pass `":memory:"` for an
    /// ephemeral in-memory database.
    public init(path: String) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(
            path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX,
            nil
        )
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
            sqlite3_close(handle)
            throw Failure(code: rc, extendedCode: rc, message: msg, sql: "<open>")
        }
        self.path = path
        db = handle
        try Self.configure(handle: handle)
        Self.log.info("opened \(path, privacy: .public)")
    }

    /// Convenience for `:memory:` (tests, scratch DBs).
    public static func openMemory() throws -> SQLDB {
        try SQLDB(path: ":memory:")
    }

    public init(fileURL: URL) throws {
        try self.init(path: fileURL.path)
    }

    /// Version of the system libsqlite3 actually linked (ADR-002).
    public nonisolated static func sqliteLibraryVersion() -> String {
        KeelogPersistenceInfo.sqliteVersion()
    }

    /// Finalize cached statements and close the connection. Cached-statement
    /// handles are owned by the actor (actors cannot run a `deinit`), so
    /// long-lived DBs should call this when done; a leaked `SQLDB` leaks only
    /// one sqlite connection until process exit.
    public func close() throws {
        for (_, stmt) in cache { sqlite3_finalize(stmt) }
        cache = [:]
        cacheOrder = []
        guard let db else { return }
        self.db = nil
        let rc = sqlite3_close(db)
        guard rc == SQLITE_OK else {
            throw Failure(code: rc, extendedCode: rc, message: "sqlite3_close failed (unfinalized statements?)", sql: "<close>")
        }
        Self.log.info("closed \(self.path, privacy: .public)")
    }

    // MARK: - Statement cache

    private func cachedStatement(for sql: String) throws -> OpaquePointer {
        if let stmt = cache[sql] { return stmt }
        let handle = try openHandle()
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw lastFailure(handle, sql: sql)
        }
        cache[sql] = stmt
        cacheOrder.append(sql)
        while cacheOrder.count > Self.statementCacheLimit {
            let old = cacheOrder.removeFirst()
            if let stale = cache.removeValue(forKey: old) { sqlite3_finalize(stale) }
        }
        return stmt
    }

    /// Test seam: number of live prepared statements in the cache.
    var debugCachedStatementCount: Int { cacheOrder.count }

    private func openHandle() throws -> OpaquePointer {
        guard let db else { throw Failure(code: SQLITE_MISUSE, extendedCode: SQLITE_MISUSE, message: "SQLDB is closed", sql: "<handle>") }
        return db
    }

    private func lastFailure(_ handle: OpaquePointer, sql: String) -> Failure {
        Failure(
            code: sqlite3_errcode(handle),
            extendedCode: sqlite3_extended_errcode(handle),
            message: String(cString: sqlite3_errmsg(handle)),
            sql: sql
        )
    }

    /// The `SQLITE_TRANSIENT` destructor (`(sqlite3_destructor_type)-1`).
    private var transient: sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }

    private func bind(_ stmt: OpaquePointer, _ params: [ColumnValue], sql: String) throws {
        let handle = try openHandle()
        _ = sqlite3_reset(stmt)
        _ = sqlite3_clear_bindings(stmt)
        for (offset, value) in params.enumerated() {
            let i = Int32(offset + 1) // sqlite bind indexes are 1-based
            let rc: Int32
            switch value {
            case .null:
                rc = sqlite3_bind_null(stmt, i)
            case let .int(v):
                rc = sqlite3_bind_int64(stmt, i, v)
            case let .double(v):
                rc = sqlite3_bind_double(stmt, i, v)
            case let .text(v):
                rc = v.withCString { sqlite3_bind_text(stmt, i, $0, -1, transient) }
            }
            if rc != SQLITE_OK { throw lastFailure(handle, sql: sql) }
        }
    }

    private func columnValue(_ stmt: OpaquePointer, _ col: Int32) -> ColumnValue {
        switch sqlite3_column_type(stmt, col) {
        case SQLITE_INTEGER: .int(sqlite3_column_int64(stmt, col))
        case SQLITE_FLOAT: .double(sqlite3_column_double(stmt, col))
        case SQLITE_NULL: .null
        default:
            // SQLITE_TEXT, and SQLITE_BLOB defensively (see ColumnValue doc).
            if let cStr = sqlite3_column_text(stmt, col) {
                .text(String(cString: cStr))
            } else {
                .null
            }
        }
    }

    // MARK: - Public SQL surface

    /// Execute one or more statements with **no** parameters (DDL, PRAGMA).
    /// Parameterized statements must go through `run`/`query` and bind.
    public func exec(_ sql: String) throws {
        _ = try execLiteral(sql)
    }

    /// Shared literal-exec path; used by init/pragmas/transactions. Multi
    /// statement via sqlite3_exec (fine for scripts/DDL — statement caching
    /// exists for the bind path, not one-shot DDL).
    @discardableResult
    private func execLiteral(_ sql: String) throws -> String {
        let handle = try openHandle()
        var errmsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errmsg)
        if rc != SQLITE_OK {
            let msg = errmsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(errmsg)
            throw Failure(code: rc, extendedCode: sqlite3_extended_errcode(handle), message: msg, sql: sql)
        }
        // Read pragma output (if any) is intentionally dropped here; callers
        // that need values use `query`.
        return sql
    }

    /// Run a parameterized statement to completion; returns
    /// `sqlite3_last_insert_rowid` (0 for statements that don't insert —
    /// call `changes()` for the affected-row count).
    @discardableResult
    public func run(_ sql: String, params: any SQLParameter...) throws -> Int64 {
        try run(sql, params: params)
    }

    /// Array-taking sibling of `run(_:params:)`.
    @discardableResult
    public func run(_ sql: String, params: [any SQLParameter]) throws -> Int64 {
        let handle = try openHandle()
        let stmt = try cachedStatement(for: sql)
        try bind(stmt, params.map(\.columnValue), sql: sql)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw lastFailure(handle, sql: sql)
        }
        _ = sqlite3_reset(stmt)
        return sqlite3_last_insert_rowid(handle)
    }

    /// `sqlite3_changes` for the most recent INSERT/UPDATE/DELETE.
    public func changes() throws -> Int {
        Int(sqlite3_changes(try openHandle()))
    }

    /// Run a statement and return its affected-row count **atomically**.
    /// Because actors are reentrant at `await`, reading `changes()` as a
    /// second hop after `run` could observe *another* task's write; every
    /// repository UPDATE/DELETE goes through this single actor hop
    /// (WI-003 reentrancy note).
    @discardableResult
    public func runReturningChanges(_ sql: String, params: any SQLParameter...) throws -> Int {
        try runReturningChanges(sql, params: params)
    }

    /// Array-taking sibling of `runReturningChanges(_:)`.
    @discardableResult
    public func runReturningChanges(_ sql: String, params: [any SQLParameter]) throws -> Int {
        let handle = try openHandle()
        _ = try run(sql, params: params)
        return Int(sqlite3_changes(handle))
    }

    /// Query returning positional rows (WI-003 card contract:
    /// `query(_:_:) -> [[ColumnValue]]`). Use `rows(_:params:)` for
    /// column-name-keyed access.
    public func query(_ sql: String, _ params: any SQLParameter...) throws -> [[ColumnValue]] {
        try query(sql, params: params)
    }

    /// Array-taking sibling of `query(_:_:)`.
    public func query(_ sql: String, params: [any SQLParameter]) throws -> [[ColumnValue]] {
        let handle = try openHandle()
        let stmt = try cachedStatement(for: sql)
        try bind(stmt, params.map(\.columnValue), sql: sql)
        defer { _ = sqlite3_reset(stmt) }
        let columnCount = sqlite3_column_count(stmt)
        var out: [[ColumnValue]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                var row: [ColumnValue] = []
                row.reserveCapacity(Int(columnCount))
                for col in 0..<columnCount {
                    row.append(columnValue(stmt, col))
                }
                out.append(row)
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw lastFailure(handle, sql: sql)
            }
        }
        return out
    }

    /// A query row with its column names (what repos build DTOs from).
    public struct Row: Sendable, Equatable {
        public let columns: [String]
        public let values: [ColumnValue]

        public subscript(name: String) -> ColumnValue? {
            guard let idx = columns.firstIndex(of: name) else { return nil }
            return values[idx]
        }

        public subscript(index: Int) -> ColumnValue { values[index] }
    }

    /// Query returning name-keyed rows.
    public func rows(_ sql: String, _ params: any SQLParameter...) throws -> [Row] {
        try rows(sql, params: params)
    }

    /// Array-taking sibling of `rows(_:_:)`.
    public func rows(_ sql: String, params: [any SQLParameter]) throws -> [Row] {
        let handle = try openHandle()
        let stmt = try cachedStatement(for: sql)
        try bind(stmt, params.map(\.columnValue), sql: sql)
        defer { _ = sqlite3_reset(stmt) }
        let columnCount = Int(sqlite3_column_count(stmt))
        var names: [String] = []
        names.reserveCapacity(columnCount)
        for col in 0..<columnCount {
            names.append(String(cString: sqlite3_column_name(stmt, Int32(col))))
        }
        var out: [Row] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                var values: [ColumnValue] = []
                values.reserveCapacity(columnCount)
                for col in 0..<columnCount {
                    values.append(columnValue(stmt, Int32(col)))
                }
                out.append(Row(columns: names, values: values))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw lastFailure(handle, sql: sql)
            }
        }
        return out
    }

    /// Single scalar helper (first column of first row, `nil` when empty).
    public func scalar(_ sql: String, _ params: any SQLParameter...) throws -> ColumnValue? {
        try query(sql, params: params).first?.first
    }

    // MARK: - Transactions (SAVEPOINT-nested)

    /// Run `body` inside a transaction. Top level uses
    /// `BEGIN IMMEDIATE`/`COMMIT`/`ROLLBACK`; nested calls use
    /// `SAVEPOINT`/`RELEASE`/`ROLLBACK TO`. Any thrown error unwinds exactly
    /// this level (inner unwinds leave the outer transaction alive).
    public func transaction<T>(_ body: @Sendable (SQLDB) async throws -> T) async throws -> T {
        try beginLevel()
        do {
            let value = try await body(self)
            try commitLevel()
            return value
        } catch {
            unwindLevel()
            throw error
        }
    }

    /// Transaction-level machinery (visible within the module so migrations
    /// can wrap DDL without the async closure dance of `transaction`).
    func beginLevel() throws {
        txDepth += 1
        if txDepth == 1 {
            try execLiteral("BEGIN IMMEDIATE")
        } else {
            try execLiteral("SAVEPOINT " + Self.savepointName(depth: txDepth))
        }
    }

    func commitLevel() throws {
        defer { txDepth -= 1 }
        if txDepth == 1 {
            try execLiteral("COMMIT")
        } else {
            try execLiteral("RELEASE SAVEPOINT " + Self.savepointName(depth: txDepth))
        }
    }

    func unwindLevel() {
        // Best-effort: keep the original error as the caller's error and just
        // make sure the connection is left in a sane state.
        do {
            if txDepth == 1 {
                try execLiteral("ROLLBACK")
            } else {
                let name = Self.savepointName(depth: txDepth)
                try execLiteral("ROLLBACK TO SAVEPOINT " + name)
                try execLiteral("RELEASE SAVEPOINT " + name)
            }
        } catch {
            Self.log.error("transaction unwind failed at depth \(self.txDepth): \(error)")
        }
        txDepth -= 1
    }

    /// Depth for the savepoint naming; internal + test-visible.
    var debugTransactionDepth: Int { txDepth }

    /// Savepoint names are identifiers, which SQLite cannot bind as
    /// parameters — they are derived from a counter (never user data) and
    /// built by concatenation so no string literal in this package mixes an
    /// SQL keyword with `\( … )` interpolation (see the audit test).
    static func savepointName(depth: Int) -> String {
        "keelog_sp_" + String(depth)
    }

    // MARK: - Introspection helpers used by migrations

    /// True if a table with `name` exists in the main schema.
    public func tableExists(_ name: String) throws -> Bool {
        try query("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?;", params: [name]).isEmpty == false
    }
}

// Extended constraint codes per SDK sqlite3.h:
//   #define SQLITE_CONSTRAINT_FOREIGNKEY (SQLITE_CONSTRAINT | (3<<8))
//   #define SQLITE_CONSTRAINT_UNIQUE     (SQLITE_CONSTRAINT | (8<<8))
// spelled in Swift because the C macros don't import as typed constants.
let sqliteConstraintForeignKey: Int32 = SQLITE_CONSTRAINT | (3 << 8)
let sqliteConstraintUnique: Int32 = SQLITE_CONSTRAINT | (8 << 8)
