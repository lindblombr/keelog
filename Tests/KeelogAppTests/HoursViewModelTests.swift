import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogPersistence

/// WI-009 view-model suite (runs hosted in KeelogAppTests): the
/// plausibility matrix, the never-silent gate, proposal Confirm/Dismiss
/// persistence, batch confirm, the HoursResolver recompute paths
/// (including the work-item date edit picking a different reading),
/// unconfirmed-ignored, latest-per-system home data, sort/search, and
/// the document-delete cascade reality (schema flags inline).
/// Same seeded `:memory:` fixture pattern as the WI-011 suite.

// MARK: - Fixture helpers (reuses HistoryTestSupport)

@MainActor
func makeHoursVM(
    _ fixture: HistoryFixture,
    now: @escaping @Sendable () -> Date = { historyFixedNow }
) -> HoursViewModel {
    HoursViewModel(
        hours: HourRepo(db: fixture.db),
        systems: SystemRepo(db: fixture.db),
        vessels: VesselRepo(db: fixture.db),
        settings: SettingsRepo(db: fixture.db),
        documents: DocumentRepo(db: fixture.db),
        now: now
    )
}

@MainActor
func loadedHoursVM(
    _ fixture: HistoryFixture,
    now: @escaping @Sendable () -> Date = { historyFixedNow }
) async throws -> HoursViewModel {
    let vm = makeHoursVM(fixture, now: now)
    vm.selectVessel(fixture.vessel.id)
    await vm.reload()
    return vm
}

/// A WI-008-shaped extracted proposal: source extracted, unconfirmed,
/// provenance quote stored as the note.
@discardableResult
func seedProposal(
    _ fixture: HistoryFixture,
    systemID: UUID,
    hours: Double,
    recordedOn: String,
    note: String? = "From page 4 of Invoice 9396.pdf",
    documentID: UUID? = nil
) async throws -> HourEntry {
    try await HourRepo(db: fixture.db).insert(HourEntry(
        vesselId: fixture.vessel.id, systemId: systemID,
        documentId: documentID,
        hours: hours,
        recordedOn: day(recordedOn), source: .extracted, note: note, confirmed: false
    ))
}

func makeInvoiceDocument(_ fixture: HistoryFixture, filename: String, shaSeed: String = "a") async throws -> VesselDocument {
    try await DocumentRepo(db: fixture.db).insert(VesselDocument(
        vesselId: fixture.vessel.id, kind: .invoice,
        filename: filename, mime: "application/pdf",
        sha256: String(repeating: shaSeed, count: 64),
        storedPath: "aa/\(UUID().uuidString).pdf",
        importedAt: historyFixedNow, status: .done
    ))
}

/// Wire the Hours VM to the History VM exactly like `AppContainer` does,
/// so hour mutations demonstrably recompute hours-at-service at the
/// view-model level (FR-5, no denormalization).
@MainActor
func wire(_ hoursVM: HoursViewModel, to historyVM: HistoryViewModel) {
    hoursVM.onHoursChanged = { await historyVM.reload() }
}

// MARK: - Plausibility matrix (pure)

@MainActor
@Suite("Hours — plausibility matrix (WI-009)")
struct HourPlausibilityTests {
    private func entry(
        _ hours: Double, on ymd: String, system: UUID,
        confirmed: Bool = true, id: UUID = UUID()
    ) -> HourEntry {
        HourEntry(id: id, vesselId: UUID(), systemId: system, hours: hours,
                  recordedOn: day(ymd), source: .manual, confirmed: confirmed)
    }

    @Test("first reading: no previous ⇒ no warn")
    func firstReading() {
        let s = UUID()
        let verdict = HoursViewModel.plausibility(
            hours: 10, recordedOn: day("2026-01-05"), systemID: s, entries: []
        )
        #expect(verdict == .noPreviousReading)
        #expect(!verdict.requiresDecision)
    }

