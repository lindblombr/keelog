import Foundation
import SQLite3
import Testing

@testable import KeelogPersistence

@Test("KeelogPersistence scaffold smoke: system SQLite3 reachable")
func scaffoldSmoke() {
    #expect(KeelogPersistenceInfo.layerName == "KeelogPersistence")
    #expect(!KeelogPersistenceInfo.sqliteVersion().isEmpty)
    #expect(scaffoldMemoryProbe() == SQLITE_OK)
    // Sanity: we are NOT linking a vendored SQLite — system lib is >= 3.4x
    // on any supported macOS.
    let major = sqlite3_libversion_number()
    #expect(major >= 3_040_000)
}
