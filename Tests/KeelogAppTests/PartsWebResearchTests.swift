import Foundation
import Testing

@testable import Keelog
import KeelogAI
import KeelogDomain
import KeelogPersistence
import KeelogPipelines

/// SchemaV6 wave (hosted): the Parts pane's web-research surface. Offer
/// JSON → display mapping, the Accept/Discard draft transitions (the
/// owner's one-tap gate), catch-up eligibility for the toolbar button,
/// and the call-log rows the offers/enrichment helpers leave behind.
/// Same seeded `:memory:` + real-queue fixture pattern as the WI-012b
/// suites (ManualTestSupport).

// MARK: - Fixture helpers

@MainActor
func makePartsVM(
    _ fixture: ManualFixture,
    jobQueue: JobQueue? = nil,
    research: PartResearch? = nil
) -> PartsViewModel {
    PartsViewModel(
        parts: PartsRepo(db: fixture.db),
        systems: SystemRepo(db: fixture.db),
        vessels: VesselRepo(db: fixture.db),
        settings: fixture.settings,
        documents: fixture.documents,
        workItems: WorkItemRepo(db: fixture.db),
        jobQueue: jobQueue ?? fixture.queue,
        research: research
    )
}

@discardableResult
func seedWebPart(
    _ fixture: ManualFixture,
    partNumber: String,
    notes: String? = nil,
    notesDraft: String? = nil
) async throws -> PartRef {
    try await PartsRepo(db: fixture.db).insert(PartRef(
        vesselId: fixture.vessel.id, partNumber: partNumber, name: "Part \(partNumber)",
        category: "Engine", notes: notes, notesDraft: notesDraft
    ))
}

private func offersStub(db: SQLDB, reply replyText: String) -> PartResearch {
    PartResearch(
        parts: PartsRepo(db: db),
        provider: {
            .init(
                client: StubProvider(fixtures: [
                    StubProvider.FixtureExchange(
                        requestHash: nil,
                        requestMatch: ["part_offers"],
                        response: StubProvider.StubResponse(
                            text: replyText, json: nil, finishReason: .stop,
                            usage: TokenUsage(inputTokens: 120, outputTokens: 60)
                        )
                    )
                ]),
                capabilities: Capabilities(webSearch: true)
            )
        },
        nowProvider: { fixedHistoryDate("2026-11-27T09:00:00Z") }
    )
}

// MARK: - Offer JSON → display mapping