    @Test("higher than previous ⇒ plain ok")
    func higher() {
        let s = UUID()
        let previous = entry(412, on: "2026-06-05", system: s)
        let verdict = HoursViewModel.plausibility(
            hours: 412.3, recordedOn: day("2026-07-01"), systemID: s, entries: [previous]
        )
        #expect(verdict == .higher)
        #expect(!verdict.requiresDecision)
    }

    @Test("equal ⇒ ok-but-note (sameAsPrevious, not a block)")
    func equal() {
        let s = UUID()
        let previous = entry(412, on: "2026-06-05", system: s)
        let verdict = HoursViewModel.plausibility(
            hours: 412, recordedOn: day("2026-07-01"), systemID: s, entries: [previous]
        )
        #expect(verdict == .sameAsPrevious(previousHours: 412, previousDate: day("2026-06-05")))
        #expect(!verdict.requiresDecision)
    }

    @Test("lower ⇒ warns and requires a decision (never silent)")
    func lower() {
        let s = UUID()
        let previous = entry(412, on: "2026-06-05", system: s)
        let verdict = HoursViewModel.plausibility(
            hours: 98.5, recordedOn: day("2026-07-01"), systemID: s, entries: [previous]
        )
        #expect(verdict == .lowerThanPrevious(previousHours: 412, previousDate: day("2026-06-05")))
        #expect(verdict.requiresDecision)
    }

    @Test("unconfirmed rows are never 'your last reading'")
    func unconfirmedIgnored() {
        let s = UUID()
        let ghost = entry(999, on: "2026-06-05", system: s, confirmed: false)
        let verdict = HoursViewModel.plausibility(
            hours: 10, recordedOn: day("2026-07-01"), systemID: s, entries: [ghost]
        )
        #expect(verdict == .noPreviousReading)
    }

    @Test("comparison is date-scoped: only at-or-before counts, latest wins")
    func dateScoped() {
        let s = UUID()
        let older = entry(400, on: "2026-01-10", system: s)
        let newer = entry(450, on: "2026-08-10", system: s)
        // Candidate dated before `newer` compares against `older` only.
        let verdict = HoursViewModel.plausibility(
            hours: 410, recordedOn: day("2026-02-01"), systemID: s, entries: [older, newer]
        )
        #expect(verdict == .higher)
        // Dated after both, the last confirmed reading (450) is the bar.
        let later = HoursViewModel.plausibility(
            hours: 440, recordedOn: day("2026-09-01"), systemID: s, entries: [older, newer]
        )
        #expect(later == .lowerThanPrevious(previousHours: 450, previousDate: day("2026-08-10")))
    }

    @Test("same-date tie compares against the larger reading (resolver rule)")
    func sameDateTie() {
        let s = UUID()
        let a = entry(412, on: "2026-06-05", system: s)
        let b = entry(430, on: "2026-06-05", system: s)
        let verdict = HoursViewModel.plausibility(
            hours: 420, recordedOn: day("2026-06-05"), systemID: s, entries: [a, b]
        )
        #expect(verdict == .lowerThanPrevious(previousHours: 430, previousDate: day("2026-06-05")))
    }

    @Test("edit excludes its own row: raising a reading doesn't argue with its old value")
    func editExcludesSelf() {
        let s = UUID()
        let itself = entry(412, on: "2026-06-05", system: s)
        let verdict = HoursViewModel.plausibility(
            hours: 412.2, recordedOn: day("2026-06-05"), systemID: s,
            entries: [itself], excluding: itself.id
        )
        #expect(verdict == .noPreviousReading)
        // And lowering it vs a genuinely earlier reading still warns.
        let jan = entry(400, on: "2026-01-01", system: s)
        let lowerEdit = HoursViewModel.plausibility(
            hours: 390, recordedOn: day("2026-06-05"), systemID: s,
            entries: [itself, jan], excluding: itself.id
        )
        #expect(lowerEdit == .lowerThanPrevious(previousHours: 400, previousDate: day("2026-01-01")))
    }
}

