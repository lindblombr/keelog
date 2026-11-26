import Foundation
import SQLite3
import Testing

@testable import KeelogPersistence

@Test("open :memory:, connection pragmas, run/query/rows mapping, close")
func openMemoryDatabaseWithPragmas() async throws {
    let db = try SQLDB.openMemory()
    #expect(try await db.scalar("PRAGMA foreign_keys;") == .int(1))
    #expect(try await db.scalar("PRAGMA busy_timeout;") == .int(5000))
    // WAL only applies to file databases; :memory: reports "memory". File-DB
    // WAL persistence is asserted in the migration file tests.
    #expect(try await db.scalar("PRAGMA journal_mode;") == .text("memory"))

    try await db.exec("CREATE TABLE t(id INTEGER PRIMARY KEY, d REAL, s TEXT, n TEXT);")
    let rowid = try await db.run(
        "INSERT INTO t(d, s, n) VALUES(?, ?, ?);",
        params: [2.5, "hello", Optional<String>.none]
    )
    #expect(rowid == 1)
    #expect(try await db.changes() == 1)

    // ColumnValue mapping: int / double / text / null round-trip.
    let rows = try await db.query("SELECT id, d, s, n FROM t;")
    #expect(rows == [[.int(1), .double(2.5), .text("hello"), .null]])

    // Bind-side Swift mapping: Bool → INTEGER 1/0, Int64, optional nil → NULL.
    #expect(try await db.query("SELECT ?, ?, ?;", true, false, Int64(4_000_000_000))
        == [[.int(1), .int(0), .int(4_000_000_000)]])
    #expect(try await db.query("SELECT ?;", Optional<String>.none) == [[.null]])

    // Named-row access (WI-004 repos build DTOs from this).
    let named = try await db.rows("SELECT id, s FROM t WHERE id = ?;", 1)
    #expect(named.count == 1)
    #expect(named[0]["s"] == .text("hello"))
    #expect(named[0]["id"] == .int(1))
    #expect(named[0][1] == .text("hello"))
    #expect(named[0]["nope"] == nil)

    try await db.close()
    await #expect(throws: SQLDB.Failure.self) {
        _ = try await db.query("SELECT 1;")
    }
}

@Test("prepared-statement cache: reuse, growth, eviction at limit")
func preparedStatementCache() async throws {
    let db = try SQLDB.openMemory()
    try await db.exec("CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT);")
    #expect(await db.debugCachedStatementCount == 0)

    _ = try await db.run("INSERT INTO t(b) VALUES(?);", params: ["x"])
    #expect(await db.debugCachedStatementCount == 1)
    _ = try await db.run("INSERT INTO t(b) VALUES(?);", params: ["y"])
    // Same SQL text → cached handle reused, not re-prepared:
    #expect(await db.debugCachedStatementCount == 1)
    _ = try await db.query("SELECT b FROM t WHERE a = ?;", 1)
    #expect(await db.debugCachedStatementCount == 2)

    // Distinct SQL texts beyond the limit evict oldest-first.
    for i in 0..<SQLDB.statementCacheLimit + 5 {
        let sql = "SELECT " + String(i) + ";"
        #expect(try await db.query(sql) == [[.int(Int64(i))]])
    }
    #expect(await db.debugCachedStatementCount == SQLDB.statementCacheLimit)
    try await db.close()
}

@Test("constraint failures surface extended result codes")
func failureClassification() async throws {
    let db = try await migratedMemoryDB()
    do {
        try await db.run("INSERT INTO vessels(id, name) VALUES('v-dup', 'no created_at');")
        Issue.record("expected NOT NULL failure")
    } catch let failure as SQLDB.Failure {
        #expect(failure.isConstraintViolation)
        #expect(!failure.isForeignKeyViolation)
        #expect(failure.primaryCode == SQLITE_CONSTRAINT)
    }
    // Same failing SQL twice exercises the cached statement after error.
    await #expect(throws: SQLDB.Failure.self) {
        try await db.run("INSERT INTO vessels(id, name) VALUES('v-dup', 'no created_at');")
    }
    try await db.close()
}
