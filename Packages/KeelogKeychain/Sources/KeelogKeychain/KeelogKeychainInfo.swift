import Foundation
import Security

/// Scaffold placeholder (WI-001), now delegating to the WI-005 implementation.
/// Real Keychain access lives in ``KeychainStore``.
public enum KeelogKeychainInfo: Sendable {
    public static let layerName = "KeelogKeychain"

    /// Keychain service identifier (architecture §10).
    public static let serviceIdentifier = KeychainStore.standardService

    /// Class used for stored secrets (constant read only — no Keychain access).
    public static let itemClass = kSecClassGenericPassword as String
}
