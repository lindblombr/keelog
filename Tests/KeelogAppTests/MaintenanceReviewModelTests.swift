import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogPersistence
import KeelogPipelines

/// WI-012b hosted suite: the maintenance review queue against real repos.
/// The three rulings this file exists to enforce:
/// - zero-confirmed-without-tap is absolute (a load changes no state);
/// - a `quoteVerified=false` row accepts ONLY through the informed-confirm
///   tap, and the accepted row keeps its unverified provenance flag
///   permanently (the badge population);
/// - bulk-accept touches verified manual rows ONLY.
@Suite("MaintenanceReviewModel (WI-012b)")
@MainActor
struct MaintenanceReviewModelTests {
    private func seededFixture() async throws -> ManualFixture {
        try await makeManualFixture()
    }

    // MARK: - Grouping

    @Test("queue groups needsReview rows by basis and keeps accepted separate")
    func grouping() async throws {
        let fixture = try await seededFixture()
        try await seedMaintenance(fixture, title: "Engine oil", basis: .manual, months: 12)
        try await seedMaintenance(fixture, title: "Impeller", basis: .manual, months: 24, quoteVerified: false)
        try await seedMaintenance(
            fixture, title: "Anode", basis: .web, hours: 250,
            quoteVerified: nil, quote: nil, page: nil, url: "https://example.com/anode"
        )
        try await seedMaintenance(fixture, title: "Old accepted", basis: .manual, state: .confirmed)
        let vm = fixture.makeReviewVM()
        await vm.load()
        #expect(vm.manualDrafts.count == 2)
        #expect(vm.webDrafts.count == 1)
        #expect(vm.otherDrafts.isEmpty)
        #expect(vm.acceptedRows.count == 1)
        #expect(vm.pendingCount == 3)
    }

    // MARK: - Zero-confirmed-without-tap (VM level)

    @Test("loading the queue confirms NOTHING (zero-confirmed-without-tap)")
    func loadConfirmsNothing() async throws {
        let fixture = try await seededFixture()
        let verified = try await seedMaintenance(fixture, title: "Engine oil", basis: .manual)
        let unverified = try await seedMaintenance(
            fixture, title: "Impeller", basis: .manual, quoteVerified: false
        )
        let web = try await seedMaintenance(
            fixture, title: "Anode", basis: .web, quoteVerified: nil, quote: nil, page: nil,
            url: "https://example.com/anode"
        )
        let vm = fixture.makeReviewVM()
        await vm.load()
        #expect(vm.pendingCount == 3)
        // Direct repo read: the DB itself is untouched — still needsReview.
        for id in [verified.id, unverified.id, web.id] {
            let row = try #require(await fixture.maintenance.fetch(id: id))
            #expect(row.state == .needsReview)
        }
    }

    // MARK: - Accept (verified)

