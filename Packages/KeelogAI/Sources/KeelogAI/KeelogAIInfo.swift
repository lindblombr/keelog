import Foundation
import KeelogDomain

/// Scaffold marker kept from WI-001 (its smoke test proves the Domain link).
/// The real module surface landed with WI-006: `ProviderClient`, OpenAI/
/// Anthropic wire adapters, `StructuredOutput`, `CapabilityProbe`,
/// `StubProvider`. Secrets never live here — see KeelogKeychain (§10).
public enum KeelogAIInfo: Sendable {
    public static let layerName = "KeelogAI"

    /// Layering proof: KeelogAI sees KeelogDomain types (AI → Domain).
    public static func domainWiringSample() -> String { KeelogDomainInfo.layerName }
}
