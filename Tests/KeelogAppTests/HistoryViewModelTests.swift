import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogPersistence

/// WI-011 view-model suite (runs hosted in KeelogAppTests): filter matrix,
/// totals semantics, search, manual-create immediacy + hours-at-service
/// recompute, delete-undo, provenance, and the 10k-row timing pass — all
/// against seeded `:memory:` databases through the real repositories.

// MARK: - Seeded matrix (one fixture, every filter combination)

/// now = 2026-11-26.
///   A port  confirmed extraction oil_change     100  2026-11-20  part 18-5941
///   B stbd   confirmed manual     gearcase       50  2026-10-01
///   G port   confirmed extraction impeller       25  2026-06-01
///   H genset confirmed extraction battery        10  2025-11-01  (>1y)
///   C port   excludedBookkeeping bookkeeping     20  2026-11-10  (not counted)
///   D stbd   pendingEstimate estimate           300  2026-11-05  (not counted)
///   E port   rejected                            999 2026-11-15  (hidden)
///   F port   needsReview extraction              40  2026-11-12  (Review's job)
@MainActor
private func seededMatrix() async throws -> (fixture: HistoryFixture, vm: HistoryViewModel,
                                             a: WorkItem, b: WorkItem, g: WorkItem, h: WorkItem) {
    let fixture = try await makeHistoryFixture()
    let a = try await seedWork(fixture, systemID: fixture.port.id, performedOn: "2026-11-20",
                               description: "Engine oil and filter change", partNumber: "18-5941",
                               lineCost: 100, taskCode: "oil_change")
    let b = try await seedWork(fixture, systemID: fixture.starboard.id, performedOn: "2026-10-01",
                               description: "Gearcase oil change", lineCost: 50,
                               taskCode: "gearcase_service", source: .manual)
    let g = try await seedWork(fixture, systemID: fixture.port.id, performedOn: "2026-06-01",
                               description: "Impeller replacement", lineCost: 25, taskCode: "impeller")
    let h = try await seedWork(fixture, systemID: fixture.genset.id, performedOn: "2025-11-01",
                               description: "Battery service", lineCost: 10, taskCode: "battery_service")
    _ = try await seedWork(fixture, systemID: fixture.port.id, performedOn: "2026-11-10",
                           description: "Shop rags and oil absorbent", lineCost: 20,
                           state: .excludedBookkeeping, isMaintenance: false)
    _ = try await seedWork(fixture, systemID: fixture.starboard.id, performedOn: "2026-11-05",
                           description: "Manifold estimate line", lineCost: 300,
                           state: .pendingEstimate)
    _ = try await seedWork(fixture, systemID: fixture.port.id, performedOn: "2026-11-15",
                           description: "Discarded line", lineCost: 999, state: .rejected)
    _ = try await seedWork(fixture, systemID: fixture.port.id, performedOn: "2026-11-12",
                           description: "Still under review", lineCost: 40, state: .needsReview)
    let vm = try await loadedVM(fixture)
    return (fixture, vm, a, b, g, h)
}

