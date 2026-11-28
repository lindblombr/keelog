import Foundation

// MARK: - Output types (architecture §8)

/// One maintenance item's computed position (architecture §8 snapshot row).
/// The App calls this the "status card" payload; naming avoids the SwiftUI
/// `StatusView` type the app target owns (documented deviation from the
/// §8 pseudocode's `[StatusView]`).
public struct ItemStatus: Sendable, Identifiable, Equatable {
    /// Which trigger produced `nextDue` (evidence for the UI + goldens).
    public enum DueSource: String, Codable, Sendable, CaseIterable {
        /// Hours already passed the due reading (overdue evidence date).
        case hoursCrossed
        /// Months trigger date.
        case months
        /// Annual calendar trigger date.
        case calendarMonth
        /// Hours trigger projected onto the calendar from measured usage.
        case hoursProjected
    }

    public let itemID: UUID
    public var id: UUID { itemID }
    public let status: ScheduleStatus
    /// `min(defined trigger dates)` (design §7); nil when no trigger
    /// produced a date (hours-remaining-only items).
    public let nextDue: Date?
    public let nextDueSource: DueSource?
    public let anchor: StatusAnchor?
    /// Per-trigger evaluation, in design §7 order (months, hours, calendar).
    public let triggers: [TriggerOutcome]
    /// Hours trigger: `dueHours − latestHours` (may be ≤ 0 once crossed).
    public let remainingHours: Double?
    /// Hours measured in the trailing-90-day window (projection evidence).
    public let usageHoursTrailing90d: Double?
    /// True when `nextDue` comes from a projection (not a hard date).
    public let projected: Bool
    /// True when at least one defined trigger could not be evaluated
    /// (design §8: never silently dropped).
    public let partial: Bool
    /// Stable machine reason when `status == .needsInput`
    /// (`noTriggers` | `noAnchor` | `noHourData`).
    public let needsInputReason: String?
    /// Effective warning window for this item (days).
    public let warnWindowDays: Int?
    /// The item carries a snooze that still covers `now`.
    public let snoozed: Bool

    public init(
        itemID: UUID, status: ScheduleStatus, nextDue: Date?,
        nextDueSource: DueSource?, anchor: StatusAnchor?, triggers: [TriggerOutcome],
        remainingHours: Double?, usageHoursTrailing90d: Double?, projected: Bool,
        partial: Bool, needsInputReason: String?, warnWindowDays: Int?, snoozed: Bool
    ) {
        self.itemID = itemID
        self.status = status
        self.nextDue = nextDue
        self.nextDueSource = nextDueSource
        self.anchor = anchor
        self.triggers = triggers
        self.remainingHours = remainingHours
        self.usageHoursTrailing90d = usageHoursTrailing90d
        self.projected = projected
        self.partial = partial
        self.needsInputReason = needsInputReason
        self.warnWindowDays = warnWindowDays
        self.snoozed = snoozed
    }
}

/// Computed anchor (design §7): newest confirmed match → baseline → none.
public struct StatusAnchor: Sendable, Equatable, Codable {
    public enum Source: String, Codable, Sendable {
        case confirmedMatch
        case baseline
    }

    public var source: Source
    public var date: Date?
    public var hours: Double?
    /// The confirmed work item this anchor came from (evidence link).
    public var workItemId: UUID?

    public init(source: Source, date: Date?, hours: Double?, workItemId: UUID?) {
        self.source = source
        self.date = date
        self.hours = hours
        self.workItemId = workItemId
    }
}

/// One trigger's evaluation (UI + golden evidence).
public struct TriggerOutcome: Sendable, Equatable, Codable {
    public enum Kind: String, Codable, Sendable {
        case months
        case hours
        case calendarMonth
    }

    public enum Resolution: String, Codable, Sendable {
        /// Produced a hard due date.
        case resolved
        /// Hours trigger projected onto a date from measured usage.
        case projected
        /// Hours trigger known but without a date ("N h remaining").
        case remaining
        /// Data missing — item flagged `partial` / `needsInput`, never
        /// silently dropped (architecture §8).
        case indeterminate
        /// Hours already at/past the due reading.
        case crossed
    }

    public var kind: Kind
    public var resolution: Resolution
    /// The date this trigger contributes (resolved/projected/crossed).
    public var dueDate: Date?
    /// Hours trigger only: hours left until the due reading.
    public var remainingHours: Double?

