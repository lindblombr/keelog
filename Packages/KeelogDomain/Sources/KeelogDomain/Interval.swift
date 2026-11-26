import Foundation

/// Maintenance interval trigger bundle (design §7 / architecture §8).
/// Mirrors the flat DDL trigger columns `interval_months`, `interval_hours`,
/// `due_month` (1–12); the evaluation *algorithm* is WI-013 — this file only
/// defines the types (WI-002 card).
public struct Interval: Codable, Sendable, Hashable {
    /// "every M months" trigger.
    public var months: Int?
    /// "every N hours on the item's system" trigger.
    public var hours: Double?
    /// Annual calendar trigger: month 1–12 (`due_month`).
    public var calendarMonth: Int?

    public init(months: Int? = nil, hours: Double? = nil, calendarMonth: Int? = nil) {
        self.months = months
        self.hours = hours
        self.calendarMonth = calendarMonth
    }

    /// Design §7: at least one trigger, or the item is `needsReview`.
    /// (JSON spec §4.d import invariant — WI-010 enforces it.)
    public var hasAnyTrigger: Bool {
        months != nil || hours != nil || calendarMonth != nil
    }

    /// The first-to-hit trigger set in design §7 order: months, hours, calendar.
    public func triggers() -> [IntervalTrigger] {
        var result: [IntervalTrigger] = []
        if let months { result.append(.months(months)) }
        if let hours { result.append(.hours(hours)) }
        if let calendarMonth { result.append(.calendarMonth(calendarMonth)) }
        return result
    }

    enum CodingKeys: String, CodingKey {
        case months
        case hours
        case calendarMonth
    }
}

/// One evaluated trigger candidate (algorithm consumes these in WI-013).
public enum IntervalTrigger: Codable, Sendable, Hashable {
    case months(Int)
    case hours(Double)
    case calendarMonth(Int)
}
