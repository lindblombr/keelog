import Foundation
import Observation

import KeelogDomain
import KeelogPersistence

/// WI-013: the Maintenance Status board. This view-model is deliberately
/// THIN arithmetic-wise: every date, interval and hour projection comes
/// from the pure `Scheduler` with an injected clock — this layer only
/// loads the board, buckets it for display, and writes the user's
/// explicit decisions (record done / snooze / disable / edit / confirm).
@MainActor
@Observable
final class StatusViewModel {
    /// One schedule row with everything the card renders.
    struct Row: Identifiable, Sendable {
        let item: MaintenanceItem
        let status: ItemStatus
        /// Newest CONFIRMED work↔schedule link's work item ("last done").
        let lastDoneWork: WorkItem?
        let lastDoneSourceDocument: VesselDocument?
        /// Unconfirmed suggestion cards for this item ("Is this the same job?").
        let suggestions: [WorkMatch]
        /// `suggestions` id → the logged-work description the card names.
        let suggestionWork: [UUID: String]
        let systemName: String?

        var id: UUID { item.id }
    }

    enum Section: String, CaseIterable {
        case needsInput = "Needs your input"
        case overdue = "Overdue"
        case due = "Due now"
        case upcoming = "Coming up"
        case paused = "Paused"
    }

    // Storage (same shape as the other VMs: repos + clock seam).
    private let maintenance: MaintenanceRepo
    private let workItems: WorkItemRepo
    private let hours: HourRepo
    private let matches: MatchRepo
    private let systems: SystemRepo
    private let vessels: VesselRepo
    private let documents: DocumentRepo
    private let documentStore: DocumentStore
    private let settings: SettingsRepo
    let now: @Sendable () -> Date

    // Loaded board.
    var vesselsList: [Vessel] = []
    var selectedVesselID: UUID?
    var rows: [Row] = []
    var isLoading = false
    var actionNote: String?

    /// Sheet state (view drives presentation; the VM owns the decision).
    var recordingRow: Row?
    var editingRow: Row?

    init(
        maintenance: MaintenanceRepo,
        workItems: WorkItemRepo,
        hours: HourRepo,
        matches: MatchRepo,
        systems: SystemRepo,
        vessels: VesselRepo,
        documents: DocumentRepo,
        documentStore: DocumentStore,
        settings: SettingsRepo,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.maintenance = maintenance
        self.workItems = workItems
        self.hours = hours
        self.matches = matches
        self.systems = systems
        self.vessels = vessels
        self.documents = documents
        self.documentStore = documentStore
        self.settings = settings
        self.now = now
    }

    // MARK: - Loading + recompute

    var hasVessels: Bool { !vesselsList.isEmpty }

    func load() async {
        do {
            vesselsList = try await vessels.list()
            if selectedVesselID == nil {
                let stored = try await settings.currentVesselId()
                selectedVesselID = stored ?? vesselsList.first?.id
            }
            await reload()
        } catch {
            actionNote = UserCopy.historySaveFailed
        }
    }

    func selectVessel(_ id: UUID?) async {
        selectedVesselID = id
        if let id { try? await settings.setCurrentVesselId(id) }
        await reload()
    }

