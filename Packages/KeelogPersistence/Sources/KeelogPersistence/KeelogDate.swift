import Foundation

/// Date ⇄ text formats for stored columns (§5 conventions, WI-002 card):
///
/// - **Datetimes** (`created_at`, `updated_at`, `imported_at`) are stored as
///   ISO-8601 UTC with a `Z` designator (`2026-01-31T08:05:00Z`).
/// - **Date-only fields** (`performed_on`, `recorded_on`, `invoice_date`,
///   `baseline_date`) are stored as `YYYY-MM-DD` (JSON spec §4 exports the
///   same shape).
///
/// Parsing is deliberately *dual-format on read* (a date-only column also
/// accepts a full ISO-8601 instant, and vice versa — midnight-UTC assumed),
/// mirroring the domain's tolerant decoders, while formatting is canonical
/// and lossless for round-trips. All calendar math uses UTC components so a
/// user's local timezone can never shift a stored day.
public enum KeelogDate: Sendable {
    // Formatter instances are immutable once configured, and
    // `NSDateFormatter`/`ISO8601DateFormatter` are documented thread-safe
    // since macOS 10.9, so the configured singletons are safe to share
    // across the serial-queue-backed actor hops (WI-012 chore: a fresh
    // formatter per call showed hot in the perf profiles; the ISO ones
    // carry a real ICU init cost). Behavior is byte-identical to the
    // per-call construction it replaces — same options, same timezone.
    nonisolated(unsafe) private static let isoDateTime: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    nonisolated(unsafe) private static let isoDateTimeFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    nonisolated(unsafe) private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    nonisolated(unsafe) private static let dayStrict: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.isLenient = false
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    /// Canonical datetime text: `YYYY-MM-DDTHH:MM:SSZ` (UTC).
    public static func formatDateTime(_ date: Date) -> String {
        isoDateTime.string(from: date)
    }

    /// Parses ISO-8601 (with or without fractional seconds) or bare
    /// `YYYY-MM-DD` (→ midnight UTC). `nil` for anything else.
    public static func parseDateTime(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let date = isoDateTime.date(from: trimmed) { return date }
        if let date = isoDateTimeFractional.date(from: trimmed) { return date }
        return parseDay(trimmed)
    }

    /// Canonical date-only text: `YYYY-MM-DD` in UTC.
    public static func formatDay(_ date: Date) -> String {
        day.string(from: date)
    }

    /// Parses `YYYY-MM-DD` strictly, or a full ISO-8601 instant (kept as-is,
    /// so an instant stored in a date-only column still round-trips its
    /// time-of-day rather than silently truncating).
    public static func parseDay(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let date = dayStrict.date(from: trimmed) { return date }
        return isoDateTime.date(from: trimmed)
    }
}