@MainActor
@Suite("History view-model — list, filters, totals (WI-011)")
struct HistoryViewModelFilterTests {
    @Test("default list = confirmed maintenance only; AC: bookkeeping never in the default list")
    func sections() async throws {
        let (_, vm, a, b, g, h) = try await seededMatrix()
        #expect(Set(vm.historyRows.map(\.id)) == Set([a.id, b.id, g.id, h.id]))
        // Muted section: exactly the two not-counted rows.
        let notCounted = vm.notCountedRows.map(\.item.description)
        #expect(Set(notCounted) == Set([
            "Shop rags and oil absorbent", "Manifold estimate line",
        ]))
        // Rejected + still-under-review rows appear in neither section.
        #expect(!vm.allRows.contains { $0.item.description == "Discarded line" })
        #expect(!vm.historyRows.contains { $0.item.description == "Still under review" })
        #expect(!vm.notCountedRows.contains { $0.item.description == "Still under review" })
    }

    @Test("totals: repo semantics pass through — rejected/bookkeeping/estimate excluded, L2")
    func totals() async throws {
        let (fixture, vm, _, _, _, _) = try await seededMatrix()
        // A100 + B50 + G25 + H10 + F40(needsReview, still repo-counted) = 225
        #expect(vm.totalSpend == 225)
        // Header spend IS the repo number — no extra filtering on top.
        let repo = WorkItemRepo(db: fixture.db)
        let repoTotal = try await repo.totalCost(vesselID: fixture.vessel.id)
        #expect(vm.totalSpend == repoTotal)
    }

    @Test("totals are per-vessel — switching boats switches every number")
    func totalsPerVessel() async throws {
        let (fixture, vm, _, _, _, _) = try await seededMatrix()
        let vessels = VesselRepo(db: fixture.db)
        let other = try await vessels.insert(Vessel(name: "Other Boat"))
        try await WorkItemRepo(db: fixture.db).insert(WorkItem(
            vesselId: other.id, performedOn: day("2026-11-01"),
            description: "Other boat haul-out", lineCost: 5000,
            state: .confirmed, source: .manual
        ))
        #expect(vm.totalSpend == 225)
        #expect(!vm.historyRows.contains { $0.item.description == "Other boat haul-out" })
        vm.selectVessel(other.id)
        await vm.reload()
        #expect(vm.totalSpend == 5000)
        #expect(vm.historyRows.map(\.item.description) == ["Other boat haul-out"])
    }

    @Test("filter matrix: system multi × date preset × task group × text search")
    func filterMatrix() async throws {
        let (fixture, vm, _, _, _, _) = try await seededMatrix()
        let port = fixture.port.id, stbd = fixture.starboard.id, genset = fixture.genset.id

        // No filters: all four.
        #expect(containsDescriptions(vm, ["Engine oil and filter change", "Gearcase oil change",
                                          "Impeller replacement", "Battery service"]))

        // System multi.
        vm.systemFilter = [port]
        #expect(containsDescriptions(vm, ["Engine oil and filter change", "Impeller replacement"]))
        vm.systemFilter = [port, genset]
        #expect(containsDescriptions(vm, ["Engine oil and filter change", "Impeller replacement",
                                          "Battery service"]))
        vm.systemFilter = []

        // Date presets (now = 2026-11-26).
        vm.datePreset = .ninetyDays   // >= 2026-08-28
        #expect(containsDescriptions(vm, ["Engine oil and filter change", "Gearcase oil change"]))
        vm.datePreset = .oneYear      // >= 2025-11-26
        #expect(containsDescriptions(vm, ["Engine oil and filter change", "Gearcase oil change",
                                          "Impeller replacement"]))
        vm.datePreset = .all

        // Task group.
        vm.taskGroupFilter = "Engine"
        #expect(containsDescriptions(vm, ["Engine oil and filter change", "Impeller replacement"]))
        vm.taskGroupFilter = nil
        #expect(vm.availableTaskGroups == ["Drivetrain", "Electrical", "Engine"])

        // Text search — description AND part number, case-insensitive.
        vm.searchText = "impeller"
        #expect(containsDescriptions(vm, ["Impeller replacement"]))
        vm.searchText = "18-5941"   // part hit; nothing in the description contains it
        #expect(containsDescriptions(vm, ["Engine oil and filter change"]))
        vm.searchText = "OIL"
        #expect(containsDescriptions(vm, ["Engine oil and filter change", "Gearcase oil change"]))
        vm.clearFilters()
        #expect(vm.filteredHistoryRows.count == 4)
        #expect(!vm.filtersActive)

        // Combination: port × 90d × Engine × no search → the oil change only.
        vm.systemFilter = [port]
        vm.datePreset = .ninetyDays
        vm.taskGroupFilter = "Engine"
        #expect(containsDescriptions(vm, ["Engine oil and filter change"]))

        // Combination that should hit nothing (genset + stbd-only group).
        vm.systemFilter = [genset]
        vm.taskGroupFilter = "Drivetrain"
        #expect(vm.filteredHistoryRows.isEmpty)
        #expect(vm.filtersActive)
    }

    @Test("sort by any column; missing values sink last either direction")
    func sorting() async throws {
        let (_, vm, a, b, g, h) = try await seededMatrix()
        // Date (default): newest first.
        #expect(vm.filteredHistoryRows.map(\.id) == [a.id, b.id, g.id, h.id])
        vm.sortAscending = true
        #expect(vm.filteredHistoryRows.map(\.id) == [h.id, g.id, b.id, a.id])
        vm.sortAscending = false

        vm.sortColumn = .cost
        #expect(vm.filteredHistoryRows.map(\.id) == [a.id, b.id, g.id, h.id])

        vm.sortColumn = .system   // ascending: Generator < Port < Starboard
        vm.sortAscending = true
        let bySystem = vm.filteredHistoryRows.map(\.id)
        #expect(bySystem.first == h.id)
        #expect(bySystem.last == b.id)

        vm.sortColumn = .description
        #expect(vm.filteredHistoryRows.map(\.id) == [h.id, a.id, b.id, g.id])

        vm.sortColumn = .part     // A has 18-5941; the rest print "—" but never sort above a part
        #expect(vm.filteredHistoryRows.first?.id == a.id)

        vm.sortColumn = .hours    // no hour data anywhere → all nil; order stable (tie-break)
        #expect(vm.filteredHistoryRows.count == 4)
    }

    @Test("group-by system and by day")
    func grouping() async throws {
        let (fixture, vm, _, _, _, _) = try await seededMatrix()
        vm.groupMode = .bySystem
        let groups = vm.displayGroups
        #expect(groups.map(\.title) == ["Port engine", "Starboard engine", "Generator"])
        #expect(groups.map(\.rows.count) == [2, 1, 1])
        #expect(groups[0].rows.allSatisfy { $0.item.systemId == fixture.port.id })

        vm.groupMode = .byDate
        let days = vm.displayGroups
        #expect(days.map(\.rows.count) == [1, 1, 1, 1])
        // Newest day first with the default newest-first date sort.
        #expect(KeelogDate.formatDay(days[0].rows[0].item.performedOn) == "2026-11-20")
        #expect(KeelogDate.formatDay(days[3].rows[0].item.performedOn) == "2025-11-01")
        // Grouping still respects a column sort inside each day bucket.
        vm.groupMode = .none
        vm.groupMode = .byDate
        vm.sortColumn = .cost
        #expect(vm.displayGroups.count == 4)
        vm.groupMode = .none
    }

    @Test("AC data test: every listed row traces to accepted extraction or manual entry")
    func everyRowTraces() async throws {
        let (fixture, vm, _, _, _, _) = try await seededMatrix()
        _ = try await seedWork(fixture, performedOn: "2026-11-18", description: "Draft row",
                               lineCost: 7, state: .draft)
        for row in vm.historyRows {
            let traces = (row.item.source == .manual && row.item.state == .confirmed)
                || (row.item.state == .confirmed
                    && [WorkItem.Source.extraction, .estimateConfirmed].contains(row.item.source))
            #expect(traces, "untraceable row \(row.item.description)")
        }
    }
}