    /// Full re-read + Scheduler snapshot. Called after EVERY decision the
    /// user makes (the card's "immediate recompute" requirement).
    func reload() async {
        guard let vesselID = selectedVesselID else { rows = []; return }
        isLoading = true
        defer { isLoading = false }
        do {
            // The accepted plan: confirmed items, enabled AND disabled
            // (disabled rows render as Paused, they never vanish).
            let items = try await maintenance.list(
                vesselID: vesselID, state: .confirmed, enabledOnly: false
            )
            // Official history only (unconfirmed/estimates never anchor).
            let work = try await workItems.list(
                WorkItemQuery(vesselId: vesselID, state: .confirmed)
            )
            // Matches: per-item reads (≤ plan size; the perf test pins
            // the batch cost). The Scheduler itself ignores unconfirmed
            // rows for anchoring — suggestions ride along for display.
            var allMatches: [WorkMatch] = []
            for item in items {
                allMatches += try await matches.list(maintenanceItemID: item.id)
            }
            // Hour readings per touched system (Scheduler filters to
            // confirmed readings internally — design L5). SchemaV8:
            // EVERY associated system of a work row (a clubbed
            // Port+Starboard line measures against either meter).
            var systemIDs: Set<UUID> = []
            for item in items { if let s = item.systemId { systemIDs.insert(s) } }
            for w in work { for s in w.associatedSystemIds { systemIDs.insert(s) } }
            var allHours: [HourEntry] = []
            for s in systemIDs {
                allHours += try await hours.timeline(vesselID: vesselID, systemID: s)
            }

            let systemNames = Dictionary(
                (try await systems.list(vesselID: vesselID)).map { ($0.id, $0.name) },
                uniquingKeysWith: { first, _ in first }
            )
            let statuses = Scheduler.snapshot(
                items: items, matches: allMatches, work: work, hours: allHours, as: now()
            )
            let workByID = Dictionary(
                work.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
            )
            var docCache: [UUID: VesselDocument] = [:]

            var built: [Row] = []
            for status in statuses {
                guard let item = items.first(where: { $0.id == status.itemID }) else { continue }
                let itemMatches = allMatches.filter { $0.maintenanceItemId == item.id }
                // Last done = newest PERFORMED confirmed-linked work item.
                let confirmed = itemMatches.filter(\.confirmed)
                let lastDone = confirmed.compactMap { workByID[$0.workItemId] }
                    .max { $0.performedOn < $1.performedOn }
                var doc: VesselDocument?
                if let docID = confirmed
                    .compactMap({ workByID[$0.workItemId]?.documentId }).first {
                    if let cached = docCache[docID] { doc = cached }
                    else {
                        doc = try await documents.fetch(id: docID)
                        if let doc { docCache[docID] = doc }
                    }
                }
                let suggestions = itemMatches
                    .filter { !$0.confirmed }
                    .sorted { $0.score > $1.score }
                built.append(Row(
                    item: item, status: status,
                    lastDoneWork: lastDone, lastDoneSourceDocument: doc,
                    suggestions: suggestions,
                    suggestionWork: Dictionary(
                        suggestions.compactMap { m in
                            workByID[m.workItemId].map { (m.id, $0.description) }
                        },
                        uniquingKeysWith: { first, _ in first }
                    ),
                    systemName: item.systemId.flatMap { systemNames[$0] }
                ))
            }
            rows = built
        } catch {
            actionNote = UserCopy.historySaveFailed
        }
    }

    /// Sections in card order; Overdue newest-overdue first, Due by
    /// soonest, Upcoming by soonest due date.
    func sectioned() -> [(Section, [Row])] {
        // Day math on the DATE CONTRACT: scheduler due dates are UTC-day
        // midnights; `now` is reduced to its LOCAL calendar day (expressed
        // as a UTC midnight) so users west of UTC never lose a day.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let today = HistoryViewModel.utcDay(of: now())
        func days(_ row: Row) -> Int {
            guard let due = row.status.nextDue else { return .max }
            return calendar.dateComponents([.day], from: today, to: due).day ?? .max
        }
        let groups: [(Section, [Row])] = [
            (.needsInput, rows.filter { $0.status.status == .needsInput && !$0.status.snoozed }),
            (.overdue, rows.filter { $0.status.status == .overdue && !$0.status.snoozed }
                .sorted { days($0) < days($1) }),
            (.due, rows.filter { $0.status.status == .due && !$0.status.snoozed }
                .sorted { days($0) < days($1) }),
            (.upcoming, rows.filter { $0.status.status == .upcoming && !$0.status.snoozed }
                .sorted { days($0) < days($1) }),
            (.paused, rows.filter { $0.status.status == .disabled || $0.status.snoozed }),
        ]
        return groups.filter { !$0.1.isEmpty }
    }

