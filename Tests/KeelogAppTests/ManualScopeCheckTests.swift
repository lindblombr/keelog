import Foundation
import Testing

@testable import Keelog
import KeelogAI
import KeelogDomain
import KeelogPersistence
import KeelogPipelines

/// Variant scoping at the view-model seam (Learn sheet contract): the
/// coverage check asks the owner when a manual covers several engines,
/// the chosen variant is persisted on the document row AND travels in the
/// job payload, "All of it — keep everything" keeps both nil, a saved
/// scope skips the probe, and a missing helper or a garbage answer settles
/// silently as "unscoped" — learning is never blocked by this step.
@MainActor
@Suite("Learn sheet: variant scoping")
struct ManualScopeCheckTests {
    private struct FlowFailure: Error, CustomStringConvertible {
        let what: String
        var description: String { what }
    }

    private func vm(
        _ fixture: ManualFixture,
        helper: @escaping @Sendable () async -> ManualLearningPipeline.ProviderPlan?
    ) -> ManualsViewModel {
        ManualsViewModel(
            documents: fixture.documents, vessels: VesselRepo(db: fixture.db),
            settings: fixture.settings, providerSettings: fixture.providerSettings,
            documentStore: fixture.store, jobQueue: fixture.queue,
            scopeHelper: helper
        )
    }

    /// A one-fixture helper: every coverage ask replays this answer text.
    private func helper(_ answerText: String) throws -> (
            StubProvider, @Sendable () async -> ManualLearningPipeline.ProviderPlan?
    ) {
        let stub = try StubProvider(fixtures: [
            StubProvider.FixtureExchange(
                requestHash: nil, requestMatch: nil,
                response: .init(text: answerText)
            ),
        ])
        let plan: @Sendable () async -> ManualLearningPipeline.ProviderPlan? = {
            .init(client: stub, capabilities: Capabilities())
        }
        return (stub, plan)
    }

    private func queuedPayload(
        _ fixture: ManualFixture, documentID: UUID
    ) async throws -> ManualLearningPipeline.Payload {
        let job = try #require(
            (try await fixture.jobs.list(includeFinished: true))
                .first { JobQueue.documentId(inPayload: $0.payload) == documentID }
        )
        return try #require(ManualLearningPipeline.Payload.decode(job.payload))
    }

    @Test("multi-engine manual: owner picks, choice persists AND rides in the payload")
    func asksOwnerThenLearnsScoped() async throws {
        let f = try await makeManualFixture()
        let doc = try await seedManualDocument(f, pages: 2)
        let (client, plan) = try helper(
            "{\"multiVariant\": true, \"variants\": [\"4.3 MPI\", \"5.7 EFI\"]}"
        )
        let model = vm(f, helper: plan)

        await model.prepareVariantScope(for: doc)
        guard case .choose(let variants)? = model.scopeStages[doc.id] else {
            throw FlowFailure(what: "expected the picker, got \(String(describing: model.scopeStages[doc.id]))")
        }
        #expect(variants == ["4.3 MPI", "5.7 EFI"])
        // Start is meant to stay locked until a pick — the VM half of that
        // is just "no pick yet".
        #expect(model.scopePick(for: doc) == nil)

        model.setScopePick(.variant("4.3 MPI"), for: doc)
        #expect(model.effectiveScope(for: doc) == "4.3 MPI")
        await model.learn(doc, variantScope: model.effectiveScope(for: doc))

        let saved = try #require(await f.documents.fetch(id: doc.id))
        #expect(saved.variantScope == "4.3 MPI")
        let payload = try await queuedPayload(f, documentID: doc.id)
        #expect(payload.variantScope == "4.3 MPI")
        // The probed LIST lives in the view-model only (never the DB).
        #expect(model.probedVariants[doc.id] == ["4.3 MPI", "5.7 EFI"])
        _ = client
    }

    @Test("\"All of it — keep everything\": document row and payload stay nil")
    func allOfItKeepsEverything() async throws {
        let f = try await makeManualFixture()
        let doc = try await seedManualDocument(f, pages: 2)
        let (_, plan) = try helper(
            "{\"multiVariant\": true, \"variants\": [\"4.3 MPI\", \"5.7 EFI\"]}"
        )
        let model = vm(f, helper: plan)
        await model.prepareVariantScope(for: doc)
        model.setScopePick(.all, for: doc)
        #expect(model.effectiveScope(for: doc) == nil)
        await model.learn(doc, variantScope: model.effectiveScope(for: doc))

        let saved = try #require(await f.documents.fetch(id: doc.id))
        #expect(saved.variantScope == nil, "\"all of it\" must not record a scope")
        let payload = try await queuedPayload(f, documentID: doc.id)
        #expect(payload.variantScope == nil)
    }

    @Test("no helper available → unscoped, silent, learning proceeds")
    func missingHelperNeverBlocks() async throws {
        let f = try await makeManualFixture()
        let doc = try await seedManualDocument(f, pages: 2)
        let model = vm(f, helper: { nil })
        await model.prepareVariantScope(for: doc)
        #expect(model.scopeStages[doc.id] == .unscoped)
        await model.learn(doc)
        let payload = try await queuedPayload(f, documentID: doc.id)
        #expect(payload.variantScope == nil)
    }

    @Test("garbage coverage answer → treated as unscoped, never a failure")
    func garbageAnswerProceedsUnscoped() async throws {
        let f = try await makeManualFixture()
        let doc = try await seedManualDocument(f, pages: 2)
        // Prose, not JSON: the repair retry gets nothing back — the sheet
        // must simply proceed.
        let (_, plan) = try helper("This looks like a multi-engine manual to me.")
        let model = vm(f, helper: plan)
        await model.prepareVariantScope(for: doc)
        #expect(model.scopeStages[doc.id] == .unscoped)
        await model.learn(doc)
        let payload = try await queuedPayload(f, documentID: doc.id)
        #expect(payload.variantScope == nil)
    }

    @Test("saved scope skips the probe; \"change\" reopens the picker seeded with it")
    func savedScopeSkipsProbeChangeReopens() async throws {
        let f = try await makeManualFixture()
        var doc = try await seedManualDocument(f, pages: 2)
        doc.variantScope = "4.3 MPI"
        _ = try await f.documents.update(doc)

        let (client, plan) = try helper("{\"multiVariant\": false, \"variants\": []}")
        let model = vm(f, helper: plan)

        await model.prepareVariantScope(for: doc)
        #expect(model.scopeStages[doc.id] == nil, "a saved scope must skip the probe entirely")
        let asked = await client.callCount()
        #expect(asked == 0)

        // "change" re-probes lazily for the list; a thin answer still
        // leaves the owner's saved choice as a selectable option.
        await model.reopenVariantChoice(for: doc)
        guard case .choose(let options)? = model.scopeStages[doc.id] else {
            throw FlowFailure(what: "change did not reopen the picker")
        }
        #expect(options == ["4.3 MPI"])
        #expect(model.scopePick(for: doc) == .variant("4.3 MPI"), "picker seeds with the saved choice")

        // Switching to "all of it" clears the honest record.
        model.setScopePick(.all, for: doc)
        await model.learn(doc, variantScope: model.effectiveScope(for: doc))
        let saved = try #require(await f.documents.fetch(id: doc.id))
        #expect(saved.variantScope == nil)
    }
}
