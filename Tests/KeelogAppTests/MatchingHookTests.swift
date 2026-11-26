import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogPersistence
import KeelogPipelines

/// WI-013 hosted: the accept paths must funnel through the matcher seam
/// and the matcher must persist through the same repos the app wires.
/// Covers the card's "matching fires on work-item accept" hook point and
/// the accept-policy interaction (a blocked accept never matches).
@Suite("WI-013 accept-path matching (hosted)")
struct MatchingHookTests {

    /// Records exactly what the VM handed the seam (actor: async context).
    actor SeamBox {
        private(set) var scheduleItems: [MaintenanceItem] = []
        private(set) var workItems: [WorkItem] = []
        func noteSchedule(_ item: MaintenanceItem) { scheduleItems.append(item) }
        func noteWork(_ item: WorkItem) { workItems.append(item) }
    }

    @MainActor
    @Test("schedule accept fires the seam; exact part+system+task auto-confirms")
    func scheduleAcceptConfirmsExactPair() async throws {
        let f = try await makeManualFixture()
        let works = WorkItemRepo(db: f.db)
        let matches = MatchRepo(db: f.db)
        _ = try await works.insert(WorkItem(
            vesselId: f.vessel.id, systemId: f.engine.id,
            performedOn: fixedHistoryDate("2026-06-01T00:00:00Z"),
            description: "Replaced raw-water impeller", partNumber: "710-22-863786A1",
            taskCode: "impeller", state: .confirmed, source: .manual
        ))
        let item = try await f.maintenance.insert(MaintenanceItem(
            vesselId: f.vessel.id, systemId: f.engine.id,
            title: "Impeller replacement", taskCode: "impeller",
            partNumbers: ["71022 863786A1"], intervalMonths: 12,
            basis: .manual, state: .needsReview
        ))
        let vm = f.makeReviewVM()
        let box = SeamBox()
        vm.onScheduleConfirmed = { [db = f.db] item in
            await box.noteSchedule(item)
            _ = try? await Matching.onScheduleAccepted(
                item, work: WorkItemRepo(db: db), matches: MatchRepo(db: db)
            )
        }

        let ok = await vm.accept(item)
        #expect(ok)
        let handed = await box.scheduleItems
        #expect(handed.count == 1)
        #expect(handed[0].state == .confirmed)

        let linked = try await matches.list(maintenanceItemID: item.id)
        #expect(linked.count == 1)
        #expect(linked[0].confirmed)               // 3-of-3 door
        #expect(linked[0].method == .partNumber)
    }

    @MainActor
    @Test("blocked accept (unverified quote, no informed tap) never reaches the matcher")
    func blockedAcceptStaysSilent() async throws {
        let f = try await makeManualFixture()
        let item = try await f.maintenance.insert(MaintenanceItem(
            vesselId: f.vessel.id, systemId: f.engine.id,
            title: "Coolant flush", intervalMonths: 24,
            basis: .manual, state: .needsReview,
            provenance: Provenance(quote: "flush every 24 months", quoteVerified: false)
        ))
        let vm = f.makeReviewVM()
        let box = SeamBox()
        vm.onScheduleConfirmed = { await box.noteSchedule($0) }

        let blocked = await vm.accept(item)
        #expect(!blocked)
        #expect(await box.scheduleItems.isEmpty)

        // The informed tap goes through — and the matcher finally runs.
        let ok = await vm.accept(item, informedConfirm: true)
        #expect(ok)
        #expect(await box.scheduleItems.count == 1)
        #expect(await box.scheduleItems.first?.provenance?.quoteVerified == false)
    }

    @MainActor
    @Test("manual work log fires the seam; 2-of-3 lands as an unconfirmed suggestion")
    func workLogCreatesSuggestion() async throws {
        let fixture = try await makeHistoryFixture()
        let maint = MaintenanceRepo(db: fixture.db)
        let matches = MatchRepo(db: fixture.db)
        _ = try await maint.insert(MaintenanceItem(
            vesselId: fixture.vessel.id, systemId: fixture.port.id,
            title: "Zinc anode replacement", taskCode: "anode_service",
            intervalMonths: 12, basis: .manual, state: .confirmed
        ))
        let vm = try await loadedVM(fixture)
        let box = SeamBox()
        vm.onWorkLogged = { [db = fixture.db] work in
            await box.noteWork(work)
            _ = try? await Matching.onWorkItemAccepted(
                work, schedules: MaintenanceRepo(db: db), matches: MatchRepo(db: db)
            )
        }

        var draft = ManualWorkDraft()
        draft.systemID = fixture.port.id
        draft.performedOn = historyFixedNow
        draft.description = "Zinc anode replacement"
        draft.taskCode = "anode_service"
        let ok = await vm.addWork(draft)
        #expect(ok)

        let handed = await box.workItems
        #expect(handed.count == 1)
        #expect(handed[0].state == .confirmed)

        // Same system + same task, NO shared part number ⇒ suggestion,
        // never a confirmation (the card's 2-of-3 rule, hosted).
        let all = try await maint.list(vesselID: fixture.vessel.id, state: .confirmed)
        let item = try #require(all.first { $0.title == "Zinc anode replacement" })
        let linked = try await matches.list(maintenanceItemID: item.id)
        #expect(linked.count == 1)
        #expect(!linked[0].confirmed)
        #expect(linked[0].method == .taxonomy)
        #expect(linked[0].score >= Matcher.suggestionThreshold)
    }

    @MainActor
    @Test("model-assist toggle defaults OFF")
    func assistDefaultsOff() async throws {
        let f = try await makeManualFixture()
        let on = try await f.settings.bool(
            forKey: SettingsKey.matchingModelAssist.rawValue, default: false
        )
        #expect(!on)   // deterministic pass is the default; assist is opt-in
    }
}
