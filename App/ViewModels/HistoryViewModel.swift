import Foundation
import KeelogDomain
import KeelogPersistence
import Observation

/// View-model behind the History view (WI-011, design FR-4): the logged
/// work of one vessel — full list with sort / filters / grouping, header
/// stats, "+ Add work done", detail edits, document click-through, and
/// delete-with-undo.
///
/// Loading strategy (v1 scale): the vessel's whole non-rejected work set
/// loads once per change and every column sort, multi-system filter,
/// date preset and text search (description **and** part number) run
/// client-side — SQLite `LIKE` stays available server-side but the
/// multi-select + part hit need the in-memory pass anyway. Header spend
/// comes from `WorkItemRepo.totalCost` exactly as shipped (already
/// maintenance-only: `rejected` / `excludedBookkeeping` / `pendingEstimate`
/// and non-maintenance rows never count — design L2, WI-010 ruling); we
/// add no extra filtering around it.
@MainActor
@Observable
final class HistoryViewModel {
    private let workItems: WorkItemRepo
    private let hours: HourRepo
    private let systems: SystemRepo
    private let vessels: VesselRepo
    private let documents: DocumentRepo
    private let invoices: InvoiceRepo
    private let taskCodes: TaskCodeRepo
    private let settings: SettingsRepo
    private let documentStore: DocumentStore
    /// Clock seam (architecture §16) so date presets are testable.
    private let now: @Sendable () -> Date

    // MARK: - Loaded state

    private(set) var vesselsList: [Vessel] = []
    private(set) var boatSystems: [SystemNode] = []
    private(set) var knownCodes: [TaskCode] = []
    /// Every non-rejected work row of the selected vessel, fully resolved
    /// (history rows + the muted "not counted" rows). Rejected rows stay
    /// invisible everywhere (L6: retained, reviewable in Review, never in
    /// History).
    private(set) var allRows: [HistoryRow] = []
    private(set) var totalSpend: Double = 0
    private(set) var isLoading = false
    var loadError: String?
    var actionNote: String?

    /// nil until a vessel is picked (none yet, or the picker).
    var selectedVesselID: UUID?

    // MARK: - Controls

    var systemFilter: Set<UUID> = []
    var datePreset: HistoryDatePreset = .all
    var taskGroupFilter: String?
    var searchText = ""
    var sortColumn: HistorySortColumn = .date
    var sortAscending = false
    var groupMode: HistoryGroupMode = .none
    var notCountedExpanded = false

    /// One-slot-per-delete undo buffer (view-model level, session-scoped).
    private var undoStack: [WorkItem] = []
    var canUndo: Bool { !undoStack.isEmpty }
    private(set) var lastDeleted: WorkItem?

    /// Dismisses the undo banner without undoing (buffer empties; the
    /// delete itself already settled — this only closes the offer).
    func clearUndo() {
        undoStack.removeAll()
        lastDeleted = nil
    }

    init(
        workItems: WorkItemRepo,
        hours: HourRepo,
        systems: SystemRepo,
        vessels: VesselRepo,
        documents: DocumentRepo,
        invoices: InvoiceRepo,
        taskCodes: TaskCodeRepo,
        settings: SettingsRepo,
        documentStore: DocumentStore,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.workItems = workItems
        self.hours = hours
        self.systems = systems
        self.vessels = vessels
        self.documents = documents
        self.invoices = invoices
        self.taskCodes = taskCodes
        self.settings = settings
        self.documentStore = documentStore
        self.now = now
    }

    // MARK: - Sections (the AC: bookkeeping never in the default list)

    /// Official history: accepted extractions and manual entries only —
    /// `state == .confirmed` and counted as maintenance. Drafts and
    /// needs-review rows live in the Review queue until tapped (FR-3).
    var historyRows: [HistoryRow] {
        allRows.filter { $0.item.state == .confirmed && $0.item.isMaintenance }
    }

    /// Muted "Not counted as maintenance": bookkeeping exclusions,
    /// estimate lines, and any row the user marked as not work (L6).
    /// Drafts / needs-review rows are absent from both sections — they
    /// live in the Review queue until accepted (FR-3).
    var notCountedRows: [HistoryRow] {
        allRows.filter { row in
            row.item.state == .excludedBookkeeping
                || row.item.state == .pendingEstimate
                || !row.item.isMaintenance
        }
    }

    var hasVessels: Bool { !vesselsList.isEmpty }
    var selectedVessel: Vessel? {
        vesselsList.first { $0.id == selectedVesselID }
    }

    // MARK: - Filtering / sorting / grouping (pure over loaded rows)

