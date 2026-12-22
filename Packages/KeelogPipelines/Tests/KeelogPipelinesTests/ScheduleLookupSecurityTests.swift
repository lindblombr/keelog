import Foundation
import KeelogAI
import KeelogDomain
import KeelogPersistence
import Testing

@testable import KeelogPipelines

/// End-to-end replay for the schedule-lookup safety gate: the real queue and
/// repos must refuse an unsafe suggestion instead of creating a web draft.
struct ScheduleLookupSecurityTests {
    @Test("unsafe web suggestion is refused without creating a draft")
    func unsafeSuggestionIsNotDrafted() async throws {
        let h = try await makeIntakeHarness()
        let vessel = try await seedVessel(h)
        let document = try await h.documents.insert(VesselDocument(
            vesselId: vessel.id,
            kind: .manual,
            filename: "manual.pdf",
            mime: "application/pdf",
            sha256: String(repeating: "a", count: 64),
            storedPath: "documents/manual.pdf"
        ))
        let maintenance = MaintenanceRepo(db: h.db)
        _ = try await maintenance.insert(MaintenanceItem(
            vesselId: vessel.id,
            title: "Oil change",
            basis: .manual,
            state: .needsReview,
            provenance: Provenance(
                documentId: document.id, page: 1, quote: "Oil change interval",
                url: nil, sourceName: "Manual"
            )
        ))

        let reply = #"{"interval":{"months":12},"url":"http://127.0.0.1/admin","sourceName":"OEM","note":"Change the oil every 12 months."}"#
        let replay = ReplayingProvider {
            StubProvider(fixtures: [exchange(match: "schedule_suggestion", reply)])
        }
        let pipeline = ScheduleLookupPipeline(
            deps: .init(
                documents: h.documents, vessels: h.vessels,
                systems: h.systems, maintenance: maintenance
            ),
            provider: {
                try? await replay.beginRun()
                return .init(client: replay, capabilities: Capabilities(webSearch: true))
            },
            addressResolver: { _ in ["8.8.8.8"] }
        )
        await h.queue.register(kind: .scheduleLookup, handler: ScheduleLookup.jobHandler(pipeline))
        let job = try await h.queue.enqueue(
            kind: .scheduleLookup,
            payload: ScheduleLookupPayload(documentId: document.id).encoded(),
            vesselId: vessel.id,
            documentId: document.id
        )
        try await h.queue.waitForIdle(timeout: 15)

        #expect((try await h.jobs.fetch(id: job.id))?.state == .done)
        let items = try await maintenance.list(vesselID: vessel.id, state: nil, enabledOnly: false)
        #expect(items.count == 1)
        #expect(items.allSatisfy { $0.basis == .manual })
    }

    @Test("safe web suggestion still creates a review draft with provenance")
    func safeSuggestionIsDrafted() async throws {
        let h = try await makeIntakeHarness()
        let vessel = try await seedVessel(h)
        let document = try await h.documents.insert(VesselDocument(
            vesselId: vessel.id,
            kind: .manual,
            filename: "manual.pdf",
            mime: "application/pdf",
            sha256: String(repeating: "b", count: 64),
            storedPath: "documents/manual.pdf"
        ))
        let maintenance = MaintenanceRepo(db: h.db)
        _ = try await maintenance.insert(MaintenanceItem(
            vesselId: vessel.id,
            title: "Oil change",
            basis: .manual,
            state: .needsReview,
            provenance: Provenance(
                documentId: document.id, page: 1, quote: "Oil change interval",
                url: nil, sourceName: "Manual"
            )
        ))

        let reply = #"{"interval":{"months":12},"url":"https://example.com/manual","sourceName":"OEM","note":"Change the oil every 12 months."}"#
        let replay = ReplayingProvider {
            StubProvider(fixtures: [exchange(match: "schedule_suggestion", reply)])
        }
        let pipeline = ScheduleLookupPipeline(
            deps: .init(
                documents: h.documents, vessels: h.vessels,
                systems: h.systems, maintenance: maintenance
            ),
            provider: {
                try? await replay.beginRun()
                return .init(client: replay, capabilities: Capabilities(webSearch: true))
            },
            addressResolver: { _ in ["8.8.8.8"] }
        )
        await h.queue.register(kind: .scheduleLookup, handler: ScheduleLookup.jobHandler(pipeline))
        let job = try await h.queue.enqueue(
            kind: .scheduleLookup,
            payload: ScheduleLookupPayload(documentId: document.id).encoded(),
            vesselId: vessel.id,
            documentId: document.id
        )
        try await h.queue.waitForIdle(timeout: 15)

        #expect((try await h.jobs.fetch(id: job.id))?.state == .done)
        let items = try await maintenance.list(vesselID: vessel.id, state: nil, enabledOnly: false)
        #expect(items.count == 2)
        let web = try #require(items.first { $0.basis == .web })
        #expect(web.intervalMonths == 12)
        #expect(web.state == .needsReview)
        #expect(web.provenance?.url == "https://example.com/manual")
    }
}
