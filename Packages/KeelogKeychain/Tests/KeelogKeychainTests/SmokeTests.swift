import Foundation
import Testing

@testable import KeelogKeychain

@Test("KeelogKeychain scaffold smoke: Security framework linked")
func scaffoldSmoke() {
    #expect(KeelogKeychainInfo.layerName == "KeelogKeychain")
    #expect(KeelogKeychainInfo.serviceIdentifier == "com.keelog.keys")
    // Constant read proves the Security module links; no Keychain I/O here.
    #expect(KeelogKeychainInfo.itemClass == "genp")
}