@MainActor
@Suite("Parts web research — offer mapping (SchemaV6, hosted)")
struct PartOffersDisplayTests {
    @Test("valid stored JSON maps to rows; broken or absent JSON maps to none")
    func storedOffersMapping() throws {
        let good = PartRef(
            vesselId: UUID(), partNumber: "1",
            offersJSON: #"[{"retailer":"West Marine","title":"Impeller kit","price":"$41.50","availability":null,"url":"https://x.example/a"}]"#,
            offersAt: fixedHistoryDate("2026-11-27T09:00:00Z")
        )
        let offers = PartsViewModel.storedOffers(in: good)
        #expect(offers.count == 1)
        #expect(offers[0].retailer == "West Marine")
        #expect(offers[0].availability == nil)

        // Half-written or nonsense JSON is "nothing to show", never a
        // partial row and never a crash.
        let broken = PartRef(vesselId: UUID(), partNumber: "2", offersJSON: #"{"offers": ["#, offersAt: Date())
        #expect(PartsViewModel.storedOffers(in: broken).isEmpty)
        #expect(PartsViewModel.storedOffers(in: PartRef(vesselId: UUID(), partNumber: "3")).isEmpty)
    }
}

// MARK: - Accept / Discard the suggested note

@MainActor
@Suite("Parts web research — draft gate (SchemaV6, hosted)")
struct PartDraftGateTests {
    @Test("Accept moves the draft into notes; Discard clears it — notes untouched")
    func acceptAndDiscard() async throws {
        let fixture = try await makeManualFixture()
        let accepted = try await seedWebPart(fixture, partNumber: "18-6094", notesDraft: "Spin-on oil filter.")
        let discarded = try await seedWebPart(
            fixture, partNumber: "18-6342", notes: "Owner's own words.", notesDraft: "A stranger's guess."
        )
        let vm = makePartsVM(fixture)
        vm.selectVessel(fixture.vessel.id)
        await vm.reload()

        await vm.acceptSuggestedNote(partID: accepted.id)
        var stored = try #require(await PartsRepo(db: fixture.db).fetch(id: accepted.id))
        #expect(stored.notes == "Spin-on oil filter.")
        #expect(stored.notesDraft == nil)

        await vm.discardSuggestedNote(partID: discarded.id)
        stored = try #require(await PartsRepo(db: fixture.db).fetch(id: discarded.id))
        #expect(stored.notes == "Owner's own words.")
        #expect(stored.notesDraft == nil)

        // The pane reflects it without a manual reload.
        let row = try #require(vm.allParts.first { $0.id == discarded.id })
        #expect(row.notesDraft == nil)
    }
}

// MARK: - Catch-up eligibility + queueing

@MainActor
@Suite("Parts web research — catch-up (SchemaV6, hosted)")
struct PartCatchUpTests {
    @Test("qualifying parts queue first, capped at 20, no part twice; drafted/noted parts are skipped")
    func catchUpCapsAndSkips() async throws {
        let fixture = try await makeManualFixture()
        // 24 bare parts + one already-noted + one with a draft waiting.
        for index in 1...24 { try await seedWebPart(fixture, partNumber: "P-\(index)") }
        try await seedWebPart(fixture, partNumber: "HAS-NOTES", notes: "Already described.")
        try await seedWebPart(fixture, partNumber: "HAS-DRAFT", notesDraft: "Waiting for Accept.")

        let vm = makePartsVM(fixture)
        vm.selectVessel(fixture.vessel.id)
        await vm.reload()

        #expect(vm.enrichCandidates.count == 24)
        #expect(vm.canCatchUpDescriptions)

        let firstRun = await vm.catchUpDescriptions()
        #expect(firstRun == PartsViewModel.enrichLimit)          // 20, not 24
        var open = try await fixture.queue.list(includeFinished: false)
        #expect(open.filter { $0.kind == .partEnrich }.count == 20)

        // A second press tops up only what is NOT already queued.
        let secondRun = await vm.catchUpDescriptions()
        #expect(secondRun == 4)
        open = try await fixture.queue.list(includeFinished: false)
        let jobs = open.filter { $0.kind == .partEnrich }
        #expect(jobs.count == 24)
        let queuedPartIDs = Set(jobs.compactMap { PartEnrichPayload.decode($0.payload)?.partId })
        #expect(queuedPartIDs.count == 24)
        let all = try await PartsRepo(db: fixture.db).list(vesselID: fixture.vessel.id)
        #expect(!queuedPartIDs.contains(all.first { $0.partNumber == "HAS-NOTES" }!.id))
        #expect(!queuedPartIDs.contains(all.first { $0.partNumber == "HAS-DRAFT" }!.id))
        for job in jobs { #expect(job.vesselId == fixture.vessel.id) }
    }

    @Test("a boat where every part is described or drafted has no button")
    func nothingQualifies() async throws {
        let fixture = try await makeManualFixture()
        try await seedWebPart(fixture, partNumber: "A", notes: "Done")
        try await seedWebPart(fixture, partNumber: "B", notesDraft: "Pending")
        let vm = makePartsVM(fixture)
        vm.selectVessel(fixture.vessel.id)
        await vm.reload()
        #expect(!vm.canCatchUpDescriptions)
        #expect(await vm.catchUpDescriptions() == 0)
        #expect(try await fixture.queue.list(includeFinished: false).isEmpty)
    }
}

// MARK: - Offers flow through the view-model

@MainActor
@Suite("Parts web research — offers flow (SchemaV6, hosted)")
struct PartOffersFlowTests {
    @Test("a good run stores offers on the part and stays quiet; a gated run says why")
    func findOffersFlow() async throws {
        let fixture = try await makeManualFixture()
        let part = try await seedWebPart(fixture, partNumber: "18-6094")

        let okVM = makePartsVM(
            fixture,
            research: offersStub(
                db: fixture.db,
                reply: #"{"offers":[{"retailer":"Defender","title":"Filter 18-6094","price":"$29.95"}]}"#
            )
        )
        okVM.selectVessel(fixture.vessel.id)
        await okVM.reload()
        let live = try #require(okVM.allParts.first { $0.id == part.id })
        await okVM.findOffers(for: live)
        #expect(okVM.researchMessage == nil)
        #expect(okVM.researchingOffers == false)
        let stored = try #require(await PartsRepo(db: fixture.db).fetch(id: part.id))
        #expect(stored.offersAt == fixedHistoryDate("2026-11-27T09:00:00Z"))
        #expect(PartsViewModel.storedOffers(in: stored).first?.retailer == "Defender")

        // No helper wired → the honest reason surfaces, nothing stored.
        // A fresh part: the good run above legitimately wrote to its own.
        let barePart = try await seedWebPart(fixture, partNumber: "18-6342")
        let bareVM = makePartsVM(fixture, research: PartResearch(parts: PartsRepo(db: fixture.db), provider: { nil }))
        bareVM.selectVessel(fixture.vessel.id)
        await bareVM.reload()
        let bareLive = try #require(bareVM.allParts.first { $0.id == barePart.id })
        await bareVM.findOffers(for: bareLive)
        #expect(bareVM.researchMessage == PartResearchCopy.noHelper)
        #expect((try? await PartsRepo(db: fixture.db).fetch(id: barePart.id))?.offersJSON == nil)
    }
}

// MARK: - The call log sees the versioned instructions

@MainActor
@Suite("Parts web research — call log (SchemaV6, hosted)")
struct PartCallLogTests {
    /// Scripted success client (same shape as the settings suite's).
    private struct OKClient: ProviderClient {
        func chat(_ req: ChatRequest) async throws -> ChatResponse {
            ChatResponse(text: "{}", json: nil, finishReason: .stop,
                         usage: TokenUsage(inputTokens: 10, outputTokens: 4))
        }
        func listModels() async throws -> [ModelInfo] { [] }
        func probe() async throws -> Capabilities { Capabilities() }
    }

    @Test("offers and enrichment calls land in the call log, named and versioned")
    func purposesRecord() async throws {
        let db = try SQLDB.openMemory()
        try await db.migrate()
        let log = CallLogRepo(db: db)
        let tape = ActivityStore()

        for (purpose, version) in [
            (CallRecordingClient.Purpose.partOffers, "part-offers.v1"),
            (CallRecordingClient.Purpose.partEnrich, "part-enrich.v1"),
        ] {
            let client = CallRecordingClient(
                inner: OKClient(), purpose: purpose,
                helperLabel: "Local endpoint", defaultModelName: "some-model",
                log: log, activity: tape
            )
            _ = try await client.chat(ChatRequest(messages: [ChatMessage(role: .user, text: "read")]))
            let row = try #require(try await log.recent(limit: 1).first)
            #expect(row.purpose == purpose.label)
            #expect(row.systemSummary.contains(version))
        }
    }
}
