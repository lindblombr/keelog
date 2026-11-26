import Foundation
import KeelogKeychain

/// OpenAI wire (architecture §10): Chat Completions with bearer auth,
/// `response_format: json_schema strict`, `image_url` data URLs, `file` part
/// with `file_data` for PDF, `GET {base}/models`; web search switches to
/// `POST {base}/responses` with `tools:[{"type":"web_search_preview"}]`
/// and is used only when requested AND the endpoint capability says true.
public struct OpenAIClient: ProviderClient {
    public let config: ProviderConfig
    public let transport: ProviderTransport

    static let chatPath = "/chat/completions"
    static let responsesPath = "/responses"
    static let modelsPath = "/models"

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

    private var headers: [String: String] {
        ["Authorization": "Bearer \(config.apiKey)"]
    }

    // MARK: - chat

    public func chat(_ req: ChatRequest) async throws -> ChatResponse {
        let useWebSearch = req.webSearch && (config.capabilities?.webSearch ?? false)
        if req.webSearch, !useWebSearch {
            transport.log(
                "web search requested but endpoint capability flag is false — plain chat used")
        }
        let model = req.model ?? config.defaultModel
        if useWebSearch {
            let (status, body) = try await transport.execute(
                method: "POST",
                path: Self.responsesPath,
                headers: headers,
                body: Self.responsesBody(for: req, model: model),
                baseURL: config.baseURL,
                allowInsecure: config.allowInsecure)
            return try Self.parseResponses(body: body, status: status, transport: transport)
        }
        let (status, body) = try await transport.execute(
            method: "POST",
            path: Self.chatPath,
            headers: headers,
            body: Self.chatBody(for: req, model: model),
            baseURL: config.baseURL,
            allowInsecure: config.allowInsecure)
        return try Self.parseChatCompletions(body: body, status: status, transport: transport)
    }

    // MARK: - listModels / probe

    public func listModels() async throws -> [ModelInfo] {
        let (_, body) = try await transport.execute(
            method: "GET",
            path: Self.modelsPath,
            headers: headers,
            body: nil,
            baseURL: config.baseURL,
            allowInsecure: config.allowInsecure)
        return try Self.parseModels(body: body, transport: transport)
    }

    public func probe() async throws -> Capabilities {
        let prober = CapabilityProbe()
        guard await prober.ping(self) else {
            return Capabilities() // ping failed: nothing verified, flags false, non-fatal
        }
        var caps = config.capabilities ?? Capabilities()
        caps.listModels = await prober.listModels(self) != nil
        // vision/pdf/webSearch are not cheaply ping-verifiable; they carry
        // the endpoint's stored flags unless CapabilityProbe.probeVision()
        // was run explicitly by the caller.
        return caps
    }

    // MARK: - Request bodies (pure — byte fixtures assert against these)

    /// Chat Completions body: `{model, messages, max_tokens, response_format?}`.
    /// Attachments (images/PDF) are appended to the last user message as
    /// `image_url` data URLs and a `file` part with `file_data`.
    static func chatBody(for req: ChatRequest, model: String) -> JSONValue {
        var messages: [JSONValue] = []
        if let system = req.system {
            messages.append(.object(["content": .string(system), "role": "system"]))
        }
        messages += wireMessages(req, contentKey: "content",
                                 imagePart: { .object([
                                     "image_url": .object(["url": .string($0.dataURL)]),
                                     "type": "image_url",
                                 ]) },
                                 pdfPart: { .object([
                                     "file": .object([
                                         "file_data": .string($0.dataURL),
                                         "filename": .string($0.filename),
                                     ]),
                                     "type": "file",
                                 ]) })
        var body: [String: JSONValue] = [
            "max_tokens": .int(req.maxTokens),
            "messages": .array(messages),
            "model": .string(model),
        ]
        // Reasoning-channel off: honored by local relays (llama.cpp/omlx
        // chat-template extension), ignored by hosted OpenAI's tolerant
        // parser. Extraction JSON never needs hidden deliberation, and on
        // reasoning models it eats the whole answer budget (live-verified
        // 2026-11-26).
        body["chat_template_kwargs"] = .object([
            "enable_thinking": .bool(false),
        ])
        if let schema = req.schema {
            body["response_format"] = .object([
                "json_schema": .object([
                    "name": .string(schema.name),
                    "schema": schema.root,
                    "strict": .bool(true),
                ]),
                "type": "json_schema",
            ])
        }
        return .object(body)
    }

