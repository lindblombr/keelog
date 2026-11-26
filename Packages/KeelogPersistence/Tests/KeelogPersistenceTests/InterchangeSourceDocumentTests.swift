import Foundation
import KeelogDomain
import Testing

@testable import KeelogPersistence

/// docs/05 §4.c addendum (WI-012 wave): `hourEntries[].sourceDocumentId`.
/// Emitted only when non-null, appended last, resolved leniently on import
/// (unusable reference → null + soft note, the reading is kept).
@Suite("§4.c addendum: hourEntries.sourceDocumentId")
struct SourceDocumentIDTests {
    /// v1-linked DB: one vessel/system/document, one extracted linked
    /// reading and one manual unlinked reading.
    private struct World {
        let db: SQLDB
        let store: DocumentStore
        let documentID: UUID
        let linkedDay = "2026-04-01"
    }

    private func makeWorld() async throws -> World {
        let db = try await migratedMemoryDB()
        let store = DocumentStore(root: try makeTempDir(tag: "ic-srcdoc"))
        let vessel = try await seedVessel(db, name: "Addendum")
        let system = try await seedSystem(db, vessel: vessel, kind: .engine, name: "Main", sort: 0)
        let stored = try await store.ingest(
            data: Data("addendum invoice bytes".utf8),
            filename: "addendum.pdf", mimeHint: "application/pdf"
        )
        let document = try await DocumentRepo(db: db).insert(VesselDocument(
            vesselId: vessel.id, kind: .invoice, filename: stored.originalFilename,
            mime: stored.mime, sha256: stored.sha256, storedPath: stored.storedPath
        ))
        _ = try await HourRepo(db: db).insert(HourEntry(
            vesselId: vessel.id, systemId: system.id, documentId: document.id,
            hours: 7.5, recordedOn: fixedDate("2026-04-01"),
            source: .extracted, note: "Engine hours 7.5", confirmed: false
        ))
        _ = try await HourRepo(db: db).insert(HourEntry(
            vesselId: vessel.id, systemId: system.id,
            hours: 6.0, recordedOn: fixedDate("2026-03-01"),
            source: .manual, confirmed: true
        ))
        return World(db: db, store: store, documentID: document.id)
    }

