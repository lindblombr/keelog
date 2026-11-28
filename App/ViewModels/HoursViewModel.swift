import Foundation
import KeelogDomain
import KeelogPersistence
import Observation

/// View-model behind the Hours view (WI-009, design FR-5): the hour-meter
/// log of one vessel grouped by system — manual add/edit/delete, the
/// plausibility gate for lower-than-previous readings, and the
/// Confirm/Dismiss surface for unconfirmed extracted proposals (WI-008's
/// `hour_entries` rows, `confirmed = 0`).
///
/// Nothing hour-based is denormalized: `HistoryViewModel` re-resolves
/// hours-at-service through `KeelogDomain.HoursResolver` on every reload,
/// and every mutation here calls `onHoursChanged` so the History view
/// recomputes at the view-model level (FR-5 "re-lookup happens when
/// hours or dates are edited").
///
/// Dates follow the WI-011 contract (`HistoryViewModel.utcDay/localDay`):
/// the DatePicker hands back local noon of the tapped calendar day, the
/// VM stores exactly that UTC day.
@MainActor
@Observable
final class HoursViewModel {
    private let hours: HourRepo
    private let systems: SystemRepo
    private let vessels: VesselRepo
    private let settings: SettingsRepo
    /// SchemaV2 link resolution: proposals batch by `hour_entries.document_id`
    /// and the batch label is that document's stored filename — never a
    /// parse of the provenance note text.
    private let documents: DocumentRepo
    /// Clock seam (architecture §16) for the default reading date.
    private let now: @Sendable () -> Date

    /// Wired by `AppContainer` to `HistoryViewModel.reload` — the only
    /// way hour edits reach the history's "≈N h at service" column.
    var onHoursChanged: (() async -> Void)?

    // MARK: - Loaded state

    private(set) var vesselsList: [Vessel] = []
    private(set) var boatSystems: [SystemNode] = []
    /// Every `hour_entries` row of the selected vessel (all systems).
    private(set) var allEntries: [HourEntry] = []
    /// Stored filenames per document of the selected vessel (batch labels).
    private(set) var documentNames: [UUID: String] = [:]
    private(set) var isLoading = false
    var loadError: String?
    var actionNote: String?

    var selectedVesselID: UUID?

    // MARK: - Controls

    var systemFilter: Set<UUID> = []
    /// Usability wave one-shot: another surface (a noHourData status
    /// row's "Add meter reading…") asks Hours to filter to this system
    /// and open the add sheet with it chosen. HoursView consumes it.
    var pendingAddSystemID: UUID?
    var searchText = ""
    var sortColumn: HourSortColumn = .date
    var sortAscending = false

    init(
        hours: HourRepo,
        systems: SystemRepo,
        vessels: VesselRepo,
        settings: SettingsRepo,
        documents: DocumentRepo,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.hours = hours
        self.systems = systems
        self.vessels = vessels
        self.settings = settings
        self.documents = documents
        self.now = now
    }

    var hasVessels: Bool { !vesselsList.isEmpty }

    /// The date the add sheet pre-fills: today (the VM keeps the clock
    /// seam so tests pin it).
    var today: Date { now() }

    // MARK: - Loading

    func load() async {
        do {
            vesselsList = try await vessels.list()
            if selectedVesselID == nil {
                selectedVesselID = try await settings.currentVesselId() ?? vesselsList.first?.id
            }
            await reload()
        } catch {
            loadError = UserCopy.hoursLoadFailed
        }
    }

    func selectVessel(_ id: UUID?) {
        selectedVesselID = id
        systemFilter = []
    }