// MARK: - Add / reset / edit / delete through the VM

@MainActor
@Suite("Hours — add, reset gate, edit, delete (WI-009)")
struct HoursMutationTests {
    @Test("normal add lands confirmed & manual; first reading saves straight through")
    func addFirstReading() async throws {
        let fixture = try await makeHistoryFixture()
        let vm = try await loadedHoursVM(fixture)
        var draft = HourDraft()
        draft.systemID = fixture.port.id
        draft.hoursText = "412.3"
        draft.recordedOn = localNoon("2026-06-05")
        draft.noteText = "after the mechanic's visit"
        let outcome = await vm.requestAdd(draft)
        #expect(outcome == .saved)
        #expect(vm.allEntries.count == 1)
        let stored = try await HourRepo(db: fixture.db).fetch(id: try #require(vm.allEntries.first?.id))
        #expect(stored?.confirmed == true)
        #expect(stored?.source == .manual)
        #expect(stored?.hours == 412.3)
        #expect(stored?.note == "after the mechanic's visit")
        // UTC-day contract: the picked calendar day is what got stored.
        let storedEntry = try #require(stored)
        #expect(HoursViewModel.dayKeyString(storedEntry.recordedOn) == "2026-06-05")
    }

    @Test("AC: lower-than-previous blocks the write until the reset question is answered")
    func lowerBlocksSilentBadData() async throws {
        let fixture = try await makeHistoryFixture()
        _ = try await seedHours(fixture, systemID: fixture.port.id, hours: 412, recordedOn: "2026-06-05")
        let vm = try await loadedHoursVM(fixture)
        var draft = HourDraft()
        draft.systemID = fixture.port.id
        draft.hoursText = "98"
        draft.recordedOn = localNoon("2026-07-01")
        let outcome = await vm.requestAdd(draft)
        // Nothing was written — the amber box comes first.
        #expect(outcome == .needsDecision(.lowerThanPrevious(
            previousHours: 412, previousDate: day("2026-06-05")
        )))
        #expect(vm.allEntries.count == 1)
        // "Yes, reset": card's literal note + confirmed, and it lands.
        let reset = await vm.requestAddAsReset(draft)
        #expect(reset == .saved)
        #expect(vm.allEntries.count == 2)
        let fresh = try #require(vm.allEntries.first { $0.hours == 98 })
        #expect(fresh.confirmed == true)
        #expect(fresh.note == "meter replaced/reset")
        // "No, fix it" path = the draft stays open; nothing extra landed.
        #expect(vm.allEntries.filter { $0.hours == 98 }.count == 1)
    }

    @Test("equal reading saves (note, not a block)")
    func equalSaves() async throws {
        let fixture = try await makeHistoryFixture()
        _ = try await seedHours(fixture, systemID: fixture.port.id, hours: 412, recordedOn: "2026-06-05")
        let vm = try await loadedHoursVM(fixture)
        var draft = HourDraft()
        draft.systemID = fixture.port.id
        draft.hoursText = "412"
        draft.recordedOn = localNoon("2026-07-01")
        #expect(await vm.requestAdd(draft) == .saved)
        #expect(vm.allEntries.count == 2)
    }

    @Test("invalid draft is rejected without a write")
    func invalidDraft() async throws {
        let fixture = try await makeHistoryFixture()
        let vm = try await loadedHoursVM(fixture)
        var draft = HourDraft()
        draft.systemID = fixture.port.id
        draft.hoursText = "not a number"
        #expect(await vm.requestAdd(draft) == .rejected)
        draft.hoursText = "412"
        draft.systemID = nil
        #expect(await vm.requestAdd(draft) == .rejected)
        #expect(vm.allEntries.isEmpty)
    }

    @Test("edit keeps identity + provenance of extracted rows; delete removes")
    func editAndDelete() async throws {
        let fixture = try await makeHistoryFixture()
        let proposal = try await seedProposal(
            fixture, systemID: fixture.port.id, hours: 412.3, recordedOn: "2026-06-05"
        )
        _ = try await HourRepo(db: fixture.db).setConfirmed(id: proposal.id, confirmed: true)
        let vm = try await loadedHoursVM(fixture)
        var edit = HourDraft()
        edit.systemID = fixture.port.id
        edit.hoursText = "413"
        edit.recordedOn = localNoon("2026-06-06")
        edit.noteText = "re-checked the gauge"
        #expect(await vm.requestSave(of: proposal, edit) == .saved)
        let stored = try await HourRepo(db: fixture.db).fetch(id: proposal.id)
        #expect(stored?.hours == 413)
        #expect(stored?.source == .extracted)     // provenance survives an edit
        #expect(stored?.note == "re-checked the gauge")
        #expect(stored?.confirmed == true)
        // A single-row system stays on the no-warn path: excluding the
        // row being edited leaves no previous reading (no hidden clobber
        // of the plausibility gate either way).
        _ = try await seedHours(fixture, systemID: fixture.genset.id, hours: 300, recordedOn: "2026-01-01")
        await vm.reload()
        let gensetReading = try #require(vm.allEntries.first { $0.systemId == fixture.genset.id })
        var gensetEdit = HourDraft()
        gensetEdit.systemID = fixture.genset.id
        gensetEdit.hoursText = "250"
        gensetEdit.recordedOn = localNoon("2026-01-01")
        gensetEdit.noteText = ""
        #expect(await vm.requestSave(of: gensetReading, gensetEdit) == .saved)
        let gensetStored = try await HourRepo(db: fixture.db).fetch(id: gensetReading.id)
        #expect(gensetStored?.hours == 250)
        #expect(gensetStored?.note == nil)
        await vm.delete(gensetReading)
        #expect(vm.allEntries.first { $0.id == gensetReading.id } == nil)
    }

    @Test("edit lowers vs a real earlier reading ⇒ same gate, reset remedy")
    func editLowerGate() async throws {
        let fixture = try await makeHistoryFixture()
        _ = try await seedHours(fixture, systemID: fixture.port.id, hours: 400, recordedOn: "2026-01-10")
        let newer = try await seedHours(fixture, systemID: fixture.port.id, hours: 450, recordedOn: "2026-08-10")
        let vm = try await loadedHoursVM(fixture)
        var edit = HourDraft()
        edit.systemID = fixture.port.id
        edit.hoursText = "390"
        edit.recordedOn = localNoon("2026-08-10")
        let outcome = await vm.requestSave(of: newer, edit)
        #expect(outcome == .needsDecision(.lowerThanPrevious(
            previousHours: 400, previousDate: day("2026-01-10")
        )))
        #expect(await vm.requestSave(of: newer, edit, asReset: true) == .saved)
        let stored = try await HourRepo(db: fixture.db).fetch(id: newer.id)
        #expect(stored?.hours == 390)
        #expect(stored?.note == "meter replaced/reset")
    }
}

