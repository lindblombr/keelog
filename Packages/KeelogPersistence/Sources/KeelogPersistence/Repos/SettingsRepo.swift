import Foundation
import KeelogDomain

/// `settings` table (architecture §5): key TEXT PRIMARY KEY, value TEXT.
/// Values are stored as plain TEXT (UUID strings, `true`/`false`, decimal
/// strings); structured values will be JSON when a later key needs them.
/// Unknown keys are ignored by readers and survive untouched (forward
/// compat, see KeelogDomain.SettingsKey docs).
public struct SettingsRepo: Sendable {
    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    // MARK: - Raw access

    public func string(forKey key: String) async throws -> String? {
        try await db.scalar(
            "SELECT value FROM settings WHERE key = ?;",
            key
        )?.textValue
    }

    /// `nil` value deletes the key (back to "unset"/default).
    public func setString(_ key: String, to value: String?) async throws {
        if let value {
            try await db.run(
                "INSERT INTO settings(key, value) VALUES(?, ?)"
                    + " ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
                params: [key, value]
            )
        } else {
            try await db.run("DELETE FROM settings WHERE key = ?;", params: [key])
        }
    }

    public func all() async throws -> [String: String] {
        let rows = try await db.rows("SELECT key, value FROM settings ORDER BY key ASC;")
        var out: [String: String] = [:]
        for row in rows {
            guard let key = row["key"]?.textValue, let value = row["value"]?.textValue else {
                continue
            }
            out[key] = value
        }
        return out
    }

    // MARK: - Typed helpers

    public func bool(forKey key: String, default fallback: Bool = false) async throws -> Bool {
        switch try await string(forKey: key) {
        case nil: fallback
        case let value?: Self.parseBool(value) ?? fallback
        }
    }

    public func setBool(_ key: String, to value: Bool) async throws {
        try await setString(key, to: value ? "true" : "false")
    }

    public func uuid(forKey key: String) async throws -> UUID? {
        guard let text = try await string(forKey: key), !text.isEmpty else { return nil }
        return UUID(uuidString: text)
    }

    public func setUUID(_ key: String, to value: UUID?) async throws {
        try await setString(key, to: value?.uuidString)
    }

    public func int(forKey key: String, default fallback: Int? = nil) async throws -> Int? {
        guard let text = try await string(forKey: key), !text.isEmpty else { return fallback }
        return Int(text) ?? fallback
    }

    public func setInt(_ key: String, to value: Int?) async throws {
        try await setString(key, to: value.map(String.init))
    }

    public func double(forKey key: String, default fallback: Double? = nil) async throws -> Double? {
        guard let text = try await string(forKey: key), !text.isEmpty else { return fallback }
        return Double(text) ?? fallback
    }

    public func setDouble(_ key: String, to value: Double?) async throws {
        try await setString(key, to: value.map { String($0) })
    }

    // MARK: - Named keys (KeelogDomain.SettingsKey)

    /// Currently selected vessel; nil = none stored yet.
    public func currentVesselId() async throws -> UUID? {
        try await uuid(forKey: SettingsKey.currentVesselId.rawValue)
    }

    public func setCurrentVesselId(_ vesselID: UUID?) async throws {
        try await setUUID(SettingsKey.currentVesselId.rawValue, to: vesselID)
    }

    /// FR-1 "Always ask which boat" toggle — default true (ask) until the
    /// user turns it off (KeelogDomain.SettingsKey doc).
    public func askEveryImport() async throws -> Bool {
        try await bool(forKey: SettingsKey.askEveryImport.rawValue, default: true)
    }

    public func setAskEveryImport(_ ask: Bool) async throws {
        try await setBool(SettingsKey.askEveryImport.rawValue, to: ask)
    }

    /// WI-014 first-run tour — default false until the owner finishes or
    /// skips the welcome sheets (KeelogDomain.SettingsKey doc).
    public func onboardingCompleted() async throws -> Bool {
        try await bool(forKey: SettingsKey.onboardingCompleted.rawValue, default: false)
    }

    public func setOnboardingCompleted(_ completed: Bool) async throws {
        try await setBool(SettingsKey.onboardingCompleted.rawValue, to: completed)
    }

    /// Lenient stored-bool parse ("true"/"1"/"yes" ⇄ "false"/"0"/"no").
    static func parseBool(_ text: String) -> Bool? {
        switch text.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true", "1", "yes": true
        case "false", "0", "no": false
        default: nil
        }
    }
}
