import Foundation
import SQLite3

/// Package identity + the libsqlite3 linkage proof left by WI-001.
/// WI-003's `SQLDB` consumes this (`SQLDB.sqliteLibraryVersion()`); the App
/// scaffold (`AppContainer`) also reads `sqliteVersion()`.
public enum KeelogPersistenceInfo: Sendable {
    public static let layerName = "KeelogPersistence"

    /// Version of the *system* libsqlite3 linked through the SDK SQLite3
    /// module (ADR-002: no embedded SQLite).
    public static func sqliteVersion() -> String {
        String(cString: sqlite3_libversion())
    }
}