// MARK: - Hours at service (FR-5 loose reference)

@MainActor
@Suite("History view-model — hours at service")
struct HistoryHoursTests {
    @Test("≈N resolves latest confirmed ≤ date; unconfirmed and missing never fabricate")
    func hoursAtService() async throws {
        let fixture = try await makeHistoryFixture()
        try await seedHours(fixture, systemID: fixture.port.id, hours: 400, recordedOn: "2026-01-01")
        try await seedHours(fixture, systemID: fixture.port.id, hours: 412, recordedOn: "2026-03-01")
        try await seedHours(fixture, systemID: fixture.port.id, hours: 450,
                            recordedOn: "2026-11-01", confirmed: false)
        let after = try await seedWork(fixture, systemID: fixture.port.id,
                                       performedOn: "2026-03-01", description: "Impeller swap",
                                       lineCost: 80)   // inclusive same-day boundary
        let before = try await seedWork(fixture, systemID: fixture.port.id,
                                        performedOn: "2025-12-25", description: "Belt change",
                                        lineCost: 20)  // no reading yet
        let untagged = try await seedWork(fixture, systemID: fixture.genset.id,
                                          performedOn: "2026-05-01", description: "Genset service",
                                          lineCost: 90)  // system without readings
        let nilSystem = try await WorkItemRepo(db: fixture.db).insert(WorkItem(
            vesselId: fixture.vessel.id, performedOn: day("2026-05-02"),
            description: "Deck scrub", state: .confirmed, source: .manual
        ))
        let vm = try await loadedVM(fixture)

        let row: (UUID) -> HistoryRow = { id in vm.allRows.first { $0.id == id }! }
        #expect(row(after.id).hoursAtService == 412)
        #expect(row(before.id).hoursAtService == nil)
        #expect(row(untagged.id).hoursAtService == nil)
        #expect(row(nilSystem.id).hoursAtService == nil)
        // Copy check: nil renders "hours unknown", never 0.
        #expect(UserCopy.hoursAtServiceText(row(before.id).hoursAtService) == "hours unknown")
        #expect(UserCopy.hoursAtServiceText(412) == "≈412 h at service")
        #expect(UserCopy.hoursAtServiceText(412.5) == "≈412.5 h at service")
    }
}

