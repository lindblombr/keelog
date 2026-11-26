import Foundation
import Security
import Testing
@testable import KeelogKeychain

/// Unit-level checks on the exact Keychain attribute dictionaries produced by
/// ``KeychainStore`` (architecture §10) and its typed error mapping — all
/// against the fake façade, never the real Keychain.
@Test("set() emits exactly the §10 attribute set on SecItemAdd")
func setWritesExactAttributes() throws {
    let fake = FakeKeychainOperations()
    let store = KeychainStore(service: KeychainStore.testService, ops: fake)

    try store.set(sentinelSecret, account: "endpoint-42", label: "Anthropic")

    let add = try #require(fake.recordedCalls.first)
    #expect(add.operation == "add")
    #expect(add.className == (kSecClassGenericPassword as String))
    #expect(add.className == "genp")
    #expect(add.service == KeychainStore.testService)
    #expect(add.account == "endpoint-42")
    #expect(add.usesDataProtectionKeychain == true)
    #expect(add.accessible == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
    #expect(add.value == Data(sentinelSecret.utf8))
    #expect(add.comment == "Keelog — Anthropic")
    // The secret itself never lands in the label/comment attribute.
    #expect(add.comment?.contains(sentinelSecret) == false)
    // Exactly one call — no silent extra Keychain traffic.
    #expect(fake.recordedCalls.count == 1)
}

@Test("Every query/delete path carries the same §10 identity attributes")
func queryPathsCarryIdentityAttributes() throws {
    let fake = FakeKeychainOperations()
    let store = KeychainStore(service: KeychainStore.testService, ops: fake)

    try store.set(sentinelSecret, account: "endpoint-42")
    _ = try store.get(account: "endpoint-42")
    try store.delete(account: "endpoint-42")

    for call in fake.recordedCalls where call.operation != "add" {
        #expect(call.className == (kSecClassGenericPassword as String))
        #expect(call.service == KeychainStore.testService)
        #expect(call.account == "endpoint-42")
        #expect(call.usesDataProtectionKeychain == true)
    }
}

@Test("overwrite routes through SecItemUpdate and refreshes value + comment")
func overwriteUpdatesInPlace() throws {
    let fake = FakeKeychainOperations()
    let store = KeychainStore(service: KeychainStore.testService, ops: fake)

    try store.set(sentinelSecret, account: "endpoint-42", label: "Old Label")
    try store.set(sentinelRotation, account: "endpoint-42", label: "OpenAI")

    // Second set = duplicate add attempt, then update (query + change dicts).
    let updateChange = fake.recordedCalls.last
    #expect(updateChange?.operation == "update")
    #expect(updateChange?.value == Data(sentinelRotation.utf8))
    #expect(updateChange?.comment == "Keelog — OpenAI")

    // Read back through the façade: value and label both moved.
    #expect(try store.get(account: "endpoint-42") == sentinelRotation)
    #expect(try store.comment(account: "endpoint-42") == "Keelog — OpenAI")
    #expect(try store.comment(account: "endpoint-42")?.contains(sentinelRotation) == false)
}

@Test("not-found maps to nil (get) / no-op (delete), never an error")
func notFoundIsNotAnError() throws {
    let fake = FakeKeychainOperations()
    let store = KeychainStore(service: KeychainStore.testService, ops: fake)

    #expect(try store.get(account: "ghost") == nil)
    try store.delete(account: "ghost")
    #expect(try store.comment(account: "ghost") == nil)
}

@Test("unexpected OSStatus surfaces typed error carrying the code, never the secret")
func unexpectedStatusIsTyped() throws {
    let fake = FakeKeychainOperations()
    let store = KeychainStore(service: KeychainStore.testService, ops: fake)
    try store.set(sentinelSecret, account: "endpoint-42")

    // get: hard copy failure
    fake.setNextCopyStatus(-50) // errSecParam — anything not 0/-25308
    #expect(throws: KeychainError.unexpectedStatus(-50, operation: "copyMatching")) {
        _ = try store.get(account: "endpoint-42")
    }

    // set: add fails with an unexpected status
    fake.setNextAddStatus(-25291) // errSecAuthFailed
    #expect(throws: KeychainError.unexpectedStatus(-25291, operation: "add")) {
        try store.set(sentinelRotation, account: "endpoint-99")
    }

    // set overwrite: update reports a vanished item -> typed itemNotFound
    fake.setNextUpdateStatus(errSecItemNotFound)
    #expect(throws: KeychainError.itemNotFound(account: "endpoint-42")) {
        try store.set(sentinelRotation, account: "endpoint-42")
    }

    // delete: real failure must throw so the §10 "couldn't remove key" path fires
    fake.setNextDeleteStatus(-25308 - 1)
    #expect(throws: KeychainError.unexpectedStatus(-25309, operation: "delete")) {
        try store.delete(account: "endpoint-42")
    }
}

@Test("error descriptions and labels are secret-free (sentinel leak check)")
func noSecretMaterialInErrorsOrLabels() throws {
    let fake = FakeKeychainOperations()
    let store = KeychainStore(service: KeychainStore.testService, ops: fake)
    try store.set(sentinelSecret, account: "endpoint-42", label: "Anthropic")

    fake.setNextCopyStatus(-50)
    var thrown: (any Error)?
    do { _ = try store.get(account: "endpoint-42") } catch { thrown = error }
    let error = try #require(thrown)
    let described = String(describing: error) + " " + (error.localizedDescription)
    #expect(!described.contains(sentinelSecret))
    #expect(!described.contains("sk-fake"))
    #expect(described.contains("-50")) // the code IS surfaced, per card

    // Corrupt payload path: invalidData carries no payload either.
    let corruptFake = FakeKeychainOperations()
    let corruptStore = KeychainStore(service: KeychainStore.testService, ops: corruptFake)
    try corruptStore.set(sentinelSecret, account: "endpoint-42")
    // Force stored bytes to be invalid UTF-8 by replaying an add with bad data
    // directly through the fake façade.
    _ = corruptFake.add([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: KeychainStore.testService,
        kSecAttrAccount as String: "corrupt-account",
        kSecValueData as String: Data([0xC3, 0x28, 0xA0, 0xFF]),
    ])
    #expect(throws: KeychainError.invalidData(account: "corrupt-account")) {
        _ = try corruptStore.get(account: "corrupt-account")
    }
}
