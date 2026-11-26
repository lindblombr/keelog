import Foundation
import Testing

@testable import KeelogPersistence

/// Open a `:memory:` database already migrated to registry head.
func migratedMemoryDB() async throws -> SQLDB {
    let db = try SQLDB.openMemory()
    try await db.migrate()
    return db
}

/// Minimal vessel row (parent for every FK test). SQL is static; values bind.
func insertVessel(_ db: SQLDB, id: String, name: String = "Test Boat") async throws {
    try await db.run(
        "INSERT INTO vessels(id, name, created_at) VALUES(?, ?, ?);",
        params: [id, name, "2026-01-01T00:00:00Z"]
    )
}

func textOf(_ value: ColumnValue?) -> String? {
    if case let .text(s)? = value { s } else { nil }
}

struct Boom: Error {}

/// Fresh unique temp directory owned by one test.
func makeTempDir(tag: String) throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("keelog-tests-" + tag + "-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}