    /// Responses API body (web search only): `{model, instructions?, input,
    /// max_output_tokens, tools:[web_search_preview], text.format?}` — the
    /// system prompt rides `instructions`, attachments use
    /// `input_image` / `input_file` content types.
    static func responsesBody(for req: ChatRequest, model: String) -> JSONValue {
        var input: [JSONValue] = []
        for message in orderedMessages(req) {
            switch message.role {
            case .assistant:
                input.append(.object([
                    "content": .array([.object([
                        "text": .string(message.text), "type": "output_text",
                    ])]),
                    "role": "assistant",
                ]))
            case .user:
                var parts: [JSONValue] = [.object([
                    "text": .string(message.text), "type": "input_text",
                ])]
                for image in message.images {
                    parts.append(.object([
                        "image_url": .string(image.dataURL), "type": "input_image",
                    ]))
                }
                for pdf in message.pdfs {
                    parts.append(.object([
                        "file_data": .string(pdf.dataURL),
                        "filename": .string(pdf.filename),
                        "type": "input_file",
                    ]))
                }
                input.append(.object(["content": .array(parts), "role": "user"]))
            }
        }
        var body: [String: JSONValue] = [
            "input": .array(input),
            "max_output_tokens": .int(req.maxTokens),
            "model": .string(model),
            "tools": .array([.object(["type": "web_search_preview"])]),
        ]
        if let system = req.system {
            body["instructions"] = .string(system)
        }
        if let schema = req.schema {
            body["text"] = .object(["format": .object([
                "name": .string(schema.name),
                "schema": schema.root,
                "strict": .bool(true),
                "type": "json_schema",
            ])])
        }
        return .object(body)
    }

    // MARK: - Shared message assembly

    /// Message tuple with request-level attachments merged into the last
    /// user turn (creating one when none exists).
    private struct WireMessage {
        var role: ChatRole
        var text: String
        var images: [ImagePart]
        var pdfs: [PDFPart]
    }

    private static func orderedMessages(_ req: ChatRequest) -> [WireMessage] {
        var msgs = req.messages.map {
            WireMessage(role: $0.role, text: $0.text, images: [], pdfs: [])
        }
        guard !req.images.isEmpty || req.pdf != nil else {
            return msgs
        }
        if let last = msgs.indices.last(where: { msgs[$0].role == .user }) {
            msgs[last].images.append(contentsOf: req.images)
            if let pdf = req.pdf { msgs[last].pdfs.append(pdf) }
        } else {
            msgs.append(WireMessage(
                role: .user, text: "",
                images: req.images, pdfs: req.pdf.map { [$0] } ?? []))
        }
        return msgs
    }

    /// Chat Completions message array: string content when there are no
    /// attachments, array-of-parts otherwise.
    private static func wireMessages(
        _ req: ChatRequest,
        contentKey: String,
        imagePart: @escaping (ImagePart) -> JSONValue,
        pdfPart: @escaping (PDFPart) -> JSONValue
    ) -> [JSONValue] {
        orderedMessages(req).map { message in
            let hasAttachments = !message.images.isEmpty || !message.pdfs.isEmpty
            let content: JSONValue
            if hasAttachments {
                var parts: [JSONValue] = []
                if !message.text.isEmpty {
                    parts.append(.object(["text": .string(message.text), "type": "text"]))
                }
                parts += message.images.map(imagePart)
                parts += message.pdfs.map(pdfPart)
                content = .array(parts)
            } else {
                content = .string(message.text)
            }
            return .object(["content": content, "role": .string(message.role.rawValue)])
        }
    }

