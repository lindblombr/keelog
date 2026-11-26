import Foundation
import Testing

@testable import KeelogPersistence
import KeelogDomain

@Suite("JobRepo")
struct JobRepoTests {
    @Test("enqueue idempotency: same (kind, docId) while non-terminal returns the existing job")
    func enqueueIdempotency() async throws {
        let db = try await migratedMemoryDB()
        let repo = JobRepo(db: db)
        let vessel = try await seedVessel(db)
        let docID = UUID()
        let payload = "{\"documentId\":\"\(docID.uuidString)\",\"chunkPlan\":\"auto\"}"

        let first = try await repo.enqueue(kind: .invoiceExtract, payload: payload, vesselId: vessel.id, documentId: docID)
        #expect(first.state == .queued)
        let again = try await repo.enqueue(kind: .invoiceExtract, payload: payload, vesselId: vessel.id, documentId: docID)
        #expect(again.id == first.id, "non-terminal duplicate must return existing")
        #expect(try await repo.list().count == 1)

        // Different document → new job.
        let otherDoc = UUID()
        let different = try await repo.enqueue(
            kind: .invoiceExtract,
            payload: "{\"documentId\":\"\(otherDoc.uuidString)\"}",
            documentId: otherDoc
        )
        #expect(different.id != first.id)

        // Terminal state releases the idempotency key (§11).
        _ = try await repo.setState(id: first.id, state: .done)
        let afterDone = try await repo.enqueue(kind: .invoiceExtract, payload: payload, vesselId: vessel.id, documentId: docID)
        #expect(afterDone.id != first.id)
        #expect(try await repo.list().count == 2) // first is done (excluded); different + afterDone active

        // Different kind, same document → independent job.
        let learn = try await repo.enqueue(kind: .manualLearn, payload: payload, documentId: docID)
        #expect(learn.kind == .manualLearn)
        #expect(learn.id != afterDone.id)

        // No documentId → no dedupe key, always inserts.
        let lookupA = try await repo.enqueue(kind: .scheduleLookup, payload: "{}")
        let lookupB = try await repo.enqueue(kind: .scheduleLookup, payload: "{}")
        #expect(lookupA.id != lookupB.id)

        // Garbage payload never matches (no crash).
        _ = try await repo.enqueue(kind: .invoiceExtract, payload: "not json at all")
    }

    @Test("state/progress updates stamp updated_at; list filters finished")
    func stateAndProgress() async throws {
        let db = try await migratedMemoryDB()
        let repo = JobRepo(db: db)
        let job = try await repo.enqueue(
            kind: .manualLearn, payload: "{}", documentId: nil,
            now: fixedDate("2026-05-01T09:00:00Z")
        )
        _ = try await repo.setState(id: job.id, state: .running, now: fixedDate("2026-05-01T10:00:00Z"))
        #expect(try await repo.fetch(id: job.id)?.state == .running)
        _ = try await repo.setProgress(id: job.id, done: 7, total: 12, detail: "chunk 7/12", now: fixedDate("2026-05-01T10:05:00Z"))
        let updated = try await #require(repo.fetch(id: job.id))
        #expect(updated.progressDone == 7)
        #expect(updated.progressTotal == 12)
        #expect(updated.detail == "chunk 7/12")
        #expect(updated.updatedAt == fixedDate("2026-05-01T10:05:00Z"))
        #expect(updated.createdAt == job.createdAt)

        _ = try await repo.setState(id: job.id, state: .failed)
        #expect(try await repo.list().isEmpty) // finished excluded
        #expect(try await repo.list(includeFinished: true).count == 1)
    }

    @Test("resume-on-launch: running rows become queued, others untouched")
    func requeueRunning() async throws {
        let db = try await migratedMemoryDB()
        let repo = JobRepo(db: db)
        let running = try await repo.enqueue(kind: .invoiceExtract, payload: "{}")
        _ = try await repo.setState(id: running.id, state: .running)
        let paused = try await repo.enqueue(kind: .manualLearn, payload: "{}")
        _ = try await repo.setState(id: paused.id, state: .paused)
        let done = try await repo.enqueue(kind: .scheduleLookup, payload: "{}")
        _ = try await repo.setState(id: done.id, state: .done)

        #expect(try await repo.requeueRunningOnLaunch(now: fixedDate("2026-05-02T08:00:00Z")) == 1)
        #expect(try await repo.fetch(id: running.id)?.state == .queued)
        #expect(try await repo.fetch(id: paused.id)?.state == .paused)
        #expect(try await repo.fetch(id: done.id)?.state == .done)
    }
}

@Suite("TaskCodeRepo taxonomy seed")
struct TaxonomySeedTests {
    @Test("seed is idempotent and never clobbers user edits")
    func seedIdempotency() async throws {
        let db = try await migratedMemoryDB()
        let repo = TaskCodeRepo(db: db)

        let first = try await repo.seedBuiltinTaxonomy()
        #expect(first == TaskTaxonomy.starter.count)
        let second = try await repo.seedBuiltinTaxonomy()
        #expect(second == 0, "re-seed must insert nothing")
        let all = try await repo.list()
        #expect(all.count == TaskTaxonomy.starter.count)
        #expect(all.allSatisfy { $0.builtin })
        let oil = try await #require(repo.fetch(code: "oil_change"))
        #expect(oil.label == "Engine oil & filter change")
        #expect(oil.group == "Engine")

        // A user renamed a builtin label; re-seeding must not roll it back.
        _ = try await repo.upsert(TaskCode(code: "oil_change", label: "Oil + filter (my wording)", group: "Engine", builtin: true))
        _ = try await repo.seedBuiltinTaxonomy()
        let kept = try await #require(repo.fetch(code: "oil_change"))
        #expect(kept.label == "Oil + filter (my wording)")
    }
}
