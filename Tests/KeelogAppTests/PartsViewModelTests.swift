import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogPersistence

/// Parts pane view-model suite (runs hosted in KeelogAppTests): search
/// over part number + description, the case-insensitive category
/// buckets with the Uncategorized catch-all, the category-first sort
/// with missing part numbers last, and the resolved system/source
/// columns. Same seeded `:memory:` fixture pattern as the WI-009 suite
/// (HistoryTestSupport), built through the real repositories.

// MARK: - Fixture helpers (reuses HistoryTestSupport)

@MainActor
func makePartsVM(_ fixture: HistoryFixture) -> PartsViewModel {
    PartsViewModel(
        parts: PartsRepo(db: fixture.db),
        systems: SystemRepo(db: fixture.db),
        vessels: VesselRepo(db: fixture.db),
        settings: SettingsRepo(db: fixture.db),
        documents: DocumentRepo(db: fixture.db),
        workItems: WorkItemRepo(db: fixture.db)
    )
}

@MainActor
func loadedPartsVM(_ fixture: HistoryFixture) async throws -> PartsViewModel {
    let vm = makePartsVM(fixture)
    vm.selectVessel(fixture.vessel.id)
    await vm.reload()
    return vm
}

@discardableResult
func seedPart(
    _ fixture: HistoryFixture,
    partNumber: String? = nil,
    name: String? = nil,
    systemID: UUID? = nil,
    documentID: UUID? = nil,
    category: String? = nil
) async throws -> PartRef {
    try await PartsRepo(db: fixture.db).insert(PartRef(
        vesselId: fixture.vessel.id,
        documentId: documentID,
        partNumber: partNumber,
        name: name,
        systemId: systemID ?? fixture.port.id,
        category: category
    ))
}

/// A learned manual whose filename the parts table should surface.
/// `unassigned: true` parks it with no boat — the row exists (the
/// link's FK holds) but never appears in the vessel's document list,
/// which is how a part ends up with a source we genuinely can't name.
func seedManualDoc(
    _ fixture: HistoryFixture,
    filename: String,
    shaSeed: String = "c",
    unassigned: Bool = false
) async throws -> VesselDocument {
    try await DocumentRepo(db: fixture.db).insert(VesselDocument(
        vesselId: unassigned ? nil : fixture.vessel.id, kind: .manual,
        filename: filename, mime: "application/pdf",
        sha256: String(repeating: shaSeed, count: 64),
        storedPath: "cc/\(UUID().uuidString).pdf",
        importedAt: historyFixedNow, status: .done
    ))
}

// MARK: - Search

@MainActor
@Suite("Parts — search (Parts list)")
struct PartsSearchTests {
    @Test("needle matches part number or description, case-insensitive")
    func searchMatchesNumberOrDescription() async throws {
        let fixture = try await makeHistoryFixture()
        try await seedPart(fixture, partNumber: "18-4785", name: "Oil filter", category: "Engine")
        try await seedPart(fixture, partNumber: "ZINC-1", name: "Zinc anode", category: "Hull")
        try await seedPart(fixture, name: "Water pump impeller", category: "Engine")

        var vm = try await loadedPartsVM(fixture)
        #expect(vm.filteredRows.count == 3)

        vm.searchText = "OIL" // case differs from both fields of row 1
        #expect(vm.filteredRows.map(\.part.name) == ["Oil filter"])

        vm.searchText = "4785" // part number only
        #expect(vm.filteredRows.map(\.part.partNumber) == ["18-4785"])

        vm.searchText = "impeller" // description only, no part number at all
        #expect(vm.filteredRows.map(\.part.name) == ["Water pump impeller"])

        vm.searchText = "  AnODE  " // padded needle still matches
        #expect(vm.filteredRows.map(\.part.name) == ["Zinc anode"])
        #expect(vm.filtersActive)

        vm.clearFilters()
        #expect(vm.filteredRows.count == 3)
        #expect(!vm.filtersActive)
    }
}

// MARK: - Category buckets

