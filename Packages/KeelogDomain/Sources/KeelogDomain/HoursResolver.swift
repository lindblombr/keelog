import Foundation

/// hours-at-service lookup (architecture §4/§8, design FR-5):
/// the latest *confirmed* hour reading for a system at or before a date.
public enum HoursResolver: Sendable {
    /// Latest confirmed reading for `systemId` with `recordedOn <= date`.
    ///
    /// - Boundary is inclusive: an entry recorded exactly on `date` wins over
    ///   earlier ones ("≈412 h at service").
    /// - Unconfirmed entries are ignored entirely — extracted readings only
    ///   count after user confirmation (FR-5).
    /// - No qualifying entry ⇒ `nil` ("hours unknown"), never a fabricated
    ///   number (FR-5 AC).
    /// - Same-date tie (multiple confirmed readings on the winning date): the
    ///   larger reading wins — meters only move forward, and the newest tap
    ///   on a reset meter is the larger one. Deterministic, tested.
    public static func hours(at date: Date, systemId: UUID, entries: some Sequence<HourEntry>) -> Double? {
        var best: HourEntry?
        for entry in entries {
            guard entry.confirmed, entry.systemId == systemId, entry.recordedOn <= date else { continue }
            if let current = best {
                if entry.recordedOn > current.recordedOn
                    || (entry.recordedOn == current.recordedOn && entry.hours > current.hours) {
                    best = entry
                }
            } else {
                best = entry
            }
        }
        return best?.hours
    }
}
