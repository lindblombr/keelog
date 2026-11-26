import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogPersistence
import KeelogPipelines

/// WI-012b hosted suite: the Manuals view-model against the real repos +
/// JobQueue. Covers the FR-6 opt-in (default off), the capability
/// grey-out, the payload/enqueue contract, the page-count cost estimate,
/// and the auto-offer — which must never start a job by itself.
@Suite("ManualsViewModel (WI-012b)")
@MainActor
struct ManualsViewModelTests {
    // MARK: - Web-lookup double gate, UI half

    @Test("web lookup availability: needs an ENABLED search-capable endpoint (first-enabled = current)")
    func webLookupAvailability() async throws {
        // No endpoint at all ⇒ greyed.
        let empty = try await makeManualFixture()
        let vmEmpty = empty.makeManualsVM()
        await vmEmpty.load()
        #expect(vmEmpty.webSearchAvailable == false)

        // The current endpoint (the first enabled one) lacks search ⇒ greyed,
        // even though a later row would have the capability.
        let plain = try await makeManualFixture()
        _ = try await plain.providerSettings.create(
            label: "Plain helper", wire: .openai, baseUrl: "https://helper.example/v1",
            capabilities: ProviderEndpoint.Capabilities(vision: true, pdf: true, webSearch: false)
        )
        _ = try await plain.providerSettings.create(
            label: "Searching helper", wire: .anthropic, baseUrl: "https://search.example/v1",
            capabilities: ProviderEndpoint.Capabilities(webSearch: true)
        )
        let vmPlain = plain.makeManualsVM()
        await vmPlain.load()
        #expect(vmPlain.webSearchAvailable == false)

        // A search-capable current endpoint enables the option…
        let search = try await makeManualFixture()
        let endpoint = try await search.providerSettings.create(
            label: "Searching helper", wire: .anthropic, baseUrl: "https://search.example/v1",
            capabilities: ProviderEndpoint.Capabilities(webSearch: true)
        )
        let vmSearch = search.makeManualsVM()
        await vmSearch.load()
        #expect(vmSearch.webSearchAvailable == true)

        // …and turning the endpoint off greys it again (enabled AND capable).
        var off = endpoint
        off.enabled = false
        _ = try await search.providerSettings.update(off)
        await vmSearch.load()
        #expect(vmSearch.webSearchAvailable == false)
    }

    // MARK: - Enqueue contract

    @Test("learn enqueues manualLearn with the canonical payload (webLookup travels in payload)")
    func learnEnqueuesCanonicalPayload() async throws {
        let fixture = try await makeManualFixture()
        let document = try await seedManualDocument(fixture)
        let vm = fixture.makeManualsVM()
        await vm.load()

        await vm.learn(document, webLookup: true, relearn: true)
        let jobs = try await fixture.jobs.list(includeFinished: true)
        #expect(jobs.count == 1)
        let job = try #require(jobs.first)
        #expect(job.kind == .manualLearn)
        #expect(job.state == .queued)   // no handler registered in this fixture
        #expect(job.vesselId == fixture.vessel.id)
        let payload = try #require(ManualLearningPipeline.Payload.decode(job.payload))
        #expect(payload.documentId == document.id)
        #expect(payload.webLookup == true)
        #expect(payload.relearn == true)
    }

    @Test("opt-in defaults OFF — plain Learn enqueues webLookup=false")
    func optInDefaultsOff() async throws {
        let fixture = try await makeManualFixture()
        let document = try await seedManualDocument(fixture)
        let vm = fixture.makeManualsVM()
        await vm.load()

        await vm.learn(document)   // sheet default: webLookup false
        let payload = ManualLearningPipeline.Payload.decode(
            try #require(try await fixture.jobs.list(includeFinished: true).first?.payload)
        )
        #expect(payload?.webLookup == false)
        #expect(payload?.relearn == false)
    }