@MainActor
@Suite("Parts — category filter (Parts list)")
struct PartsCategoryFilterTests {
    @Test("same category in any case/spacing is one bucket; blanks land Uncategorized")
    func caseInsensitiveBuckets() async throws {
        let fixture = try await makeHistoryFixture()
        // "A-1" sorts first, so "Engine" is that bucket's display form.
        try await seedPart(fixture, partNumber: "A-1", name: "Thermostat", category: "Engine")
        try await seedPart(fixture, partNumber: "B-2", name: "Zinc", category: " engine ")
        try await seedPart(fixture, partNumber: "C-3", name: "Water pump", category: "ENGINE")
        try await seedPart(fixture, partNumber: "D-4", name: "Battery switch", category: nil)
        try await seedPart(fixture, partNumber: "E-5", name: "Blanket", category: "   ")

        let vm = try await loadedPartsVM(fixture)
        // One chip for the engine bucket (display trimmed), one bucket
        // for the parts with nothing usable.
        #expect(vm.availableCategories == ["Engine"])
        #expect(vm.hasUncategorized)

        vm.categoryFilter = .category(PartsViewModel.categoryKey("ENGINE") ?? "")
        #expect(vm.filteredRows.map(\.part.name) == ["Thermostat", "Zinc", "Water pump"])

        vm.categoryFilter = .uncategorized
        #expect(vm.filteredRows.map(\.part.name) == ["Battery switch", "Blanket"])
        #expect(vm.filtersActive)

        vm.clearFilters()
        #expect(vm.filteredRows.count == 5)
        #expect(vm.categoryFilter == .all)
    }
}

// MARK: - Sort order

@MainActor
@Suite("Parts — sort order (Parts list)")
struct PartsSortTests {
    @Test("category A→Z (uncategorized last), part number A→Z, no-number last")
    func categoryThenNumberNullsLast() async throws {
        let fixture = try await makeHistoryFixture()
        try await seedPart(fixture, partNumber: nil, name: "Loose hose", category: "Batteries")
        try await seedPart(fixture, partNumber: "ABC-2", name: "Battery", category: "batteries")
        try await seedPart(fixture, partNumber: "18-4785", name: "Impeller", category: "Engine")
        try await seedPart(fixture, partNumber: "18-6094", name: "Thermostat", category: "engine")
        try await seedPart(fixture, partNumber: nil, name: "Mystery gasket", category: "Engine")
        try await seedPart(fixture, partNumber: "ZINC-1", name: "Anode", category: nil)
        try await seedPart(fixture, partNumber: nil, name: "Unknown loose part", category: nil)

        let vm = try await loadedPartsVM(fixture)
        let order = vm.filteredRows.map { row in
            "\(PartsViewModel.categoryKey(row.part.category) ?? "∅")|\(row.part.partNumber ?? "nil")"
        }
        #expect(order == [
            "batteries|ABC-2",
            "batteries|nil",      // no number sorts last inside its bucket
            "engine|18-4785",
            "engine|18-6094",
            "engine|nil",
            "∅|ZINC-1",           // uncategorized bucket last
            "∅|nil",
        ])
    }
}

// MARK: - Resolved columns (system name, source document)

@MainActor
@Suite("Parts — resolved columns (Parts list)")
struct PartsResolvedColumnsTests {
    @Test("system id maps to the system name; source shows the file, or honest blanks")
    func systemAndSourceResolve() async throws {
        let fixture = try await makeHistoryFixture()
        let manual = try await seedManualDoc(fixture, filename: "Owner's Manual.pdf")

        // A system and a document the selected boat cannot see: the ids
        // satisfy the schema's foreign keys but resolve to nothing
        // through this vessel's lists — the two honest-blank paths a
        // FK-backed store actually allows (phantom ids cannot be inserted).
        let otherVessel = try await VesselRepo(db: fixture.db).insert(Vessel(name: "Borrowed dinghy"))
        let alienSystem = try await SystemRepo(db: fixture.db).insert(
            SystemNode(vesselId: otherVessel.id, kind: .engine, name: "Dinghy motor", sort: 0)
        )
        let parkedDoc = try await seedManualDoc(
            fixture, filename: "Unsorted scan.pdf", shaSeed: "d", unassigned: true
        )

        try await seedPart(
            fixture, partNumber: "18-4785", name: "Oil filter",
            systemID: fixture.port.id, documentID: manual.id, category: "Engine"
        )
        try await seedPart(fixture, partNumber: "H-1", name: "Hand-added strap")
        try await seedPart(
            fixture, partNumber: "G-1", name: "Alien-system seal", systemID: alienSystem.id
        )
        try await seedPart(
            fixture, partNumber: "G-2", name: "Parked-manual seal",
            systemID: fixture.genset.id, documentID: parkedDoc.id
        )

        let vm = try await loadedPartsVM(fixture)
        let byNumber = Dictionary(
            uniqueKeysWithValues: vm.filteredRows.map { ($0.part.partNumber ?? "nil", $0) }
        )

        let learned = byNumber["18-4785"]
        #expect(learned?.systemName == "Port engine")
        #expect(learned?.sourceName == "Owner's Manual.pdf")

        let byHand = byNumber["H-1"]
        #expect(byHand?.sourceName == nil)
        #expect(byHand?.part.documentId == nil) // view words this "Added by hand"

        let alien = byNumber["G-1"]
        #expect(alien?.systemName == nil) // view words this "—"

        let parked = byNumber["G-2"]
        #expect(parked?.sourceName == nil)
        #expect(parked?.part.documentId == parkedDoc.id) // view words this "Unknown"
        #expect(parked?.systemName == "Generator")
    }
}

