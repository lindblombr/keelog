import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogPersistence

/// WI-013 hosted: the Status board against real repos + the real
/// Scheduler. Clock is pinned (2026-11-26T12:00Z via ManualTestSupport).
@Suite("WI-013 Status board (hosted)")
struct StatusViewModelTests {
    private static let clock = fixedHistoryDate("2026-11-26T12:00:00Z")

    private struct Board {
        var f: ManualFixture
        var vm: StatusViewModel
        var works: WorkItemRepo
        var matches: MatchRepo
        var hours: HourRepo

        @MainActor
        func row(_ title: String) -> StatusViewModel.Row? {
            vm.rows.first { $0.item.title == title }
        }
    }

    @MainActor
    private static func makeBoard() async throws -> Board {
        let f = try await makeManualFixture()
        let works = WorkItemRepo(db: f.db)
        let matches = MatchRepo(db: f.db)
        let hours = HourRepo(db: f.db)
        let vm = StatusViewModel(
            maintenance: f.maintenance, workItems: works, hours: hours,
            matches: matches, systems: SystemRepo(db: f.db),
            vessels: VesselRepo(db: f.db), documents: DocumentRepo(db: f.db),
            documentStore: f.store, settings: f.settings,
            now: { fixedHistoryDate("2026-11-26T12:00:00Z") }
        )
        return Board(f: f, vm: vm, works: works, matches: matches, hours: hours)
    }

