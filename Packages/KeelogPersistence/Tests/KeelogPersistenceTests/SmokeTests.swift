import Foundation
import SQLite3
import Testing

@testable import KeelogPersistence

@Test("KeelogPersistence scaffold smoke: system SQLite3 reachable")
func scaffoldSmoke() async throws {
    #expect(KeelogPersistenceInfo.layerName == "KeelogPersistence")
    #expect(!KeelogPersistenceInfo.sqliteVersion().isEmpty)
    #expect(SQLDB.sqliteLibraryVersion() == KeelogPersistenceInfo.sqliteVersion())

    // The WI-001 open/execute/close probe, now through the real SQLDB actor.
    let db = try SQLDB.openMemory()
    let rows = try await db.query("SELECT 1;")
    #expect(rows == [[.int(1)]])
    try await db.close()

    // Sanity: we are NOT linking a vendored SQLite — system lib is >= 3.4x
    // on any supported macOS.
    let major = sqlite3_libversion_number()
    #expect(major >= 3_040_000)
}
