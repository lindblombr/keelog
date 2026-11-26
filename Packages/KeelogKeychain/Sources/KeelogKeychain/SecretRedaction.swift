import Foundation
import os

/// Mandatory redaction middleware (architecture §14, WI-005 acceptance:
/// "redaction middleware exists and unit-tested with fake secret sentinels").
///
/// Any component that can hold a secret registers it here at the moment it
/// loads the secret; anything that logs a string that could transitively
/// contain a secret (provider error bodies, HTTP header dumps, job error
/// text) passes it through ``redact(_:)`` first. CONTEXT.md rule 5: secrets
/// never appear in logs — this is the mechanism that enforces it for the
/// App, AI, and Pipelines lanes.
///
/// Sendable without `@unchecked` via `OSAllocatedUnfairLock`.
public final class SecretRedaction: Sendable {
    /// Process-wide registry (logging is process-wide by nature). Lanes may
    /// also create private instances for scoped use or tests.
    public static let shared = SecretRedaction()

    public static let placeholder = "[REDACTED]"

    private let lock = OSAllocatedUnfairLock(initialState: [String]())

    public init() {}

    /// Registers a secret value for redaction. Empty strings are ignored;
    /// a secret shorter than 3 characters is ignored as well (it would
    /// shred ordinary prose — such values are not viable API keys anyway).
    public func register(_ secret: String) {
        guard secret.utf8.count >= 3 else { return }
        lock.withLock { secrets in
            guard !secrets.contains(secret) else { return }
            secrets.append(secret)
        }
    }

    /// Convenience that registers the secret half of an account/secret pair.
    /// The account is the non-secret endpoint id and is not registered.
    public func register(secret: String, account: String) {
        _ = account // documented: accounts are non-secret by contract
        register(secret)
    }

    public func unregister(_ secret: String) {
        lock.withLock { $0.removeAll { $0 == secret } }
    }

    public func unregisterAll() {
        lock.withLock { $0.removeAll() }
    }

    /// Number of currently registered secrets (tests/diagnostics only —
    /// values are never exposed).
    public var registeredCount: Int {
        lock.withLock(\.count)
    }

    /// True when `message` contains any registered secret. Useful as an
    /// assertion before anything reaches an `os_log` call.
    public func containsRegisteredSecret(_ message: String) -> Bool {
        let secrets = lock.withLock { $0 }
        return secrets.contains { message.contains($0) }
    }

    /// Replaces every occurrence of every registered secret with
    /// ``placeholder``. Longer secrets are replaced first so overlapping
    /// registrations cannot leave a partial fragment behind.
    public func redact(_ message: String) -> String {
        let secrets = lock.withLock { $0.sorted { $0.utf8.count > $1.utf8.count } }
        var result = message
        for secret in secrets {
            result = result.replacingOccurrences(of: secret, with: Self.placeholder)
        }
        return result
    }

    /// Stateless one-shot redaction for call sites that already know the
    /// secret(s) in play (e.g. a provider client holding one API key) and do
    /// not want to depend on shared registry state.
    public static func redact(_ message: String, secrets: some Sequence<String>) -> String {
        var result = message
        for secret in secrets where secret.utf8.count >= 3 {
            result = result.replacingOccurrences(of: secret, with: placeholder)
        }
        return result
    }
}