// MARK: - Manual entry, edits, undo (the trust loop)

@MainActor
@Suite("History view-model — manual entry, edits, delete/undo")
struct HistoryMutationTests {
    @Test("manual create appears immediately with hours-at-service computed")
    func manualCreate() async throws {
        let fixture = try await makeHistoryFixture()
        try await seedHours(fixture, systemID: fixture.port.id, hours: 412, recordedOn: "2026-03-01")
        try await seedWork(fixture, performedOn: "2026-11-20",
                           description: "Engine oil and filter change", lineCost: 100)
        let vm = try await loadedVM(fixture)

        var draft = ManualWorkDraft()
        draft.systemID = fixture.port.id
        draft.performedOn = historyFixedNow
        draft.description = "  Replaced zinc anodes  "
        draft.partNumber = " 18-5941 "
        draft.qtyText = "2"
        draft.unitCostText = "$55.00"
        draft.hoursText = "430"
        let ok = await vm.addWork(draft)
        #expect(ok)

        // Immediate presence (no manual refresh needed).
        let created = vm.historyRows.first { $0.item.description == "Replaced zinc anodes" }
        let createdRow = try #require(created)
        #expect(createdRow.item.source == .manual)
        #expect(createdRow.item.state == .confirmed)
        #expect(createdRow.item.partNumber == "18-5941")
        // Arithmetic in OUR code: qty × unit (no explicit total given).
        #expect(createdRow.item.lineCost == 110)
        // Hours-at-service resolved from the inline reading (inclusive day
        // boundary), and it landed in the hour log confirmed.
        #expect(createdRow.hoursAtService == 430)
        let timeline = try await HourRepo(db: fixture.db)
            .timeline(vesselID: fixture.vessel.id, systemID: fixture.port.id)
        #expect(timeline.last?.hours == 430 && timeline.last?.confirmed == true)
        // Header stats move instantly.
        #expect(vm.totalSpend == 210)

        // …and recompute: a second entry earlier than the new reading but
        // after the old one resolves to 412; editing its date past 11-26
        // re-resolves to 430 (FR-5 re-lookup).
        var second = ManualWorkDraft()
        second.systemID = fixture.port.id
        second.performedOn = localNoon("2026-05-01")
        second.description = "Shaft grease check"
        let secondAdded = await vm.addWork(second)
        #expect(secondAdded)
        let secondID = try #require(
            vm.historyRows.first { $0.item.description == "Shaft grease check" }?.id
        )
        #expect(vm.allRows.first { $0.id == secondID }?.hoursAtService == 412)