    public init(kind: Kind, resolution: Resolution, dueDate: Date? = nil, remainingHours: Double? = nil) {
        self.kind = kind
        self.resolution = resolution
        self.dueDate = dueDate
        self.remainingHours = remainingHours
    }
}

// MARK: - Scheduler

/// The deterministic status engine (architecture §8, design §7). PURE:
/// Foundation only, no I/O, no AI (lesson L5 — the model never does
/// arithmetic). Every calendar/hour computation runs here with an injected
/// `now` so the golden matrix reproduces byte-for-byte.
///
/// Documented algorithm rules (binding for goldens and the UI copy):
///
/// - **Anchor selection** (design §7): the newest *confirmed-matched* work
///   item wins (its `performed_on`), then the item's baseline; same-day
///   ties resolve to the larger hours-at-service, then id-ascending
///   (deterministic). A confirmed match on a rejected/non-maintenance work
///   row never anchors. Hours-at-service uses `HoursResolver`
///   (confirmed readings only, ≤ performed_on, same system — L5; for a
///   multi-system work row the item's own meter wins when the row is
///   tagged to it, SchemaV8).
///   `baselineHours` is the fallback hours-anchor whenever no resolved
///   reading exists at the anchor date.
/// - **months**: `anchorDate + M months` via `Calendar(.gregorian)`, UTC
///   zone — Jan-31 clamps to the month's last day, leap years included.
/// - **calendarMonth m**: next first-of-month-anchored occurrence of m
///   *strictly after* the anchor date, day = min(anchor day, m's length).
/// - **hours**: `dueHours = anchorHours + N`;
///   `latest = max(confirmed reading ≤ now, anchorHours)`;
///   `remaining = dueHours − latest`. At/past `dueHours` the trigger is
///   **crossed** with due-date evidence = the earliest confirmed reading
///   ≥ dueHours at/after the anchor (else the anchor date itself).
///   A date projection exists ONLY when ≥ 5 h were measured in the
///   trailing 90 days (`rate = Δhours / Δdays` between the latest reading
///   ≤ now and the latest reading ≤ now−90d; no baseline reading ⇒ no
///   projection). `naive = now + remaining/rate` days, **capped** at
///   `anchor + 2 × observed-interval-cadence` (cadence = elapsed time ×
///   N ÷ hours burned since the anchor; when no cadence can be observed,
///   the cap is `now + 2 × N/rate` days). Otherwise the UI shows
///   "N h remaining" instead of a date (design FR-5 AC).
/// - `next_due = min(defined trigger dates)`; ties prefer hard dates over
///   projections (months < calendarMonth < hoursCrossed < hoursProjected).
/// - **Warning window**: `min(round(10 % of the anchor→next_due interval
///   in days), item.warnDays)` — the user-approved default
///   min(10 %, 30 d) falls out of `warnDays = 30`; a smaller per-item
///   `warnDays` tightens it (design §7 "configurable per item").
///   `now ≥ next_due` ⇒ `overdue`; `now ≥ next_due − window` ⇒ `due`.
/// - **Snooze**: while `snoozedUntil > now` a computed `due`/`overdue`
///   presents as `upcoming` with `snoozed == true` (data edit, not a
///   status regression).
/// - **Statuses**: `disabled` (enabled = false) > `needsInput` (nothing
///   computable) > `overdue` > `due` > `upcoming`. Advancing `now` with
///   fixed inputs never softens a status (property-tested).
public enum Scheduler: Sendable {
    /// Projection eligibility: hours measured within 90 trailing days.
    public static let minUsageHours = 5.0
    /// Trailing usage window (days).
    public static let usageWindowDays = 90
    /// Projection cap: never further than +2× the interval's duration.
    public static let projectionCapFactor = 2.0

    /// §8 snapshot over a caller-supplied board. The Scheduler does not
    /// filter by lifecycle state — the caller (Status view-model) feeds it
    /// the accepted plan; matches participate ONLY when `confirmed`
    /// (structural guarantee: an unconfirmed suggestion cannot move a
    /// date — see `SchedulerTests` and the AC code review).
    public static func snapshot(
        items: [MaintenanceItem],
        matches: [WorkMatch],
        work: [WorkItem],
        hours: [HourEntry],
        as date: Date
    ) -> [ItemStatus] {
        // One shared index for the whole batch: 200 items × 5k rows must
        // recompute in <50 ms, so per-item linear scans over the full
        // logs are not acceptable (WI-013 perf gate).
        let index = Index(matches: matches, work: work, hours: hours)
        return items.map { status(for: $0, index: index, now: date) }
    }