// MARK: - Extracted proposals: inert until confirmed; Confirm/Dismiss/batch

@MainActor
@Suite("Hours — extracted proposals (WI-009)")
struct HourProposalTests {
    @Test("AC: proposals are inert — invisible to the table and to HoursResolver")
    func proposalsInert() async throws {
        let fixture = try await makeHistoryFixture()
        let doc = try await makeInvoiceDocument(fixture, filename: "Invoice 9396.pdf")
        let work = try await seedWork(
            fixture, systemID: fixture.port.id, performedOn: "2026-06-10",
            description: "Manifold gasket", documentID: doc.id
        )
        let proposal = try await seedProposal(
            fixture, systemID: fixture.port.id, hours: 412.3, recordedOn: "2026-06-05",
            note: "From page 4 of Invoice 9396.pdf"
        )
        let hoursVM = try await loadedHoursVM(fixture)
        let historyVM = try await loadedVM(fixture)

        // Table shows nothing; the amber strip shows exactly one proposal
        // with its provenance quote.
        #expect(hoursVM.confirmedRows.isEmpty)
        #expect(hoursVM.sections.isEmpty)
        #expect(hoursVM.proposals.map(\.id) == [proposal.id])
        #expect(hoursVM.provenanceQuote(for: proposal) == "From page 4 of Invoice 9396.pdf")
        // Hours stay unknown — never a fabricated 0 (FR-5 AC).
        let row = try #require(historyVM.historyRows.first { $0.id == work.id })
        #expect(row.hoursAtService == nil)
        #expect(UserCopy.hoursAtServiceText(row.hoursAtService) == "hours unknown")
    }

