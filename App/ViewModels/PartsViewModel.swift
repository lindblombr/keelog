import Foundation
import KeelogDomain
import KeelogPersistence
import KeelogPipelines
import Observation

/// Which category chip is selected in the Parts list. `.category` carries
/// the grouping key (`PartsViewModel.categoryKey`) so "Engine", "engine"
/// and " ENGINE " are one bucket, matched case-insensitively.
enum PartsCategoryFilter: Hashable, Sendable {
    case all
    case category(String)
    case uncategorized
}

/// Which Parts table column a header click asked to sort by
/// (`PartsViewModel.sortState`). The comparator entry in the table's
/// sort binding is identified by testing equality against freshly
/// built candidates for each column/order — `KeyPathComparator`'s `==`
/// is exact (same key path, same initializer, same order), so the
/// candidates are built through precisely the initializer the table
/// columns use.
enum PartSortColumn: String, CaseIterable, Sendable {
    case partNumber, name, category, system, lastReplaced, source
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

    // Sort keys for the sortable headers (see `PartSortColumn`): the
    // table's `value:` columns need plain non-optional key paths (the
    // optional-field overloads are beyond the compiler's inference
    // here), so blanks and unknown dates collapse to a key that always
    // sorts last. The key paths exist only to tell the table WHICH
    // column was clicked — the VM's own comparison below is what
    // actually orders the rows, keeping blanks and unknown dates last
    // in both directions.
    static let sortKeySentinel = "\u{FFFF}"
    var partNumberSortKey: String { sortKey(part.partNumber) }
    var nameSortKey: String { sortKey(part.name) }
    var categorySortKey: String { sortKey(part.category) }
    var systemSortKey: String { sortKey(systemName) }
    var sourceSortKey: String { sortKey(sourceName) }
    var lastReplacedSortKey: Date { lastReplaced ?? .distantFuture }

    private func sortKey(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? Self.sortKeySentinel : trimmed
    }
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
    /// The app's job queue (nil in bare test wiring). Only used for
    /// `partEnrich` — "Suggest Description…" and the catch-up button.
    private let jobQueue: JobQueue?
    /// The web offers reader (nil until the container wires it). The VM
    /// owns the interactive flow state; the pipelines type owns the call.
    private let research: PartResearch?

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

    /// True while a "Find Offers Online…" call is in flight (spinner).
    private(set) var researchingOffers = false
    /// The honest reason the last offers run saved nothing (nil = keep
    /// quiet). The details sheet words it; the raw error stays in the log.
    private(set) var researchMessage: String?

    // MARK: - Controls

    var searchText = ""
    var categoryFilter: PartsCategoryFilter = .all
    /// The Parts table's sort control (sortable-columns wave): the one
    /// `[KeyPathComparator<PartRow>]` entry the last header click wrote,
    /// empty for the default order (category-first, missing part numbers
    /// last). Lives only while the pane is open — the database never
    /// stores a sort. Single column by design: the view trims the
    /// binding to the latest click.
    var sortState: [KeyPathComparator<PartRow>] = []