    @Test("enqueue is idempotent per (kind, documentId) while non-terminal")
    func enqueueCoalescesWhileActive() async throws {
        let fixture = try await makeManualFixture()
        let document = try await seedManualDocument(fixture)
        let vm = fixture.makeManualsVM()
        await vm.load()

        await vm.learn(document)
        await vm.learn(document, webLookup: true)   // tap twice: still one row
        let jobs = try await fixture.jobs.list(includeFinished: true)
        #expect(jobs.count == 1)
        // The coalesced row keeps the FIRST payload (existing-row rule).
        #expect(ManualLearningPipeline.Payload.decode(jobs[0].payload)?.webLookup == false)
    }

    @Test("a manual without a boat can't be learned — nothing enqueues")
    func learnNeedsBoat() async throws {
        let fixture = try await makeManualFixture()
        let document = try await seedManualDocument(fixture, withVessel: false)
        let vm = fixture.makeManualsVM()
        await vm.learn(document)
        #expect(vm.actionNote == UserCopy.needsBoatFirst)
        let jobs = try await fixture.jobs.list(includeFinished: true)
        #expect(jobs.isEmpty)
    }

    // MARK: - Cost estimate (offline)

    @Test("page count + read-round estimate come from PDFKit only")
    func costEstimateOffline() async throws {
        let fixture = try await makeManualFixture()
        let document = try await seedManualDocument(fixture, pages: 212)
        let vm = fixture.makeManualsVM()
        await vm.load()
        #expect(vm.pageCounts[document.id] == 212)
        // Fallback window: 20 pages with 3 overlap → step 17 → ⌈212/17⌉ = 13.
        #expect(vm.estimatedReadRounds(for: document) == 13)
        let chip = UserCopy.costEstimateChip(
            pages: 212, rounds: vm.estimatedReadRounds(for: document) ?? 0
        )
        #expect(chip.contains("212"))
        #expect(chip.contains("13"))
    }

    // MARK: - Auto-offer (Flow C)

    @Test("auto-offer fires for a boat-attached manual and starts nothing")
    func autoOfferNeverStartsAJob() async throws {
        let fixture = try await makeManualFixture()
        let manual = try await seedManualDocument(fixture)
        let vm = fixture.makeManualsVM()
        await vm.offerLearnAfterImport(documentIDs: [manual.id])
        #expect(vm.pendingLearnOffer?.id == manual.id)
        // Zero-tap: the offer alone enqueues NOTHING.
        let jobs = try await fixture.jobs.list(includeFinished: true)
        #expect(jobs.isEmpty)
        vm.dismissLearnOffer()
        #expect(vm.pendingLearnOffer == nil)
    }

    @Test("auto-offer skips invoices, unassigned manuals, and settled documents")
    func autoOfferFilters() async throws {
        let fixture = try await makeManualFixture()
        let invoice = try await seedInvoiceDocument(fixture)
        let unassigned = try await seedManualDocument(fixture, filename: "orphan.pdf", withVessel: false)
        let settled = try await seedManualDocument(
            fixture, filename: "learned.pdf", status: .needsReview
        )
        let vm = fixture.makeManualsVM()
        await vm.offerLearnAfterImport(documentIDs: [invoice.id, unassigned.id, settled.id])
        #expect(vm.pendingLearnOffer == nil)
    }

    // MARK: - Progress rendering ("34/212 pages")

    @Test("manualLearn progress renders as '34/212 pages'; lookups as items")
    func pagesProgressString() {
        let learn = JobRecord(
            kind: .manualLearn, state: .running, progressDone: 34, progressTotal: 212,
            payload: "{\"documentId\":\"\(UUID().uuidString)\"}"
        )
        #expect(UserCopy.jobProgress(learn) == "34/212 pages")
        let lookup = JobRecord(
            kind: .scheduleLookup, state: .running, progressDone: 2, progressTotal: 5,
            payload: "{\"documentId\":\"\(UUID().uuidString)\",\"itemIds\":[]}"
        )
        #expect(UserCopy.jobProgress(lookup) == "2/5 items")
        let invoice = JobRecord(
            kind: .invoiceExtract, state: .running, progressDone: 1, progressTotal: 2,
            payload: "{}"
        )
        #expect(UserCopy.jobProgress(invoice) == "1/2")
    }
}
