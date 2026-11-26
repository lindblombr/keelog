import Foundation

/// Status-engine vocabulary (architecture §8). Types only — the deterministic
/// snapshot algorithm and its golden tests are WI-013.
public enum ScheduleStatus: String, Codable, Sendable, CaseIterable {
    case upcoming
    case due
    case overdue
    /// Anchor/trigger data missing — "Keelog needs your input", never a fake
    /// date (design FR-7).
    case needsInput
    case disabled

    /// Display severity order for grouped views (highest first).
    public static let severityOrder: [ScheduleStatus] = [.overdue, .due, .upcoming, .needsInput, .disabled]
}
