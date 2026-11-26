import Foundation
import Security
import Testing
@testable import KeelogKeychain

/// Shared contract every ``SecretStore`` must satisfy (set/get/overwrite/
/// delete/not-found). Run against both the fake-backed ``KeychainStore`` and
/// ``InMemorySecretStore`` so the façade parity is proven at unit level
/// (WI-005: "using KeychainStore against a façade-injected fake at unit level").
///
/// Fake sentinel used across the suite — anything matching this appearing in
/// an error description or comment is a leak.
let sentinelSecret = "sk-fake-SENTI...3456"
let sentinelRotation = "sk-fake-SENTI...9012"

func verifySecretStoreContract(_ store: some SecretStore) throws {
    let account = "endpoint-\(UUID().uuidString)"

    // not-found
    #expect(try store.get(account: account) == nil, "fresh account must read as nil")

    // set + get
    try store.set(sentinelSecret, account: account)
    #expect(try store.get(account: account) == sentinelSecret)

    // overwrite
    try store.set(sentinelRotation, account: account)
    #expect(try store.get(account: account) == sentinelRotation)

    // delete + idempotent delete
    try store.delete(account: account)
    #expect(try store.get(account: account) == nil)
    try store.delete(account: account) // must not throw for missing account
}

@Test("SecretStore contract — KeychainStore over fake SecItem façade")
func keychainStoreContract() throws {
    let store = KeychainStore(service: KeychainStore.testService, ops: FakeKeychainOperations())
    try verifySecretStoreContract(store)
}

@Test("SecretStore contract — InMemorySecretStore")
func inMemoryContract() throws {
    try verifySecretStoreContract(InMemorySecretStore())
}

@Test("InMemorySecretStore: accounts are isolated; labels + snapshots work")
func inMemoryDetails() throws {
    let store = InMemorySecretStore()
    try store.set("a-secret-value", account: "ep-1", label: "Anthropic")
    try store.set("b-secret-value", account: "ep-2")

    #expect(try store.get(account: "ep-1") == "a-secret-value")
    #expect(try store.get(account: "ep-2") == "b-secret-value")
    #expect(try store.comment(account: "ep-1") == "Keelog — Anthropic")
    #expect(try store.comment(account: "ep-1")?.contains("a-secret-value") == false)
    #expect(store.storedAccounts() == ["ep-1", "ep-2"])

    try store.delete(account: "ep-1")
    #expect(try store.get(account: "ep-1") == nil)
    #expect(try store.comment(account: "ep-1") == nil)
    #expect(store.storedAccounts() == ["ep-2"])
}
