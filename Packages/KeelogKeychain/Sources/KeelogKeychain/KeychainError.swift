import Foundation

/// Typed Keychain errors (WI-005: "item-not-found ≠ unexpected;
/// unexpected-OSStatus surfaces typed error with code, no key material").
///
/// No case carries secret material — `account` is the non-secret endpoint id
/// (architecture §5: `provider_endpoints.id`), and OSStatus is an integer.
/// `description` is therefore safe to log.
public enum KeychainError: Error, Equatable, CustomStringConvertible {
    /// `errSecItemNotFound`, surfaced where "absence" is meaningful to the
    /// caller (e.g. a required key vanished between add-duplicate and update).
    /// ``SecretStore/get(account:)`` maps this to nil rather than throwing.
    case itemNotFound(account: String)

    /// An OSStatus we did not expect for this operation. Carries the numeric
    /// code so support can diagnose without ever seeing key material.
    case unexpectedStatus(OSStatus, operation: String)

    /// Stored bytes were not valid UTF-8 — corruption or a foreign writer.
    /// Carries only the account, never the payload.
    case invalidData(account: String)

    public var description: String {
        switch self {
        case .itemNotFound(let account):
            "Keychain item not found for account '\(account)'."
        case .unexpectedStatus(let status, let operation):
            "Unexpected Keychain OSStatus \(Int(status)) during \(operation)."
        case .invalidData(let account):
            "Keychain item for account '\(account)' is not valid UTF-8."
        }
    }
}
