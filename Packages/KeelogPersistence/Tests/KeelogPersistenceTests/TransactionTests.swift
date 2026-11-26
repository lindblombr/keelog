import Foundation
import Testing

@testable import KeelogPersistence

@Test("transaction: commits on success, rolls the whole level back on throw")
func topLevelTransactionCommitAndRollback() async throws {
    let db = try await migratedMemoryDB()

    // Successful level.
    try await db.transaction { d in
        try await insertVessel(d, id: "keep")
    }
    #expect(try await db.scalar("SELECT COUNT(*) FROM vessels;") == .int(1))

    // Throwing level: its insert must vanish.
    await #expect(throws: Boom.self) {
        try await db.transaction { d in
            try await insertVessel(d, id: "gone")
            #expect(try await d.scalar("SELECT COUNT(*) FROM vessels;") == .int(2)) // visible pre-throw
            throw Boom()
        }
    }
    #expect(try await db.scalar("SELECT COUNT(*) FROM vessels;") == .int(1))
    #expect(try await db.scalar("SELECT id FROM vessels;") == .text("keep"))
    #expect(await db.debugTransactionDepth == 0) // level bookkeeping clean
    try await db.close()
}

@Test("nested transactions: savepoint rollback keeps outer alive; inner commit sticks")
func nestedSavepointSemantics() async throws {
    let db = try await migratedMemoryDB()

    try await db.transaction { d in
        try await insertVessel(d, id: "outer")
        #expect(await d.debugTransactionDepth == 1)

        // Inner level fails: only the inner insert is undone.
        do {
            try await d.transaction { inner in
                #expect(await inner.debugTransactionDepth == 2)
                try await insertVessel(inner, id: "inner")
                throw Boom()
            }
            Issue.record("inner transaction should have rethrown")
        } catch is Boom {
            // expected
        }
        #expect(try await d.scalar("SELECT COUNT(*) FROM vessels;") == .int(1))
        #expect(await d.debugTransactionDepth == 1)

        // Inner level commits: becomes part of the outer transaction.
        try await d.transaction { inner in
            try await insertVessel(inner, id: "inner-kept")
        }
        #expect(try await d.scalar("SELECT COUNT(*) FROM vessels;") == .int(2))

        try await insertVessel(d, id: "after")
    }

    let ids = try await db
        .query("SELECT id FROM vessels ORDER BY id;")
        .compactMap { $0.first?.textValue }
    #expect(ids == ["after", "inner-kept", "outer"])
    #expect(await db.debugTransactionDepth == 0)
    try await db.close()
}

@Test("outer rollback undoes even inner-committed savepoints (top-level ROLLBACK)")
func outerRollbackDiscardsInnerCommits() async throws {
    let db = try await migratedMemoryDB()
    await #expect(throws: Boom.self) {
        try await db.transaction { d in
            try await insertVessel(d, id: "a")
            try await d.transaction { inner in
                try await insertVessel(inner, id: "b") // RELEASE SAVEPOINT
            }
            throw Boom() // top-level ROLLBACK unwinds 'a' and released 'b'
        }
    }
    #expect(try await db.scalar("SELECT COUNT(*) FROM vessels;") == .int(0))
    #expect(await db.debugTransactionDepth == 0)
    // Connection fully usable after the unwind:
    try await insertVessel(db, id: "later")
    #expect(try await db.scalar("SELECT COUNT(*) FROM vessels;") == .int(1))
    try await db.close()
}
