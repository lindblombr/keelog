import Foundation
import KeelogDomain
import Testing

@testable import KeelogPersistence

/// SchemaV2 repository contracts (WI-012 bundled ticket 1):
/// the document⇄hour-proposal link and the delete policy that rides on it,
/// plus the manual-learning chunk ledger.
@Suite("SchemaV2 hour link + chunk ledger")
struct DocumentDeleteCascadeTests {
    /// Fresh v2 database with one vessel, one system and one stored PDF.
    private struct World {
        let db: SQLDB
        let vesselID: UUID
        let systemID: UUID
        let documentID: UUID
    }

    private func makeWorld() async throws -> World {
        let db = try await migratedMemoryDB()
        let vesselID = UUID()
        let systemID = UUID()
        _ = try await VesselRepo(db: db).insert(Vessel(id: vesselID, name: "Cascade Boat"))
        _ = try await SystemRepo(db: db).insert(
            SystemNode(id: systemID, vesselId: vesselID, kind: .engine, name: "Main")
        )
        let store = DocumentStore(root: try makeTempDir(tag: "delete-cascade"))
        let stored = try await store.ingest(
            data: Data("%PDF-1.4 fake".utf8), filename: "yacht.pdf", mimeHint: "application/pdf"
        )
        let documentID = UUID()
        _ = try await DocumentRepo(db: db).insert(
            VesselDocument(
                id: documentID, vesselId: vesselID, kind: .invoice,
                filename: "yacht.pdf", mime: "application/pdf",
                sha256: stored.sha256, storedPath: stored.storedPath,
                importedAt: Date(timeIntervalSince1970: 1_755_000_000),
                status: .needsReview
            )
        )
        return World(db: db, vesselID: vesselID, systemID: systemID, documentID: documentID)
    }

    @Test("hour round-trip keeps document_id; nil stays nil")
    func documentIDRoundTrip() async throws {
        let w = try await makeWorld()
        let linked = HourEntry(
            vesselId: w.vesselID, systemId: w.systemID, documentId: w.documentID,
            hours: 101.0, recordedOn: Date(timeIntervalSince1970: 1_755_800_000),
            source: .extracted, note: "Engine hours 101.0", confirmed: false
        )
        _ = try await HourRepo(db: w.db).insert(linked)
        let fetched = try #require(try await HourRepo(db: w.db).fetch(id: linked.id))
        #expect(fetched.documentId == w.documentID)

        let manual = HourEntry(
            vesselId: w.vesselID, systemId: w.systemID,
            hours: 102.0, recordedOn: Date(timeIntervalSince1970: 1_755_900_000),
            source: .manual, confirmed: true
        )
        _ = try await HourRepo(db: w.db).insert(manual)
        #expect(try await HourRepo(db: w.db).fetch(id: manual.id)?.documentId == nil)
        try await w.db.close()
    }

    @Test("document delete: unconfirmed proposals vanish, confirmed readings stay")
    func documentDeletePolicy() async throws {
        let w = try await makeWorld()
        let hours = HourRepo(db: w.db)
        let proposal = HourEntry(
            vesselId: w.vesselID, systemId: w.systemID, documentId: w.documentID,
            hours: 101.0, recordedOn: Date(timeIntervalSince1970: 1_755_800_000),
            source: .extracted, confirmed: false
        )
        let keptReading = HourEntry(
            vesselId: w.vesselID, systemId: w.systemID, documentId: w.documentID,
            hours: 999.0, recordedOn: Date(timeIntervalSince1970: 1_755_700_000),
            source: .extracted, confirmed: true
        )
        let unrelated = HourEntry(
            vesselId: w.vesselID, systemId: w.systemID,
            hours: 50.0, recordedOn: Date(timeIntervalSince1970: 1_755_600_000),
            source: .manual, confirmed: false
        )
        for e in [proposal, keptReading, unrelated] { _ = try await hours.insert(e) }

        #expect(try await DocumentRepo(db: w.db).delete(id: w.documentID))
        #expect(try await hours.fetch(id: proposal.id) == nil)
        #expect(try await hours.fetch(id: keptReading.id) != nil)
        #expect(try await hours.fetch(id: unrelated.id) != nil)
        try await w.db.close()
    }

    @Test("deleteUnconfirmed(documentID:) targets only that document's proposals")
    func deleteUnconfirmedScoped() async throws {
        let w = try await makeWorld()
        let hours = HourRepo(db: w.db)
        let mine = HourEntry(
            vesselId: w.vesselID, systemId: w.systemID, documentId: w.documentID,
            hours: 101.0, recordedOn: Date(timeIntervalSince1970: 1_755_800_000),
            source: .extracted, confirmed: false
        )
        let alsoMine = HourEntry(
            vesselId: w.vesselID, systemId: w.systemID, documentId: w.documentID,
            hours: 103.0, recordedOn: Date(timeIntervalSince1970: 1_755_850_000),
            source: .extracted, confirmed: false
        )
        for e in [mine, alsoMine] { _ = try await hours.insert(e) }
        #expect(try await hours.deleteUnconfirmed(documentID: w.documentID) == 2)
        #expect(try await hours.fetch(id: mine.id) == nil)
        // Second sweep is a no-op, not an error.
        #expect(try await hours.deleteUnconfirmed(documentID: w.documentID) == 0)
        try await w.db.close()
    }

    @Test("chunk ledger: idempotent record, resume filter, document delete wipes it")
    func chunkLedger() async throws {
        let w = try await makeWorld()
        let ledger = LearnedChunkRepo(db: w.db)
        let first = LearnedChunkRepo.Chunk(
            documentId: w.documentID, chunkHash: String(repeating: "a", count: 64),
            pages: "6-8", completedAt: Date(timeIntervalSince1970: 1_755_800_000)
        )
        try await ledger.record(first)
        try await ledger.record(first) // duplicate completion is a no-op
        _ = try await ledger.record(LearnedChunkRepo.Chunk(
            documentId: w.documentID, chunkHash: String(repeating: "b", count: 64),
            pages: "9-11", completedAt: Date(timeIntervalSince1970: 1_755_800_100)
        ))
        #expect(try await ledger.completedHashes(documentID: w.documentID)
            == [first.chunkHash, String(repeating: "b", count: 64)])

        // Re-learn clears the ledger without deleting the document.
        #expect(try await ledger.delete(documentID: w.documentID) == 2)
        #expect(try await ledger.completedHashes(documentID: w.documentID).isEmpty)

        // And deleting the document removes any ledger rows it still had.
        try await ledger.record(first)
        #expect(try await DocumentRepo(db: w.db).delete(id: w.documentID))
        #expect(try await ledger.completedHashes(documentID: w.documentID).isEmpty)
        try await w.db.close()
    }
}
