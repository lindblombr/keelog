import Foundation

/// App-wide error taxonomy (architecture §14). Defined in KeelogAI because
/// WI-006 is the lane that must produce the `.provider` / `.unparseable`
/// members; every payload string in `.provider`/`.unparseable`/`.storage` has
/// already passed through `SecretRedaction` at the throw site (docs/04 §4.6
/// sentinel contract), so `localizedDescription` is always log-safe.
///
/// NOTE for the App lane (contract): if a later work item promotes
/// `KeelogError` into KeelogDomain, this declaration moves verbatim — the
/// case list below is the §14 contract, nothing AI-specific leaked into it.
public enum KeelogError: Error, Sendable, Equatable, CustomStringConvertible {
    case duplicate(what: String)
    case needsVessel
    case noProviderConfigured
    case provider(ProviderError)
    case unparseable(raw: String)
    case storage(String)
    case unsupportedFormat(String)

    /// `.provider(.unauthorized/.rateLimited/.server/.transport/.truncated)`
    /// per architecture §14. `.truncated` carries the raw model payload so the
    /// job can persist it to `documents.raw_extraction` (§12) — never a
    /// partial parse.
    public enum ProviderError: Error, Sendable, Equatable {
        /// HTTP 401/403. Message is plain-language (glossary §3: no "API key"
        /// wording outside Advanced settings) and secret-free.
        case unauthorized(String)
        /// 429 (or 5xx-after-retries? no — that is `.server`) after the
        /// retry policy was exhausted.
        case rateLimited(String)
        /// 5xx / non-2xx after retries, or an undecodable success envelope.
        case server(status: Int, message: String)
        /// Connection/timeout/decoding-level failure, or refused endpoint
        /// configuration (insecure URL, invalid URL).
        case transport(String)
        /// Model output hit the token limit. `raw` = last raw text payload.
        case truncated(raw: String?)
    }

    public var description: String {
        switch self {
        case .duplicate(let what): "Duplicate: \(what)"
        case .needsVessel: "Pick which boat this belongs to first."
        case .noProviderConfigured: "No AI helper is set up yet."
        case .provider(let e): "AI helper: \(e.description)"
        case .unparseable(let raw):
            "The reply couldn't be read as JSON. Raw payload attached (\(raw.count) chars)."
        case .storage(let message): "Storage: \(message)"
        case .unsupportedFormat(let what): "Unsupported format: \(what)"
        }
    }
}

extension KeelogError.ProviderError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .unauthorized(let m): m
        case .rateLimited(let m): m
        case .server(let status, let m): "HTTP \(status): \(m)"
        case .transport(let m): m
        case .truncated(let raw):
            raw == nil
                ? "The reply was cut off before it was complete."
                : "The reply was cut off before it was complete (raw payload attached)."
        }
    }
}