    @MainActor
    @Test("record done: confirmed work + confirmed hour reading + auto-confirmed match + immediate recompute")
    func recordDoneRoundTrip() async throws {
        let b = try await Self.makeBoard()
        let item = try await b.f.maintenance.insert(MaintenanceItem(
            vesselId: b.f.vessel.id, systemId: b.f.engine.id,
            title: "Impeller replacement", taskCode: "impeller",
            intervalMonths: 12, warnDays: 30,
            baselineDate: fixedHistoryDate("2026-01-15T00:00:00Z"),
            basis: .manual, state: .confirmed
        ))
        await b.vm.load()
        let r = try #require(b.row("Impeller replacement"))
        #expect(r.status.nextDue != nil)   // anchored on the baseline

        let ok = await b.vm.recordDone(row: r,
            performedOn: Self.clock, hoursText: "430")
        #expect(ok)

        // Work item landed CONFIRMED with the item's identity.
        let created = try await b.works.list(
            WorkItemQuery(vesselId: b.f.vessel.id, state: .confirmed)
        )
        let work = try #require(created.first { $0.description == "Impeller replacement" })
        #expect(work.state == .confirmed)
        #expect(work.source == .manual)
        #expect(work.taskCode == "impeller")

        // Hour reading is CONFIRMED (FR-5: manual readings need no gate).
        let timeline = try await b.hours.timeline(
            vesselID: b.f.vessel.id, systemID: b.f.engine.id
        )
        let reading = try #require(timeline.first { $0.hours == 430 })
        #expect(reading.confirmed)
        #expect(reading.source == .manual)

        // The pair auto-CONFIRMED through the record-done door.
        let links = try await b.matches.list(maintenanceItemID: item.id)
        #expect(links.count == 1)
        #expect(links[0].confirmed)
        #expect(links[0].method == .user)

        // Immediate recompute: anchor = today ⇒ due = today + 12 months.
        let after = try #require(b.row("Impeller replacement"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let due = try #require(after.status.nextDue)
        #expect(calendar.dateComponents([.year, .month, .day], from: due) ==
                DateComponents(year: 2027, month: 11, day: 26))
        #expect(after.lastDoneWork?.description == "Impeller replacement")
    }

    @MainActor
    @Test("snooze 30 days suppresses without touching triggers; disable/enable round trip")
    func snoozeAndDisable() async throws {
        let b = try await Self.makeBoard()
        _ = try await b.f.maintenance.insert(MaintenanceItem(
            vesselId: b.f.vessel.id, systemId: b.f.engine.id,
            title: "Coolant flush", intervalMonths: 6,
            baselineDate: fixedHistoryDate("2026-04-30T00:00:00Z"),
            basis: .user, state: .confirmed
        ))
        await b.vm.load()
        let r = try #require(b.row("Coolant flush"))
        let dueBefore = r.status.nextDue
        // Baseline Apr-30 + 6 months = Oct-30 → overdue at the clock.
        #expect(r.status.status == .overdue)

        #expect(await b.vm.snooze30(row: r))
        let snoozed = try #require(b.row("Coolant flush"))
        #expect(snoozed.status.snoozed)
        #expect(snoozed.status.nextDue == dueBefore)   // trigger untouched
        let sections = b.vm.sectioned().map(\.0)
        #expect(sections.contains(.paused))
        #expect(!sections.contains(.overdue))

        #expect(await b.vm.setEnabled(row: snoozed, enabled: false))
        #expect(b.row("Coolant flush")?.status.status == .disabled)

        // Re-enable lifts the old snooze and restores urgency.
        let disabled = try #require(b.row("Coolant flush"))
        #expect(await b.vm.setEnabled(row: disabled, enabled: true))
        let back = try #require(b.row("Coolant flush"))
        #expect(back.status.status == .overdue)
    }

    @MainActor
    @Test("needsInput: no trigger ⇒ Tell Keelog section; setting one takes effect immediately")
    func needsInputToScheduled() async throws {
        let b = try await Self.makeBoard()
        _ = try await b.f.maintenance.insert(MaintenanceItem(
            vesselId: b.f.vessel.id, systemId: b.f.engine.id,
            title: "Through-hull inspection",
            basis: .manual, state: .confirmed   // no trigger at all
        ))
        await b.vm.load()
        var sections = b.vm.sectioned().map(\.0)
        #expect(sections.contains(.needsInput))
        let r = try #require(b.row("Through-hull inspection"))
        #expect(r.status.status == .needsInput)
        #expect(StatusFormat.dueText(r.status, now: Self.clock)
            .contains("due") || r.status.needsInputReason != nil)

        // The "Tell Keelog" save: every-6-months.
        #expect(await b.vm.saveSchedule(
            row: r, monthsText: "6", hoursText: "", monthText: "", warnDaysText: "14"
        ))
        let scheduled = try #require(b.row("Through-hull inspection"))
        #expect(scheduled.status.status == .upcoming)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let due = try #require(scheduled.status.nextDue)
        #expect(calendar.dateComponents([.year, .month, .day], from: due) ==
                DateComponents(year: 2027, month: 5, day: 26))
        #expect(scheduled.status.warnWindowDays == 14)
        sections = b.vm.sectioned().map(\.0)
        #expect(!sections.contains(.needsInput))
    }

    @MainActor
    @Test("suggestion card: never moves the date; the YES tap anchors it")
    func suggestionConfirmBarrier() async throws {
        let b = try await Self.makeBoard()
        let item = try await b.f.maintenance.insert(MaintenanceItem(
            vesselId: b.f.vessel.id, systemId: b.f.engine.id,
            title: "Gearcase oil", taskCode: "gearcase_service", intervalMonths: 12,
            baselineDate: fixedHistoryDate("2026-01-15T00:00:00Z"),
            basis: .user, state: .confirmed
        ))
        let work = try await b.works.insert(WorkItem(
            vesselId: b.f.vessel.id, systemId: b.f.engine.id,
            performedOn: fixedHistoryDate("2026-06-01T00:00:00Z"),
            description: "Gearcase oil change", taskCode: "gearcase_service",
            state: .confirmed, source: .manual
        ))
        _ = try await b.matches.upsert(WorkMatch(
            maintenanceItemId: item.id, workItemId: work.id,
            method: .taxonomy, score: 0.85, confirmed: false
        ))
        await b.vm.load()
        let r = try #require(b.row("Gearcase oil"))
        #expect(r.suggestions.count == 1)
        // UNCONFIRMED row has zero influence: baseline still anchors.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        #expect(calendar.dateComponents([.year, .month, .day],
                from: try #require(r.status.nextDue))
            == DateComponents(year: 2027, month: 1, day: 15))
        #expect(r.lastDoneWork == nil)

        // The tap: confirm → the link participates, date re-anchors.
        #expect(await b.vm.confirmSuggestion(try #require(r.suggestions.first)))
        let after = try #require(b.row("Gearcase oil"))
        #expect(after.suggestions.isEmpty)
        #expect(after.lastDoneWork?.description == "Gearcase oil change")
        #expect(calendar.dateComponents([.year, .month, .day],
                from: try #require(after.status.nextDue))
            == DateComponents(year: 2027, month: 6, day: 1))
    }

    @MainActor
    @Test("due expressions and basis badges speak the card's language")
    func copy() async throws {
        let b = try await Self.makeBoard()
        _ = try await b.f.maintenance.insert(MaintenanceItem(
            vesselId: b.f.vessel.id, systemId: b.f.engine.id,
            title: "Zinc anode replacement", intervalMonths: 2,
            warnDays: 10,
            baselineDate: fixedHistoryDate("2026-10-14T00:00:00Z"),
            basis: .manual, state: .confirmed,
            provenance: Provenance(page: 42, quoteVerified: true)
        ))
        _ = try await b.f.maintenance.insert(MaintenanceItem(
            vesselId: b.f.vessel.id, systemId: b.f.engine.id,
            title: "Winterization", dueMonth: 11, warnDays: 14,
            baselineDate: fixedHistoryDate("2025-11-05T00:00:00Z"),
            basis: .user, state: .confirmed
        ))
        await b.vm.load()
        let anode = try #require(b.row("Zinc anode replacement"))
        // Oct-14 + 2 months = Dec-14 → 18 days out at the clock.
        #expect(b.vm.dueText(for: anode) == "due in 18 days")
        #expect(b.vm.basisBadge(for: anode) == "Your manual, p.42")
        let winter = try #require(b.row("Winterization"))
        // Annual Nov-5 already passed at the clock (and no later work
        // re-anchored it) → overdue until it's done (golden semantics).
        #expect(winter.status.status == .overdue)
        #expect(b.vm.dueText(for: winter) == "overdue by 21 days")
        #expect(b.vm.basisBadge(for: winter) == "You set this")
    }

    // MARK: - noHourData closes on the spot (usability wave)

    @MainActor
    @Test(
        "noHourData: Start from current meter pins the latest CONFIRMED reading and clears the state"
    )
    func noHourDataMeterBaseline() async throws {
        let b = try await Self.makeBoard()
        _ = try await b.f.maintenance.insert(MaintenanceItem(
            vesselId: b.f.vessel.id, systemId: b.f.engine.id,
            title: "Gearbox oil", intervalHours: 100, warnDays: 10,
            // A baseline DATE but no baseline HOURS — the live noHourData
            // shape: the anchor exists, the hour count doesn't.
            baselineDate: fixedHistoryDate("2026-01-01T00:00:00Z"),
            basis: .manual, state: .confirmed    // hours trigger, no logged work
        ))
        _ = try await b.hours.insert(HourEntry(
            vesselId: b.f.vessel.id, systemId: b.f.engine.id, hours: 405,
            recordedOn: fixedHistoryDate("2026-10-01T00:00:00Z"), source: .manual, confirmed: true
        ))
        _ = try await b.hours.insert(HourEntry(
            vesselId: b.f.vessel.id, systemId: b.f.engine.id, hours: 412.5,
            recordedOn: fixedHistoryDate("2026-11-20T00:00:00Z"), source: .manual, confirmed: true
        ))
        // An UNCONFIRMED later reading must never become the baseline.
        _ = try await b.hours.insert(HourEntry(
            vesselId: b.f.vessel.id, systemId: b.f.engine.id, hours: 415,
            recordedOn: fixedHistoryDate("2026-11-25T00:00:00Z"), source: .extracted, confirmed: false
        ))

        await b.vm.load()
        let r = try #require(b.row("Gearbox oil"))
        #expect(r.status.status == .needsInput)
        #expect(r.status.needsInputReason == "noHourData")

        // The button's proposal = latest CONFIRMED reading as of the clock.
        let proposal = try #require(await b.vm.meterBaselineProposal(row: r))
        #expect(proposal.hours == 412.5)

        await b.vm.setMeterBaseline(row: r)
        let after = try #require(b.row("Gearbox oil"))
        #expect(after.item.baselineHours == 412.5)
        #expect(after.status.status != .needsInput)
        // 412.5 + 100 due, nothing newer confirmed → 100 h left.
        #expect(after.status.remainingHours == 100)
        #expect(!b.vm.sectioned().map(\.0).contains(.needsInput))
    }

    @MainActor
    @Test("noHourData with no system: honest note, routes to Hours instead (no baseline written)")
    func noHourDataWithoutReading() async throws {
        let b = try await Self.makeBoard()
        _ = try await b.f.maintenance.insert(MaintenanceItem(
            vesselId: b.f.vessel.id, systemId: b.f.genset.id,
            title: "Genset zinc", intervalHours: 50,
            baselineDate: fixedHistoryDate("2026-01-01T00:00:00Z"),
            basis: .manual, state: .confirmed
        ))
        await b.vm.load()
        let r = try #require(b.row("Genset zinc"))
        #expect(r.status.needsInputReason == "noHourData")
        #expect(await b.vm.meterBaselineProposal(row: r) == nil)

        await b.vm.setMeterBaseline(row: r)
        #expect(b.vm.actionNote == UserCopy.statusMeterBaselineNoReading)
        // Nothing was written; the state stands until a reading exists.
        #expect(b.row("Genset zinc")?.item.baselineHours == nil)
        #expect(b.row("Genset zinc")?.status.needsInputReason == "noHourData")
    }
}
