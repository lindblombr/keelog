import Foundation

// MARK: - ProviderClient (architecture §10)

/// The single AI surface of the app. Both wire adapters (OpenAI, Anthropic)
/// and the offline `StubProvider` implement exactly this protocol, so
/// provider churn never leaks into pipelines (arch §10, ADR-001).
public protocol ProviderClient: Sendable {
    /// Structured chat via `req.schema` (wire-level enforcement per §10).
    func chat(_ req: ChatRequest) async throws -> ChatResponse
    /// Wire models list (`GET {base}/models` / `GET {base}/v1/models`).
    func listModels() async throws -> [ModelInfo]
    /// Ping + feature flags. Failures set flags false — never fatal (§10,
    /// WI-006 card); a throw means nothing at all could be verified.
    func probe() async throws -> Capabilities
}

// MARK: - Chat types

public enum ChatRole: String, Codable, Sendable {
    case user
    case assistant
}

/// One piece of message content. Request-level `images`/`pdf` on
/// ``ChatRequest`` are appended to the last user message by the adapters,
/// so blocks exist mainly for callers that need interleaved ordering.
public enum ContentBlock: Sendable, Equatable {
    case text(String)
    case image(ImagePart)
    case pdf(PDFPart)
}

public struct ChatMessage: Sendable, Equatable {
    public var role: ChatRole
    public var blocks: [ContentBlock]

    public init(role: ChatRole, text: String) {
        self.role = role
        self.blocks = [.text(text)]
    }

    public init(role: ChatRole, blocks: [ContentBlock]) {
        self.role = role
        self.blocks = blocks
    }

    /// All text blocks joined (what the wires send for plain turns).
    public var text: String {
        blocks.compactMap { if case .text(let t) = $0 { t } else { nil } }
            .joined(separator: "\n")
    }
}

/// Raw image bytes + UTI-ish media type (`image/jpeg`, `image/png`, …).
/// OpenAI wire: `image_url` data URL; Anthropic wire: base64 `image` block.
public struct ImagePart: Sendable, Equatable {
    public var data: Data
    public var mediaType: String

    public init(data: Data, mediaType: String) {
        self.data = data
        self.mediaType = mediaType
    }

    /// `data:<mediaType>;base64,<payload>` — the OpenAI `image_url` form.
    public var dataURL: String {
        "data:\(mediaType);base64,\(data.base64EncodedString())"
    }
}

/// A PDF attachment. Anthropic wire: `document` base64 block; OpenAI wire:
/// `file` content part with `file_data` data URL (only when the endpoint's
/// `pdf` capability is true — otherwise pages are rasterized upstream).
public struct PDFPart: Sendable, Equatable {
    public var data: Data
    public var filename: String

    public init(data: Data, filename: String = "document.pdf") {
        self.data = data
        self.filename = filename
    }

    public var dataURL: String {
        "data:application/pdf;base64,\(data.base64EncodedString())"
    }
}

/// Why a generation stopped, mapped from `finish_reason` (OpenAI) and
/// `stop_reason` (Anthropic) — see the adapters for the exact tables.
public enum FinishReason: String, Codable, Sendable {
    case stop
    case length
    case toolUse
    case contentFilter
    case unknown
}

public struct TokenUsage: Sendable, Equatable, Codable {
    public var inputTokens: Int?
    public var outputTokens: Int?

