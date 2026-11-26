import Foundation
import Testing

@testable import KeelogDomain

/// WI-013 quality bar: "status monotone — advancing `now` never
/// regresses overdue→due". Sweeping `now` forward over every schedule
/// template must show the urgency rank (upcoming 1 → due 2 → overdue 3)
/// never going DOWN. Templates cover each trigger shape, combinations,
/// the pure-remaining path and a live-meter hours projection.
@Suite("Scheduler monotone property (WI-013)")
struct SchedulerMonotoneTests {
    private static let vessel = UUID()
    private static let system = UUID()

    private static func utcDay(_ offsetDays: Int, from base: Date = day0) -> Date {
        base.addingTimeInterval(TimeInterval(offsetDays * 86_400))
    }
    private static let day0 = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-15 00:00-ish UTC

    private static func rank(_ s: ScheduleStatus) -> Int {
        switch s {
        case .overdue: return 3
        case .due: return 2
        case .upcoming: return 1
        case .needsInput, .disabled: return 0
        }
    }

    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    /// Advance `now` across the horizon; assert urgency never regresses
    /// and once overdue, always overdue.
    private func sweep(
        _ label: String,
        item: MaintenanceItem,
        matches: [WorkMatch] = [],
        work: [WorkItem] = [],
        hours: [HourEntry] = [],
        from: Int, to: Int
    ) {
        var prev = 0
        var wasOverdue = false
        for step in stride(from: from, through: to, by: 1) {
            let now = Self.utcDay(step)
            let status = Scheduler.snapshot(
                items: [item], matches: matches, work: work, hours: hours, as: now
            ).first!.status
            let r = Self.rank(status)
            if status == .overdue { wasOverdue = true }
            if wasOverdue {
                #expect(status == .overdue,
                        "\(label): regressed out of overdue at day \(step) → \(status.rawValue)")
            }
            #expect(r >= prev,
                    "\(label): urgency regressed \(prev)→\(r) at day \(step) (\(status.rawValue))")
            prev = r
        }
    }

    @Test("months-only schedule never regresses")
    func monthsOnly() {
        let it = MaintenanceItem(
            vesselId: Self.vessel, systemId: Self.system, title: "Service",
            intervalMonths: 3, baselineDate: Self.utcDay(0), basis: .user, state: .confirmed
        )
        sweep("months", item: it, from: 0, to: 400)
    }

    @Test("calendar-month schedule never regresses")
    func calendarOnly() {
        let it = MaintenanceItem(
            vesselId: Self.vessel, systemId: Self.system, title: "Service",
            dueMonth: 6, baselineDate: Self.utcDay(0), basis: .user, state: .confirmed
        )
        sweep("calendar", item: it, from: 0, to: 800)
    }

    @Test("months + calendar (min-wins) never regresses")
    func monthsPlusCalendar() {
        let it = MaintenanceItem(
            vesselId: Self.vessel, systemId: Self.system, title: "Service",
            intervalMonths: 7, dueMonth: 11, warnDays: 12,
            baselineDate: Self.utcDay(0), basis: .user, state: .confirmed
        )
        sweep("months+calendar", item: it, from: 0, to: 500)
    }

    @Test("months + hours-remaining-only never regresses")
    func monthsPlusRemainingOnly() {
        // No baseline hours + no trailing-90d usage ⇒ hours stays
        // date-less (pure "N h remaining"); months carries the date.
        let anchorWork = WorkItem(
            vesselId: Self.vessel, systemId: Self.system,
            performedOn: Self.utcDay(0), description: "did it",
            state: .confirmed, source: .manual
        )
        let it = MaintenanceItem(
            vesselId: Self.vessel, systemId: Self.system, title: "Service",
            intervalMonths: 4, intervalHours: 100,
            baselineDate: Self.utcDay(0), baselineHours: 400,
            basis: .user, state: .confirmed
        )
        let m = WorkMatch(
            maintenanceItemId: it.id, workItemId: anchorWork.id,
            method: .partNumber, score: 1, confirmed: true
        )
        sweep("months+remaining", item: it, matches: [m], work: [anchorWork], from: 0, to: 300)
    }

    @Test("hours crossing over a fixed meter never regresses")
    func hoursCrossing() {
        // anchor 400 h @ day 0; one big jump to 520 (> due 500) at day 50.
        let anchorWork = WorkItem(
            vesselId: Self.vessel, systemId: Self.system,
            performedOn: Self.utcDay(0), description: "did it",
            state: .confirmed, source: .manual
        )
        let it = MaintenanceItem(
            vesselId: Self.vessel, systemId: Self.system, title: "Service",
            intervalHours: 100, baselineDate: Self.utcDay(0), baselineHours: 400,
            basis: .user, state: .confirmed
        )
        let m = WorkMatch(
            maintenanceItemId: it.id, workItemId: anchorWork.id,
            method: .partNumber, score: 1, confirmed: true
        )
        let readings = [
            HourEntry(vesselId: Self.vessel, systemId: Self.system, hours: 400,
                      recordedOn: Self.utcDay(0), source: .manual),
            HourEntry(vesselId: Self.vessel, systemId: Self.system, hours: 520,
                      recordedOn: Self.utcDay(50), source: .manual),
        ]
        sweep("crossing", item: it, matches: [m], work: [anchorWork], hours: readings,
              from: 0, to: 300)
    }

    @Test("live-meter projection to crossing never regresses")
    func projectionToCrossing() {
        // Steady 1 h/day meter: projection ≈ now + remaining/rate, then
        // the crossing fires. Due window opens as remaining shrinks.
        let anchorWork = WorkItem(
            vesselId: Self.vessel, systemId: Self.system,
            performedOn: Self.utcDay(0), description: "oil change",
            state: .confirmed, source: .manual
        )
        let it = MaintenanceItem(
            vesselId: Self.vessel, systemId: Self.system, title: "Service",
            intervalHours: 100, warnDays: 30,
            baselineDate: Self.utcDay(0), baselineHours: 400,
            basis: .user, state: .confirmed
        )
        let m = WorkMatch(
            maintenanceItemId: it.id, workItemId: anchorWork.id,
            method: .partNumber, score: 1, confirmed: true
        )
        var readings: [HourEntry] = [
            HourEntry(vesselId: Self.vessel, systemId: Self.system, hours: 400,
                      recordedOn: Self.utcDay(0), source: .manual)
        ]
        // readings every 10 days from day 10, +10 h each (1 h/day ⇒
        // trailing-90d usage 90 h ≥ 5) until 520 h (well past due 500).
        var h = 400.0
        var d = 10
        while h < 520 {
            h += 10
            readings.append(HourEntry(vesselId: Self.vessel, systemId: Self.system,
                                      hours: h, recordedOn: Self.utcDay(d), source: .manual))
            d += 10
        }
        sweep("projection", item: it, matches: [m], work: [anchorWork], hours: readings,
              from: 0, to: 250)
    }
}
