import Foundation
import Security

/// Scaffold placeholder (WI-001). WI-005 replaces this with the
/// protocol-backed KeychainStore (generic passwords,
/// `kSecUseDataProtectionKeychain`, AfterFirstUnlockThisDeviceOnly).
public enum KeelogKeychainInfo: Sendable {
    public static let layerName = "KeelogKeychain"

    /// Keychain service identifier (architecture §10).
    public static let serviceIdentifier = "com.keelog.keys"

    /// Class used for stored secrets (constant read only — no Keychain access).
    public static let itemClass = kSecClassGenericPassword as String
}
