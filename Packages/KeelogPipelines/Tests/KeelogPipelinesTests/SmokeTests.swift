import Foundation
import KeelogAI
import KeelogDomain
import KeelogPersistence
import Testing

@testable import KeelogPipelines

@Test("KeelogPipelines scaffold smoke: layering deps wired")
func scaffoldSmoke() {
    #expect(KeelogPipelinesInfo.layerName == "KeelogPipelines")
    #expect(KeelogPipelinesInfo.wiringSample() == "KeelogAI+KeelogPersistence→KeelogDomain")
    #expect(KeelogAIInfo.domainWiringSample() == KeelogDomainInfo.layerName)
    #expect(!KeelogPersistenceInfo.sqliteVersion().isEmpty)
}