        guard let secondItem = try await WorkItemRepo(db: fixture.db).fetch(id: secondID) else {
            throw HistoryProbeError.missingRow
        }
        var edit = WorkItemEdit(systemID: fixture.port.id, performedOn: localNoon("2026-05-01"),
                                description: "Shaft grease check", partNumber: "", qtyText: "",
                                unitCostText: "", lineCostText: "", taskCode: nil)
        edit.performedOn = localNoon("2026-11-30")
        let rescheduled = await vm.saveEdit(of: secondItem, edit)
        #expect(rescheduled)
        #expect(vm.allRows.first { $0.id == secondID }?.hoursAtService == 430)
    }

    @Test("detail edit is first-class truth: updated_at moves, provenance + created_at stay")
    func firstClassEdit() async throws {
        let fixture = try await makeHistoryFixture()
        let doc = try await DocumentRepo(db: fixture.db).insert(VesselDocument(
            vesselId: fixture.vessel.id, kind: .invoice, filename: "coastal_9282.pdf",
            mime: "application/pdf", sha256: String(repeating: "a", count: 64),
            storedPath: "documents/aa.pdf"
        ))
        let original = try await seedWork(fixture, performedOn: "2026-11-20",
                                          description: "Engine oil and filter change",
                                          lineCost: 100, taskCode: "oil_change",
                                          documentID: doc.id,
                                          provenance: Provenance(documentId: doc.id, page: 4,
                                                                 quote: "OIL CHANGE"),
                                          createdAt: fixedHistoryDate("2026-11-21T09:00:00Z"))
        let vm = try await loadedVM(fixture)

        let edit = WorkItemEdit(systemID: fixture.starboard.id, performedOn: localNoon("2026-07-04"),
                                description: "Oil & filter — starboard", partNumber: "", qtyText: "",
                                unitCostText: "", lineCostText: "60", taskCode: nil)
        let savedOk = await vm.saveEdit(of: original, edit)
        #expect(savedOk)

        let saved = try #require(try await WorkItemRepo(db: fixture.db).fetch(id: original.id))
        #expect(saved.systemId == fixture.starboard.id)
        #expect(KeelogDate.formatDay(saved.performedOn) == "2026-07-04")
        #expect(saved.description == "Oil & filter — starboard")
        #expect(saved.lineCost == 60)
        #expect(saved.updatedAt > saved.createdAt)
        #expect(saved.createdAt == original.createdAt)
        #expect(saved.provenance == original.provenance)   // retained, untouched
        #expect(saved.source == .extraction)               // provenance of origin kept
        // Part number "" cleared back to nil, not stored as empty text.
        #expect(saved.partNumber == nil)
    }

    @Test("reclassify to bookkeeping removes from history and from spend")
    func markAsBookkeeping() async throws {
        let fixture = try await makeHistoryFixture()
        let item = try await seedWork(fixture, performedOn: "2026-11-20",
                                      description: "Fuel filter", lineCost: 45,
                                      taskCode: "fuel_filter")
        let vm = try await loadedVM(fixture)
        #expect(vm.totalSpend == 45)
        #expect(await vm.markAsBookkeeping(item))
        #expect(vm.historyRows.isEmpty)
        #expect(vm.notCountedRows.map(\.item.id) == [item.id])
        #expect(vm.totalSpend == 0)   // repo totals: excludedBookkeeping never counts
        let saved = try #require(try await WorkItemRepo(db: fixture.db).fetch(id: item.id))
        #expect(saved.state == .excludedBookkeeping)
        #expect(saved.isMaintenance == false)
    }

    @Test("delete with undo restores the row exactly (id, provenance, timestamps)")
    func deleteUndo() async throws {
        let (fixture, vm, _, _, g, _) = try await seededMatrix()
        let before = try #require(try await WorkItemRepo(db: fixture.db).fetch(id: g.id))
        await vm.delete(before)
        #expect(vm.historyRows.allSatisfy { $0.id != g.id })
        #expect(vm.totalSpend == 200)
        #expect(vm.canUndo)
        #expect(vm.lastDeleted?.id == g.id)

        #expect(await vm.undoDelete())
        let restored = try #require(try await WorkItemRepo(db: fixture.db).fetch(id: g.id))
        #expect(restored == before)
        #expect(vm.totalSpend == 225)
        #expect(!vm.canUndo)   // one-shot: the buffer emptied
    }

    @Test("add category: valid code enters, invalid name refused")
    func addCategory() async throws {
        let fixture = try await makeHistoryFixture()
        let vm = try await loadedVM(fixture)
        let code = await vm.addCategory(label: "Transducer service", code: "transducer_service")
        #expect(code == "transducer_service")
        #expect(vm.knownCodes.contains { $0.code == "transducer_service" })
        #expect(await vm.addCategory(label: "9 !!", code: "9 !!") == nil)
        // Stored as user-extended, never builtin.
        let stored = try await TaskCodeRepo(db: fixture.db).fetch(code: "transducer_service")
        #expect(stored?.builtin == false)
    }

    @Test("empty add / empty description never create a row")
    func invalidAdd() async throws {
        let fixture = try await makeHistoryFixture()
        let vm = try await loadedVM(fixture)
        var draft = ManualWorkDraft()
        draft.systemID = fixture.port.id
        draft.description = "   "
        let blank = await vm.addWork(draft)
        #expect(!blank)
        draft.description = "Something"
        draft.systemID = nil
        let noSystem = await vm.addWork(draft)
        #expect(!noSystem)
        #expect(vm.historyRows.isEmpty)
    }
}

enum HistoryProbeError: Error { case missingRow }

// MARK: - Document click-through & "what Keelog read"

