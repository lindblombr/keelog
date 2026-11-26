import Foundation
import CryptoKit

/// Fixture-replay ``ProviderClient`` (arch §16 testing seam): deterministic,
/// offline, records every call for assertions. Unblocks all downstream lanes
/// (pipelines, eval replay) without any network.
///
/// Matching order for `chat`:
/// 1. fixture whose `requestHash` equals the canonical SHA-256 of the
///    request — reusable (idempotent, may be hit repeatedly);
/// 2. first *unconsumed* fixture whose `requestMatch` substrings ALL appear
///    in the canonical request JSON (consumed once — lets you script a
///    sequence, e.g. truncated-then-complete);
/// 3. first *unconsumed* fixture with neither key (pure positional replay).
/// No match ⇒ `.provider(.transport)` error mentioning "no fixture".
public actor StubProvider: ProviderClient {
    public struct StubResponse: Sendable, Equatable, Codable {
        public var text: String
        public var json: JSONValue?
        public var finishReason: FinishReason
        public var usage: TokenUsage?

        public init(
            text: String,
            json: JSONValue? = nil,
            finishReason: FinishReason = .stop,
            usage: TokenUsage? = nil
        ) {
            self.text = text
            self.json = json
            self.finishReason = finishReason
            self.usage = usage
        }

        public var chatResponse: ChatResponse {
            ChatResponse(text: text, json: json, finishReason: finishReason, usage: usage)
        }
    }

    public struct FixtureExchange: Sendable, Equatable, Codable {
        public var requestHash: String?
        public var requestMatch: [String]?
        public var response: StubResponse

        public init(
            requestHash: String? = nil,
            requestMatch: [String]? = nil,
            response: StubResponse
        ) {
            self.requestHash = requestHash
            self.requestMatch = requestMatch
            self.response = response
        }
    }

    public enum RecordedCall: Sendable, Equatable {
        case chat(ChatRequest)
        case listModels
        case probe
    }

    private let fixtures: [FixtureExchange]
    private let models: [ModelInfo]
    private let capabilities: Capabilities
    private var consumed: Set<Int> = []
    private var recorded: [RecordedCall] = []

    public init(
        fixtures: [FixtureExchange],
        models: [ModelInfo] = [],
        capabilities: Capabilities = Capabilities(listModels: true)
    ) {
        self.fixtures = fixtures
        self.models = models
        self.capabilities = capabilities
    }

    /// Load a `[FixtureExchange]` JSON file (arch §16: fixtures on disk).
    public init(fixtureFile: URL) throws {
        let data = try Data(contentsOf: fixtureFile)
        self.fixtures = try JSONDecoder().decode([FixtureExchange].self, from: data)
        self.models = []
        self.capabilities = Capabilities(listModels: true)
    }

    // MARK: - ProviderClient

    public func chat(_ req: ChatRequest) async throws -> ChatResponse {
        recorded.append(.chat(req))
        let canonical = try? Self.canonicalRequestJSON(req)
        for fixture in fixtures {
            if let want = fixture.requestHash, want == Self.requestHashValue(canonical) {
                return fixture.response.chatResponse
            }
        }
        if let canonical {
            for index in fixtures.indices where !consumed.contains(index) {
                let fixture = fixtures[index]
                if let needles = fixture.requestHash == nil ? fixture.requestMatch : nil,
                   needles.allSatisfy({ canonical.contains($0) }) {
                    consumed.insert(index)
                    return fixture.response.chatResponse
                }
                if fixture.requestHash == nil, fixture.requestMatch == nil {
                    consumed.insert(index)
                    return fixture.response.chatResponse
                }
            }
        }
        throw KeelogError.provider(.transport(
            "StubProvider has no fixture for this request (hash \(Self.requestHashValue(canonical) ?? "?"))."))
    }

    public func listModels() async throws -> [ModelInfo] {
        recorded.append(.listModels)
        return models
    }

    public func probe() async throws -> Capabilities {
        recorded.append(.probe)
        return capabilities
    }

    // MARK: - Recording

    public func calls() -> [RecordedCall] { recorded }

    public func chatCalls() -> [ChatRequest] {
        recorded.compactMap { if case .chat(let r) = $0 { r } else { nil } }
    }

    public func callCount() -> Int { recorded.count }

    // MARK: - Canonical request hashing

    /// Canonical JSON of a request (sorted keys, data URLs inline) — the
    /// string both `requestHash` and `requestMatch` operate on.
    public static func canonicalRequestJSON(_ req: ChatRequest) throws -> String {
        try req.normalizedForHashing.canonicalString()
    }

    /// SHA-256 hex of ``canonicalRequestJSON(_:)-2d6px``.
    public static func requestHash(_ req: ChatRequest) -> String {
        requestHashValue(try? canonicalRequestJSON(req)) ?? ""
    }

    private static func requestHashValue(_ canonical: String?) -> String? {
        guard let canonical else { return nil }
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
