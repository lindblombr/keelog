import Foundation
import KeelogDomain

/// Scaffold placeholder (WI-001). WI-006 replaces this with ProviderClient,
/// OpenAI/Anthropic wire adapters, StructuredOutput, CapabilityProbe and
/// StubProvider. Secrets never live here — see KeelogKeychain (§10).
public enum KeelogAIInfo: Sendable {
    public static let layerName = "KeelogAI"

    /// Layering proof: KeelogAI sees KeelogDomain types (AI → Domain).
    public static func domainWiringSample() -> String { KeelogDomainInfo.layerName }
}