    @Test("confirm persists to the repo, leaves the strip, and history recomputes")
    func confirmPersists() async throws {
        let fixture = try await makeHistoryFixture()
        let doc = try await makeInvoiceDocument(fixture, filename: "Invoice 9396.pdf")
        let work = try await seedWork(
            fixture, systemID: fixture.port.id, performedOn: "2026-06-10",
            description: "Manifold gasket", documentID: doc.id
        )
        let proposal = try await seedProposal(
            fixture, systemID: fixture.port.id, hours: 412.3, recordedOn: "2026-06-05"
        )
        let hoursVM = try await loadedHoursVM(fixture)
        let historyVM = try await loadedVM(fixture)
        wire(hoursVM, to: historyVM)

        await hoursVM.confirm(proposal)
        // Persisted through the real repo (not just VM state).
        let stored = try await HourRepo(db: fixture.db).fetch(id: proposal.id)
        #expect(stored?.confirmed == true)
        // Strip emptied; table now carries it, confirmed checkmark set.
        #expect(hoursVM.proposals.isEmpty)
        #expect(hoursVM.confirmedRows.map(\.id) == [proposal.id])
        // History recomputed through the AppContainer seam — no explicit reload.
        let row = try #require(historyVM.historyRows.first { $0.id == work.id })
        #expect(row.hoursAtService == 412.3)
        #expect(UserCopy.hoursAtServiceText(row.hoursAtService) == "≈412.3 h at service")
    }

    @Test("dismiss removes the proposal row (it was never a meter fact)")
    func dismissPersists() async throws {
        let fixture = try await makeHistoryFixture()
        let proposal = try await seedProposal(
            fixture, systemID: fixture.genset.id, hours: 431.7, recordedOn: "2026-06-05"
        )
        let vm = try await loadedHoursVM(fixture)
        await vm.dismiss(proposal)
        #expect(try await HourRepo(db: fixture.db).fetch(id: proposal.id) == nil)
        #expect(vm.proposals.isEmpty)
    }

