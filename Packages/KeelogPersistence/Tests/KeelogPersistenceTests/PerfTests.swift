import Foundation
import Testing

@testable import KeelogPersistence

@Test("perf sanity: 1000-row insert + query round-trip well under 1s", .timeLimit(.minutes(1)))
func thousandRowsUnderOneSecond() async throws {
    let db = try await migratedMemoryDB()
    let clock = ContinuousClock()
    let start = clock.now

    // One transaction; the INSERT statement is prepared once and rebound 1000×.
    try await db.transaction { d in
        for i in 0..<1000 {
            try await insertVessel(d, id: "vessel-" + String(i), name: "Hull " + String(i))
        }
    }
    #expect(try await db.scalar("SELECT COUNT(*) FROM vessels;") == .int(1000))

    // Query all 1000 back through the row mapper.
    let names = try await db
        .query("SELECT name FROM vessels ORDER BY id;")
        .compactMap { $0.first?.textValue }
    #expect(names.count == 1000)
    #expect(names.first == "Hull 0")
    #expect(names.last == "Hull 999")

    // Batched UPDATE pass too (1000 bound updates).
    try await db.transaction { d in
        for i in 0..<1000 {
            let n = try await d.run(
                "UPDATE vessels SET notes = ? WHERE id = ?;",
                params: ["note", "vessel-" + String(i)],
            )
            #expect(try await d.changes() == 1)
            _ = n
        }
    }
    #expect(try await db.scalar("SELECT COUNT(*) FROM vessels WHERE notes = 'note';") == .int(1000))

    let elapsed = start.duration(to: clock.now)
    #expect(elapsed < .seconds(1), "insert+query of 1000 rows took \(elapsed)")
    try await db.close()
}