    // MARK: - Record done (the card's round trip)

    /// Confirmed work item + optional CONFIRMED hour reading + auto-
    /// confirmed match, then immediate recompute. Manual entries are
    /// truth (FR-4/FR-5) — no second gate, and the match is confirmed
    /// because the USER recorded this very job against this very item.
    @discardableResult
    func recordDone(
        row: Row, performedOn: Date, hoursText: String
    ) async -> Bool {
        let day = HistoryViewModel.utcDay(of: performedOn)
        let item = row.item
        var partNumber: String?
        if let first = item.partNumbers?.first,
           !first.trimmingCharacters(in: .whitespaces).isEmpty {
            partNumber = first.trimmingCharacters(in: .whitespaces)
        }
        let work = WorkItem(
            vesselId: item.vesselId, systemId: item.systemId,
            performedOn: day, description: item.title, partNumber: partNumber,
            taskCode: item.taskCode, state: .confirmed, source: .manual
        )
        do {
            let stored = try await workItems.insert(work)
            if let reading = HistoryInputs.number(hoursText) {
                // A meter reading needs a system to hang on. If the
                // schedule row has none, the work line still lands —
                // the reading is refused with a clear note (never
                // silently dropped into the wrong system).
                guard let systemID = item.systemId else {
                    actionNote = "That job was logged, but the hour reading needs a system — set one in Edit schedule."
                    await reload()
                    return false
                }
                try await hours.insert(HourEntry(
                    vesselId: item.vesselId, systemId: systemID, hours: reading,
                    recordedOn: day, source: .manual, confirmed: true
                ))
            }
            // Auto-confirm through the ONLY door for this path
            // (Matcher.recordedDone → ConfirmedMatch; unconfirmed rows
            // for the same pair are replaced, never downgraded).
            let confirmedPair = Matcher.recordedDone(
                maintenanceItemID: item.id, workItemID: stored.id
            )
            try await matches.upsert(WorkMatch(
                id: confirmedPair.id, maintenanceItemId: confirmedPair.maintenanceItemId,
                workItemId: confirmedPair.workItemId,
                method: .user, score: confirmedPair.score, confirmed: true
            ))
            actionNote = UserCopy.workLogged(item.title)
            await reload()   // immediate recompute (card requirement)
            return true
        } catch {
            actionNote = UserCopy.historySaveFailed
            return false
        }
    }

    // MARK: - Snooze / Disable / Edit

    /// "Snooze 30 d" — day-granular suppression; never touches triggers.
    @discardableResult
    func snooze30(row: Row) async -> Bool {
        var updated = row.item
        let calendar = Calendar(identifier: .gregorian)
        guard let until = calendar.date(byAdding: .day, value: 30, to: HistoryViewModel.utcDay(of: now()))
        else { return false }
        updated.snoozedUntil = until
        guard (try? await maintenance.update(updated)) ?? false else {
            actionNote = UserCopy.historySaveFailed
            return false
        }
        await reload()
        return true
    }

    @discardableResult
    func setEnabled(row: Row, enabled: Bool) async -> Bool {
        var updated = row.item
        updated.enabled = enabled
        // Re-enabling also lifts any old snooze (the card's re-enable).
        if enabled { updated.snoozedUntil = nil }
        guard (try? await maintenance.update(updated)) ?? false else {
            actionNote = UserCopy.historySaveFailed
            return false
        }
        await reload()
        return true
    }

