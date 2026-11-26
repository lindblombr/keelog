import Foundation
import Security

/// Thin, testable facade over the Security framework for generic-password
/// secrets (WI-005, architecture §10).
///
/// Exact attribute set (architecture §10 — nothing more, nothing less):
/// - `kSecClass = kSecClassGenericPassword`
/// - `kSecUseDataProtectionKeychain = true` (modern data-protection Keychain)
/// - `kSecAttrService = "com.keelog.keys"` (test builds pass
///   ``KeychainStore/testService`` so fixtures can never collide with app entries)
/// - `kSecAttrAccount = <endpoint id>` (non-secret; ties to `provider_endpoints.id`)
/// - `kSecAttrComment = "Keelog — <label>"` (display label; never the secret)
/// - `kSecAttrAccessible = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
///   (no iCloud sync, device-only)
public struct KeychainStore: SecretStore {
    /// Production service identifier (architecture §10).
    public static let standardService = "com.keelog.keys"

    /// Test-only service identifier so integration fixtures can never collide
    /// with real app entries.
    public static let testService = "com.keelog.keys.test"

    /// Prefix for the `kSecAttrComment` label, per architecture §10.
    public static let labelPrefix = "Keelog — "

    public let service: String
    /// Keychain selection knob (see ``init(service:ops:usesDataProtectionKeychain:)``).
    /// Always true for the public production initializer.
    private let usesDataProtectionKeychain: Bool
    private let ops: any KeychainOperations

    /// Facade-injection seam: unit tests pass a fake that records the exact
    /// attribute dictionaries instead of touching the real Keychain.
    ///
    /// `usesDataProtectionKeychain` history (2026-11-26): `true` was the
    /// production choice per ADR, but the sandboxed ad-hoc-signed bundle has
    /// no application-identifier/keychain-access-groups entitlement, so
    /// securityd rejects data-protection writes with -34018 (secd log, user
    /// repro). Without a provisioning profile the data-protection Keychain
    /// is unreachable for this signing model; the app now selects `false`
    /// (login-Keychain path, still securityd-mediated, secret never on
    /// disk). See ENV-NOTES deviation entry.
    init(service: String, ops: any KeychainOperations, usesDataProtectionKeychain: Bool = true) {
        self.service = service
        self.ops = ops
        self.usesDataProtectionKeychain = usesDataProtectionKeychain
    }

    /// Production selection: which Keychain the real SecItem calls target.
    /// The app layer decides the flag (login path while signing is ad-hoc);
    /// default keeps legacy call sites on the data-protection path.
    public init(service: String = KeychainStore.standardService,
                usesDataProtectionKeychain: Bool = true) {
        self.init(service: service, ops: SystemKeychainOperations(),
                  usesDataProtectionKeychain: usesDataProtectionKeychain)
    }

    /// Builds the `kSecAttrComment` value for a provider label.
    public static func comment(forLabel label: String) -> String {
        KeychainStore.labelPrefix + label
    }

    // MARK: - SecretStore

    public func get(account: String) throws -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        let (status, result) = ops.copyMatching(query)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw KeychainError.invalidData(account: account) }
            guard let secret = String(data: data, encoding: .utf8) else {
                throw KeychainError.invalidData(account: account)
            }
            return secret
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.unexpectedStatus(status, operation: "copyMatching")
        }
    }

    public func set(_ secret: String, account: String) throws {
        try set(secret, account: account, label: "key")
    }

    /// Stores the secret and records the human-readable provider label as
    /// `kSecAttrComment`. The label is caller-supplied display text; the
    /// secret value never enters any attribute except `kSecValueData`.
    public func set(_ secret: String, account: String, label: String) throws {
        var attributes = baseQuery(account: account)
        attributes[kSecValueData as String] = Data(secret.utf8)
        attributes[kSecAttrComment as String] = KeychainStore.comment(forLabel: label)

        let addStatus = ops.add(attributes)
        if addStatus == errSecSuccess { return }
        guard addStatus == errSecDuplicateItem else {
            throw KeychainError.unexpectedStatus(addStatus, operation: "add")
        }

        // Overwrite path: update value + comment on the existing item.
        let change: [String: Any] = [
            kSecValueData as String: Data(secret.utf8),
            kSecAttrComment as String: KeychainStore.comment(forLabel: label),
        ]
        let updateStatus = ops.update(attributes: change, query: baseQuery(account: account))
        switch updateStatus {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            // Vanished between add-duplicate and update — a real race, typed.
            throw KeychainError.itemNotFound(account: account)
        default:
            throw KeychainError.unexpectedStatus(updateStatus, operation: "update")
        }
    }

    public func delete(account: String) throws {
        let status = ops.delete(baseQuery(account: account))
        switch status {
        case errSecSuccess, errSecItemNotFound:
            return
        default:
            throw KeychainError.unexpectedStatus(status, operation: "delete")
        }
    }

    /// Reads back the stored `kSecAttrComment` for an account (nil when the
    /// item does not exist). Used by tests — and available to the app — to
    /// prove the label carries the display text and never the secret.
    public func comment(account: String) throws -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        let (status, result) = ops.copyMatching(query)
        switch status {
        case errSecSuccess:
            guard let attributes = result as? [String: Any] else { return nil }
            return attributes[kSecAttrComment as String] as? String
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.unexpectedStatus(status, operation: "copyAttributes")
        }
    }

    // MARK: - Queries

    /// The identity attributes present on every add/query/update, exactly as
    /// specced in architecture §10 (the data-protection selector is omitted
    /// only by the documented test-host fallback above).
    private func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if usesDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }
}

// MARK: - Security-framework implementation

/// Internal façade over the four SecItem calls so unit tests can inject a
/// fake and assert the exact attribute dictionaries.
protocol KeychainOperations: Sendable {
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(attributes: [String: Any], query: [String: Any]) -> OSStatus
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?)
    func delete(_ query: [String: Any]) -> OSStatus
}

struct SystemKeychainOperations: KeychainOperations {
    func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func update(attributes: [String: Any], query: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, status == errSecSuccess ? result : nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}
