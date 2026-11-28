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
    /// The day the most recent *confirmed maintenance* work item naming
    /// this exact part number (case-insensitive) was performed. Matching
    /// is by part number only — descriptions are never fuzzy-matched, so
    /// a nil here honestly means "no confirmed work lists this number",
    /// not "this part was never replaced".
    let lastReplaced: Date?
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
    private let workItems: WorkItemRepo

    // MARK: - Loaded state

    private(set) var vesselsList: [Vessel] = []
    private(set) var boatSystems: [SystemNode] = []
    /// Every `parts_index` row of the selected vessel.
    private(set) var allParts: [PartRef] = []
    /// Stored filenames per document of the selected vessel (source column).
    private(set) var documentNames: [UUID: String] = [:]
    /// Latest confirmed maintenance `performed_on` per lowercased work-item
    /// part number of the selected vessel ("Last replaced" column). Built
    /// in `reload()` under the same semantics the History list uses for
    /// maintenance rows: `state == .confirmed && isMaintenance` (drafts,
    /// bookkeeping lines and rejected rows never count).
    private(set) var lastReplacedByPartNumber: [String: Date] = [:]
    private(set) var isLoading = false
    /// Plain flag — the words live with the rest of the Parts copy.
    private(set) var loadFailed = false

    var selectedVesselID: UUID?

    /// Row selection of the Parts table (⌘/⇧-click multi-select). Keyed
    /// by part id so it survives filtering and reloads while the rows
    /// remain visible; `deleteParts` prunes what it removes.
    var selection: Set<UUID> = []

    // MARK: - Controls

    var searchText = ""
    var categoryFilter: PartsCategoryFilter = .all

    init(
        parts: PartsRepo,
        systems: SystemRepo,
        vessels: VesselRepo,
        settings: SettingsRepo,
        documents: DocumentRepo,
        workItems: WorkItemRepo
    ) {
        self.parts = parts
        self.systems = systems
        self.vessels = vessels
        self.settings = settings
        self.documents = documents
        self.workItems = workItems
    }

    var hasVessels: Bool { !vesselsList.isEmpty }

    /// Display name of the selected boat (delete-confirmation copy).
    var selectedVesselName: String? {
        vesselsList.first { $0.id == selectedVesselID }?.name
    }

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

    /// Refetch parts + systems + documents + last-replaced dates for the
    /// selected vessel. Cheap at v1 scale; controls and selection survive it.
    func reload() async {
        guard let vesselID = selectedVesselID else {
            boatSystems = []
            allParts = []
            documentNames = [:]
            lastReplacedByPartNumber = [:]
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
            lastReplacedByPartNumber = try await loadLastReplaced(vesselID: vesselID)
        } catch {
            loadFailed = true
        }
    }

    /// Latest confirmed maintenance `performed_on` per lowercased work-item
    /// part number. The fetch carries both halves of the History list's
    /// maintenance semantics: `state = 'confirmed'` (query filter) and
    /// `is_maintenance = 1` (`WorkItemQuery`'s default), so drafts,
    /// estimates, rejections and bookkeeping lines never count.
    /// The fold keeps the latest day outright, whatever order arrives.
    private func loadLastReplaced(vesselID: UUID) async throws -> [String: Date] {
        let confirmedWork = try await workItems.list(
            WorkItemQuery(vesselId: vesselID, state: .confirmed)
        )
        var latest: [String: Date] = [:]
        for item in confirmedWork {
            guard let number = item.partNumber, !number.isEmpty else { continue }
            let key = number.lowercased()
            // Explicit max: correct whatever order the query returns in,
            // no dependence on the sort.
            if let seen = latest[key], seen >= item.performedOn { continue }
            latest[key] = item.performedOn
        }
        return latest
    }

    // MARK: - Row actions (delete / edit)

    /// Delete the given parts, drop them from the selection, refetch.
    /// One logical unit: the reload happens once at the end, so the
    /// surviving selection stays put.
    func deleteParts(ids: [UUID]) async {
        guard !ids.isEmpty else { return }
        do {
            for id in ids {
                _ = try await parts.delete(id: id)
            }
            selection.subtract(ids)
            await reload()
        } catch {
            loadFailed = true
        }
    }

    /// Persist an edited part through `PartsRepo.update`, then refetch.
    /// False when the row is gone (deleted underneath the sheet). The
    /// id never changes, so the selection survives the save untouched.
    @discardableResult
    func savePartEdit(_ part: PartRef) async -> Bool {
        do {
            let updated = try await parts.update(part)
            if updated { await reload() }
            return updated
        } catch {
            loadFailed = true
            return false
        }
    }

    // MARK: - Search online

    /// DuckDuckGo search URL for one part: its part number when it has
    /// one, otherwise its description plus a plain boat word (a bare
    /// "impeller" finds car parts). Nil when neither field is usable —
    /// nothing honest to search for. Encoding goes through
    /// `URLComponents.queryItems`, so spaces, `&`, `#` all arrive safe.
    static func onlineSearchURL(for part: PartRef) -> URL? {
        let number = part.partNumber?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = part.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let query: String
        if !number.isEmpty {
            query = number
        } else if !name.isEmpty {
            query = name + " boat"
        } else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "duckduckgo.com"
        components.path = "/"
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        return components.url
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
            sourceName: part.documentId.flatMap { documentNames[$0] },
            // Exact part number, case-insensitive — never a description
            // guess. No number, or no confirmed work naming it: nil.
            lastReplaced: part.partNumber.map { $0.lowercased() }
                .flatMap { lastReplacedByPartNumber[$0] }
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
