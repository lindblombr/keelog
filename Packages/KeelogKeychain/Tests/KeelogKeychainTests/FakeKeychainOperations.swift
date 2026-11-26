import Foundation
import os
import Security
@testable import KeelogKeychain

/// One recorded SecItem call with the security-relevant attributes extracted
/// into Sendable fields so tests can assert the exact attribute dictionary
/// without ever storing `Any` across concurrency domains.
struct RecordedCall: Sendable {
    let operation: String // "add" | "update" | "copyMatching" | "delete"
    let className: String?
    let service: String?
    let account: String?
    let accessible: String?
    let usesDataProtectionKeychain: Bool?
    let value: Data?
    let comment: String?

    init(operation: String, attributes: [String: Any]) {
        self.operation = operation
        self.className = attributes[kSecClass as String] as? String
        self.service = attributes[kSecAttrService as String] as? String
        self.account = attributes[kSecAttrAccount as String] as? String
        self.accessible = attributes[kSecAttrAccessible as String] as? String
        self.usesDataProtectionKeychain = attributes[kSecUseDataProtectionKeychain as String] as? Bool
        self.value = attributes[kSecValueData as String] as? Data
        self.comment = attributes[kSecAttrComment as String] as? String
    }
}

/// In-memory fake of the SecItem façade. Mimics duplicate/not-found behavior
/// of the real Keychain and lets tests force arbitrary OSStatus values.
final class FakeKeychainOperations: KeychainOperations, Sendable {
    private struct State {
        struct Item {
            var value: Data
            var comment: String?
        }
        var items: [String: Item] = [:]
        var calls: [RecordedCall] = []
        var overrideAddStatus: OSStatus?
        var overrideUpdateStatus: OSStatus?
        var overrideCopyStatus: OSStatus?
        var overrideDeleteStatus: OSStatus?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var recordedCalls: [RecordedCall] { lock.withLock(\.calls) }

    func setNextAddStatus(_ status: OSStatus?) { lock.withLock { $0.overrideAddStatus = status } }
    func setNextUpdateStatus(_ status: OSStatus?) { lock.withLock { $0.overrideUpdateStatus = status } }
    func setNextCopyStatus(_ status: OSStatus?) { lock.withLock { $0.overrideCopyStatus = status } }
    func setNextDeleteStatus(_ status: OSStatus?) { lock.withLock { $0.overrideDeleteStatus = status } }

    func add(_ attributes: [String: Any]) -> OSStatus {
        let call = RecordedCall(operation: "add", attributes: attributes)
        return lock.withLock { state in
            state.calls.append(call)
            if let override = state.overrideAddStatus {
                state.overrideAddStatus = nil
                return override
            }
            guard let account = call.account else { return errSecParam }
            guard state.items[account] == nil else { return errSecDuplicateItem }
            state.items[account] = State.Item(value: call.value ?? Data(), comment: call.comment)
            return errSecSuccess
        }
    }

    func update(attributes: [String: Any], query: [String: Any]) -> OSStatus {
        let call = RecordedCall(operation: "update", attributes: attributes)
        let queryCall = RecordedCall(operation: "query", attributes: query)
        return lock.withLock { state in
            state.calls.append(queryCall)
            state.calls.append(call)
            if let override = state.overrideUpdateStatus {
                state.overrideUpdateStatus = nil
                return override
            }
            guard let account = queryCall.account, state.items[account] != nil else {
                return errSecItemNotFound
            }
            if let value = call.value { state.items[account]?.value = value }
            if let comment = call.comment { state.items[account]?.comment = comment }
            return errSecSuccess
        }
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        let call = RecordedCall(operation: "copyMatching", attributes: query)
        let wantsData = (query[kSecReturnData as String] != nil)
        let wantsAttributes = (query[kSecReturnAttributes as String] != nil)
        // Keep the lock result Sendable; build the AnyObject payload outside.
        let outcome: (status: OSStatus, value: Data?, comment: String?, account: String?) = lock.withLock { state in
            state.calls.append(call)
            if let override = state.overrideCopyStatus {
                state.overrideCopyStatus = nil
                return (override, nil, nil, nil)
            }
            guard let account = call.account, let item = state.items[account] else {
                return (errSecItemNotFound, nil, nil, nil)
            }
            return (errSecSuccess, item.value, item.comment, account)
        }
        guard outcome.status == errSecSuccess else { return (outcome.status, nil) }
        if wantsData { return (errSecSuccess, outcome.value as AnyObject?) }
        if wantsAttributes {
            let attrs: [String: Any] = [
                kSecAttrAccount as String: outcome.account as Any,
                kSecAttrComment as String: outcome.comment as Any,
            ]
            return (errSecSuccess, attrs as NSDictionary)
        }
        return (errSecSuccess, nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        let call = RecordedCall(operation: "delete", attributes: query)
        return lock.withLock { state in
            state.calls.append(call)
            if let override = state.overrideDeleteStatus {
                state.overrideDeleteStatus = nil
                return override
            }
            guard let account = call.account, state.items[account] != nil else {
                return errSecItemNotFound
            }
            state.items[account] = nil
            return errSecSuccess
        }
    }
}
