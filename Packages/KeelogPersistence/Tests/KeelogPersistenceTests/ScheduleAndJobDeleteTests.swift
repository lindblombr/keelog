import Foundation
import Testing

@testable import KeelogPersistence
import KeelogDomain

/// Usability wave: the Jobs panel can delete a finished job row and the
/// Status board can delete a schedule item. Both doors must be honest at
/// the storage layer: the DELETIONS below touch exactly the plan/row the
/// owner pointed at — match links included (immediate FKs demand child
/// rows first) — and nothing else. Logged work, recorded hours and the
/// durable call log all survive.
@Suite("Schedule-item + job-row deletion")
struct ScheduleAndJobDeleteTests {
    @Test("Item delete drops its match links; logged work and hours stay")
    func itemDeleteKeepsHistory() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let system = try await seedSystem(db, vessel: vessel)
        let doc = try await seedDocument(db, vessel: vessel)
        _ = try await TaskCodeRepo(db: db).seedBuiltinTaxonomy()

        let maintenance = MaintenanceRepo(db: db)
        let item = try await maintenance.insert(
            MaintenanceItem(
                vesselId: vessel.id, systemId: system.id, title: "Impeller",
                basis: .user, state: .confirmed
            )
        )
        let work = try await WorkItemRepo(db: db).insert(
            makeWorkItem(vessel: vessel, documentID: doc.id)
        )
        let matches = MatchRepo(db: db)
        try await matches.upsert(
            WorkMatch(maintenanceItemId: item.id, workItemId: work.id, method: .taxonomy, score: 0.6)
        )
        let hours = HourRepo(db: db)
        let entry = try await hours.insert(
            HourEntry(
                vesselId: vessel.id, systemId: system.id, hours: 412.5,
                recordedOn: fixedDate("2026-05-01"), source: .manual, confirmed: true
            )
        )

        // foreign_keys=ON makes a naive delete throw while a match row
        // exists — the repo must clear children first (transaction).
        #expect(try await maintenance.delete(id: item.id))
        #expect(try await maintenance.fetch(id: item.id) == nil)
        #expect(try await matches.list(maintenanceItemID: item.id).isEmpty)

        // The log of the work and the meter facts are untouched.
        #expect(try await WorkItemRepo(db: db).fetch(id: work.id) != nil)
        #expect(try await hours.fetch(id: entry.id)?.hours == 412.5)

        // Second delete says so honestly.
        #expect(!(try await maintenance.delete(id: item.id)))
    }

    @Test("Job-row delete clears ONLY the job — the durable call log stays")
    func jobDeleteKeepsCallLog() async throws {
        let db = try await migratedMemoryDB()
        let jobs = JobRepo(db: db)
        let job = try await jobs.enqueue(kind: .invoiceExtract, payload: "{}")
        let logs = CallLogRepo(db: db)
        try await logs.record(.init(
            helper: "Garage", purpose: "invoice",
            systemSummary: "Standing instructions.",
            userSummary: "One page, 1 attachment.",
            attachmentCount: 1, estimatedCostUSD: nil
        ))
        _ = try await jobs.setState(id: job.id, state: .done)

        #expect(try await jobs.delete(id: job.id))
        #expect(try await jobs.list(includeFinished: true).isEmpty)
        #expect(try await logs.recent(limit: 5).count == 1)
        #expect(!(try await jobs.delete(id: job.id)))
    }
}