    /// Single-item evaluation (exposed for tests and the recompute seam).
    public static func status(
        for item: MaintenanceItem,
        matches: [WorkMatch],
        work: [WorkItem],
        hours: [HourEntry],
        now: Date
    ) -> ItemStatus {
        status(for: item, index: Index(matches: matches, work: work, hours: hours), now: now)
    }

    /// Pre-bucketed read model for one snapshot batch. `systemReadings`
    /// holds only CONFIRMED entries (design L5: hour anchors come from
    /// confirmed readings), each system's list sorted by
    /// (recorded_on asc, hours asc) — so "latest ≤ date" is a backward
    /// scan and same-date ties take larger hours, exactly mirroring
    /// `HoursResolver` semantics.
    struct Index: Sendable {
        var workByID: [UUID: WorkItem]
        var confirmedMatchesByItem: [UUID: [WorkMatch]]
        var systemReadings: [UUID: [HourEntry]]

        init(matches: [WorkMatch], work: [WorkItem], hours: [HourEntry]) {
            var w: [UUID: WorkItem] = [:]
            w.reserveCapacity(work.count)
            for row in work { w[row.id] = row }      // later wins == uniqueKeys fallback-free
            var m: [UUID: [WorkMatch]] = [:]
            for match in matches where match.confirmed {
                m[match.maintenanceItemId, default: []].append(match)
            }
            var h: [UUID: [HourEntry]] = [:]
            for entry in hours where entry.confirmed {
                h[entry.systemId, default: []].append(entry)
            }
            for key in h.keys {
                h[key]?.sort { ($0.recordedOn, $0.hours) < ($1.recordedOn, $1.hours) }
            }
            workByID = w
            confirmedMatchesByItem = m
            systemReadings = h
        }

        /// Latest confirmed reading ≤ `date` (HoursResolver tie rule).
        func readingAtOrBefore(_ date: Date, systemID: UUID) -> HourEntry? {
            guard let entries = systemReadings[systemID] else { return nil }
            for entry in entries.reversed() where entry.recordedOn <= date {
                return entry   // sorted ⇒ first hit backwards is latest (date, hours) max
            }
            return nil
        }

        /// Earliest confirmed reading at/after `fromDate` whose hours
        /// reached `dueHours` (crossing evidence date).
        func firstCrossing(onOrAfter fromDate: Date?, dueHours: Double, systemID: UUID) -> Date? {
            guard let entries = systemReadings[systemID] else { return nil }
            for entry in entries {
                if let from = fromDate, entry.recordedOn < from { continue }
                if entry.hours >= dueHours { return entry.recordedOn }
            }
            return nil
        }
    }