    // MARK: - Response parsing

    static func mapFinishReason(_ raw: String?) -> FinishReason {
        switch raw {
        case "stop": .stop
        case "length": .length
        case "content_filter": .contentFilter
        case "tool_calls": .toolUse
        default: .unknown
        }
    }

    static func parseChatCompletions(
        body: Data, status: Int, transport: ProviderTransport
    ) throws -> ChatResponse {
        let value = try decodeEnvelope(body, status: status, transport: transport)
        guard let choice = value["choices"]?.arrayValue?.first else {
            throw KeelogError.provider(.server(
                status: status, message: transport.excerpt(body)))
        }
        let content = choice["message"]?["content"]?.stringValue ?? ""
        let finish = mapFinishReason(choice["finish_reason"]?.stringValue)
        let usage = usageNode(value, inputKey: "prompt_tokens", outputKey: "completion_tokens")
        return ChatResponse(
            text: content,
            json: structured(from: content),
            finishReason: finish,
            usage: usage)
    }

    static func parseResponses(
        body: Data, status: Int, transport: ProviderTransport
    ) throws -> ChatResponse {
        let value = try decodeEnvelope(body, status: status, transport: transport)
        var text = ""
        for item in value["output"]?.arrayValue ?? [] {
            guard item["type"]?.stringValue == "message" else { continue }
            for part in item["content"]?.arrayValue ?? [] {
                if part["type"]?.stringValue == "output_text",
                   let t = part["text"]?.stringValue {
                    text += t
                }
            }
        }
        let finish: FinishReason
        if value["status"]?.stringValue == "incomplete" {
            finish = value["incomplete_details"]?["reason"]?.stringValue == "max_output_tokens"
                ? .length : .unknown
        } else {
            finish = .stop
        }
        let usage = usageNode(value, inputKey: "input_tokens", outputKey: "output_tokens")
        return ChatResponse(
            text: text,
            json: structured(from: text),
            finishReason: finish,
            usage: usage)
    }

    static func parseModels(body: Data, transport: ProviderTransport) throws -> [ModelInfo] {
        let value: JSONValue
        do {
            value = try JSONValue.decode(body)
        } catch {
            throw KeelogError.provider(.server(status: 0, message: transport.excerpt(body)))
        }
        return (value["data"]?.arrayValue ?? []).compactMap { entry in
            guard let id = entry["id"]?.stringValue else { return nil }
            return ModelInfo(
                id: id,
                created: entry["created"]?.intValue.map {
                    Date(timeIntervalSince1970: TimeInterval($0))
                },
                owner: entry["owned_by"]?.stringValue)
        }
    }

    // MARK: - Parse helpers

    private static func decodeEnvelope(
        _ body: Data, status: Int, transport: ProviderTransport
    ) throws -> JSONValue {
        do {
            return try JSONValue.decode(body)
        } catch {
            throw KeelogError.provider(.server(
                status: status,
                message: "Unreadable reply from the AI helper: \(transport.excerpt(body))"))
        }
    }

    private static func usageNode(
        _ value: JSONValue, inputKey: String, outputKey: String
    ) -> TokenUsage? {
        guard let usage = value["usage"]?.objectValue else { return nil }
        return TokenUsage(
            inputTokens: usage[inputKey]?.intValue,
            outputTokens: usage[outputKey]?.intValue)
    }

    /// Structured payloads arrive as a JSON *string* in `content` on this
    /// wire; parse leniently so fence noise still yields `json`.
    private static func structured(from content: String) -> JSONValue? {
        guard let extracted = StructuredOutput.extractJSONFragment(from: content) else {
            return nil
        }
        return try? JSONValue.decode(extracted)
    }
}