    @Test("batch: named per document LINK ('Confirm 3 new readings from Invoice 9396.pdf')")
    func batchConfirm() async throws {
        let fixture = try await makeHistoryFixture()
        // Batching follows the SchemaV2 document link, not the note text:
        // all three carry the same document_id and a deliberately
        // UNPARSEABLE note to prove the filename parse is gone.
        let doc9396 = try await makeInvoiceDocument(fixture, filename: "Invoice 9396.pdf")
        let doc5412 = try await makeInvoiceDocument(fixture, filename: "Southeastern RO 5412.pdf", shaSeed: "b")
        let a = try await seedProposal(fixture, systemID: fixture.port.id, hours: 412.3,
                                       recordedOn: "2026-06-05", note: "meter read at dock",
                                       documentID: doc9396.id)
        let b = try await seedProposal(fixture, systemID: fixture.starboard.id, hours: 407.1,
                                       recordedOn: "2026-06-05", note: "meter read at dock",
                                       documentID: doc9396.id)
        let c = try await seedProposal(fixture, systemID: fixture.genset.id, hours: 431.7,
                                       recordedOn: "2026-06-05", note: "meter read at dock",
                                       documentID: doc9396.id)
        _ = try await seedProposal(
            fixture, systemID: fixture.port.id, hours: 12, recordedOn: "2026-06-05",
            note: "meter read at dock", documentID: doc5412.id
        )
        let vm = try await loadedHoursVM(fixture)
        let groups = vm.proposalGroups
        #expect(groups.count == 2)
        let big = try #require(groups.first { $0.entries.count == 3 })
        #expect(big.sourceName == "Invoice 9396.pdf")
        #expect(UserCopy.confirmReadingsLabel(count: big.entries.count, from: big.sourceName)
                == "Confirm 3 new readings from Invoice 9396.pdf")
        await vm.confirmGroup(big)
        let repo = HourRepo(db: fixture.db)
        for id in [a.id, b.id, c.id] {
            #expect(try await repo.fetch(id: id)?.confirmed == true)
        }
        // The other document's proposal is untouched — batches stay honest.
        #expect(vm.proposals.count == 1)
        // Confirm-all finishes the rest.
        await vm.confirmAllProposals()
        #expect(vm.proposals.isEmpty)
    }

    @Test("unlinked proposals land in one direct bucket; link drives the label")
    func groupByLink() async throws {
        let fixture = try await makeHistoryFixture()
        let doc = try await makeInvoiceDocument(fixture, filename: "Invoice 9396.pdf")
        _ = try await seedProposal(fixture, systemID: fixture.port.id, hours: 412.3,
                                   recordedOn: "2026-06-05", documentID: doc.id)
        // Same note text as the linked row — grouping must ignore it.
        _ = try await seedProposal(fixture, systemID: fixture.genset.id, hours: 431.7,
                                   recordedOn: "2026-06-05")
        let vm = try await loadedHoursVM(fixture)
        let groups = vm.proposalGroups
        #expect(groups.count == 2)
        let linked = try #require(groups.first { $0.id == "doc:\(doc.id.uuidString)" })
        #expect(linked.sourceName == "Invoice 9396.pdf")
        let direct = try #require(groups.first { $0.id == "direct" })
        #expect(direct.sourceName == nil)
    }
}

// MARK: - HoursResolver recompute paths (VM level, FR-5)

@MainActor
@Suite("Hours — resolver recompute (WI-009)")
struct HoursRecomputeTests {
    @Test("work-item date edit picks a different reading")
    func dateEditPicksDifferentReading() async throws {
        let fixture = try await makeHistoryFixture()
        _ = try await seedHours(fixture, systemID: fixture.port.id, hours: 400, recordedOn: "2026-01-10")
        _ = try await seedHours(fixture, systemID: fixture.port.id, hours: 450, recordedOn: "2026-08-10")
        let work = try await seedWork(
            fixture, systemID: fixture.port.id, performedOn: "2026-03-01",
            description: "Impeller swap"
        )
        let vm = try await loadedVM(fixture)
        #expect(vm.historyRows.first { $0.id == work.id }?.hoursAtService == 400)
        var edit = WorkItemEdit(
            systemID: fixture.port.id, performedOn: localNoon("2026-09-01"),
            description: "Impeller swap", partNumber: "", qtyText: "",
            unitCostText: "", lineCostText: "", taskCode: nil
        )
        #expect(await vm.saveEdit(of: work, edit))
        #expect(vm.historyRows.first { $0.id == work.id }?.hoursAtService == 450)
        // Moving the date back before the January reading ⇒ unknown again.
        edit.performedOn = localNoon("2025-12-25")
        #expect(await vm.saveEdit(of: work, edit))
        let row = try #require(vm.historyRows.first { $0.id == work.id })
        #expect(row.hoursAtService == nil)
        #expect(UserCopy.hoursAtServiceText(row.hoursAtService) == "hours unknown")
    }

