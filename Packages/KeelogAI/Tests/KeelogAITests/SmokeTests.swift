import Foundation
import KeelogDomain
import Testing

@testable import KeelogAI

@Test("KeelogAI scaffold smoke: domain dependency wired")
func scaffoldSmoke() {
    #expect(KeelogAIInfo.layerName == "KeelogAI")
    #expect(KeelogAIInfo.domainWiringSample() == KeelogDomainInfo.layerName)
}
