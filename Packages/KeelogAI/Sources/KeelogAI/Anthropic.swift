import Foundation
import KeelogKeychain

/// Anthropic wire (architecture §10): Messages API with `x-api-key` +
/// `anthropic-version: 2023-06-01`; structured output via forced
/// `tool_choice` + `input_schema`; PDF as base64 `document` block, images as
/// base64 `image` block; web search adds the `web_search_20250305` server
/// tool plus the `anthropic-beta: web-search-2025-03-05` header, and is used
/// only when requested AND the endpoint capability says true; `GET
/// {base}/v1/models`.
public struct AnthropicClient: ProviderClient {
    public static let versionHeader = "2023-06-01"
    public static let webSearchBetaHeader = "web-search-2025-03-05"
    public static let webSearchToolType = "web_search_20250305"

    public let config: ProviderConfig
    public let transport: ProviderTransport

    static let messagesPath = "/v1/messages"
    static let modelsPath = "/v1/models"

    public init(
        config: ProviderConfig,
        session: URLSession? = nil,
        retry: ProviderTransport.RetryPolicy = .init(),
        sleeper: ProviderTransport.Sleeper? = nil,
        logSink: ProviderTransport.LogSink? = nil,
        redaction: SecretRedaction = .shared
    ) {
        redaction.register(config.apiKey)
        self.config = config
        self.transport = ProviderTransport(
            session: session,
            retry: retry,
            sleeper: sleeper,
            logSink: logSink,
            redaction: redaction,
            secrets: [config.apiKey]
        )
    }

    private func headers(webSearch: Bool) -> [String: String] {
        var h = [
            "anthropic-version": Self.versionHeader,
            "x-api-key": config.apiKey,
        ]
        if webSearch { h["anthropic-beta"] = Self.webSearchBetaHeader }
        return h
    }

    // MARK: - chat

    public func chat(_ req: ChatRequest) async throws -> ChatResponse {
        let useWebSearch = req.webSearch && (config.capabilities?.webSearch ?? false)
        if req.webSearch, !useWebSearch {
            transport.log(
                "web search requested but endpoint capability flag is false — plain chat used")
        }
        let (status, body) = try await transport.execute(
            method: "POST",
            path: Self.messagesPath,
            headers: headers(webSearch: useWebSearch),
            body: Self.messagesBody(for: req, model: req.model ?? config.defaultModel,
                                    webSearch: useWebSearch),
            baseURL: config.baseURL,
            allowInsecure: config.allowInsecure)
        return try parseMessages(body: body, status: status)
    }

    // MARK: - listModels / probe

    public func listModels() async throws -> [ModelInfo] {
        let (_, body) = try await transport.execute(
            method: "GET",
            path: Self.modelsPath,
            headers: headers(webSearch: false),
            body: nil,
            baseURL: config.baseURL,
            allowInsecure: config.allowInsecure)
        return try Self.parseModels(body: body, transport: transport)
    }

    public func probe() async throws -> Capabilities {
        let prober = CapabilityProbe()
        guard await prober.ping(self) else {
            return Capabilities() // nothing verified; flags false, non-fatal
        }
        var caps = config.capabilities ?? Capabilities()
        caps.listModels = await prober.listModels(self) != nil
        return caps
    }

    // MARK: - Request body (pure — byte fixtures assert against this)

