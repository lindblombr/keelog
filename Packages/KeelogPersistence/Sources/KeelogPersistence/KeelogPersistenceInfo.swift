import Foundation
import SQLite3

/// Scaffold placeholder (WI-001). WI-003 replaces this with the SQLDB actor,
/// Statement/Value wrappers and schema v1 migrations.
public enum KeelogPersistenceInfo: Sendable {
    public static let layerName = "KeelogPersistence"

    /// Version of the *system* libsqlite3 linked through the SDK SQLite3
    /// module (ADR-002: no embedded SQLite).
    public static func sqliteVersion() -> String {
        String(cString: sqlite3_libversion())
    }
}

/// Minimal open/execute/close round-trip against `:memory:` used by the
/// scaffold smoke test; WI-003 supersedes it with the real SQLDB actor.
func scaffoldMemoryProbe() -> Int32 {
    var db: OpaquePointer?
    let opened = sqlite3_open(":memory:", &db)
    guard opened == SQLITE_OK, let db else {
        sqlite3_close(db)
        return opened
    }
    defer { sqlite3_close(db) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT 1;", -1, &statement, nil) == SQLITE_OK else {
        return SQLITE_ERROR
    }
    defer { sqlite3_finalize(statement) }
    return sqlite3_step(statement) == SQLITE_ROW ? SQLITE_OK : SQLITE_ERROR
}