    public init(inputTokens: Int? = nil, outputTokens: Int? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

/// One chat turn to a provider. `schema` is enforced wire-side (§10);
/// `webSearch` is honored only when the endpoint's capability flag is true
/// (arch §7/§10) — otherwise adapters fall back to a plain call and log it.
public struct ChatRequest: Sendable, Equatable {
    public var system: String?
    public var messages: [ChatMessage]
    public var schema: JSONSchema?
    public var images: [ImagePart]
    public var pdf: PDFPart?
    public var maxTokens: Int
    /// Overrides the client's default model (e.g. route to `visionModel`).
    public var model: String?
    public var webSearch: Bool
    /// Set when Keelog browsed the web itself and this helper only reads
    /// what Keelog fetched: the one-line call summary (e.g. "looked up on
    /// the web · 3 pages read") for the call log and the Activity tape.
    /// Deliberately NOT part of `normalizedForHashing` — it is a label
    /// about the call, not request content, so recorded fixtures and
    /// stub hashes stay byte-stable across this field's existence.
    public var webLookupSummary: String?

    public init(
        system: String? = nil,
        messages: [ChatMessage],
        schema: JSONSchema? = nil,
        images: [ImagePart] = [],
        pdf: PDFPart? = nil,
        maxTokens: Int = 2048,
        model: String? = nil,
        webSearch: Bool = false,
        webLookupSummary: String? = nil
    ) {
        self.system = system
        self.messages = messages
        self.schema = schema
        self.images = images
        self.pdf = pdf
        self.maxTokens = maxTokens
        self.model = model
        self.webSearch = webSearch
        self.webLookupSummary = webLookupSummary
    }

    /// System/user/attachment turns flattened for StubProvider hashing.
    var normalizedForHashing: JSONValue {
        var obj: [String: JSONValue] = [
            "maxTokens": .int(maxTokens),
            "messages": .array(messages.map { message in
                .object([
                    "blocks": .array(message.blocks.map { block in
                        switch block {
                        case .text(let t): .object(["t": .string(t)])
                        case .image(let p): .object(["img": .string(p.dataURL), "mt": .string(p.mediaType)])
                        case .pdf(let p): .object(["pdf": .string(p.dataURL), "fn": .string(p.filename)])
                        }
                    }),
                    "role": .string(message.role.rawValue),
                ])
            }),
            "webSearch": .bool(webSearch),
        ]
        if let system { obj["system"] = .string(system) }
        if let schema {
            obj["schema"] = .object([
                "description": .string(schema.description),
                "name": .string(schema.name),
                "root": schema.root,
            ])
        }
        if let model { obj["model"] = .string(model) }
        if let pdf { obj["pdfName"] = .string(pdf.filename) }
        if !images.isEmpty {
            obj["images"] = .array(images.map { .string($0.mediaType) })
        }
        return .object(obj)
    }
}

/// A provider reply. `json` is the schema-enforced payload when a schema was
/// requested and the wire delivered parseable structured output; `text` is
/// always the best-effort prose (tool-use inputs included for Anthropic).
public struct ChatResponse: Sendable, Equatable {
    public var text: String
    public var json: JSONValue?
    public var finishReason: FinishReason
    public var usage: TokenUsage?

    public init(
        text: String,
        json: JSONValue? = nil,
        finishReason: FinishReason,
        usage: TokenUsage? = nil
    ) {
        self.text = text
        self.json = json
        self.finishReason = finishReason
        self.usage = usage
    }
}

// MARK: - Models & capabilities (DEFINED IN KeelogAI — orchestrator ruling)

/// One entry of the provider's model list. The App lane maps persistence-side
/// preset data onto this type; persistence-side storage must not reach here.
public struct ModelInfo: Sendable, Equatable, Codable {
    public var id: String
    public var displayName: String?
    public var created: Date?
    public var owner: String?

    public init(
        id: String,
        displayName: String? = nil,
        created: Date? = nil,
        owner: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.created = created
        self.owner = owner
    }
}

/// Endpoint capability flags (arch §10 table; `provider_endpoints.capabilities`
/// JSON leaf `{vision,pdf,webSearch,listModels}`). Produced by
/// ``CapabilityProbe``/`ProviderClient.probe()`; failures set flags false.
public struct Capabilities: Sendable, Equatable, Codable {
    public var vision: Bool
    public var pdf: Bool
    public var webSearch: Bool
    public var listModels: Bool

    public init(
        vision: Bool = false,
        pdf: Bool = false,
        webSearch: Bool = false,
        listModels: Bool = false
    ) {
        self.vision = vision
        self.pdf = pdf
        self.webSearch = webSearch
        self.listModels = listModels
    }
}

// MARK: - Endpoint configuration (non-secret half)

/// Everything a wire adapter needs that is *not* a stored-secret lookup:
/// the App lane injects `apiKey` (from KeelogKeychain) at construction —
/// KeelogAI never touches the Keychain itself (layering ruling, WI-006).
public struct ProviderConfig: Sendable, Equatable {
    /// e.g. `https://api.openai.com/v1` or a proxy base with a path prefix.
    public var baseURL: URL
    /// The secret, injected by the caller. Registered with `SecretRedaction`
    /// by adapters at init so any log/error line is scrubbed.
    public var apiKey: String
    public var defaultModel: String
    public var visionModel: String?
    /// Cleartext `http://` is refused before any request unless true (§10).
    public var allowInsecure: Bool
    /// Last known/desired capability flags; `probe()` verifies what it can.
    public var capabilities: Capabilities?

    public init(
        baseURL: URL,
        apiKey: String,
        defaultModel: String,
        visionModel: String? = nil,
        allowInsecure: Bool = false,
        capabilities: Capabilities? = nil
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.defaultModel = defaultModel
        self.visionModel = visionModel
        self.allowInsecure = allowInsecure
        self.capabilities = capabilities
    }
}
