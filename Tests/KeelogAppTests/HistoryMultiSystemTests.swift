import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogPersistence

/// SchemaV8 through the History view-model (the owner's round trip):
/// edit one logged row to cover BOTH engines → the system column shows
/// both names, the per-system filter finds the row by EITHER engine,
/// the by-system grouping shows the row once under each — and the
/// header spend still counts the row exactly ONCE (a cost is never
/// split or doubled across systems).
@MainActor
@Suite("History multi-system association (SchemaV8)")
struct HistoryMultiSystemTests {
    /// Full-field edit bundle helper (the detail sheet hands the same
    /// shapes to `saveEdit`).
    private func edit(
        system: UUID, extra: [UUID] = [], description: String, lineCost: String
    ) -> WorkItemEdit {
        WorkItemEdit(
            systemID: system, additionalSystemIDs: extra,
            performedOn: localNoon("2026-11-20"), description: description,
            partNumber: "", qtyText: "", unitCostText: "",
            lineCostText: lineCost, taskCode: "oil_change"
        )
    }

    @Test("edit to both engines: History shows both, filters by EITHER, spend counts once")
    func editToBothEngines() async throws {
        let fixture = try await makeHistoryFixture()
        let clubbed = try await seedWork(fixture, performedOn: "2026-11-20",
                                         description: "Oil change — both engines",
                                         lineCost: 120, taskCode: "oil_change")
        _ = try await seedWork(fixture, systemID: fixture.genset.id,
                               performedOn: "2026-11-10",
                               description: "Genset oil", lineCost: 40)
        let vm = try await loadedVM(fixture)
        #expect(vm.totalSpend == 160)

        // The edit: primary stays Port, Starboard gets ticked on.
        #expect(await vm.saveEdit(of: clubbed, edit(
            system: fixture.port.id, extra: [fixture.starboard.id],
            description: "Oil change — both engines", lineCost: "120"
        )))

        // Stored: the join row exists and reads back through the repo.
        let saved = try #require(
            try await WorkItemRepo(db: fixture.db).fetch(id: clubbed.id)
        )
        #expect(saved.systemId == fixture.port.id)          // primary unchanged
        #expect(saved.additionalSystemIds == [fixture.starboard.id])

        // History column: comma-joined, main first.
        let row = try #require(vm.historyRows.first { $0.id == clubbed.id })
        #expect(row.systemName == "Port engine, Starboard engine")

        // The filter finds it by EITHER engine — and not by a third.
        vm.systemFilter = [fixture.port.id]
        #expect(vm.filteredHistoryRows.map(\.id).contains(clubbed.id))
        vm.systemFilter = [fixture.starboard.id]
        #expect(vm.filteredHistoryRows.map(\.id).contains(clubbed.id))
        vm.systemFilter = [fixture.genset.id]
        #expect(vm.filteredHistoryRows.map(\.id) != [clubbed.id])
        vm.clearFilters()

        // By-system grouping: the row appears once under EACH engine it
        // covers — nothing is split, nothing is doubled in spend.
        vm.groupMode = .bySystem
        let groups = vm.displayGroups
        let portGroup = try #require(groups.first { $0.title == "Port engine" })
        let stbdGroup = try #require(groups.first { $0.title == "Starboard engine" })
        #expect(portGroup.rows.filter { $0.id == clubbed.id }.count == 1)
        #expect(stbdGroup.rows.filter { $0.id == clubbed.id }.count == 1)
        vm.groupMode = .none

        // Cost honesty: one row once — 120 + 40, never 120 + 120 + 40.
        #expect(vm.totalSpend == 160)

        // Undo-delete restores the associations too (insert rewrites
        // the join rows from the stored set).
        await vm.delete(saved)
        #expect(vm.historyRows.isEmpty || vm.historyRows.allSatisfy { $0.id != clubbed.id })
        #expect(await vm.undoDelete())
        let restored = try #require(
            try await WorkItemRepo(db: fixture.db).fetch(id: clubbed.id)
        )
        #expect(restored.additionalSystemIds == [fixture.starboard.id])
    }

    @Test("manual add with extra systems persists the tags straight into history")
    func manualAddMultiSystem() async throws {
        let fixture = try await makeHistoryFixture()
        let vm = try await loadedVM(fixture)
        var draft = ManualWorkDraft()
        draft.systemID = fixture.port.id
        draft.additionalSystemIDs = [fixture.starboard.id]
        draft.performedOn = localNoon("2026-11-20")
        draft.description = "Winter service, both engines"
        draft.lineCostText = "300"
        #expect(await vm.addWork(draft))

        let row = try #require(
            vm.historyRows.first { $0.item.description == "Winter service, both engines" }
        )
        #expect(row.systemName == "Port engine, Starboard engine")
        #expect(row.item.additionalSystemIds == [fixture.starboard.id])
        #expect(vm.totalSpend == 300)   // one row, once

        // The vessel-wide SQL filter finds it by the extra engine too.
        let byStarboard = try await WorkItemRepo(db: fixture.db).list(
            WorkItemQuery(vesselId: fixture.vessel.id, systemId: fixture.starboard.id)
        )
        #expect(byStarboard.map(\.id) == [row.item.id])
    }
}
