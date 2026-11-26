import Foundation

/// One SQLite value as read from (or bound into) a statement.
///
/// The four cases mirror the storage classes that appear in the §5 DDL; every
/// column in schema v1 is TEXT/INTEGER/REAL or a NULL. Blobs can only appear
/// via SQLite's dynamic typing (nothing in Keelog writes one); a blob read is
/// surfaced as lossy UTF-8 `text` rather than inventing a fifth case, since
/// `ColumnValue`'s shape is a contract (WI-003 card: null/int/double/text).
public enum ColumnValue: Sendable, Equatable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)

    /// `nil` for `.null`; converts int→Bool (0 = false) when `asBool`.
    public var intValue: Int64? {
        if case let .int(v) = self { v } else { nil }
    }

    public var doubleValue: Double? {
        switch self {
        case let .double(v): v
        case let .int(v): Double(v)
        default: nil
        }
    }

    public var textValue: String? {
        if case let .text(v) = self { v } else { nil }
    }

    /// Convenience for the DDL's `INTEGER NOT NULL DEFAULT 0` boolean flags
    /// (`archived`, `confirmed`, `enabled`, `builtin`).
    public var boolValue: Bool? {
        if case let .int(v) = self { v != 0 } else { nil }
    }

    /// Swift-friendly description for logs (never dumps full text blobs).
    public var debugSummary: String {
        switch self {
        case .null: "NULL"
        case let .int(v): "\(v)"
        case let .double(v): "\(v)"
        case let .text(v): v.count > 48 ? String(v.prefix(45)) + "…" : v
        }
    }
}

/// Anything bindable with `sqlite3_bind_*`. SQL is *always* constructed from
/// static text with `?` placeholders and values are passed here — the package
/// has an automated audit test that fails on interpolated SQL.
public protocol SQLParameter: Sendable {
    var columnValue: ColumnValue { get }
}

extension ColumnValue: SQLParameter {
    public var columnValue: ColumnValue { self }
}

extension Int: SQLParameter {
    public var columnValue: ColumnValue { .int(Int64(self)) }
}

extension Int64: SQLParameter {
    public var columnValue: ColumnValue { .int(self) }
}

extension Double: SQLParameter {
    public var columnValue: ColumnValue { .double(self) }
}

extension Bool: SQLParameter {
    public var columnValue: ColumnValue { .int(self ? 1 : 0) }
}

extension String: SQLParameter {
    public var columnValue: ColumnValue { .text(self) }
}

extension Optional: SQLParameter where Wrapped: SQLParameter {
    public var columnValue: ColumnValue {
        switch self {
        case let .some(v): v.columnValue
        case .none: .null
        }
    }
}