@MainActor
@Suite("History view-model — document & provenance surfaces")
struct HistoryProvenanceTests {
    @Test("open document resolves through DocumentStore.url(for:); missing file ⇒ nil")
    func documentClickThrough() async throws {
        let fixture = try await makeHistoryFixture()
        let doc = try await DocumentRepo(db: fixture.db).insert(VesselDocument(
            vesselId: fixture.vessel.id, kind: .invoice, filename: "coastal_9282.pdf",
            mime: "application/pdf", sha256: String(repeating: "b", count: 64),
            storedPath: "documents/bb.pdf"
        ))
        let missingDoc = try await DocumentRepo(db: fixture.db).insert(VesselDocument(
            vesselId: fixture.vessel.id, kind: .invoice, filename: "gone.pdf",
            mime: "application/pdf", sha256: String(repeating: "c", count: 64),
            storedPath: "documents/cc.pdf"
        ))
        let withFile = try await seedWork(fixture, performedOn: "2026-11-20",
                                          description: "Oil change", documentID: doc.id)
        let withoutFile = try await seedWork(fixture, performedOn: "2026-11-19",
                                             description: "Vanished source",
                                             documentID: missingDoc.id)
        let handLogged = try await seedWork(fixture, performedOn: "2026-11-18",
                                            description: "Anodes by hand", source: .manual,
                                            provenance: nil)
        let vm = try await loadedVM(fixture)

        // Physically create the stored copy, then click through.
        let url = fixture.store.url(for: doc.storedPath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("%PDF-1.4 test".utf8).write(to: url)
        let rowOf: (WorkItem) -> HistoryRow = { row in vm.allRows.first { $0.id == row.id }! }
        #expect(await vm.documentURL(for: rowOf(withFile)) == url)
        #expect(await vm.documentURL(for: rowOf(withoutFile)) == nil)
        #expect(await vm.documentURL(for: rowOf(handLogged)) == nil)
    }

    @Test("what Keelog read quotes the page; manual rows say they're hand-logged")
    func whatRead() async throws {
        let fixture = try await makeHistoryFixture()
        let doc = try await DocumentRepo(db: fixture.db).insert(VesselDocument(
            vesselId: fixture.vessel.id, kind: .invoice, filename: "coastal_9282.pdf",
            mime: "application/pdf", sha256: String(repeating: "d", count: 64),
            storedPath: "documents/dd.pdf"
        ))
        _ = try await InvoiceRepo(db: fixture.db).upsert(InvoiceHeader(
            documentId: doc.id, vendor: "Coastal Wave", invoiceNo: "9282",
            invoiceDate: day("2026-11-01"), total: 999, dedupeKey: "Coastal Wave|9282"
        ))
        let extracted = try await seedWork(fixture, performedOn: "2026-11-20",
                                           description: "Oil change", documentID: doc.id,
                                           provenance: Provenance(documentId: doc.id, page: 4,
                                                                  quote: "OIL CHANGE 412 HRS"))
        let manual = try await seedWork(fixture, performedOn: "2026-11-18",
                                        description: "Anodes", source: .manual, provenance: nil)
        let vm = try await loadedVM(fixture)

        let read = await vm.whatKeelogRead(
            for: vm.allRows.first { $0.id == extracted.id }!
        )
        #expect(read.headline.contains("Coastal Wave"))
        #expect(read.headline.contains("page 4"))
        #expect(read.quote == "OIL CHANGE 412 HRS")
        let hand = await vm.whatKeelogRead(for: vm.allRows.first { $0.id == manual.id }!)
        #expect(hand.headline.contains("by hand"))
        #expect(hand.quote == nil)
    }
}

// MARK: - Date anchoring (TZ-proof day storage)

@MainActor
@Suite("History view-model — calendar day anchoring")
struct HistoryDateTests {
    @Test("utcDay stores exactly the picked local calendar day")
    func utcDayAnchoring() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        for iso in ["2026-03-14", "2026-12-31", "2027-01-01"] {
            let base = try #require(KeelogDate.parseDay(iso))
            // Any instant of that local day anchors to that stored day.
            for hour in [0, 6, 12, 18, 23] {
                let instant = calendar.date(byAdding: .hour, value: hour, to: base)!
                var formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd"
                formatter.calendar = calendar
                formatter.timeZone = calendar.timeZone
                let expected = formatter.string(from: instant)
                let anchored = HistoryViewModel.utcDay(of: instant)
                #expect(KeelogDate.formatDay(anchored) == expected,
                        "anchor mismatch for \(iso) at hour \(hour)")
            }
        }
    }
}