    @Test("export emits key only-when-non-null, appended after confirmed")
    func exportOnlyWhenNonNull() async throws {
        let w = try await makeWorld()
        let exported = try await Exporter(db: w.db, store: w.store)
            .export(scope: .allVessels, embedDocuments: false, now: interchangeNow)
        let text = try #require(String(data: exported.data, encoding: .utf8))

        // Exactly one key in the whole file (the linked row), absent for the
        // manual row — presence count proves both directions at once.
        #expect(text.components(separatedBy: "\"sourceDocumentId\"").count - 1 == 1)
        #expect(text.contains("\"sourceDocumentId\": \"" + w.documentID.uuidString.lowercased() + "\""))

        // Key order: after the linked entry's `recordedOn` (and therefore
        // its `confirmed`), still inside the hourEntries array.
        let linkedDay = text.range(of: "\"recordedOn\": \"" + w.linkedDay + "\"")
        let keyIndex = text.range(of: "\"sourceDocumentId\"")
        let nextSection = text.range(of: "\"maintenanceItems\"", range:
            (linkedDay?.lowerBound ?? text.startIndex)..<text.endIndex)
        #expect(linkedDay != nil && keyIndex != nil && nextSection != nil)
        if let keyIndex, let linkedDay, let nextSection {
            #expect(keyIndex.lowerBound > linkedDay.lowerBound)
            #expect(keyIndex.lowerBound < nextSection.lowerBound)
        }

        // Byte-stability without the addendum: a DB whose rows carry no
        // link exports with zero occurrences (the goldens' guarantee).
        let plain = try await migratedMemoryDB()
        let plainStore = DocumentStore(root: try makeTempDir(tag: "ic-srcdoc-plain"))
        let plainVessel = try await seedVessel(plain, name: "NoLink")
        let plainSystem = try await seedSystem(plain, vessel: plainVessel, kind: .engine, name: "Main", sort: 0)
        _ = try await HourRepo(db: plain).insert(HourEntry(
            vesselId: plainVessel.id, systemId: plainSystem.id,
            hours: 1.0, recordedOn: fixedDate("2026-01-01"), source: .manual, confirmed: true
        ))
        let plainText = try #require(String(
            data: try await Exporter(db: plain, store: plainStore)
                .export(scope: .allVessels, embedDocuments: false, now: interchangeNow).data,
            encoding: .utf8
        ))
        #expect(!plainText.contains("\"sourceDocumentId\""))
        try await plain.close()
    }

    @Test("export → import → export: link resolves, bytes idempotent")
    func linkRoundTrip() async throws {
        let w = try await makeWorld()
        let exported = try await Exporter(db: w.db, store: w.store)
            .export(scope: .allVessels, embedDocuments: false, now: interchangeNow)

        let db2 = try await migratedMemoryDB()
        let store2 = DocumentStore(root: try makeTempDir(tag: "ic-srcdoc2"))
        let importer = Importer(db: db2, store: store2)
        let plan = try await importer.plan(data: exported.data, mode: .replace)
        let report = try await importer.commit(plan)
        #expect(report.canCommit)
        #expect(report.notes.isEmpty) // the reference resolves — no degradation note
        let linked = try await db2.rows(
            "SELECT document_id FROM hour_entries WHERE source = 'extracted';"
        )
        #expect(try linked.map { row -> String? in
            if case let .text(v)? = row["document_id"] { return v }
            return nil
        } == [w.documentID.uuidString])

        let again = try await Exporter(db: db2, store: store2)
            .export(scope: .allVessels, embedDocuments: false, now: interchangeNow)
        #expect(again.data == exported.data)
        try await w.db.close()
        try await db2.close()
    }

    /// Replace the resolvable uuid inside the exported bytes with `text`
    /// so the reference becomes unresolvable/garbage without hand-writing
    /// a full canonical file.
    private func tampered(_ exported: Exporter.Result, replacingWith text: String, documentID: UUID) throws -> Data {
        let body = try #require(String(data: exported.data, encoding: .utf8))
        let patched = body.replacingOccurrences(
            of: "\"sourceDocumentId\": \"" + documentID.uuidString.lowercased() + "\"",
            with: "\"sourceDocumentId\": \"" + text + "\""
        )
        #expect(patched != body, "tamper target not found")
        return Data(patched.utf8)
    }

    @Test("unresolvable reference: reading kept, link nulled, soft note")
    func unresolvableDegradesToNull() async throws {
        let w = try await makeWorld()
        let exported = try await Exporter(db: w.db, store: w.store)
            .export(scope: .allVessels, embedDocuments: false, now: interchangeNow)
        let ghost = UUID()
        let data = try tampered(exported, replacingWith: ghost.uuidString, documentID: w.documentID)

        let db2 = try await migratedMemoryDB()
        let store2 = DocumentStore(root: try makeTempDir(tag: "ic-srcdoc3"))
        let importer = Importer(db: db2, store: store2)
        let plan = try await importer.plan(data: data, mode: .replace)
        #expect(plan.report.canCommit, "a dangling sourceDocumentId must never reject")
        let report = try await importer.commit(plan)
        #expect(report.inserted[.hourEntries] == 2)
        let note = report.notes.first { $0.field == "sourceDocumentId" }
        #expect(note != nil, "expected a soft note naming sourceDocumentId")
        let rows = try await db2.rows(
            "SELECT document_id FROM hour_entries WHERE source = 'extracted';"
        )
        #expect(rows.count == 1)
        #expect(rows[0]["document_id"] == nil || rows[0]["document_id"] == .null)
        try await w.db.close()
        try await db2.close()
    }

    @Test("malformed uuid text: reading kept, link nulled, soft note")
    func malformedDegradesToNull() async throws {
        let w = try await makeWorld()
        let exported = try await Exporter(db: w.db, store: w.store)
            .export(scope: .allVessels, embedDocuments: false, now: interchangeNow)
        let data = try tampered(exported, replacingWith: "not-a-uuid", documentID: w.documentID)

        let db2 = try await migratedMemoryDB()
        let store2 = DocumentStore(root: try makeTempDir(tag: "ic-srcdoc4"))
        let importer = Importer(db: db2, store: store2)
        let plan = try await importer.plan(data: data, mode: .replace)
        #expect(plan.report.canCommit)
        let report = try await importer.commit(plan)
        #expect(report.inserted[.hourEntries] == 2)
        #expect(report.notes.contains { $0.field == "sourceDocumentId" })
        let rows = try await db2.rows(
            "SELECT document_id FROM hour_entries WHERE source = 'extracted';"
        )
        #expect(rows.count == 1)
        #expect(rows[0]["document_id"] == nil || rows[0]["document_id"] == .null)
        try await w.db.close()
        try await db2.close()
    }
}
