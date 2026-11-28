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
        documents: DocumentRepo(db: fixture.db)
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