// MARK: - Last replaced (from confirmed work)

@MainActor
@Suite("Parts — last replaced (Parts list)")
struct PartsLastReplacedTests {
    @Test("latest confirmed maintenance day wins; case-insensitive; nothing else counts")
    func latestConfirmedMaintenanceWins() async throws {
        let fixture = try await makeHistoryFixture()
        try await seedPart(fixture, partNumber: "18-4785", name: "Oil filter", category: "Engine")
        try await seedPart(fixture, partNumber: "ZINC-1", name: "Zinc anode", category: "Hull")
        try await seedPart(fixture, partNumber: "NONE-9", name: "Never touched")
        try await seedPart(fixture, name: "Loose hose") // no number: never a date

        // Two confirmed replacements of the same number: the later day wins.
        try await seedWork(fixture, performedOn: "2025-05-02",
                           description: "Replaced oil filter", partNumber: "18-4785")
        try await seedWork(fixture, performedOn: "2026-07-01",
                           description: "Oil filter again", partNumber: "18-4785")
        // Newer days that must never count — History's maintenance-only
        // semantics (`state == .confirmed && isMaintenance`): an
        // unconfirmed draft and a confirmed bookkeeping line.
        try await seedWork(fixture, performedOn: "2026-09-09",
                           description: "Unconfirmed filter proposal",
                           partNumber: "18-4785", state: .draft)
        try await seedWork(fixture, performedOn: "2026-08-08",
                           description: "Filter cost line",
                           partNumber: "18-4785", isMaintenance: false)
        // Case-insensitive exact match: work item "zinc-1" matches "ZINC-1".
        try await seedWork(fixture, performedOn: "2024-01-05",
                           description: "New anode", partNumber: "zinc-1")
        // No part number, or a number no part carries: nothing maps.
        try await seedWork(fixture, performedOn: "2026-10-10", description: "Greased shaft log")
        try await seedWork(fixture, performedOn: "2026-10-11",
                           description: "Bench grinder dress", partNumber: "SHOP-7")

        let vm = try await loadedPartsVM(fixture)
        let byNumber = Dictionary(
            uniqueKeysWithValues: vm.filteredRows.map { ($0.part.partNumber ?? "nil", $0) }
        )
        #expect(byNumber["18-4785"]?.lastReplaced == day("2026-07-01"))
        #expect(byNumber["ZINC-1"]?.lastReplaced == day("2024-01-05"))
        #expect(byNumber["NONE-9"]?.lastReplaced == nil)
        #expect(byNumber["nil"]?.lastReplaced == nil)
    }

    @Test("only the selected boat's confirmed work counts")
    func otherVesselsWorkNeverCounts() async throws {
        let fixture = try await makeHistoryFixture()
        try await seedPart(fixture, partNumber: "18-4785", name: "Oil filter")
        let other = try await VesselRepo(db: fixture.db).insert(Vessel(name: "Neighbor’s boat"))
        try await WorkItemRepo(db: fixture.db).insert(WorkItem(
            vesselId: other.id, performedOn: day("2027-01-01"),
            description: "Their filter", partNumber: "18-4785",
            state: .confirmed, source: .manual
        ))
        let vm = try await loadedPartsVM(fixture)
        #expect(vm.filteredRows.first?.lastReplaced == nil)
    }
}

// MARK: - Selection & batch delete