    @Test("system change re-resolves against the new meter")
    func systemEditPicksNewMeter() async throws {
        let fixture = try await makeHistoryFixture()
        _ = try await seedHours(fixture, systemID: fixture.port.id, hours: 400, recordedOn: "2026-01-10")
        _ = try await seedHours(fixture, systemID: fixture.starboard.id, hours: 120, recordedOn: "2026-01-10")
        let work = try await seedWork(
            fixture, systemID: fixture.port.id, performedOn: "2026-03-01",
            description: "Anode swap"
        )
        let vm = try await loadedVM(fixture)
        #expect(vm.historyRows.first { $0.id == work.id }?.hoursAtService == 400)
        let edit = WorkItemEdit(
            systemID: fixture.starboard.id, performedOn: localNoon("2026-03-01"),
            description: "Anode swap", partNumber: "", qtyText: "",
            unitCostText: "", lineCostText: "", taskCode: nil
        )
        #expect(await vm.saveEdit(of: work, edit))
        #expect(vm.historyRows.first { $0.id == work.id }?.hoursAtService == 120)
    }

    @Test("hour-log add flows into history through the container seam (no explicit reload)")
    func hourAddRecomputesHistory() async throws {
        let fixture = try await makeHistoryFixture()
        let work = try await seedWork(
            fixture, systemID: fixture.port.id, performedOn: "2026-03-01",
            description: "Thermostat swap"
        )
        let historyVM = try await loadedVM(fixture)
        let hoursVM = try await loadedHoursVM(fixture)
        wire(hoursVM, to: historyVM)
        // Before: unknown.
        #expect(historyVM.historyRows.first { $0.id == work.id }?.hoursAtService == nil)
        var draft = HourDraft()
        draft.systemID = fixture.port.id
        draft.hoursText = "260"
        draft.recordedOn = localNoon("2026-02-15")
        #expect(await hoursVM.requestAdd(draft) == .saved)
        // After: recomputed through onHoursChanged alone.
        #expect(historyVM.historyRows.first { $0.id == work.id }?.hoursAtService == 260)
    }

    @Test("deleting a lower-than-needed reading recomputes history down a rung")
    func hourDeleteRecomputesHistory() async throws {
        let fixture = try await makeHistoryFixture()
        _ = try await seedHours(fixture, systemID: fixture.port.id, hours: 400, recordedOn: "2026-01-10")
        let newer = try await seedHours(fixture, systemID: fixture.port.id, hours: 450, recordedOn: "2026-02-20")
        let work = try await seedWork(
            fixture, systemID: fixture.port.id, performedOn: "2026-03-01",
            description: "Oil change"
        )
        let historyVM = try await loadedVM(fixture)
        let hoursVM = try await loadedHoursVM(fixture)
        wire(hoursVM, to: historyVM)
        #expect(historyVM.historyRows.first { $0.id == work.id }?.hoursAtService == 450)
        await hoursVM.delete(newer)
        #expect(historyVM.historyRows.first { $0.id == work.id }?.hoursAtService == 400)
    }

    @Test("unconfirmed readings never reach history, even after confirm-order changes")
    func unconfirmedIgnoredEndToEnd() async throws {
        let fixture = try await makeHistoryFixture()
        _ = try await seedHours(fixture, systemID: fixture.port.id, hours: 400, recordedOn: "2026-01-10")
        let ghost = try await seedProposal(
            fixture, systemID: fixture.port.id, hours: 420, recordedOn: "2026-02-01"
        )
        let work = try await seedWork(
            fixture, systemID: fixture.port.id, performedOn: "2026-03-01",
            description: "Zinc swap"
        )
        let historyVM = try await loadedVM(fixture)
        let hoursVM = try await loadedHoursVM(fixture)
        wire(hoursVM, to: historyVM)
        #expect(historyVM.historyRows.first { $0.id == work.id }?.hoursAtService == 400)
        await hoursVM.confirm(ghost)
        #expect(historyVM.historyRows.first { $0.id == work.id }?.hoursAtService == 420)
    }
}

// MARK: - Home latest + sort/search + cascade reality

