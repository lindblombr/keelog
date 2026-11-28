import Foundation
import KeelogDomain
import KeelogPersistence
import Observation

/// Which category chip is selected in the Parts list. `.category` carries
/// the grouping key (`PartsViewModel.categoryKey`) so "Engine", "engine"
/// and " ENGINE " are one bucket, matched case-insensitively.
enum PartsCategoryFilter: Hashable, Sendable {
    case all
    case category(String)
    case uncategorized
}

/// One Parts list row, resolved for display: the raw part plus the
/// system name and source-document filename behind its ids. A nil
/// `sourceName` next to a non-nil `part.documentId` means the source
/// document is gone — the view words that honestly.
struct PartRow: Identifiable, Hashable {
    let id: UUID
    let part: PartRef
    let systemName: String?
    let sourceName: String?
}

/// View-model behind the Parts pane: the selected vessel's parts index
/// (`parts_index`, SchemaV5 including `category`), searchable by part
/// number or description, filterable by the categories the data
/// actually contains (plus an "Uncategorized" bucket), sorted
/// category-first with missing part numbers last. All filtering and
/// sorting lives here so it stays testable; the view only renders.
///
/// Vessel selection follows the Hours/History pattern: the current
/// vessel from Settings falls back to the first boat (`SettingsRepo
/// .currentVesselId() ?? vesselsList.first?.id`).
@MainActor
@Observable
final class PartsViewModel {
    private let parts: PartsRepo
    private let systems: SystemRepo
    private let vessels: VesselRepo
    private let settings: SettingsRepo
    private let documents: DocumentRepo

    // MARK: - Loaded state

    private(set) var vesselsList: [Vessel] = []
    private(set) var boatSystems: [SystemNode] = []
    /// Every `parts_index` row of the selected vessel.
    private(set) var allParts: [PartRef] = []
    /// Stored filenames per document of the selected vessel (source column).
    private(set) var documentNames: [UUID: String] = [:]
    private(set) var isLoading = false
    /// Plain flag — the words live with the rest of the Parts copy.
    private(set) var loadFailed = false

    var selectedVesselID: UUID?

    // MARK: - Controls

    var searchText = ""
    var categoryFilter: PartsCategoryFilter = .all

    init(
        parts: PartsRepo,
        systems: SystemRepo,
        vessels: VesselRepo,
        settings: SettingsRepo,
        documents: DocumentRepo
    ) {
        self.parts = parts
        self.systems = systems
        self.vessels = vessels
        self.settings = settings
        self.documents = documents
    }

    var hasVessels: Bool { !vesselsList.isEmpty }

    // MARK: - Loading

    func load() async {
        do {
            vesselsList = try await vessels.list()
            if selectedVesselID == nil {
                selectedVesselID = try await settings.currentVesselId() ?? vesselsList.first?.id
            }
            await reload()
        } catch {
            loadFailed = true
        }
    }

    func selectVessel(_ id: UUID?) {
        selectedVesselID = id
        categoryFilter = .all
    }

    /// Refetch parts + systems + documents for the selected vessel.
    /// Cheap at v1 scale; controls survive it.
    func reload() async {
        guard let vesselID = selectedVesselID else {
            boatSystems = []
            allParts = []
            documentNames = [:]
            return
        }
        isLoading = true
        loadFailed = false
        defer { isLoading = false }
        do {
            boatSystems = try await systems.list(vesselID: vesselID)
            documentNames = Dictionary(
                uniqueKeysWithValues: try await documents.list(vesselID: vesselID).map { ($0.id, $0.filename) }
            )
            allParts = try await parts.list(vesselID: vesselID)
        } catch {
            loadFailed = true
        }
    }

    // MARK: - Categories

    /// The grouping key for a stored category: trimmed, case-folded;
    /// blank or missing means "Uncategorized" (nil). The view passes a
    /// chip's display name back through this to build its filter, so
    /// chips and rows always agree on what one bucket is.
    static func categoryKey(_ category: String?) -> String? {
        let trimmed = category?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed.lowercased()
    }

    /// Distinct categories actually present in the data, sorted
    /// case-insensitively. The display form is the first trimmed
    /// spelling seen in list order, so " engine " shows as "Engine"
    /// when that spelling came first — never the raw padded text.
    var availableCategories: [String] {
        var display: [String: String] = [:]
        for part in allParts {
            guard let key = Self.categoryKey(part.category), display[key] == nil else { continue }
            display[key] = part.category?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return display
            .keys
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .compactMap { display[$0] }
    }

    /// True when any part has no category (blank counts as none).
    var hasUncategorized: Bool {
        allParts.contains { Self.categoryKey($0.category) == nil }
    }

    // MARK: - Filtered, sorted rows (table content)

    /// Search + category filter applied, then the list order: category
    /// A→Z case-insensitively (Uncategorized last), then part number
    /// A→Z with parts that have no number last, then id for stability.
    var filteredRows: [PartRow] {
        var rows = allParts.map(partRow(for:))
        switch categoryFilter {
        case .all:
            break
        case .uncategorized:
            rows = rows.filter { Self.categoryKey($0.part.category) == nil }
        case .category(let key):
            rows = rows.filter { Self.categoryKey($0.part.category) == key }
        }
        let needle = searchText.trimmed.lowercased()
        if !needle.isEmpty {
            // The needle matches the part number or the description,
            // case-insensitively — nothing on either side is case-sensitive.
            rows = rows.filter { row in
                (row.part.partNumber?.lowercased().contains(needle) ?? false)
                    || (row.part.name?.lowercased().contains(needle) ?? false)
            }
        }
        return sorted(rows)
    }

    var filtersActive: Bool { !searchText.trimmed.isEmpty || categoryFilter != .all }

    func clearFilters() {
        searchText = ""
        categoryFilter = .all
    }

    // MARK: - Helpers

    private func partRow(for part: PartRef) -> PartRow {
        PartRow(
            id: part.id,
            part: part,
            // Same id→name lookup the Hours table does; an unknown id
            // (system deleted underneath) reads "—" in the view, never
            // a half-spoken sentence.
            systemName: part.systemId.flatMap { id in
                boatSystems.first { $0.id == id }?.name
            },
            // Never parsed out of the provenance note text — the link
            // resolves through DocumentRepo, same contract as Hours.
            sourceName: part.documentId.flatMap { documentNames[$0] }
        )
    }

    private func sorted(_ rows: [PartRow]) -> [PartRow] {
        rows.sorted { a, b in
            switch (Self.categoryKey(a.part.category), Self.categoryKey(b.part.category)) {
            case (.some(let x), .some(let y)):
                let order = x.localizedCaseInsensitiveCompare(y)
                if order != .orderedSame { return order == .orderedAscending }
            case (.some, nil):
                return true // categorized before uncategorized
            case (nil, .some):
                return false
            case (nil, nil):
                break
            }
            switch (a.part.partNumber, b.part.partNumber) {
            case (.some(let x), .some(let y)):
                let order = x.localizedCaseInsensitiveCompare(y)
                if order != .orderedSame { return order == .orderedAscending }
            case (.some, nil):
                return true // a part without a number sorts last
            case (nil, .some):
                return false
            case (nil, nil):
                break
            }
            return a.id.uuidString < b.id.uuidString
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
