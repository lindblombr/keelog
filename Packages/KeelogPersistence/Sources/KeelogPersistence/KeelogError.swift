import Foundation

/// App error taxonomy (architecture §14) plus the WI-004 storage case.
///
/// **Placement note (WI-004):** §14 defines `KeelogError` app-wide, but no
/// package had claimed it yet and WI-004's scope is `KeelogPersistence`
/// only, so the type lives here (Pipelines/App can import it; `Domain` must
/// stay import-free of it — CONTEXT rule 2). If a later lane needs it in
/// `KeelogAI` (which cannot import Persistence), the orchestrator should
/// promote the taxonomy to a shared module rather than let two `KeelogError`
/// types coexist.
public enum KeelogError: Error, Sendable, Equatable, CustomStringConvertible {
    /// A unique-constraint collision the app treats as a domain duplicate
    /// (document sha256, invoice dedupe key, …). Payload describes *what*,
    /// never carries secret material.
    case duplicate(what: String)
    /// An import/document has no vessel assigned yet (intake flow).
    case needsVessel
    /// No enabled `provider_endpoints` row exists.
    case noProviderConfigured
    /// Provider transport/protocol failures (§14 `.provider(…)`).
    case provider(ProviderFailure)
    /// Model JSON that failed schema/parse after the one repair retry (§12).
    case unparseable(raw: String)
    /// Unexpected SQLite/IO failure outside the mapped cases.
    case storage(detail: String)
    /// A stored row cannot be decoded: invalid enum string, unparseable
    /// UUID/date, or corrupt provenance blob. `id` is the row's primary key
    /// so the caller can point at the offending record (WI-004 card).
    case storageCorrupt(id: String)
    /// Dropped file is not one of the FR-2 supported types.
    case unsupportedFormat(String)

    /// §14 `.provider(.unauthorized/.rateLimited/.server/.transport/.truncated)`
    public enum ProviderFailure: String, Sendable, Equatable, CaseIterable {
        case unauthorized
        case rateLimited
        case server
        case transport
        case truncated
    }

    public var description: String {
        switch self {
        case let .duplicate(what): "duplicate: \(what)"
        case .needsVessel: "a vessel must be selected for this operation"
        case .noProviderConfigured: "no AI provider is configured"
        case let .provider(failure): "provider failure: \(failure.rawValue)"
        case .unparseable: "model output unparseable (raw payload saved)"
        case let .storage(detail): "storage failure: \(detail)"
        case let .storageCorrupt(id): "stored row is corrupt and cannot be decoded (id: \(id))"
        case let .unsupportedFormat(what): "unsupported file format: \(what)"
        }
    }
}
