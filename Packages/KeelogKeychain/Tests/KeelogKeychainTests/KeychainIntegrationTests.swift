import Foundation
import Security
import Testing
@testable import KeelogKeychain

/// Real-Keychain integration tests. CI-safe: skipped unless the developer opts
/// in with `KEELOG_RUN_KEYCHAIN_TESTS=1` (WI-005). Entries are written under
/// the test-only service `com.keelog.keys.test` with random accounts and are
/// deleted via `SecItemDelete` in a `defer` — even if assertions fail.
private let keychainIntegrationEnabled =
    ProcessInfo.processInfo.environment["KEELOG_RUN_KEYCHAIN_TESTS"] == "1"

private func dpQuery(account: String) -> [String: Any] {
    [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: KeychainStore.testService,
        kSecAttrAccount as String: account,
        kSecUseDataProtectionKeychain as String: true,
    ]
}

private func fileBackedQuery(account: String) -> [String: Any] {
    [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: KeychainStore.testService,
        kSecAttrAccount as String: account,
    ]
}

/// Plan-time probe (only evaluated when the env gate is open, via `&&`
/// short-circuit): can this process actually reach the data-protection
/// Keychain? Unsigned CLI/test binaries on macOS get
/// `errSecMissingEntitlement (-34018)` because that keychain requires the
/// provisioning profile a signed app bundle carries. Verified on the dev
/// host 2026-11-25. Leaves no residue: deletes on success.
private func dataProtectionKeychainAvailable() -> Bool {
    let account = "w005-dp-probe-\(UUID().uuidString)"
    var attributes = dpQuery(account: account)
    attributes[kSecValueData as String] = Data("probe".utf8)
    guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { return false }
    SecItemDelete(dpQuery(account: account) as CFDictionary)
    return true
}

@Suite(
    "Keychain integration (real Security framework)",
    .enabled(if: keychainIntegrationEnabled, "set KEELOG_RUN_KEYCHAIN_TESTS=1 to run")
)
struct KeychainIntegrationTests {
    /// Sentinel that must never appear in labels/comments.
    private let sentinel = "sk-test-SENTI...4b0e"
    private let rotated = "sk-test-SENTI...7777"

    /// The spec-exact production path (public `KeychainStore` init,
    /// data-protection Keychain). Runs on hosts where the probe passes —
    /// e.g. once this package is exercised from the signed app test bundle.
    @Test(
        "production path: data-protection Keychain round-trip",
        .enabled(
            if: keychainIntegrationEnabled && dataProtectionKeychainAvailable(),
            "host process lacks the provisioning profile for the data-protection Keychain (-34018)"
        )
    )
    func productionDataProtectionPath() throws {
        let account = "w005-integration-\(UUID().uuidString)"
        defer { SecItemDelete(dpQuery(account: account) as CFDictionary) }

        let store = KeychainStore(service: KeychainStore.testService) // production init
        try roundTripThroughRealSecurityFramework(store, account: account)

        // Re-create for a raw attribute readback: only the data-protection
        // Keychain echoes kSecAttrAccessible back.
        var add = dpQuery(account: account)
        add[kSecValueData as String] = Data(sentinel.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrComment as String] = "Keelog — Integration Test Endpoint"
        #expect(SecItemAdd(add as CFDictionary, nil) == errSecSuccess)
        defer { SecItemDelete(dpQuery(account: account) as CFDictionary) }

        var attributeQuery = dpQuery(account: account)
        attributeQuery[kSecReturnAttributes as String] = kCFBooleanTrue
        attributeQuery[kSecMatchLimit as String] = kSecMatchLimitOne
        var attributes: CFTypeRef?
        #expect(SecItemCopyMatching(attributeQuery as CFDictionary, &attributes) == errSecSuccess)
        let attrs = try #require(attributes as? [String: Any])
        #expect(attrs[kSecAttrAccessible as String] as? String
            == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        #expect((attrs[kSecAttrComment as String] as? String)?.contains(sentinel) == false)
    }

    /// Live round-trip against the real Security framework and the real
    /// per-user keychain on hosts where the data-protection Keychain is
    /// entitlement-gated for unsigned test binaries (the dev host today).
    /// Exercises the identical `KeychainStore` wrapper code against real
    /// `SecItem*` calls; only the keychain *selection* attribute differs from
    /// production, and the unit suite pins §10's exact production attributes.
    @Test("live round-trip via real SecItem calls (file-backed fallback where entitlement-gated)")
    func liveRoundTripFileBackedFallback() throws {
        let account = "w005-integration-\(UUID().uuidString)"
        defer { SecItemDelete(fileBackedQuery(account: account) as CFDictionary) }

        let store = KeychainStore(
            service: KeychainStore.testService,
            ops: SystemKeychainOperations(),
            usesDataProtectionKeychain: false
        )
        try roundTripThroughRealSecurityFramework(store, account: account)

        // Label survives a real attribute read. The file-backed keychain does
        // not echo kSecAttrAccessible (data-protection-only), which is why
        // the production test owns that readback assertion.
        var fresh = fileBackedQuery(account: account)
        fresh[kSecValueData as String] = Data(sentinel.utf8)
        fresh[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        fresh[kSecAttrComment as String] = "Keelog — Integration Test Endpoint"
        #expect(SecItemAdd(fresh as CFDictionary, nil) == errSecSuccess)
        defer { SecItemDelete(fileBackedQuery(account: account) as CFDictionary) }

        var attributeQuery = fileBackedQuery(account: account)
        attributeQuery[kSecReturnAttributes as String] = kCFBooleanTrue
        attributeQuery[kSecMatchLimit as String] = kSecMatchLimitOne
        var attributes: CFTypeRef?
        #expect(SecItemCopyMatching(attributeQuery as CFDictionary, &attributes) == errSecSuccess)
        let attrs = try #require(attributes as? [String: Any])
        #expect(attrs[kSecAttrComment as String] as? String == "Keelog — Integration Test Endpoint")
        #expect((attrs[kSecAttrComment as String] as? String)?.contains(sentinel) == false)
    }

    /// Set/get/label/overwrite/delete/not-found through the wrapper against
    /// the real Security framework (either keychain selection).
    private func roundTripThroughRealSecurityFramework(
        _ store: KeychainStore, account: String
    ) throws {
        let label = "Integration Test Endpoint"

        try store.delete(account: account) // pre-clean interrupted runs
        #expect(try store.get(account: account) == nil)

        try store.set(sentinel, account: account, label: label)
        #expect(try store.get(account: account) == sentinel)

        let comment = try #require(try store.comment(account: account))
        #expect(comment == "Keelog — Integration Test Endpoint")
        #expect(!comment.contains(sentinel))

        try store.set(rotated, account: account, label: "Integration Test Endpoint v2")
        #expect(try store.get(account: account) == rotated)
        #expect(try store.comment(account: account) == "Keelog — Integration Test Endpoint v2")

        try store.delete(account: account)
        #expect(try store.get(account: account) == nil)
        try store.delete(account: account) // idempotent
    }
}