    @Test("accepting a verified manual row persists confirmed")
    func acceptVerified() async throws {
        let fixture = try await seededFixture()
        let item = try await seedMaintenance(fixture, title: "Engine oil", basis: .manual)
        let vm = fixture.makeReviewVM()
        await vm.load()
        let accepted = try #require(vm.manualDrafts.first)
        let didAccept = await vm.accept(accepted)
        #expect(didAccept)
        let row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.state == .confirmed)
    }

    // MARK: - Accept policy ruling (unverified)

    @Test("unverified row refuses accept WITHOUT the informed-confirm toggle")
    func rejectUnverifiedWithoutToggle() async throws {
        let fixture = try await seededFixture()
        let item = try await seedMaintenance(
            fixture, title: "Impeller", basis: .manual, quoteVerified: false
        )
        let vm = fixture.makeReviewVM()
        await vm.load()
        let draft = try #require(vm.manualDrafts.first { $0.id == item.id })
        let didAccept = await vm.accept(draft, informedConfirm: false)
        #expect(didAccept == false)
        #expect(vm.actionNote == UserCopy.informedConfirmBlockedNote)
        let row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.state == .needsReview)   // refuses silently
    }

    @Test("unverified row accepts WITH the toggle and keeps the permanent badge")
    func acceptUnverifiedWithToggleKeepsBadge() async throws {
        let fixture = try await seededFixture()
        let item = try await seedMaintenance(
            fixture, title: "Impeller", basis: .manual, quoteVerified: false
        )
        let vm = fixture.makeReviewVM()
        await vm.load()
        let draft = try #require(vm.manualDrafts.first { $0.id == item.id })
        #expect(vm.isUnverified(draft))
        let didAccept = await vm.accept(draft, informedConfirm: true)
        #expect(didAccept)
        // Fresh repo read (not the VM's cache): the badge data is durable.
        let row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.state == .confirmed)
        #expect(row.provenance?.quoteVerified == false)
        #expect(row.detail == ManualCopy.quoteNotVerified)
        // And the queue still lists it as an accepted-but-unverified row.
        await vm.load()
        #expect(vm.acceptedRows.contains { $0.id == item.id })
        #expect(vm.isUnverified(row))
    }

    // MARK: - Bulk accept

    @Test("bulk accept flips ONLY manual+quoteVerified rows; unverified and web stay put")
    func bulkAcceptOnlyVerifiedManual() async throws {
        let fixture = try await seededFixture()
        let v1 = try await seedMaintenance(fixture, title: "Engine oil", basis: .manual)
        let v2 = try await seedMaintenance(fixture, title: "Cutless grease", basis: .manual, months: 6)
        let unverified = try await seedMaintenance(
            fixture, title: "Impeller", basis: .manual, quoteVerified: false
        )
        let web = try await seedMaintenance(
            fixture, title: "Anode", basis: .web, quoteVerified: nil, quote: nil, page: nil,
            url: "https://example.com/anode"
        )
        // A web row that somehow carried quoteVerified=true is still excluded.
        let sneaky = try await seedMaintenance(
            fixture, title: "Sneaky", basis: .web, quoteVerified: true, quote: nil, page: nil,
            url: "https://example.com/x"
        )
        let vm = fixture.makeReviewVM()
        await vm.load()
        #expect(vm.bulkAcceptableCount == 2)
        let flipped = await vm.acceptAllVerified()
        #expect(flipped == 2)
        for id in [v1.id, v2.id] {
            #expect(try #require(await fixture.maintenance.fetch(id: id)).state == .confirmed)
        }
        for id in [unverified.id, web.id, sneaky.id] {
            #expect(try #require(await fixture.maintenance.fetch(id: id)).state == .needsReview)
        }
    }

    // MARK: - Discard

    @Test("discard moves needsReview → rejected and leaves the row marked")
    func discard() async throws {
        let fixture = try await seededFixture()
        let item = try await seedMaintenance(fixture, title: "Spurious row", basis: .manual)
        let vm = fixture.makeReviewVM()
        await vm.load()
        await vm.discard(item)
        let row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.state == .rejected)
        #expect(vm.actionNote == UserCopy.maintenanceDiscarded("Spurious row"))
    }

    // MARK: - Edits

    @Test("trigger edits persist; invalid months/hours/month are refused")
    func triggerEdits() async throws {
        let fixture = try await seededFixture()
        let item = try await seedMaintenance(
            fixture, title: "No trigger item", basis: .manual, months: nil, quoteVerified: true
        )
        let vm = fixture.makeReviewVM()
        await vm.load()
        let draft = try #require(vm.manualDrafts.first { $0.id == item.id })
        #expect(vm.hasNoTrigger(draft))

        await vm.setTrigger(draft, months: 6, hours: nil, dueMonth: nil)
        var row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.intervalMonths == 6)
        #expect(row.state == .needsReview)   // editing never accepts

        await vm.setTrigger(row, months: nil, hours: 100, dueMonth: 3)
        row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.intervalMonths == nil)
        #expect(row.intervalHours == 100)
        #expect(row.dueMonth == 3)

        await vm.setTrigger(row, months: 0, hours: nil, dueMonth: nil)
        row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.intervalMonths == nil)   // refused, unchanged
        #expect(vm.actionNote == UserCopy.maintenanceTriggerInvalid)

        await vm.setTrigger(row, months: nil, hours: nil, dueMonth: 13)
        row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.dueMonth == 3)           // refused, previous value kept
        await vm.setTrigger(row, months: nil, hours: -5, dueMonth: nil)
        row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.intervalHours == 100)
    }

    @Test("system and task-category pickers persist; add-category matches WI-008 rules")
    func pickersAndCategory() async throws {
        let fixture = try await seededFixture()
        let item = try await seedMaintenance(fixture, title: "Engine oil", basis: .manual)
        let vm = fixture.makeReviewVM()
        await vm.load()
        let draft = try #require(vm.manualDrafts.first { $0.id == item.id })

        await vm.setSystem(draft, systemID: fixture.genset.id)
        var row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.systemId == fixture.genset.id)

        await vm.setTaskCode(row, taskCode: "oil_change")
        row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.taskCode == "oil_change")

        await vm.addCategory(code: "transducer service!", label: "  ", assignTo: row)
        row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.taskCode == "oil_change")   // invalid label refused
        #expect(vm.actionNote == UserCopy.categoryRejected)

        await vm.addCategory(code: "transducer_service", label: "Transducer service", assignTo: row)
        row = try #require(await fixture.maintenance.fetch(id: item.id))
        #expect(row.taskCode == "transducer_service")
        let codes = try await fixture.taskCodes.list()
        #expect(codes.contains { $0.code == "transducer_service" && !$0.builtin })
    }

    // MARK: - Lifecycle guards

    @Test("accepting an already-confirmed row is a refused no-op")
    func acceptConfirmedRefused() async throws {
        let fixture = try await seededFixture()
        let item = try await seedMaintenance(
            fixture, title: "Already in", basis: .manual, state: .confirmed
        )
        let vm = fixture.makeReviewVM()
        await vm.load()
        let didAccept = await vm.accept(item, informedConfirm: true)
        #expect(didAccept == false)
        #expect(vm.actionNote == UserCopy.transitionNotPossible)
    }

    // MARK: - Provenance display data

    @Test("cards expose quote, manual filename, and web source")
    func provenanceDisplay() async throws {
        let fixture = try await seededFixture()
        let doc = try await seedManualDocument(fixture, filename: "sea_ray_manual.pdf")
        try await seedMaintenance(
            fixture, title: "Engine oil", basis: .manual,
            quote: "Change the engine oil and filter every 100 operating hours.", documentID: doc.id
        )
        let vm = fixture.makeReviewVM()
        await vm.load()
        let draft = try #require(vm.manualDrafts.first)
        #expect(draft.provenance?.quote?.contains("100 operating hours") == true)
        #expect(vm.sourceFileName(for: draft) == "sea_ray_manual.pdf")
        #expect(vm.systemName(for: draft.systemId) == "Engine")
    }

    // MARK: - Per-manual filter (usability wave)

    @Test("manual row's filter narrows every bucket and the banner names the manual")
    func documentFilter() async throws {
        let fixture = try await seededFixture()
        let manual = try await seedManualDocument(fixture, filename: "owner_manual.pdf")
        let other = try await seedManualDocument(fixture, filename: "other_manual.pdf", pages: 40)
        try await seedMaintenance(fixture, title: "Engine oil", basis: .manual, documentID: manual.id)
        try await seedMaintenance(fixture, title: "Impeller", basis: .manual, months: 24, documentID: manual.id)
        try await seedMaintenance(fixture, title: "Elsewhere draft", basis: .manual, documentID: other.id)
        try await seedMaintenance(
            fixture, title: "Old accepted", basis: .manual, state: .confirmed, documentID: manual.id
        )
        let vm = fixture.makeReviewVM()
        await vm.load()
        #expect(vm.pendingCount == 3)
        #expect(vm.filterBanner == nil)

        vm.documentFilter = manual.id
        #expect(vm.pendingCount == 2)
        #expect(vm.manualDrafts.count == 2)
        #expect(vm.acceptedRows.count == 1)   // this manual's accepted row
        let banner = try #require(vm.filterBanner)
        #expect(banner.contains("owner_manual.pdf"))
        #expect(banner.contains("2 waiting"))

        // Accepting under the filter still works on the filtered row.
        let oil = try #require(vm.manualDrafts.first { $0.title == "Engine oil" })
        #expect(await vm.accept(oil))
        #expect(vm.pendingCount == 1)

        // Clearing the filter reveals the untouched rest again.
        vm.clearDocumentFilter()
        #expect(vm.pendingCount == 2)             // other manual + impeller
        #expect(vm.acceptedRows.count == 2)
        #expect(vm.filterBanner == nil)
    }
}