    var filteredHistoryRows: [HistoryRow] {
        sorted(applyFilters(to: historyRows), by: sortColumn, ascending: sortAscending)
    }

    var filteredNotCountedRows: [HistoryRow] {
        sorted(applyFilters(to: notCountedRows), by: sortColumn, ascending: sortAscending)
    }

    /// The table content for the current group mode.
    var displayGroups: [HistoryGroup] {
        let rows = applyFilters(to: historyRows)
        switch groupMode {
        case .none:
            return [HistoryGroup(
                id: "*", title: "", rows: sorted(rows, by: sortColumn, ascending: sortAscending)
            )]
        case .bySystem:
            // SchemaV8: a clubbed Port+Starboard row appears under BOTH
            // groups (per-system views show the full item once each —
            // nothing is split, and the header spend is the repo's
            // whole-row totalCost, which never counts a row twice).
            var groups: [HistoryGroup] = []
            var used = Set<UUID>()
            for system in boatSystems
                where rows.contains(where: { $0.item.associatedSystemIds.contains(system.id) }) {
                groups.append(HistoryGroup(
                    id: system.id.uuidString, title: system.name,
                    rows: sorted(
                        rows.filter { $0.item.associatedSystemIds.contains(system.id) },
                        by: sortColumn, ascending: sortAscending
                    )
                ))
                used.insert(system.id)
            }
            let strays = rows.filter { row in
                !row.item.associatedSystemIds.contains(where: used.contains)
            }
            if !strays.isEmpty {
                groups.append(HistoryGroup(
                    id: "none", title: "No system yet",
                    rows: sorted(strays, by: sortColumn, ascending: sortAscending)
                ))
            }
            return groups
        case .byDate:
            // Day buckets run newest-day-first (or oldest-first when the
            // user asked for ascending) regardless of the column sort;
            // rows inside each day still respect the chosen column.
            let byDay = sorted(rows, by: .date, ascending: sortAscending)
            var groups: [HistoryGroup] = []
            for row in byDay {
                let key = Self.dayKeyFormatter.string(from: row.item.performedOn)
                if groups.last?.id == key { groups[groups.count - 1].rows.append(row) }
                else {
                    groups.append(HistoryGroup(
                        id: key, title: UserCopy.dayTitle(row.item.performedOn), rows: [row]
                    ))
                }
            }
            return groups.map { group in
                HistoryGroup(
                    id: group.id, title: group.title,
                    rows: sorted(group.rows, by: sortColumn, ascending: sortAscending)
                )
            }
        }
    }

    var filtersActive: Bool {
        !systemFilter.isEmpty || datePreset != .all || taskGroupFilter != nil
            || !searchText.trimmed.isEmpty
    }

    func clearFilters() {
        systemFilter = []
        datePreset = .all
        taskGroupFilter = nil
        searchText = ""
    }

    /// Category groups present on this vessel's rows (filter options).
    var availableTaskGroups: [String] {
        let groups = Set(historyRows.compactMap(\.taskGroup))
        return groups.sorted()
    }

    private func applyFilters(to rows: [HistoryRow]) -> [HistoryRow] {
        var result = rows
        if !systemFilter.isEmpty {
            // SchemaV8: the ticked systems match ANY association — a
            // Port+Starboard row is found by either engine.
            result = result.filter { row in
                row.item.associatedSystemIds.contains(where: systemFilter.contains)
            }
        }
        if let lower = dateLowerBound() {
            result = result.filter { $0.item.performedOn >= lower }
        }
        if let group = taskGroupFilter {
            result = result.filter { $0.taskGroup == group }
        }
        let needle = searchText.trimmed.lowercased()
        if !needle.isEmpty {
            // FR-4 search covers the description AND the part number.
            result = result.filter { row in
                row.item.description.lowercased().contains(needle)
                    || (row.item.partNumber?.lowercased().contains(needle) ?? false)
            }
        }
        return result
    }

    private func dateLowerBound() -> Date? {
        guard datePreset != .all else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let today = calendar.startOfDay(for: now())
        switch datePreset {
        case .ninetyDays: return calendar.date(byAdding: .day, value: -90, to: today)
        case .oneYear: return calendar.date(byAdding: .year, value: -1, to: today)
        case .all: return nil
        }
    }