    static func status(
        for item: MaintenanceItem, index: Index, now: Date
    ) -> ItemStatus {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!

        let triggers = item.interval.triggers()
        guard item.enabled else {
            return ItemStatus(
                itemID: item.id, status: .disabled, nextDue: nil, nextDueSource: nil,
                anchor: nil, triggers: [], remainingHours: nil,
                usageHoursTrailing90d: nil, projected: false, partial: false,
                needsInputReason: nil, warnWindowDays: nil, snoozed: false
            )
        }
        guard !triggers.isEmpty else {
            return needsInput(item, reason: "noTriggers")
        }

        let anchor = anchorFor(item, index: index)
        if anchor == nil {
            return needsInput(item, reason: "noAnchor")
        }
        let anchorDate = anchor?.date
        let anchorHours = anchor?.hours
        // Hours trigger measures on the anchor's system (the meter the
        // work happened against), falling back to the item's system.
        // SchemaV8: when the anchor row is multi-system, prefer the
        // SCHEDULE ITEM's system when the row is tagged to it — a
        // clubbed Port+Starboard row matched to the Starboard schedule
        // measures on the Starboard meter, not the primary system's.
        let hoursSystem = anchor?.workItemId.flatMap { id -> UUID? in
            guard let row = index.workByID[id] else { return item.systemId }
            if let itemSystem = item.systemId,
               row.additionalSystemIds.contains(itemSystem) {
                return itemSystem
            }
            return row.systemId ?? item.systemId
        } ?? item.systemId

        // --- per-trigger evaluation -------------------------------------
        var outcomes: [TriggerOutcome] = []
        var remainingHours: Double?
        var usageDelta: Double?
        var partial = false
        var hourDataMissing = false

        for trigger in triggers {
            switch trigger {
            case .months(let m):
                guard m > 0, let anchorDate else {
                    outcomes.append(TriggerOutcome(kind: .months, resolution: .indeterminate))
                    partial = true
                    continue
                }
                let due = calendar.date(byAdding: .month, value: m, to: anchorDate) ?? anchorDate
                outcomes.append(TriggerOutcome(kind: .months, resolution: .resolved, dueDate: due))

            case .hours(let n):
                guard n > 0 else {
                    outcomes.append(TriggerOutcome(kind: .hours, resolution: .indeterminate))
                    partial = true
                    continue
                }
                guard let anchorHours, let systemID = hoursSystem else {
                    outcomes.append(TriggerOutcome(kind: .hours, resolution: .indeterminate))
                    partial = true
                    hourDataMissing = true
                    continue
                }
                let dueHours = anchorHours + n
                let latestEntry = index.readingAtOrBefore(now, systemID: systemID)
                let latest = max(anchorHours, latestEntry?.hours ?? anchorHours)
                let remaining = dueHours - latest
                remainingHours = remaining
                guard remaining > 0 else {
                    // Crossed: the date evidence is the first confirmed
                    // reading that reached dueHours (anchor date if the
                    // anchor itself was already past — degenerate input).
                    let crossed = index.firstCrossing(
                        onOrAfter: anchorDate, dueHours: dueHours, systemID: systemID
                    )
                    outcomes.append(TriggerOutcome(
                        kind: .hours, resolution: .crossed,
                        dueDate: crossed ?? anchorDate ?? now,
                        remainingHours: remaining
                    ))
                    continue
                }
                if let projection = project(
                    remaining: remaining, intervalHours: n, anchorDate: anchorDate,
                    anchorHours: anchorHours, latestEntry: latestEntry,
                    now: now, systemID: systemID, index: index, calendar: calendar
                ) {
                    usageDelta = projection.usage
                    outcomes.append(TriggerOutcome(
                        kind: .hours, resolution: .projected,
                        dueDate: projection.date, remainingHours: remaining
                    ))
                } else {
                    outcomes.append(TriggerOutcome(
                        kind: .hours, resolution: .remaining, remainingHours: remaining
                    ))
                }

            case .calendarMonth(let m):
                guard (1...12).contains(m), let anchorDate else {
                    outcomes.append(TriggerOutcome(kind: .calendarMonth, resolution: .indeterminate))
                    partial = true
                    continue
                }
                let due = nextCalendarOccurrence(
                    of: m, after: anchorDate, calendar: calendar
                )
                outcomes.append(TriggerOutcome(kind: .calendarMonth, resolution: .resolved, dueDate: due))
            }
        }

        // Everything computable failed ⇒ needsInput (noHourData wins when
        // the only missing piece was hour data).
        let resolved = outcomes.filter { $0.dueDate != nil || $0.resolution == .remaining }
        if resolved.isEmpty {
            return needsInput(item, reason: hourDataMissing ? "noHourData" : "noAnchor",
                              anchor: anchor, triggers: outcomes, partial: true)
        }

        // --- next_due = min(defined dates) ------------------------------
        let dated = outcomes.compactMap { outcome -> (Date, ItemStatus.DueSource, Int)? in
            guard let due = outcome.dueDate else { return nil }
            switch (outcome.kind, outcome.resolution) {
            case (.months, _): return (due, .months, 0)
            case (.calendarMonth, _): return (due, .calendarMonth, 1)
            case (.hours, .crossed): return (due, .hoursCrossed, 2)
            case (.hours, .projected): return (due, .hoursProjected, 3)
            default: return nil
            }
        }
        let next: (Date, ItemStatus.DueSource)? = dated.min { lhs, rhs in
            (lhs.0, lhs.2) < (rhs.0, rhs.2)
        }.map { ($0.0, $0.1) }

        // --- status ------------------------------------------------------
        var status: ScheduleStatus = .upcoming
        var warnWindowDays: Int?
        if let (due, _) = next {
            warnWindowDays = warningWindow(anchorDate: anchorDate, nextDue: due,
                                           item: item, calendar: calendar)
            if now >= due {
                status = .overdue
            } else if let window = warnWindowDays,
                      let warnStart = calendar.date(byAdding: .day, value: -window, to: due),
                      now >= warnStart {
                status = .due
            }
        } else {
            // Only a "remaining hours" number — no date claim (design
            // FR-5 AC); remaining ≤ 0 would have landed `.crossed` above.
            status = .upcoming
        }

        let snoozed = (item.snoozedUntil.map { $0 > now }) ?? false
        if snoozed, status == .overdue || status == .due {
            status = .upcoming
        }

        return ItemStatus(
            itemID: item.id, status: status,
            nextDue: next?.0, nextDueSource: next?.1,
            anchor: anchor, triggers: outcomes,
            remainingHours: remainingHours, usageHoursTrailing90d: usageDelta,
            projected: next?.1 == .hoursProjected,
            partial: partial, needsInputReason: nil,
            warnWindowDays: warnWindowDays, snoozed: snoozed
        )
    }