    /// Edit-schedule save (user-set triggers ⇒ basis becomes `.user`
    /// ONLY if the user changes a trigger; provenance doc/page badge is
    /// kept so the "Your manual, p.42" evidence stays truthful).
    @discardableResult
    func saveSchedule(
        row: Row, monthsText: String, hoursText: String, monthText: String, warnDaysText: String
    ) async -> Bool {
        var updated = row.item
        updated.intervalMonths = Self.number(monthsText).map { Int($0) }
        updated.intervalHours = Self.number(hoursText)
        updated.dueMonth = Self.number(monthText).map { Int($0) }.flatMap { (1...12).contains($0) ? $0 : nil }
        updated.warnDays = max(1, Int(Self.number(warnDaysText) ?? 30))
        let hasTrigger = updated.intervalMonths != nil || updated.intervalHours != nil
            || updated.dueMonth != nil
        if hasTrigger && updated.baselineDate == nil {
            // Explicit user establishment ("You set this"): the clock
            // starts now. Never done implicitly — only on this save.
            updated.baselineDate = HistoryViewModel.utcDay(of: now())
        }
        guard (try? await maintenance.update(updated)) ?? false else {
            actionNote = UserCopy.historySaveFailed
            return false
        }
        await reload()
        return true
    }

    // MARK: - Suggestion cards

    /// "Yes, same job" → confirmation flips ONLY through the repo's
    /// confirm door (the DB mirror of `Matcher.userConfirm` — a tap
    /// flips the flag; nothing else in the app writes confirmed rows
    /// except the other Matcher doors inside the pipeline).
    @discardableResult
    func confirmSuggestion(_ suggestion: WorkMatch) async -> Bool {
        guard (try? await matches.confirm(id: suggestion.id)) ?? false else {
            actionNote = UserCopy.historySaveFailed
            return false
        }
        await reload()
        return true
    }

    /// "No, different job" → suggestion disappears (re-derivable later;
    /// nothing about history changes).
    func dismissSuggestion(_ suggestion: WorkMatch) async {
        _ = try? await matches.delete(id: suggestion.id)
        await reload()
    }

    // MARK: - Formatting seams (view calls these; pure + tested)

    func dueText(for row: Row) -> String {
        StatusFormat.dueText(row.status, now: now())
    }

    func basisBadge(for row: Row) -> String {
        StatusFormat.basisBadge(row.item)
    }

    /// Opens-in-Place target for the evidence link (ADR-006: the store
    /// is content-addressed; the repo row carries the relative path).
    func documentURL(for doc: VesselDocument) -> URL {
        documentStore.url(for: doc.storedPath)
    }

    // MARK: - Helpers

    // MARK: - Actionable-state resolutions (usability wave)
    //
    // Standing rule (user): "Anything with an actionable state (Drafts
    // waiting for you, noHourData, failed, …) MUST have a button or
    // navigation item that takes the user to where it can be resolved."