@MainActor
@Suite("Parts — selection and delete (Parts list)")
struct PartsSelectionDeleteTests {
    @Test("selection survives filter changes while the row stays visible")
    func selectionSurvivesFilters() async throws {
        let fixture = try await makeHistoryFixture()
        let oilFilter = try await seedPart(fixture, partNumber: "18-4785", name: "Oil filter", category: "Engine")
        let anode = try await seedPart(fixture, partNumber: "ZINC-1", name: "Zinc anode", category: "Hull")

        let vm = try await loadedPartsVM(fixture)
        vm.selection = [oilFilter.id, anode.id]

        vm.searchText = "filter"
        #expect(vm.filteredRows.map(\.id) == [oilFilter.id])
        #expect(vm.selection == [oilFilter.id, anode.id]) // not silently dropped

        vm.searchText = ""
        vm.categoryFilter = .category("hull")
        #expect(vm.filteredRows.map(\.id) == [anode.id])
        #expect(vm.selection == [oilFilter.id, anode.id])

        vm.clearFilters()
        #expect(vm.filteredRows.count == 2)
        #expect(vm.selection == [oilFilter.id, anode.id])
    }

    @Test("delete removes the rows, prunes their ids and keeps the surviving selection")
    func deletePrunesSelection() async throws {
        let fixture = try await makeHistoryFixture()
        let a = try await seedPart(fixture, partNumber: "A-1", name: "First")
        let b = try await seedPart(fixture, partNumber: "B-2", name: "Second")
        let c = try await seedPart(fixture, partNumber: "C-3", name: "Third")

        let vm = try await loadedPartsVM(fixture)
        vm.selection = [a.id, b.id]
        await vm.deleteParts(ids: [a.id, b.id])

        #expect(vm.allParts.map(\.id) == [c.id])
        #expect(vm.filteredRows.map(\.id) == [c.id])
        #expect(vm.selection.isEmpty)

        vm.selection = [c.id]
        await vm.deleteParts(ids: [c.id])
        #expect(vm.allParts.isEmpty)
        #expect(vm.selection.isEmpty)
        #expect(!vm.loadFailed)

        // Empty request changes nothing.
        await vm.deleteParts(ids: [])
        #expect(vm.allParts.isEmpty)
    }

    @Test("deleting a part leaves logged work exactly as it was")
    func deleteLeavesWorkAlone() async throws {
        let fixture = try await makeHistoryFixture()
        let part = try await seedPart(fixture, partNumber: "18-4785", name: "Oil filter")
        let work = try await seedWork(fixture, performedOn: "2026-07-01",
                                      description: "Replaced oil filter", partNumber: "18-4785")
        let vm = try await loadedPartsVM(fixture)
        await vm.deleteParts(ids: [part.id])
        #expect(try await WorkItemRepo(db: fixture.db).fetch(id: work.id) != nil)
    }
}

// MARK: - Edit save (PartsRepo.update round-trip)

@MainActor
@Suite("Parts — edit save (Parts list)")
struct PartsEditSaveTests {
    @Test("savePartEdit persists every editable field; row id and selection survive the reload")
    func editSaveRoundTrip() async throws {
        let fixture = try await makeHistoryFixture()
        let manual = try await seedManualDoc(fixture, filename: "Owner’s Manual.pdf")
        let part = try await seedPart(
            fixture, partNumber: "OLD-1", name: "Wrong name",
            systemID: fixture.port.id, documentID: manual.id
        )

        let vm = try await loadedPartsVM(fixture)
        vm.selection = [part.id]

        var edited = part
        edited.partNumber = "18-6094"
        edited.name = "Thermostat"
        edited.category = "Engine"
        edited.systemId = fixture.genset.id
        #expect(await vm.savePartEdit(edited))

        let fetched = try await PartsRepo(db: fixture.db).fetch(id: part.id)
        // PartRef `==` ignores `category` (storage-local field) — assert it too.
        #expect(fetched == edited)
        #expect(fetched?.category == "Engine")
        // What the edit sheet never offers stays put.
        #expect(fetched?.documentId == manual.id)
        #expect(fetched?.vesselId == fixture.vessel.id)

        // The reload kept row identity, the selection and the resolved columns.
        #expect(vm.filteredRows.map(\.id) == [part.id])
        #expect(vm.selection == [part.id])
        let row = vm.filteredRows[0]
        #expect(row.part.partNumber == "18-6094")
        #expect(row.systemName == "Generator")
        #expect(row.sourceName == "Owner’s Manual.pdf")

        // A row that vanished underneath the sheet: false, nothing else moves.
        var ghost = edited
        ghost.id = UUID()
        #expect(await vm.savePartEdit(ghost) == false)
        #expect(vm.filteredRows.map(\.id) == [part.id])
    }
}