@MainActor
@Suite("Hours — home latest, sort/search, cascade (WI-009)")
struct HoursSurfaceTests {
    @Test("latest reading per system for the vessel home (unconfirmed ignored)")
    func latestPerSystem() async throws {
        let fixture = try await makeHistoryFixture()
        _ = try await seedHours(fixture, systemID: fixture.port.id, hours: 400, recordedOn: "2026-01-10")
        _ = try await seedHours(fixture, systemID: fixture.port.id, hours: 450, recordedOn: "2026-08-10")
        _ = try await seedProposal(fixture, systemID: fixture.genset.id, hours: 431.7, recordedOn: "2026-06-05")
        let vm = try await loadedHoursVM(fixture)
        #expect(vm.latestPerSystem.first { $0.system.id == fixture.port.id }?.entry?.hours == 450)
        #expect(vm.latestPerSystem.first { $0.system.id == fixture.starboard.id }?.entry == nil)
        #expect(vm.latestPerSystem.first { $0.system.id == fixture.genset.id }?.entry == nil)
    }

    @Test("search by system name filters sections; reading sort orders rows")
    func sortAndSearch() async throws {
        let fixture = try await makeHistoryFixture()
        _ = try await seedHours(fixture, systemID: fixture.port.id, hours: 450, recordedOn: "2026-08-10")
        _ = try await seedHours(fixture, systemID: fixture.port.id, hours: 400, recordedOn: "2026-01-10")
        _ = try await seedHours(fixture, systemID: fixture.genset.id, hours: 55, recordedOn: "2026-03-01")
        let vm = try await loadedHoursVM(fixture)
        #expect(vm.sections.map(\.title) == ["Port engine", "Generator"])
        // Search on the system name keeps only that section.
        vm.searchText = "gener"
        #expect(vm.sections.map(\.title) == ["Generator"])
        vm.searchText = ""
        // Newest-first dates by default (descending), and the reading sort.
        vm.sortColumn = .date
        vm.sortAscending = false
        #expect(vm.sections.first?.rows.first?.entry.hours == 450)
        vm.sortAscending = true
        #expect(vm.sections.first?.rows.first?.entry.hours == 400)
        vm.sortColumn = .reading
        vm.sortAscending = false
        #expect(vm.sections.first?.rows.map(\.entry.hours) == [450, 400])
        // System filter.
        vm.systemFilter = [fixture.genset.id]
        #expect(vm.sections.map(\.title) == ["Generator"])
        vm.clearFilters()
        #expect(vm.sections.count == 2)
    }

    @Test("document delete: hour rows are meter facts, never invoice debris")
    func documentDeleteBehavior() async throws {
        let fixture = try await makeHistoryFixture()
        let doc = try await makeInvoiceDocument(fixture, filename: "Invoice 9396.pdf")
        let confirmed = try await seedProposal(
            fixture, systemID: fixture.port.id, hours: 412.3, recordedOn: "2026-06-05",
            documentID: doc.id
        )
        _ = try await HourRepo(db: fixture.db).setConfirmed(id: confirmed.id, confirmed: true)
        _ = try await seedProposal(
            fixture, systemID: fixture.genset.id, hours: 431.7, recordedOn: "2026-06-05",
            documentID: doc.id
        )
        _ = try await DocumentRepo(db: fixture.db).delete(id: doc.id)
        let vm = try await loadedHoursVM(fixture)
        // Confirmed reading survives: it is a fact about the meter, not
        // the invoice (card's cascade rule, kept half).
        #expect(vm.latestPerSystem.first { $0.system.id == fixture.port.id }?.entry?.hours == 412.3)
        // SchemaV2 half (WI-012 addendum): deleting a document DELETES its
        // unconfirmed proposals — the amber strip is empty.
        #expect(vm.proposals.isEmpty)
        // The confirmed row stays but its link is detached (the deleted
        // document cannot be referenced); the note remains the human trail.
        let stored = try await HourRepo(db: fixture.db).fetch(id: confirmed.id)
        #expect(stored?.confirmed == true)
        #expect(stored?.documentId == nil)
    }
}