    /// The latest CONFIRMED meter reading for a system as of `now` —
    /// same selection rule HoursResolver uses (recorded_on ≤ now, latest
    /// wins, same-day tie goes to the larger reading).
    private func latestConfirmedReading(systemID: UUID) async -> HourEntry? {
        guard let vesselID = selectedVesselID else { return nil }
        let cutoff = now()
        let entries = ((try? await hours.timeline(vesselID: vesselID, systemID: systemID)) ?? [])
            .filter { $0.confirmed && $0.recordedOn <= cutoff }
        return entries.max { lhs, rhs in
            if lhs.recordedOn != rhs.recordedOn { return lhs.recordedOn < rhs.recordedOn }
            if lhs.hours != rhs.hours { return lhs.hours < rhs.hours }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    /// The reading a noHourData row's "Start from current meter" button
    /// would use (nil = no confirmed reading for the item's system yet —
    /// the button then routes to Hours instead).
    func meterBaselineProposal(row: Row) async -> HourEntry? {
        guard let systemID = row.item.systemId else { return nil }
        return await latestConfirmedReading(systemID: systemID)
    }

    /// "Start from current meter": pins the item's hour count to the
    /// latest confirmed reading (`baseline_hours` + `baseline_date`),
    /// which gives the Scheduler a hours-bearing anchor — the noHourData
    /// state recomputes on the reload below. Honest note on every path.
    func setMeterBaseline(row: Row) async {
        guard let entry = await meterBaselineProposal(row: row) else {
            actionNote = UserCopy.statusMeterBaselineNoReading
            return
        }
        var item = row.item
        item.baselineHours = entry.hours
        item.baselineDate = entry.recordedOn
        do {
            _ = try await maintenance.update(item)
            actionNote = UserCopy.statusMeterBaselineDone(
                system: row.systemName ?? "that system",
                hours: Self.hoursText(entry.hours)
            )
            await reload()
        } catch {
            actionNote = UserCopy.historySaveFailed
        }
    }

    /// Delete the schedule item (the VIEW confirms first — nothing here
    /// runs without that tap). The repo drops the item↔log match links
    /// first; logged work and recorded hours are never touched.
    func deleteScheduleItem(row: Row) async {
        do {
            _ = try await maintenance.delete(id: row.item.id)
            actionNote = UserCopy.statusScheduleDeletedNotice
            await reload()
        } catch {
            actionNote = UserCopy.statusScheduleDeleteFailed(message: "\(error)")
        }
    }

    /// Plain hours text for copy ("412" / "412.5").
    static func hoursText(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    private static func number(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : Double(trimmed)
    }
}

/// Pure display strings for scheduler outcomes — the card's exact voice:
/// "overdue by 18 h", "due in 12 days", "92 h remaining". Hour-phrased
/// when the driving trigger is an hours trigger (or the overdue gap is
/// under two days); day-phrased otherwise.
enum StatusFormat: Sendable {
    static func dueText(_ status: ItemStatus, now: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let today = localDayUTC(now)
        switch status.status {
        case .disabled:
            return "Paused"
        case .needsInput:
            return status.needsInputReason ?? "No interval set yet — tell Keelog when it is due."
        case .overdue:
            guard let due = status.nextDue else { return "Overdue" }
            let hoursOver = now.timeIntervalSince(due) / 3600
            if isHourPhrased(status) || hoursOver < 48 {
                return "overdue by \(max(1, Int(hoursOver.rounded()))) h"
            }
            let days = calendar.dateComponents([.day], from: due, to: today).day ?? 0
            return "overdue by \(max(1, days)) day\(days == 1 ? "" : "s")"
        case .due:
            if isHourPhrased(status), let remaining = status.remainingHours {
                return "\(max(0, Int(remaining.rounded()))) h remaining — due now"
            }
            return "Due now"
        case .upcoming:
            if isHourPhrased(status), !status.projected, let remaining = status.remainingHours {
                return "\(max(0, Int(remaining.rounded()))) h remaining"
            }
            guard let due = status.nextDue else { return "Upcoming" }
            let days = calendar.dateComponents([.day], from: today, to: due).day ?? 0
            return "due in \(max(0, days)) day\(days == 1 ? "" : "s")"
        }
    }

    /// Local calendar day of `date`, expressed as a UTC midnight — the
    /// project date contract (keeps day math stable west/east of UTC).
    private static func localDayUTC(_ date: Date) -> Date {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = .autoupdatingCurrent
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let parts = local.dateComponents([.year, .month, .day], from: date)
        return utc.date(from: DateComponents(
            year: parts.year, month: parts.month, day: parts.day
        )) ?? date
    }

    /// The card's hour voice applies when the NARROWEST trigger is
    /// hours-based and not a date projection (a projected date is day
    /// news; the raw meter gap is hour news).
    private static func isHourPhrased(_ status: ItemStatus) -> Bool {
        switch status.nextDueSource {
        case .hoursCrossed, .hoursProjected: true
        case .months, .calendarMonth, .none: false
        }
    }

    static func basisBadge(_ item: MaintenanceItem) -> String {
        switch item.basis {
        case .user:
            return "You set this"
        case .manual:
            if let page = item.provenance?.page {
                return "Your manual, p.\(page)"
            }
            return "Your manual"
        case .web, .modelInferred:
            if let name = item.provenance?.sourceName,
               !name.trimmingCharacters(in: .whitespaces).isEmpty {
                return "Found online: \(name)"
            }
            return "Found online"
        }
    }
}