// MARK: - Search This Part Online (URL shape only — no browser in tests)

@MainActor
@Suite("Parts — online search URL (Parts list)")
struct PartsOnlineSearchURLTests {
    private func queryValue(_ url: URL?) -> String? {
        guard let url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        return components.queryItems?.first { $0.name == "q" }?.value
    }

    @Test("number + name + fitment compose; encoding round-trips")
    func buildsHonestURL() throws {
        let numbered = PartRef(vesselId: UUID(), partNumber: "18 47&85/#x", name: "Oil filter")
        let url = PartsViewModel.onlineSearchURL(for: numbered)
        #expect(url?.scheme == "https")
        #expect(url?.host == "duckduckgo.com")
        // queryItems percent-encode, read-back decodes; the description
        // rides along next to the number now, fitment after it.
        #expect(queryValue(url) == "18 47&85/#x Oil filter")

        let fitted = PartRef(
            vesselId: UUID(), partNumber: "18-6094", name: "Oil filter",
            fitment: "Mercruiser 4.3 MPI"
        )
        #expect(queryValue(PartsViewModel.onlineSearchURL(for: fitted))
            == "18-6094 Oil filter Mercruiser 4.3 MPI")

        let described = PartRef(vesselId: UUID(), name: "Zinc anode")
        #expect(queryValue(PartsViewModel.onlineSearchURL(for: described)) == "Zinc anode boat")
        // A bare description with a fitment still keeps its boat word.
        let describedFitted = PartRef(
            vesselId: UUID(), name: "Zinc anode", fitment: "sea ray 280 manual"
        )
        #expect(queryValue(PartsViewModel.onlineSearchURL(for: describedFitted))
            == "Zinc anode boat sea ray 280 manual")
        // Fitment-only beats "nothing honest to search for".
        let onlyFitment = PartRef(vesselId: UUID(), fitment: " 4.3 MPI ")
        #expect(queryValue(PartsViewModel.onlineSearchURL(for: onlyFitment)) == "4.3 MPI")

        // Nothing usable to search for: no URL, menu stays disabled.
        #expect(PartsViewModel.onlineSearchURL(
            for: PartRef(vesselId: UUID(), partNumber: "  ", name: "\t")
        ) == nil)
        #expect(PartsViewModel.onlineSearchURL(for: PartRef(vesselId: UUID())) == nil)
    }
}

// MARK: - Sortable columns

@MainActor
@Suite("Parts — table column sorting (Parts list)")
struct PartsColumnSortTests {
    /// Four parts: two Engine (A-1 Thermostat / Z-9 with no name), one
    /// Hull (M-2 Zinc anode), one with neither number nor category
    /// (the loose hose). Confirmed work dates M-2 (2024) and A-1 (2026);
    /// Z-9 and the hose never got one.
    private func seededSortVM(
        _ fixture: HistoryFixture
    ) async throws -> PartsViewModel {
        try await seedPart(fixture, partNumber: "A-1", name: "Thermostat", category: "Engine")
        try await seedPart(fixture, partNumber: "Z-9", name: nil, category: "Engine")
        try await seedPart(fixture, partNumber: "M-2", name: "Zinc anode", category: "Hull")
        try await seedPart(fixture, name: "Loose hose")
        try await seedWork(fixture, performedOn: "2026-07-01",
                           description: "Thermostat swap", partNumber: "A-1")
        try await seedWork(fixture, performedOn: "2024-01-05",
                           description: "New anode", partNumber: "M-2")
        return try await loadedPartsVM(fixture)
    }

    @Test("no header clicked keeps the category-first default order")
    func defaultOrderUntouched() async throws {
        let fixture = try await makeHistoryFixture()
        let vm = try await seededSortVM(fixture)
        #expect(vm.sortState.isEmpty)
        #expect(vm.filteredRows.map(\.part.partNumber) == ["A-1", "Z-9", "M-2", nil])
    }

    @Test("part number asc/desc; no-number rows stay last both ways")
    func partNumberSort() async throws {
        let fixture = try await makeHistoryFixture()
        let vm = try await seededSortVM(fixture)
        vm.sortState = [KeyPathComparator(\PartRow.partNumberSortKey, order: .forward)]
        #expect(vm.filteredRows.map(\.part.partNumber) == ["A-1", "M-2", "Z-9", nil])
        vm.sortState = [KeyPathComparator(\PartRow.partNumberSortKey, order: .reverse)]
        #expect(vm.filteredRows.map(\.part.partNumber) == ["Z-9", "M-2", "A-1", nil])
    }