    /// Sort key nils always sink to the bottom, whichever way you sort —
    /// "no cost printed" rows should never masquerade as the cheapest.
    private func sorted(
        _ rows: [HistoryRow], by sortColumn: HistorySortColumn, ascending sortAscending: Bool
    ) -> [HistoryRow] {
        func order<T: Comparable>(
            _ lhs: HistoryRow, _ rhs: HistoryRow, via key: (HistoryRow) -> T?
        ) -> ComparisonResult {
            switch (key(lhs), key(rhs)) {
            case (nil, .some): return .orderedDescending
            case (.some, nil): return .orderedAscending
            case let (l?, r?) where l != r:
                return ((l < r) == sortAscending) ? .orderedAscending : .orderedDescending
            default: return .orderedSame
            }
        }
        func tieBreak(_ a: HistoryRow, _ b: HistoryRow) -> ComparisonResult {
            let byDescription = a.item.description.compare(b.item.description)
            return byDescription == .orderedSame
                ? a.id.uuidString.compare(b.id.uuidString)
                : byDescription
        }
        switch sortColumn {
        case .date:
            return rows.sorted { a, b in
                if a.item.performedOn == b.item.performedOn { return tieBreak(a, b) == .orderedAscending }
                let earlier = a.item.performedOn < b.item.performedOn
                return sortAscending ? earlier : !earlier
            }
        case .system:
            return rows.sorted { a, b in
                let c = order(a, b, via: \.systemName)
                return c == .orderedSame ? tieBreak(a, b) == .orderedAscending : c == .orderedAscending
            }
        case .description:
            return rows.sorted { a, b in
                let c = a.item.description.localizedStandardCompare(b.item.description)
                if c == .orderedSame { return tieBreak(a, b) == .orderedAscending }
                return sortAscending ? c == .orderedAscending : c == .orderedDescending
            }
        case .part:
            return rows.sorted { a, b in
                let c = order(a, b, via: { HistoryInputs.optionalText($0.item.partNumber ?? "") })
                return c == .orderedSame ? tieBreak(a, b) == .orderedAscending : c == .orderedAscending
            }
        case .task:
            return rows.sorted { a, b in
                let c = order(a, b, via: \.taskLabel)
                return c == .orderedSame ? tieBreak(a, b) == .orderedAscending : c == .orderedAscending
            }
        case .cost:
            return rows.sorted { a, b in
                let c = order(a, b, via: { $0.item.lineCost })
                return c == .orderedSame ? tieBreak(a, b) == .orderedAscending : c == .orderedAscending
            }
        case .hours:
            return rows.sorted { a, b in
                let c = order(a, b, via: \.hoursAtService)
                return c == .orderedSame ? tieBreak(a, b) == .orderedAscending : c == .orderedAscending
            }
        }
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
            loadError = UserCopy.historyLoadFailed
        }
    }

    func selectVessel(_ id: UUID?) {
        selectedVesselID = id
        systemFilter = []
    }

    /// Refetch the selected vessel's rows + stats. Cheap enough to run
    /// after every edit; filters/sort/group survive it.
    func reload() async {
        guard let vesselID = selectedVesselID else {
            boatSystems = []
            allRows = []
            totalSpend = 0
            return
        }
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            boatSystems = try await systems.list(vesselID: vesselID)
            knownCodes = try await taskCodes.list()
            let items = try await workItems.list(
                WorkItemQuery(vesselId: vesselID, includeNonMaintenance: true)
            )
            let docs = try await documents.list(vesselID: vesselID)
            var hoursBySystem: [UUID: [HourEntry]] = [:]
            for system in boatSystems {
                hoursBySystem[system.id] = try await hours.timeline(
                    vesselID: vesselID, systemID: system.id
                )
            }
            // totalCost is maintenance-only as shipped (WI-010/L2) — pass
            // through untouched, no extra filtering on top.
            totalSpend = try await workItems.totalCost(vesselID: vesselID)
            let systemNames = Dictionary(
                uniqueKeysWithValues: boatSystems.map { ($0.id, $0.name) }
            )
            let codeIndex = Dictionary(
                uniqueKeysWithValues: knownCodes.map { ($0.code, $0) }
            )
            let docNames = Dictionary(
                uniqueKeysWithValues: docs.map { ($0.id, $0.filename) }
            )
            allRows = items.compactMap { item in
                guard item.state != .rejected else { return nil }
                let resolvedHours: Double?
                if let systemID = item.systemId {
                    resolvedHours = HoursResolver.hours(
                        at: item.performedOn, systemId: systemID,
                        entries: hoursBySystem[systemID] ?? []
                    )
                } else {
                    resolvedHours = nil
                }
                // SchemaV8: the System column shows every associated
                // name, main first — "Port, Starboard".
                let names = item.associatedSystemIds.compactMap { systemNames[$0] }
                return HistoryRow(
                    item: item,
                    systemName: names.isEmpty ? nil : names.joined(separator: ", "),
                    taskLabel: item.taskCode.flatMap { codeIndex[$0]?.label },
                    taskGroup: item.taskCode.flatMap { codeIndex[$0]?.group },
                    documentName: item.documentId.flatMap { docNames[$0] },
                    hoursAtService: resolvedHours
                )
            }
        } catch {
            loadError = UserCopy.historyLoadFailed
        }
    }

    // MARK: - Manual entry ("+ Add work done" — the trust feature)

    /// WI-013: set by AppContainer — matcher pass after a manual work
    /// line lands in history. Optional (tests run without it).
    var onWorkLogged: ((WorkItem) async -> Void)?

    /// Creates `source = manual, state = confirmed` (a user entry is
    /// truth, FR-4) plus the optional inline hour reading (confirmed —
    /// manual readings need no second gate; FR-5's gate covers *proposed*
    /// readings). The new row shows immediately with its hours-at-service
    /// computed against the fresh reading.
    @discardableResult
    func addWork(_ draft: ManualWorkDraft) async -> Bool {
        guard let vesselID = selectedVesselID, let systemID = draft.systemID,
              draft.isValid
        else { return false }
        let day = Self.utcDay(of: draft.performedOn)
        let qty = HistoryInputs.number(draft.qtyText)
        let unit = HistoryInputs.money(draft.unitCostText)
        let line = HistoryInputs.resolvedLineCost(
            unit: unit, qty: qty, explicitLine: HistoryInputs.money(draft.lineCostText)
        )
        let item = WorkItem(
            vesselId: vesselID,
            systemId: systemID,
            additionalSystemIds: draft.additionalSystemIDs,
            performedOn: day,
            description: draft.trimmedDescription,
            partNumber: HistoryInputs.optionalText(draft.partNumber),
            qty: qty,
            unitCost: unit,
            lineCost: line,
            taskCode: draft.taskCode,
            state: .confirmed,
            isMaintenance: true,
            source: .manual
        )
        do {
            try await workItems.insert(item)
            if let reading = HistoryInputs.number(draft.hoursText) {
                try await hours.insert(HourEntry(
                    vesselId: vesselID, systemId: systemID, hours: reading,
                    recordedOn: day, source: .manual, confirmed: true
                ))
            }
            await onWorkLogged?(item)   // WI-013 matcher pass (best-effort)
            await reload()
            actionNote = UserCopy.workLogged(item.description)
            return true
        } catch {
            actionNote = UserCopy.historySaveFailed
            return false
        }
    }

    // MARK: - Detail edits (first-class truth, provenance retained)

    /// Saves a full-field edit. `updated_at` moves to now; `created_at`
    /// and `provenance` are kept exactly as they were (the AI's guess is
    /// a draft; this edit is the truth sitting on top of it).
    @discardableResult
    func saveEdit(of original: WorkItem, _ edit: WorkItemEdit) async -> Bool {
        guard edit.isValid else { return false }
        var updated = original
        let qty = HistoryInputs.number(edit.qtyText)
        let unit = HistoryInputs.money(edit.unitCostText)
        updated.systemId = edit.systemID
        updated.additionalSystemIds = edit.additionalSystemIDs
        updated.performedOn = Self.utcDay(of: edit.performedOn)
        updated.description = edit.trimmedDescription
        updated.partNumber = HistoryInputs.optionalText(edit.partNumber)
        updated.qty = qty
        updated.unitCost = unit
        updated.lineCost = HistoryInputs.resolvedLineCost(
            unit: unit, qty: qty, explicitLine: HistoryInputs.money(edit.lineCostText)
        )
        updated.taskCode = edit.taskCode
        updated.updatedAt = Date()
        do {
            let saved = try await workItems.update(updated)
            await reload()   // re-looks-up hours-at-service for date/system edits (FR-5)
            actionNote = saved ? UserCopy.editSaved() : UserCopy.historySaveFailed
            return saved
        } catch {
            actionNote = UserCopy.historySaveFailed
            return false
        }
    }

    /// Reclassify a logged row as bookkeeping (L6). The one transition
    /// every state legally allows, routed through the Lifecycle guard.
    @discardableResult
    func markAsBookkeeping(_ item: WorkItem) async -> Bool {
        guard Lifecycle.canTransition(item.state, to: .excludedBookkeeping) else {
            actionNote = UserCopy.transitionNotPossible
            return false
        }
        var updated = item
        updated.state = .excludedBookkeeping
        updated.isMaintenance = false
        updated.updatedAt = Date()
        do {
            let saved = try await workItems.update(updated)
            await reload()
            actionNote = saved ? UserCopy.movedToNotCounted(item.description) : UserCopy.historySaveFailed
            return saved
        } catch {
            actionNote = UserCopy.historySaveFailed
            return false
        }
    }

    // MARK: - Delete with undo

    func delete(_ item: WorkItem) async {
        undoStack.append(item)
        lastDeleted = item
        do {
            _ = try await workItems.delete(id: item.id)
            await reload()
            actionNote = UserCopy.workDeleted(item.description)
        } catch {
            undoStack.removeLast()
            lastDeleted = undoStack.last
            actionNote = UserCopy.historySaveFailed
        }
    }

    @discardableResult
    func undoDelete() async -> Bool {
        guard let item = undoStack.popLast() else { return false }
        lastDeleted = undoStack.last
        do {
            try await workItems.insert(item)   // same id + provenance, untouched
            await reload()
            actionNote = UserCopy.workRestored(item.description)
            return true
        } catch {
            actionNote = UserCopy.historySaveFailed
            return false
        }
    }

    // MARK: - Document click-through & provenance

    /// Opens the stored document (card choice: stored-path open — the
    /// copy lives inside our container, no security-scoped dance needed).
    func documentURL(for row: HistoryRow) async -> URL? {
        guard let documentID = row.item.documentId,
              let doc = try? await documents.fetch(id: documentID)
        else { return nil }
        // url(for:) is nonisolated path resolution — no actor hop.
        let url = documentStore.url(for: doc.storedPath)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func whatKeelogRead(for row: HistoryRow) async -> WhatKeelogRead {
        let provenance = row.item.provenance
        guard row.item.source != .manual,
              provenance?.documentId != nil || row.item.documentId != nil
        else {
            return WhatKeelogRead(
                headline: UserCopy.readByYou(row.item.createdAt),
                quote: nil, page: nil, documentName: nil
            )
        }
        let documentID = provenance?.documentId ?? row.item.documentId
        var doc: VesselDocument?
        if let documentID { doc = try? await documents.fetch(id: documentID) }
        var vendor: String?
        if let doc { vendor = try? await invoices.fetch(documentId: doc.id)?.vendor }
        let who = doc.map { d in
            vendor.map { "\(d.filename) — \($0)" } ?? d.filename
        } ?? "a saved document"
        return WhatKeelogRead(
            headline: UserCopy.readFromDocument(who: who, page: provenance?.page),
            quote: provenance?.quote,
            page: provenance?.page,
            documentName: doc?.filename
        )
    }

    // MARK: - Task categories (L10: codes enter only through user acceptance)

    /// "Add category" from the manual-entry sheet — user-created, so it
    /// goes straight in (`builtin == false`), same as the review pane's
    /// acceptance path. Returns the stored code, nil when invalid.
    @discardableResult
    func addCategory(label: String, code: String) async -> String? {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = TaskTaxonomy.normalizedCode(
            code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? label : code
        )
        guard TaskTaxonomy.isValidCode(normalized), !trimmedLabel.isEmpty else {
            actionNote = UserCopy.categoryRejected
            return nil
        }
        do {
            try await taskCodes.upsert(
                TaskCode(code: normalized, label: trimmedLabel, group: nil, builtin: false)
            )
            knownCodes = try await taskCodes.list()
            return normalized
        } catch {
            actionNote = UserCopy.historySaveFailed
            return nil
        }
    }

    // MARK: - Dates

    /// A picked calendar day anchored to UTC midnight, so `KeelogDate`
    /// stores exactly the day the user tapped regardless of time zone.
    static func utcDay(of date: Date, local: Calendar = .current) -> Date {
        let parts = local.dateComponents([.year, .month, .day], from: date)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .current
        return utc.date(from: DateComponents(
            year: parts.year, month: parts.month, day: parts.day
        )) ?? date
    }

    /// Fast `YYYY-MM-DD` (UTC) key for the day-bucket grouping — same
    /// output as `KeelogDate.formatDay`, formatter cached because a
    /// 10k-row pass builds one key per row per interaction.
    static let dayKeyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    /// The DatePicker-facing form of a stored UTC day: local noon of
    /// that calendar day, so the picker shows (and a no-op edit
    /// re-commits) exactly the day the row stores, any timezone.
    static func localDay(_ storedDay: Date, local: Calendar = .current) -> Date {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .current
        let parts = utc.dateComponents([.year, .month, .day], from: storedDay)
        var dayCalendar = Calendar(identifier: .gregorian)
        dayCalendar.timeZone = local.timeZone
        guard let midnight = dayCalendar.date(from: DateComponents(
            year: parts.year, month: parts.month, day: parts.day
        )) else { return storedDay }
        return dayCalendar.date(byAdding: .hour, value: 12, to: midnight) ?? midnight
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
