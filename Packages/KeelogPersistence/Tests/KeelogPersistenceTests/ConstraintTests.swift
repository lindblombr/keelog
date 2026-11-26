import Foundation
import Testing

@testable import KeelogPersistence

@Test("FK enforcement: bad parent on insert rejected; deleting vessel with children rejected")
func foreignKeyEnforcement() async throws {
    let db = try await migratedMemoryDB()

    // Child with unknown parent → FK violation on INSERT.
    do {
        try await db.run(
            "INSERT INTO systems(id, vessel_id, kind, name) VALUES('s1', 'nope', 'engine', 'Port');"
        )
        Issue.record("expected FK failure for unknown vessel_id")
    } catch let failure as SQLDB.Failure {
        #expect(failure.isConstraintViolation)
        #expect(failure.isForeignKeyViolation)
        #expect(failure.extendedCode == sqliteConstraintForeignKey)
    }

    try await insertVessel(db, id: "v1")
    try await db.run(
        "INSERT INTO systems(id, vessel_id, kind, name) VALUES('s1', 'v1', 'engine', 'Port');"
    )

    // Delete parent while child exists → FK violation (default NO ACTION).
    do {
        try await db.run("DELETE FROM vessels WHERE id = ?;", params: ["v1"])
        Issue.record("expected FK failure deleting vessel with children")
    } catch let failure as SQLDB.Failure {
        #expect(failure.isForeignKeyViolation)
    }
    // Both rows survived the refused delete.
    #expect(try await db.scalar("SELECT COUNT(*) FROM vessels WHERE id = 'v1';") == .int(1))
    #expect(try await db.scalar("SELECT COUNT(*) FROM systems WHERE vessel_id = 'v1';") == .int(1))

    // Children first, then parent: now it works.
    try await db.run("DELETE FROM systems WHERE vessel_id = ?;", params: ["v1"])
    try await db.run("DELETE FROM vessels WHERE id = ?;", params: ["v1"])
    #expect(try await db.scalar("SELECT COUNT(*) FROM vessels;") == .int(0))
    try await db.close()
}

@Test("FK forward reference: work_items.task_code REFERENCES task_codes declared before it exists")
func forwardReferencedTaskCodesEnforced() async throws {
    let db = try await migratedMemoryDB()
    try await insertVessel(db, id: "v1")

    let insertWork = """
    INSERT INTO work_items(id, vessel_id, performed_on, description, task_code, state, source, created_at, updated_at)
    VALUES('w1', 'v1', '2026-03-01', 'Oil change', 'OIL-CHANGE', 'confirmed', 'manual', '2026-03-01T00:00:00Z', '2026-03-01T00:00:00Z');
    """
    // task_codes is empty → the forward-declared FK is enforced at DML time.
    await #expect(throws: SQLDB.Failure.self) {
        try await db.run(insertWork)
    }
    try await db.run(
        "INSERT INTO task_codes(code, label, builtin) VALUES('OIL-CHANGE', 'Engine oil change', 1);"
    )
    try await db.run(insertWork)
    #expect(try await db.scalar("SELECT task_code FROM work_items WHERE id = 'w1';") == .text("OIL-CHANGE"))
    // Deleting a referenced code is refused too.
    await #expect(throws: SQLDB.Failure.self) {
        try await db.run("DELETE FROM task_codes WHERE code = ?;", params: ["OIL-CHANGE"])
    }
    try await db.close()
}

@Test("UNIQUE doc_sha: second document with the same sha256 is rejected")
func uniqueDocShaRejectsDuplicate() async throws {
    let db = try await migratedMemoryDB()
    try await insertVessel(db, id: "v1")
    let insert = """
    INSERT INTO documents(id, vessel_id, kind, filename, mime, sha256, stored_path, imported_at, status)
    VALUES(?, 'v1', 'invoice', ?, 'application/pdf', ?, 'store/' || ?, '2026-04-01T00:00:00Z', 'pending');
    """
    try await db.run(insert, params: ["d1", "a.pdf", "deadbeef", "d1.pdf"])
    do {
        try await db.run(insert, params: ["d2", "copy.pdf", "deadbeef", "copy.pdf"])
        Issue.record("expected UNIQUE failure on doc_sha")
    } catch let failure as SQLDB.Failure {
        #expect(failure.isConstraintViolation)
        #expect(failure.isUniqueViolation)
        #expect(failure.extendedCode == sqliteConstraintUnique)
    }
    #expect(try await db.scalar("SELECT COUNT(*) FROM documents;") == .int(1))
    try await db.close()
}

@Test("UNIQUE inv_dedupe: same dedupe_key across different documents is rejected")
func uniqueInvoiceDedupeRejectsDuplicate() async throws {
    let db = try await migratedMemoryDB()
    try await insertVessel(db, id: "v1")
    try await db.run(
        "INSERT INTO documents(id, vessel_id, kind, filename, mime, sha256, stored_path, imported_at, status) VALUES(?, 'v1', 'invoice', ?, 'application/pdf', ?, ?, '2026-04-01T00:00:00Z', 'done');",
        params: ["d1", "one.pdf", "aa", "s/one"],
    )
    try await db.run(
        "INSERT INTO documents(id, vessel_id, kind, filename, mime, sha256, stored_path, imported_at, status) VALUES(?, 'v1', 'invoice', ?, 'application/pdf', ?, ?, '2026-04-01T00:00:00Z', 'done');",
        params: ["d2", "two.pdf", "bb", "s/two"],
    )
    let insertInvoice = """
    INSERT INTO invoices(document_id, vendor, invoice_no, invoice_date, total, dedupe_key)
    VALUES(?, 'Ace Marine', '88', '2026-03-30', 412.50, 'ace marine|88|2026-03-30|412.5');
    """
    try await db.run(insertInvoice, params: ["d1"])
    do {
        try await db.run(insertInvoice, params: ["d2"]) // same normalized dedupe key
        Issue.record("expected UNIQUE failure on inv_dedupe")
    } catch let failure as SQLDB.Failure {
        #expect(failure.isUniqueViolation)
    }
    #expect(try await db.scalar("SELECT COUNT(*) FROM invoices;") == .int(1))
    try await db.close()
}
