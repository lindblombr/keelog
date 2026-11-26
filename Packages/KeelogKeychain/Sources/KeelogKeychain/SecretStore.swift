import Foundation

/// The single secret surface of the app (CONTEXT.md rule 5, architecture §10).
///
/// Secrets (provider API keys) live here and nowhere else — never in SQLite,
/// JSON export, or logs. Non-secret endpoint config lives in the
/// `provider_endpoints` table (KeelogPersistence); `account` is the endpoint
/// id that ties the two together.
///
/// Deviation note (WI-005): the card sketches the protocol without `throws`;
/// throwing is required to surface the typed ``KeychainError`` for unexpected
/// OSStatus values. Item-not-found is *not* an error here: `get` returns nil
/// and `delete` is idempotent, matching the card's "not-found" semantics.
public protocol SecretStore: Sendable {
    /// Returns the secret stored for `account`, or nil when none exists.
    func get(account: String) throws -> String?

    /// Stores (or overwrites) the secret for `account`.
    func set(_ secret: String, account: String) throws

    /// Removes the secret for `account`. Deleting a non-existent account is a
    /// no-op (idempotent) — but a real Keychain failure must throw so the
    /// "couldn't remove key" warning path can fire (architecture §10).
    func delete(account: String) throws
}
