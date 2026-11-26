import Foundation
import os

/// In-memory ``SecretStore`` for tests, mocks, and offline dev (WI-005).
///
/// Sendable without `@unchecked` by guarding state with
/// `OSAllocatedUnfairLock` (the protocol requirements are synchronous per the
/// card, so an actor is not an option).
public final class InMemorySecretStore: SecretStore, Sendable {
    private struct State {
        var secrets: [String: String] = [:]
        var labels: [String: String] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func get(account: String) throws -> String? {
        lock.withLock { $0.secrets[account] }
    }

    public func set(_ secret: String, account: String) throws {
        lock.withLock { $0.secrets[account] = secret }
    }

    public func delete(account: String) throws {
        lock.withLock {
            $0.secrets[account] = nil
            $0.labels[account] = nil
        }
    }

    /// Label-aware variant mirroring ``KeychainStore/set(_:account:label:)``.
    public func set(_ secret: String, account: String, label: String) throws {
        lock.withLock {
            $0.secrets[account] = secret
            $0.labels[account] = label
        }
    }

    /// Mirrors ``KeychainStore/comment(account:)``.
    public func comment(account: String) throws -> String? {
        lock.withLock { state in
            state.labels[account].map { KeychainStore.comment(forLabel: $0) }
        }
    }

    /// Snapshot of all stored accounts — test convenience.
    public func storedAccounts() -> [String] {
        lock.withLock { Array($0.secrets.keys).sorted() }
    }
}