    /// Refetch systems + every hour row of the selected vessel. Cheap at
    /// v1 scale; controls survive it.
    func reload() async {
        guard let vesselID = selectedVesselID else {
            boatSystems = []
            allEntries = []
            return
        }
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            boatSystems = try await systems.list(vesselID: vesselID)
            documentNames = Dictionary(
                uniqueKeysWithValues: try await documents.list(vesselID: vesselID).map { ($0.id, $0.filename) }
            )
            var entries: [HourEntry] = []
            for system in boatSystems {
                entries += try await hours.timeline(vesselID: vesselID, systemID: system.id)
            }
            allEntries = entries
        } catch {
            loadError = UserCopy.hoursLoadFailed
        }
    }

    // MARK: - Sections (table content)

    /// Proposal rows never appear in the table — they live in the amber
    /// proposals strip until confirmed, and stay inert for every
    /// hours computation until then (FR-5 AC).
    var confirmedRows: [HourRow] {
        allEntries.filter(\.confirmed).compactMap(hourRow(for:))
    }

    var proposals: [HourEntry] {
        allEntries.filter { !$0.confirmed }
            .sorted {
                if $0.recordedOn != $1.recordedOn { return $0.recordedOn > $1.recordedOn }
                return $0.id.uuidString < $1.id.uuidString
            }
    }

    /// Proposals bucketed per SOURCE DOCUMENT LINK (SchemaV2
    /// `hour_entries.document_id` — resolved through `DocumentRepo`, never
    /// by parsing the note text) so each batch button names its invoice.
    /// Rows with no link (manual/legacy proposals) land in one "direct"
    /// bucket.
    var proposalGroups: [HourProposalGroup] {
        var groups: [String: HourProposalGroup] = [:]
        var order: [String] = []
        for entry in proposals {
            let key = entry.documentId.map { "doc:\($0.uuidString)" } ?? "direct"
            if groups[key] == nil {
                groups[key] = HourProposalGroup(
                    id: key,
                    sourceName: entry.documentId.flatMap { documentNames[$0] },
                    entries: []
                )
                order.append(key)
            }
            groups[key]?.entries.append(entry)
        }
        return order.compactMap { groups[$0] }
    }

    /// The table sections: one per system (filtered + searched), rows in
    /// the chosen order. Systems with no matching rows are omitted.
    var sections: [HourSystemSection] {
        let needle = searchText.trimmed.lowercased()
        var result: [HourSystemSection] = []
        for system in orderedSystems {
            if !systemFilter.isEmpty, !systemFilter.contains(system.id) { continue }
            var rows = confirmedRows.filter { $0.entry.systemId == system.id }
            if !needle.isEmpty {
                // FR-5 "sort/search by system": the needle matches the
                // system name as well as the reading and the note.
                let systemMatches = system.name.lowercased().contains(needle)
                rows = rows.filter { row in
                    systemMatches
                        || (row.entry.note?.lowercased().contains(needle) ?? false)
                        || Self.hoursText(row.entry.hours).lowercased().contains(needle)
                }
            }
            if rows.isEmpty { continue }
            result.append(HourSystemSection(
                id: system.id, title: system.name, rows: sorted(rows)
            ))
        }
        return result
    }

    var filtersActive: Bool { !systemFilter.isEmpty || !searchText.trimmed.isEmpty }

    func clearFilters() {
        systemFilter = []
        searchText = ""
    }

    private var orderedSystems: [SystemNode] {
        // "Sort by system": the sections themselves follow name order
        // when the table is sorted on the reading column, keeping the
        // system grouping coherent with what's on screen.
        boatSystems.sorted { a, b in
            a.sort != b.sort ? a.sort < b.sort : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private func sorted(_ rows: [HourRow]) -> [HourRow] {
        rows.sorted { a, b in
            let ordered: Bool
            switch sortColumn {
            case .date:
                if a.entry.recordedOn == b.entry.recordedOn, a.entry.hours == b.entry.hours {
                    return a.id.uuidString < b.id.uuidString
                }
                ordered = a.entry.recordedOn < b.entry.recordedOn
                    || (a.entry.recordedOn == b.entry.recordedOn && a.entry.hours < b.entry.hours)
            case .reading:
                if a.entry.hours == b.entry.hours {
                    return a.id.uuidString < b.id.uuidString
                }
                ordered = a.entry.hours < b.entry.hours
            }
            return sortAscending ? ordered : !ordered
        }
    }

    private func hourRow(for entry: HourEntry) -> HourRow? {
        guard let system = boatSystems.first(where: { $0.id == entry.systemId }) else {
            return nil
        }
        return HourRow(entry: entry, systemName: system.name)
    }

    // MARK: - Vessel home (latest reading per system, FR-5)

    /// Latest **confirmed** reading per system (same winner rule as
    /// `HoursResolver`: latest date, same-day tie to the larger meter
    /// value). Systems with no confirmed reading stay in the list with a
    /// nil entry — "no readings yet", never 0.
    var latestPerSystem: [LatestSystemReading] {
        orderedSystems.map { system in
            let confirmed = allEntries.filter { $0.confirmed && $0.systemId == system.id }
            return LatestSystemReading(system: system, entry: Self.winner(confirmed))
        }
    }

    // MARK: - Plausibility (the "never silently accept" gate)

    /// Compare a candidate reading against the last confirmed reading for
    /// the same system at-or-before `recordedOn`. `excluding` skips the
    /// entry being edited so an edit never argues with itself.
    static func plausibility(
        hours: Double,
        recordedOn: Date,
        systemID: UUID,
        entries: [HourEntry],
        excluding entryID: UUID? = nil
    ) -> HourPlausibility {
        let candidates = entries.filter {
            $0.confirmed && $0.systemId == systemID && $0.recordedOn <= recordedOn
                && $0.id != entryID
        }
        guard let previous = winner(candidates) else { return .noPreviousReading }
        if hours > previous.hours { return .higher }
        if hours == previous.hours {
            return .sameAsPrevious(previousHours: previous.hours, previousDate: previous.recordedOn)
        }
        return .lowerThanPrevious(previousHours: previous.hours, previousDate: previous.recordedOn)
    }

    /// Same winner rule as `HoursResolver.hours(at:systemId:entries:)`:
    /// latest date wins; a same-date tie goes to the larger reading.
    static func winner(_ entries: [HourEntry]) -> HourEntry? {
        var best: HourEntry?
        for entry in entries {
            guard let current = best else { best = entry; continue }
            if entry.recordedOn > current.recordedOn
                || (entry.recordedOn == current.recordedOn && entry.hours > current.hours) {
                best = entry
            }
        }
        return best
    }

    func plausibility(
        hours: Double, systemID: UUID, recordedOn: Date, excluding entryID: UUID? = nil
    ) -> HourPlausibility {
        Self.plausibility(
            hours: hours, recordedOn: recordedOn, systemID: systemID,
            entries: allEntries, excluding: entryID
        )
    }

    // MARK: - Manual add (the plausibility-gated path)

    /// "+ Add reading". A lower-than-previous reading is **not** written:
    /// the sheet must ask the meter-reset question first, and only
    /// `confirmAsReset` (or a corrected draft) lands the row.
    func requestAdd(_ draft: HourDraft) async -> HourSaveOutcome {
        guard let systemID = draft.systemID, let value = draft.hoursValue, value >= 0,
              selectedVesselID != nil
        else { return .rejected }
        let verdict = plausibility(hours: value, systemID: systemID, recordedOn: Self.utcDay(of: draft.recordedOn))
        if verdict.requiresDecision { return .needsDecision(verdict) }
        return await insert(draft, asReset: false)
    }

    /// "Yes, reset" — the card's exact remedy: `note = "meter
    /// replaced/reset"` and confirmed (the user just affirmed it).
    func requestAddAsReset(_ draft: HourDraft) async -> HourSaveOutcome {
        guard draft.isValid, selectedVesselID != nil else { return .rejected }
        return await insert(draft, asReset: true)
    }

    private func insert(_ draft: HourDraft, asReset: Bool) async -> HourSaveOutcome {
        guard let vesselID = selectedVesselID, let systemID = draft.systemID,
              let value = draft.hoursValue
        else { return .rejected }
        let entry = HourEntry(
            vesselId: vesselID,
            systemId: systemID,
            hours: value,
            recordedOn: Self.utcDay(of: draft.recordedOn),
            source: .manual,
            // Reset takes the card's literal note verbatim; otherwise
            // whatever the owner typed (nil when blank).
            note: asReset ? UserCopy.meterResetNote : draft.trimmedNote,
            // A reading *you* typed is truth (FR-5's confirmation gate
            // covers *proposed* readings only) — same contract as the
            // History sheet's inline reading.
            confirmed: true
        )
        do {
            try await hours.insert(entry)
            await afterChange()
            actionNote = UserCopy.readingLogged(
                Self.hoursText(value), systemName(for: systemID) ?? "the meter"
            )
            return .saved
        } catch {
            actionNote = UserCopy.hoursSaveFailed
            return .rejected
        }
    }

    // MARK: - Edit / delete

    /// Save an edit to an existing row. Same gate as add, with the row's
    /// own previous value excluded from the comparison. The row is
    /// re-fetched first so a stale sheet never clobbers state that moved
    /// underneath it (e.g. a confirmation that landed from Review).
    func requestSave(
        of original: HourEntry, _ edit: HourDraft, asReset: Bool = false
    ) async -> HourSaveOutcome {
        guard let systemID = edit.systemID, let value = edit.hoursValue, value >= 0 else {
            return .rejected
        }
        let current = (try? await hours.fetch(id: original.id)) ?? original
        if !asReset {
            let verdict = plausibility(
                hours: value, systemID: systemID,
                recordedOn: Self.utcDay(of: edit.recordedOn), excluding: original.id
            )
            if verdict.requiresDecision { return .needsDecision(verdict) }
        }
        var updated = current
        updated.systemId = systemID
        updated.hours = value
        updated.recordedOn = Self.utcDay(of: edit.recordedOn)
        updated.note = asReset ? UserCopy.meterResetNote : edit.trimmedNote
        do {
            let saved = try await hours.update(updated)
            await afterChange()
            actionNote = saved ? UserCopy.hoursEditSaved() : UserCopy.hoursSaveFailed
            return saved ? .saved : .rejected
        } catch {
            actionNote = UserCopy.hoursSaveFailed
            return .rejected
        }
    }

    func delete(_ entry: HourEntry) async {
        do {
            _ = try await hours.delete(id: entry.id)
            await afterChange()
            actionNote = UserCopy.readingDeleted(
                Self.hoursText(entry.hours), systemName(for: entry.systemId) ?? "the meter"
            )
        } catch {
            actionNote = UserCopy.hoursSaveFailed
        }
    }

    // MARK: - Extracted proposals (Confirm / Dismiss, L7)

    /// Confirm one proposal — the only path that makes an extracted
    /// reading count (FR-5 gate; persistence through `HourRepo`).
    func confirm(_ entry: HourEntry) async {
        do {
            _ = try await hours.setConfirmed(id: entry.id, confirmed: true)
            await afterChange()
            actionNote = UserCopy.readingConfirmed(
                Self.hoursText(entry.hours), systemName(for: entry.systemId) ?? "the meter"
            )
        } catch {
            actionNote = UserCopy.hoursSaveFailed
        }
    }

    /// Dismiss one proposal. `hour_entries` has no lifecycle column, so
    /// dismissal = removing the row (a dismissed *proposal* was never a
    /// fact about the meter; if you meant to keep it, Confirm then Edit).
    func dismiss(_ entry: HourEntry) async {
        do {
            _ = try await hours.delete(id: entry.id)
            await afterChange()
            actionNote = UserCopy.proposalDismissed(
                Self.hoursText(entry.hours), systemName(for: entry.systemId) ?? "the meter"
            )
        } catch {
            actionNote = UserCopy.hoursSaveFailed
        }
    }

    /// Batch: "Confirm 3 new readings from Invoice 9396".
    func confirmGroup(_ group: HourProposalGroup) async {
        for entry in group.entries {
            _ = try? await hours.setConfirmed(id: entry.id, confirmed: true)
        }
        await afterChange()
        actionNote = UserCopy.readingsConfirmed(group.entries.count)
    }

    func confirmAllProposals() async {
        let entries = proposals
        for entry in entries {
            _ = try? await hours.setConfirmed(id: entry.id, confirmed: true)
        }
        await afterChange()
        if !entries.isEmpty { actionNote = UserCopy.readingsConfirmed(entries.count) }
    }

    // MARK: - Helpers

    private func afterChange() async {
        await reload()
        await onHoursChanged?()
    }

    func systemName(for id: UUID) -> String? {
        boatSystems.first { $0.id == id }?.name
    }

    func entry(id: UUID) -> HourEntry? {
        allEntries.first { $0.id == id }
    }

    /// The provenance quote the card wants under each proposal. WI-008
    /// stores it as the row note ("From page 4 of Invoice 9396.pdf").
    func provenanceQuote(for entry: HourEntry) -> String? {
        entry.note
    }

    /// Whole readings drop the decimal ("412"); tenths keep one ("412.3").
    static func hoursText(_ hours: Double) -> String {
        hours == hours.rounded() ? String(Int(hours)) : String(format: "%.1f", hours)
    }

    /// "YYYY-MM-DD" (UTC) for display/tests — same formatter the day
    /// buckets use (WI-011 contract).
    @MainActor static func dayKeyString(_ date: Date) -> String {
        HistoryViewModel.dayKeyFormatter.string(from: date)
    }

    /// UTC-day contract lives in one place (WI-011); hours follow it.
    static func utcDay(of date: Date) -> Date {
        HistoryViewModel.utcDay(of: date)
    }

    static func localDay(_ storedDay: Date) -> Date {
        HistoryViewModel.localDay(storedDay)
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
