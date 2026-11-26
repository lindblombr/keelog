import Foundation
import KeelogDomain

/// Row ⇄ domain decoding helpers. Every repository maps `SQLDB.Row` to a
/// typed KeelogDomain value through these, so a malformed stored row
/// (invalid enum string, unparseable UUID/date/JSON blob) surfaces as a
/// single, identifiable error: `KeelogError.storageCorrupt(id:)` carrying
/// the row's primary key (WI-004 card). Repositories never hand raw rows to
/// callers.
extension SQLDB.Row {
    /// Primary key text for error payloads; the "id" column by convention
    /// (task_codes uses "code", invoices "document_id").
    func rowID(column: String = "id") -> String {
        self[column]?.textValue ?? "<missing \(column)>"
    }

    // MARK: - Scalars

    func requireText(_ column: String, rowID row: String) throws -> String {
        switch self[column] {
        case let .text(v)?: v
        default: throw KeelogError.storageCorrupt(id: row)
        }
    }

    func optionalText(_ column: String, rowID row: String) throws -> String? {
        switch self[column] {
        case .null?, nil: nil
        case let .text(v)?: v
        default: throw KeelogError.storageCorrupt(id: row)
        }
    }

    func requireInt(_ column: String, rowID row: String) throws -> Int {
        switch self[column] {
        case let .int(v)?: Int(v)
        default: throw KeelogError.storageCorrupt(id: row)
        }
    }

    func optionalInt(_ column: String, rowID row: String) throws -> Int? {
        switch self[column] {
        case .null?, nil: nil
        case let .int(v)?: Int(v)
        default: throw KeelogError.storageCorrupt(id: row)
        }
    }

    func requireDouble(_ column: String, rowID row: String) throws -> Double {
        switch self[column] {
        case let .double(v)?: v
        case let .int(v)?: Double(v) // REAL columns can hold integral values
        default: throw KeelogError.storageCorrupt(id: row)
        }
    }

    func optionalDouble(_ column: String, rowID row: String) throws -> Double? {
        switch self[column] {
        case .null?, nil: nil
        case let .double(v)?: v
        case let .int(v)?: Double(v)
        default: throw KeelogError.storageCorrupt(id: row)
        }
    }

    /// NOT NULL INTEGER flag columns (`archived`, `confirmed`, `enabled`,
    /// `builtin`, `is_maintenance`).
    func requireBool(_ column: String, rowID row: String) throws -> Bool {
        switch self[column] {
        case let .int(v)?: v != 0
        default: throw KeelogError.storageCorrupt(id: row)
        }
    }

    // MARK: - UUIDs

    func requireUUID(_ column: String, rowID row: String) throws -> UUID {
        let text = try requireText(column, rowID: row)
        guard let uuid = UUID(uuidString: text) else {
            throw KeelogError.storageCorrupt(id: row)
        }
        return uuid
    }

    func optionalUUID(_ column: String, rowID row: String) throws -> UUID? {
        guard let text = try optionalText(column, rowID: row) else { return nil }
        guard let uuid = UUID(uuidString: text) else {
            throw KeelogError.storageCorrupt(id: row)
        }
        return uuid
    }

    // MARK: - Dates (dual-format tolerant read, see KeelogDate)

    func requireDay(_ column: String, rowID row: String) throws -> Date {
        let text = try requireText(column, rowID: row)
        guard let date = KeelogDate.parseDay(text) else {
            throw KeelogError.storageCorrupt(id: row)
        }
        return date
    }

    func optionalDay(_ column: String, rowID row: String) throws -> Date? {
        guard let text = try optionalText(column, rowID: row) else { return nil }
        guard let date = KeelogDate.parseDay(text) else {
            throw KeelogError.storageCorrupt(id: row)
        }
        return date
    }

    func requireDateTime(_ column: String, rowID row: String) throws -> Date {
        let text = try requireText(column, rowID: row)
        guard let date = KeelogDate.parseDateTime(text) else {
            throw KeelogError.storageCorrupt(id: row)
        }
        return date
    }

    func optionalDateTime(_ column: String, rowID row: String) throws -> Date? {
        guard let text = try optionalText(column, rowID: row) else { return nil }
        guard let date = KeelogDate.parseDateTime(text) else {
            throw KeelogError.storageCorrupt(id: row)
        }
        return date
    }

    // MARK: - Enums

    /// Stored enum string must map onto the domain enum's raw value;
    /// unknown/missing ⇒ storageCorrupt (WI-004 card).
    func requireEnum<E: RawRepresentable>(
        _ column: String,
        rowID row: String,
        as: E.Type
    ) throws -> E where E.RawValue == String {
        let text = try requireText(column, rowID: row)
        guard let value = E(rawValue: text) else {
            throw KeelogError.storageCorrupt(id: row)
        }
        return value
    }

    func optionalEnum<E: RawRepresentable>(
        _ column: String,
        rowID row: String,
        as: E.Type
    ) throws -> E? where E.RawValue == String {
        guard let text = try optionalText(column, rowID: row) else { return nil }
        guard let value = E(rawValue: text) else {
            throw KeelogError.storageCorrupt(id: row)
        }
        return value
    }

    // MARK: - JSON leaf blobs

    /// `provenance` / `class_basis` columns (docs/05 §4 shape).
    func optionalProvenance(_ column: String, rowID row: String) throws -> Provenance? {
        guard let text = try optionalText(column, rowID: row) else { return nil }
        guard let data = text.data(using: .utf8) else {
            throw KeelogError.storageCorrupt(id: row)
        }
        do {
            return try JSONDecoder().decode(Provenance.self, from: data)
        } catch {
            throw KeelogError.storageCorrupt(id: row)
        }
    }

    /// `maintenance_items.part_numbers` — JSON array of strings.
    func optionalStringArray(_ column: String, rowID row: String) throws -> [String]? {
        guard let text = try optionalText(column, rowID: row) else { return nil }
        guard let data = text.data(using: .utf8) else {
            throw KeelogError.storageCorrupt(id: row)
        }
        do {
            return try JSONDecoder().decode([String].self, from: data)
        } catch {
            throw KeelogError.storageCorrupt(id: row)
        }
    }
}

/// Encoders for the JSON leaf blobs the repos write. `sortedKeys` keeps
/// stored blobs byte-stable, which makes fixtures and diffing boring (in
/// the good way).
enum StoredJSON {
    static func encodeProvenance(_ provenance: Provenance?) throws -> String? {
        guard let provenance else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let text = String(data: try encoder.encode(provenance), encoding: .utf8) else {
            throw KeelogError.storage(detail: "provenance not UTF-8 encodable")
        }
        return text
    }

    static func encodeStringArray(_ values: [String]?) throws -> String? {
        guard let values else { return nil }
        guard let text = String(data: try JSONEncoder().encode(values), encoding: .utf8) else {
            throw KeelogError.storage(detail: "part_numbers not UTF-8 encodable")
        }
        return text
    }
}