    /// Messages body: `{model, max_tokens, system?, messages[], tools?,
    /// tool_choice?}`. Structured output = a single tool whose
    /// `input_schema` is the shared schema, forced via `tool_choice`.
    static func messagesBody(
        for req: ChatRequest, model: String, webSearch: Bool
    ) -> JSONValue {
        var messages: [JSONValue] = []
        // Attachment blocks ride the last user turn (a new user turn is
        // appended when none exists).
        var attachmentBlocks: [Int: [JSONValue]] = [:]
        var appendedTurn: [JSONValue]?
        if !req.images.isEmpty || req.pdf != nil {
            var blocks: [JSONValue] = req.images.map { image in
                .object([
                    "source": .object([
                        "data": .string(image.data.base64EncodedString()),
                        "media_type": .string(image.mediaType),
                        "type": "base64",
                    ]),
                    "type": "image",
                ])
            }
            if let pdf = req.pdf {
                blocks.append(.object([
                    "source": .object([
                        "data": .string(pdf.data.base64EncodedString()),
                        "media_type": .string("application/pdf"),
                        "type": .string("base64"),
                    ]),
                    "title": .string(pdf.filename),
                    "type": .string("document"),
                ]))
            }
            if let last = req.messages.indices.last(where: { req.messages[$0].role == .user }) {
                attachmentBlocks[last] = blocks
            } else {
                appendedTurn = blocks
            }
        }
        for (index, message) in req.messages.enumerated() {
            var blocks: [JSONValue] = []
            if !message.text.isEmpty {
                blocks.append(.object(["text": .string(message.text), "type": "text"]))
            }
            blocks.append(contentsOf: attachmentBlocks[index] ?? [])
            messages.append(.object([
                "content": .array(blocks),
                "role": .string(message.role.rawValue),
            ]))
        }
        if let appendedTurn {
            messages.append(.object([
                "content": .array(appendedTurn),
                "role": .string(ChatRole.user.rawValue),
            ]))
        }

        var body: [String: JSONValue] = [
            "max_tokens": .int(req.maxTokens),
            "messages": .array(messages),
            "model": .string(model),
        ]
        if let system = req.system {
            body["system"] = .string(system)
        }
        // Keelog's jobs are deterministic JSON extraction — extended
        // thinking only risks the answer budget. Explicit "disabled" is a
        // spec enum member (no-op on Anthropic, whose default is off) and
        // is honored by local reasoning-model relays (verified live 2026-
        // 11-26: same invoice prompt, visible output appeared once the
        // reasoning channel was off).
        body["thinking"] = .object(["type": .string("disabled")])
        var tools: [JSONValue] = []
        if webSearch {
            tools.append(.object([
                "name": "web_search",
                "type": .string(Self.webSearchToolType),
            ]))
        }
        if let schema = req.schema {
            tools.append(.object([
                "description": .string(schema.description),
                "input_schema": schema.root,
                "name": .string(schema.name),
            ]))
            body["tool_choice"] = .object([
                "name": .string(schema.name),
                "type": "tool",
            ])
        }
        if !tools.isEmpty {
            body["tools"] = .array(tools)
        }
        return .object(body)
    }

    // MARK: - Response parsing

    static func mapStopReason(_ raw: String?) -> FinishReason {
        switch raw {
        case "end_turn", "stop_sequence": .stop
        case "max_tokens": .length
        case "tool_use": .toolUse
        default: .unknown
        }
    }

    func parseMessages(body: Data, status: Int) throws -> ChatResponse {
        let value: JSONValue
        do {
            value = try JSONValue.decode(body)
        } catch {
            throw KeelogError.provider(.server(
                status: status,
                message: "Unreadable reply from the AI helper: \(transport.excerpt(body))"))
        }
        var text = ""
        var json: JSONValue?
        for block in value["content"]?.arrayValue ?? [] {
            switch block["type"]?.stringValue {
            case "text":
                text += block["text"]?.stringValue ?? ""
            case "tool_use":
                if let input = block["input"], !input.isNull { json = input }
            default:
                break // server_tool_use / web_search_result: sources shown by pipelines upstream
            }
        }
        let usage = value["usage"].map { u in
            TokenUsage(inputTokens: u["input_tokens"]?.intValue,
                       outputTokens: u["output_tokens"]?.intValue)
        }
        return ChatResponse(
            text: text,
            json: json,
            finishReason: Self.mapStopReason(value["stop_reason"]?.stringValue),
            usage: usage)
    }

    static func parseModels(body: Data, transport: ProviderTransport) throws -> [ModelInfo] {
        let value: JSONValue
        do {
            value = try JSONValue.decode(body)
        } catch {
            throw KeelogError.provider(.server(status: 0, message: transport.excerpt(body)))
        }
        let formatter = ISO8601DateFormatter()
        return (value["data"]?.arrayValue ?? []).compactMap { entry in
            guard let id = entry["id"]?.stringValue else { return nil }
            return ModelInfo(
                id: id,
                displayName: entry["display_name"]?.stringValue,
                created: entry["created_at"]?.stringValue.flatMap {
                    formatter.date(from: $0)
                },
                owner: entry["type"]?.stringValue)
        }
    }
}
