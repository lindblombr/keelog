import Foundation
import Testing

@testable import KeelogPersistence

@Test("SQLDB+Fixtures: load fixture SQL file and inline script")
func fixtureLoaderRunsScripts() async throws {
    let db = try await migratedMemoryDB()
    let dir = try makeTempDir(tag: "fixtures")
    defer { try? FileManager.default.removeItem(at: dir) }

    let fixture = dir.appendingPathComponent("seed.sql")
    let script = """
    -- two-statement fixture script
    INSERT INTO vessels(id, name, created_at) VALUES('fx-1', 'Fixture Boat', '2026-02-02T00:00:00Z');
    INSERT INTO systems(id, vessel_id, kind, name, sort) VALUES('fx-s1', 'fx-1', 'engine', 'Main', 1);
    """
    try script.write(to: fixture, atomically: true, encoding: .utf8)

    try await db.loadFixtureFile(at: fixture)
    #expect(try await db.scalar("SELECT name FROM vessels WHERE id = 'fx-1';") == .text("Fixture Boat"))
    #expect(try await db.scalar("SELECT COUNT(*) FROM systems WHERE vessel_id = 'fx-1';") == .int(1))

    // Inline script helper.
    try await db.loadFixtureSQL(
        "INSERT INTO vessels(id, name, created_at) VALUES('fx-2', 'Two', '2026-02-03T00:00:00Z');",
    )
    #expect(try await db.scalar("SELECT COUNT(*) FROM vessels;") == .int(2))

    // Fixture runs obey constraints like any SQL (FK still enforced).
    await #expect(throws: SQLDB.Failure.self) {
        try await db.loadFixtureSQL(
            "INSERT INTO systems(id, vessel_id, kind, name) VALUES('fx-s2', 'ghost', 'engine', 'Bad');",
        )
    }
    try await db.close()
}
