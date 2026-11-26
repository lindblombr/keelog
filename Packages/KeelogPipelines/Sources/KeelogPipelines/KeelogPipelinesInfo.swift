import Foundation
import KeelogAI
import KeelogDomain
import KeelogPersistence

/// Scaffold placeholder (WI-001). Feature pipelines land in WI-007+ as
/// one-stage-per-file actors over repos + ProviderClient.
public enum KeelogPipelinesInfo: Sendable {
    public static let layerName = "KeelogPipelines"

    /// Layering proof: Pipelines sees both middle layers above Domain.
    public static func wiringSample() -> String {
        "\(KeelogAIInfo.layerName)+\(KeelogPersistenceInfo.layerName)→\(KeelogDomainInfo.layerName)"
    }
}