    // MARK: - Anchor

    /// Newest confirmed match (on a confirmed maintenance work row) →
    /// baseline → nil. Same-day ties: larger hours-at-service, then id.
    static func anchorFor(_ item: MaintenanceItem, index: Index) -> StatusAnchor? {
        let confirmed = index.confirmedMatchesByItem[item.id] ?? []
        let candidates: [(WorkItem, Double?)] = confirmed.compactMap { match in
            guard let row = index.workByID[match.workItemId],
                  row.vesselId == item.vesselId,
                  row.state == .confirmed, row.isMaintenance
            else { return nil }
            // SchemaV8: a multi-system row measured against THIS item's
            // schedule uses this item's meter when it is tagged to it
            // (mirrors the `hoursSystem` rule above); otherwise the
            // row's primary system wins, exactly as before.
            let systemID: UUID?
            if let itemSystem = item.systemId,
               row.additionalSystemIds.contains(itemSystem) {
                systemID = itemSystem
            } else {
                systemID = row.systemId ?? item.systemId
            }
            let atService = systemID.flatMap {
                index.readingAtOrBefore(row.performedOn, systemID: $0)?.hours
            }
            return (row, atService)
        }
        if let best = candidates.sorted(by: { lhs, rhs in
            // Newest performed_on; same-day ties: larger hours-at-service,
            // then id-ascending (deterministic).
            if lhs.0.performedOn != rhs.0.performedOn {
                return lhs.0.performedOn > rhs.0.performedOn
            }
            if (lhs.1 ?? -1) != (rhs.1 ?? -1) { return (lhs.1 ?? -1) > (rhs.1 ?? -1) }
            return lhs.0.id.uuidString < rhs.0.id.uuidString
        }).first {
            let fallbackHours = best.1 ?? item.baselineHours
            return StatusAnchor(
                source: .confirmedMatch, date: best.0.performedOn,
                hours: fallbackHours, workItemId: best.0.id
            )
        }
        if item.baselineDate != nil || item.baselineHours != nil {
            return StatusAnchor(
                source: .baseline, date: item.baselineDate, hours: item.baselineHours,
                workItemId: nil
            )
        }
        return nil
    }

    // MARK: - Trigger helpers