    @Test("description asc/desc; blank names last, comparison ignores case")
    func descriptionSort() async throws {
        let fixture = try await makeHistoryFixture()
        let vm = try await seededSortVM(fixture)
        vm.sortState = [KeyPathComparator(\PartRow.nameSortKey, order: .forward)]
        #expect(vm.filteredRows.map(\.part.name) == ["Loose hose", "Thermostat", "Zinc anode", nil])
        vm.sortState = [KeyPathComparator(\PartRow.nameSortKey, order: .reverse)]
        #expect(vm.filteredRows.map(\.part.name) == ["Zinc anode", "Thermostat", "Loose hose", nil])
    }

    @Test("category flips on the second click; uncategorized last both ways")
    func categorySort() async throws {
        let fixture = try await makeHistoryFixture()
        let vm = try await seededSortVM(fixture)
        vm.sortState = [KeyPathComparator(\PartRow.categorySortKey, order: .forward)]
        #expect(vm.filteredRows.map(\.part.partNumber) == ["A-1", "Z-9", "M-2", nil])
        vm.sortState = [KeyPathComparator(\PartRow.categorySortKey, order: .reverse)]
        #expect(vm.filteredRows.map(\.part.partNumber) == ["M-2", "A-1", "Z-9", nil])
    }

    @Test("last replaced asc/desc; unknown dates sit last in BOTH directions")
    func lastReplacedSort() async throws {
        let fixture = try await makeHistoryFixture()
        let vm = try await seededSortVM(fixture)
        vm.sortState = [KeyPathComparator(\PartRow.lastReplacedSortKey, order: .forward)]
        // 2024 first, then 2026, then the two unknowns (default order
        // between them: Engine's Z-9 before the uncategorized hose).
        #expect(vm.filteredRows.map(\.part.partNumber) == ["M-2", "A-1", "Z-9", nil])
        vm.sortState = [KeyPathComparator(\PartRow.lastReplacedSortKey, order: .reverse)]
        #expect(vm.filteredRows.map(\.part.partNumber) == ["A-1", "M-2", "Z-9", nil])
    }

    @Test("the latest comparator wins: recognition, direction, unknowns")
    func activeSortRecognition() {
        #expect(PartsViewModel.activeSort([]) == nil)
        let asc = PartsViewModel.activeSort(
            [KeyPathComparator(\PartRow.categorySortKey, order: .forward)]
        )
        #expect(asc?.column == .category)
        #expect(asc?.ascending == true)
        let desc = PartsViewModel.activeSort(
            [KeyPathComparator(\PartRow.lastReplacedSortKey, order: .reverse)]
        )
        #expect(desc?.column == .lastReplaced)
        #expect(desc?.ascending == false)
        // A stacked shift-click: the newest entry decides.
        let stacked = PartsViewModel.activeSort([
            KeyPathComparator(\PartRow.categorySortKey, order: .forward),
            KeyPathComparator(\PartRow.systemSortKey, order: .reverse),
        ])
        #expect(stacked?.column == .system)
        #expect(stacked?.ascending == false)
        // A comparator for a column the table does not offer: no sort,
        // the default order stands — never a wrong guess.
        #expect(PartsViewModel.activeSort(
            [KeyPathComparator(\PartRow.part.notes, order: .forward)]
        ) == nil)
    }

    @Test("text column comparison: case-insensitive, blanks last both ways")
    func compareTextSemantics() {
        #expect(PartsViewModel.compareText("b", "A", ascending: true) == .orderedDescending)
        #expect(PartsViewModel.compareText("B", "a", ascending: false) == .orderedAscending)
        #expect(PartsViewModel.compareText("a", " a ", ascending: true) == .orderedSame)
        // Blank/nil last in BOTH directions.
        #expect(PartsViewModel.compareText(nil, "a", ascending: true) == .orderedDescending)
        #expect(PartsViewModel.compareText("a", nil, ascending: true) == .orderedAscending)
        #expect(PartsViewModel.compareText(nil, "a", ascending: false) == .orderedDescending)
        #expect(PartsViewModel.compareText("  ", "a", ascending: false) == .orderedDescending)
        #expect(PartsViewModel.compareText(nil, "", ascending: true) == .orderedSame)
    }
}
