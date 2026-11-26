import Foundation
import Testing

@testable import KeelogDomain

@Test("KeelogDomain scaffold smoke")
func scaffoldSmoke() {
    #expect(KeelogDomainInfo.layerName == "KeelogDomain")
    #expect(KeelogDomainInfo.allowedImports == ["Foundation"])
}