    /// Hour→date projection eligibility + value (documented at the type).
    /// `nil` ⇒ no date: the UI must show "N h remaining".
    ///
    /// Measurement: baseline = latest confirmed reading at or before
    /// `now − 90d`; window top = latest confirmed reading at or before
    /// `now`. Eligible only when both exist and their delta ≥ 5 h; the
    /// rate is `delta ÷ days between the two readings` (min 1 day).
    static func project(
        remaining: Double, intervalHours n: Double, anchorDate: Date?, anchorHours: Double,
        latestEntry: HourEntry?, now: Date, systemID: UUID,
        index: Index, calendar: Calendar
    ) -> (date: Date, usage: Double)? {
        guard let windowTop = latestEntry else { return nil }
        let cutoff = calendar.date(byAdding: .day, value: -usageWindowDays, to: now) ?? now
        guard let baseReading = index.readingAtOrBefore(cutoff, systemID: systemID)
        else { return nil }   // no trailing-window baseline ⇒ no date claim
        let delta = windowTop.hours - baseReading.hours
        guard delta >= minUsageHours, windowTop.recordedOn >= baseReading.recordedOn else {
            return nil
        }
        let spanDays = max(1, dayCount(from: baseReading.recordedOn, to: windowTop.recordedOn,
                                       calendar: calendar))
        let ratePerDay = delta / Double(spanDays)   // ≥ 5/… — finite, > 0
        let naive = now.addingTimeInterval(remaining / ratePerDay * 86_400)

        // Cap: at most +2× the interval's duration (observed cadence since
        // the anchor when measurable, else the measured rate's own 2×).
        let cap: Date
        if let anchorDate, windowTop.hours > anchorHours, now > anchorDate {
            let elapsed = now.timeIntervalSince(anchorDate)
            let cadencePerInterval = elapsed * n / (windowTop.hours - anchorHours)
            cap = anchorDate.addingTimeInterval(projectionCapFactor * cadencePerInterval)
        } else {
            cap = now.addingTimeInterval(projectionCapFactor * (n / ratePerDay) * 86_400)
        }
        return (min(naive, cap), delta)
    }

    /// Next occurrence of month `m` strictly after `anchor`, keeping the
    /// anchor's day-of-month clamped to the target month's length.
    static func nextCalendarOccurrence(of m: Int, after anchor: Date, calendar: Calendar) -> Date {
        let comps = calendar.dateComponents([.year, .month, .day], from: anchor)
        let day = comps.day ?? 1
        for year in (comps.year ?? 1970)...((comps.year ?? 1970) + 1) {
            // Measure the target month's length directly — Foundation's
            // `date(from:)` OVERFLOWS an out-of-range day (Apr 31 → May 1),
            // so probing via the overflowing date would measure the wrong
            // month (found by golden 17_calendar_day_clamp).
            let probe = DateComponents(calendar: calendar, year: year, month: m, day: 1)
            guard let probeDate = calendar.date(from: probe),
                  calendar.component(.month, from: probeDate) == m,
                  let length = calendar.range(of: .day, in: .month, for: probeDate)?.count
            else { continue }
            let clamped = min(day, length)
            let fixed = DateComponents(calendar: calendar, year: year, month: m, day: clamped)
            guard let date = calendar.date(from: fixed), date > anchor else { continue }
            return date
        }
        return anchor
    }

    /// `min(round(0.1 × intervalDays), warnDays)` — see the documented
    /// rule at the type header.
    static func warningWindow(
        anchorDate: Date?, nextDue: Date, item: MaintenanceItem, calendar: Calendar
    ) -> Int {
        guard let anchorDate, nextDue > anchorDate else {
            return min(30, max(1, item.warnDays))
        }
        let days = max(1, dayCount(from: anchorDate, to: nextDue, calendar: calendar))
        let tenth = Int((Double(days) * 0.1).rounded())
        return max(1, min(max(tenth, 1), item.warnDays))
    }

    static func dayCount(from: Date, to: Date, calendar: Calendar) -> Int {
        max(0, calendar.dateComponents([.day], from: from, to: to).day ?? 0)
    }

    // MARK: - needsInput builders

    private static func needsInput(_ item: MaintenanceItem, reason: String) -> ItemStatus {
        ItemStatus(
            itemID: item.id, status: .needsInput, nextDue: nil, nextDueSource: nil,
            anchor: nil, triggers: [], remainingHours: nil,
            usageHoursTrailing90d: nil, projected: false, partial: false,
            needsInputReason: reason, warnWindowDays: nil, snoozed: false
        )
    }

    private static func needsInput(
        _ item: MaintenanceItem, reason: String, anchor: StatusAnchor?,
        triggers: [TriggerOutcome], partial: Bool
    ) -> ItemStatus {
        ItemStatus(
            itemID: item.id, status: .needsInput, nextDue: nil, nextDueSource: nil,
            anchor: anchor, triggers: triggers, remainingHours: nil,
            usageHoursTrailing90d: nil, projected: false, partial: partial,
            needsInputReason: reason, warnWindowDays: nil, snoozed: false
        )
    }
}