    init(
        parts: PartsRepo,
        systems: SystemRepo,
        vessels: VesselRepo,
        settings: SettingsRepo,
        documents: DocumentRepo,
        workItems: WorkItemRepo,
        jobQueue: JobQueue? = nil,
        research: PartResearch? = nil
    ) {
        self.parts = parts
        self.systems = systems
        self.vessels = vessels
        self.settings = settings
        self.documents = documents
        self.workItems = workItems
        self.jobQueue = jobQueue
        self.research = research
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

    /// DuckDuckGo search URL for one part: "<part number> <name>
    /// <fitment>" — whatever the owner's row actually says about what
    /// to look for, skipping whatever is blank; a bare description with
    /// no number picks up a plain boat word (a lone "impeller" finds
    /// car parts). Nil when nothing is usable — nothing honest to
    /// search for. Encoding goes through `URLComponents.queryItems`,
    /// so spaces, `&`, `#` all arrive safe.
    static func onlineSearchURL(for part: PartRef) -> URL? {
        func trimmed(_ raw: String?) -> String {
            raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let number = trimmed(part.partNumber)
        let name = trimmed(part.name)
        let fitment = trimmed(part.fitment)
        var pieces: [String] = []
        if !number.isEmpty { pieces.append(number) }
        if !name.isEmpty { pieces.append(number.isEmpty ? name + " boat" : name) }
        if !fitment.isEmpty, pieces.last != fitment { pieces.append(fitment) }
        guard !pieces.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "duckduckgo.com"
        components.path = "/"
        components.queryItems = [URLQueryItem(name: "q", value: pieces.joined(separator: " "))]
        return components.url
    }

    // MARK: - Web offers (interactive "Find Offers Online…")

    /// Run the offers reader for one part. Spinner on while it works;
    /// a good run lands `offersJSON`/`offersAt` on the part (stored by
    /// the pipelines type) and refetches; anything else saves nothing
    /// and leaves `researchMessage` with the real reason to show.
    func findOffers(for part: PartRef) async {
        guard let research, !researchingOffers else { return }
        researchingOffers = true
        researchMessage = nil
        defer { researchingOffers = false }
        let systemName = part.systemId.flatMap { id in
            boatSystems.first { $0.id == id }?.name
        }
        let outcome = await research.findOffers(
            for: part, systemName: systemName, vesselName: selectedVesselName
        )
        switch outcome {
        case .stored:
            await reload()
        case .unavailable(let reason):
            researchMessage = reason
        }
    }

    /// The stored offer list of a part, decoded for display. Invalid or
    /// missing JSON reads as "no offers to show" — the sheet words the
    /// stamp honestly rather than showing half-read rows.
    static func storedOffers(in part: PartRef) -> [PartOffer] {
        guard let json = part.offersJSON, let data = json.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([PartOffer].self, from: data)) ?? []
    }

    // MARK: - Suggested descriptions (`partEnrich` jobs)

    /// One catch-up press queues at most this many suggestion jobs.
    static let enrichLimit = 20

    /// Parts of the selected boat that neither have a description nor a
    /// draft waiting — the catch-up candidates, in the list's own order
    /// (the queue then runs them oldest-job-first, one at a time).
    var enrichCandidates: [PartRef] {
        allParts.filter { part in
            !Self.hasText(part.notes) && !Self.hasText(part.notesDraft)
        }
    }

    /// Non-blank text counts (a draft of spaces is still "nothing here").
    private static func hasText(_ text: String?) -> Bool {
        !(text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// Toolbar enablement: the button only exists when something qualifies.
    var canCatchUpDescriptions: Bool { !enrichCandidates.isEmpty }

    /// False only in bare (container-less) wiring — the menu item words
    /// itself "not set up" instead of spinning uselessly.
    var offersReaderAvailable: Bool { research != nil }

    /// Context menu "Suggest Description…": one `partEnrich` job for
    /// one part (no-op while one for it is already waiting its turn).
    func suggestDescription(for part: PartRef) async {
        await enqueueEnrich(parts: [part])
    }

    /// Toolbar "Catch Up Descriptions": one job per qualifying part,
    /// capped at `enrichLimit` NEW jobs (parts already holding an open
    /// job neither count nor re-queue). Returns how many were queued.
    @discardableResult
    func catchUpDescriptions() async -> Int {
        await enqueueEnrich(parts: enrichCandidates)
    }

    private func enqueueEnrich(parts candidates: [PartRef]) async -> Int {
        guard let jobQueue, !candidates.isEmpty else { return 0 }
        // Don't stack a second open suggestion job on the same part;
        // the cap applies to what is genuinely new.
        let openPartIDs = (try? await jobQueue.list(includeFinished: false))?.compactMap { job in
            job.kind == .partEnrich ? PartEnrichPayload.decode(job.payload)?.partId : nil
        } ?? []
        var queued = 0
        for part in candidates where !openPartIDs.contains(part.id) && queued < Self.enrichLimit {
            guard let payload = try? PartEnrichPayload(vesselId: part.vesselId, partId: part.id).encoded()
            else { continue }
            _ = try? await jobQueue.enqueue(kind: .partEnrich, payload: payload, vesselId: part.vesselId)
            queued += 1
        }
        return queued
    }

    /// Accept the suggested note: draft → notes, draft cleared. The ONLY
    /// path to `notes` (suggested, never adopted behind the owner's back).
    func acceptSuggestedNote(partID: UUID) async {
        await mutateNote(partID: partID) { part in
            part.notes = part.notesDraft
            part.notesDraft = nil
        }
    }

    /// Discard the suggested note: draft cleared, `notes` untouched.
    func discardSuggestedNote(partID: UUID) async {
        await mutateNote(partID: partID) { part in
            part.notesDraft = nil
        }
    }

    private func mutateNote(partID: UUID, _ change: (inout PartRef) -> Void) async {
        guard var part = try? await parts.fetch(id: partID) else { return }
        change(&part)
        _ = try? await parts.update(part)
        await reload()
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

    /// Rows in the order the table should show them: the header-click
    /// sort when there is one (each column's own comparator, blanks and
    /// unknown dates last in BOTH directions), the default category order
    /// underneath it as the tie-breaker, and the plain default order
    /// whenever no recognised column is selected. The default order is
    /// category A→Z case-insensitively (Uncategorized last), then part
    /// number A→Z with parts that have no number last, then id for
    /// stability.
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
        return applyActiveSort(rows)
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
        rows.sorted { Self.defaultComesBefore($0, $1) }
    }

    /// The header-click order applied on top of the default one. The
    /// selected column is recognised by exact comparator equality (see
    /// `PartSortColumn`); anything unrecognised keeps the default order
    /// rather than guessing. Equal under the chosen column, the default
    /// order breaks the tie, so the result is always deterministic.
    private func applyActiveSort(_ rows: [PartRow]) -> [PartRow] {
        guard let active = Self.activeSort(sortState) else { return sorted(rows) }
        return rows.sorted { a, b in
            let order = Self.compare(a, b, column: active.column, ascending: active.ascending)
            if order != .orderedSame { return order == .orderedAscending }
            return Self.defaultComesBefore(a, b)
        }
    }

    /// Default order as a plain `<` (total: the id tie-break never ties).
    private static func defaultComesBefore(_ a: PartRow, _ b: PartRow) -> Bool {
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

    /// Which column+direction the sort binding asks for: the latest
    /// entry compared against candidates built through the very
    /// initializer the table's `value:` columns use (a
    /// `KeyPathComparator` is only equal to one built the same way, so
    /// this is the honest recognition path; anything else reads as
    /// "no header-click sort").
    static func activeSort(
        _ state: [KeyPathComparator<PartRow>]
    ) -> (column: PartSortColumn, ascending: Bool)? {
        guard let last = state.last else { return nil }
        for order in [SortOrder.forward, .reverse] {
            for column in PartSortColumn.allCases
            where candidates(for: column, order: order).contains(last) {
                return (column, order == .forward)
            }
        }
        return nil
    }

    private static func candidates(
        for column: PartSortColumn, order: SortOrder
    ) -> [KeyPathComparator<PartRow>] {
        switch column {
        case .partNumber: return [KeyPathComparator(\PartRow.partNumberSortKey, order: order)]
        case .name: return [KeyPathComparator(\PartRow.nameSortKey, order: order)]
        case .category: return [KeyPathComparator(\PartRow.categorySortKey, order: order)]
        case .system: return [KeyPathComparator(\PartRow.systemSortKey, order: order)]
        case .lastReplaced: return [KeyPathComparator(\PartRow.lastReplacedSortKey, order: order)]
        case .source: return [KeyPathComparator(\PartRow.sourceSortKey, order: order)]
        }
    }

    /// One column's own comparison, as the owner reads the column.
    /// Text columns compare like the rest of the pane does — case- and
    /// accent-insensitively — and blanks sort last in BOTH directions:
    /// an owner flipping to "worst first" still shouldn't have to scroll
    /// past the parts Keelog knows nothing about to find real answers.
    /// Same rule for `lastReplaced`: an unknown date is never a date.
    static func compare(
        _ a: PartRow, _ b: PartRow, column: PartSortColumn, ascending: Bool
    ) -> ComparisonResult {
        switch column {
        case .partNumber: return compareText(a.part.partNumber, b.part.partNumber, ascending: ascending)
        case .name: return compareText(a.part.name, b.part.name, ascending: ascending)
        case .category: return compareText(a.part.category, b.part.category, ascending: ascending)
        case .system: return compareText(a.systemName, b.systemName, ascending: ascending)
        case .source: return compareText(a.sourceName, b.sourceName, ascending: ascending)
        case .lastReplaced:
            switch (a.lastReplaced, b.lastReplaced) {
            case (nil, nil): return .orderedSame
            case (nil, .some): return .orderedDescending
            case (.some, nil): return .orderedAscending
            case (.some(let x), .some(let y)):
                let order = x.compare(y)
                return ascending ? order : reverse(order)
            }
        }
    }

    static func compareText(_ a: String?, _ b: String?, ascending: Bool) -> ComparisonResult {
        func blank(_ raw: String?) -> String? {
            guard let raw else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        switch (blank(a), blank(b)) {
        case (nil, nil): return .orderedSame
        case (nil, .some): return .orderedDescending
        case (.some, nil): return .orderedAscending
        case (.some(let x), .some(let y)):
            let order = x.localizedCaseInsensitiveCompare(y)
            return ascending ? order : reverse(order)
        }
    }

    private static func reverse(_ order: ComparisonResult) -> ComparisonResult {
        switch order {
        case .orderedAscending: return .orderedDescending
        case .orderedDescending: return .orderedAscending
        case .orderedSame: return .orderedSame
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
