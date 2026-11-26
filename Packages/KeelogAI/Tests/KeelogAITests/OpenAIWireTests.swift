import Foundation
import Testing
@testable import KeelogAI

/// OpenAI wire contract fixtures (docs/04 §4.2): captured requests are
/// byte-compared against hand-authored canonical JSON; canned responses map
/// `finish_reason`, usage and structured payloads.
@Suite("OpenAI wire: captured request fixtures")
struct OpenAIWireTests {
    private func client(
        host: String,
        capabilities: Capabilities? = nil,
        logSink: ProviderTransport.LogSink? = nil
    ) -> OpenAIClient {
        OpenAIClient(
            config: ProviderConfig(
                baseURL: TestHelp.mockBase(host),
                apiKey: "sk-ope...real",
                defaultModel: "gpt-keelog-test",
                capabilities: capabilities),
            session: TestHelp.mockSession(),
            logSink: logSink)
    }

    private static func completion(_ content: String, reason: String = "stop")
        -> MockURLProtocol.Reply
    {
        .init(status: 200, body: """
        {"choices":[{"finish_reason":"\(reason)","index":0,\
        "message":{"content":\(content.jsonString),"role":"assistant"}}],\
        "id":"chatcmpl-1","model":"gpt-keelog-test",\
        "usage":{"completion_tokens":9,"prompt_tokens":7,"total_tokens":16}}
        """)
    }

    private func onlyCapture(_ host: String) -> MockURLProtocol.Captured {
        let captured = MockURLProtocol.capturedRequests(host: host)
        #expect(captured.count == 1)
        return captured[0]
    }

    // MARK: chat-text

    @Test("chat-text: exact URL, bearer auth header, byte-exact body")
    func chatText() async throws {
        let host = "oa-text.invalid"
        MockURLProtocol.register(host: host, replies: [Self.completion("Hello there")])
        defer { MockURLProtocol.unregister(host: host) }

        let response = try await client(host: host).chat(
            ChatRequest(messages: [ChatMessage(role: .user, text: "Hello")], maxTokens: 32))

        let capture = onlyCapture(host)
        #expect(capture.method == "POST")
        #expect(capture.url == "https://\(host)/v1/chat/completions")
        #expect(capture.header("authorization") == "Bearer sk-ope...real")
        #expect(capture.header("content-type") == "application/json")
        let expectedBody: JSONValue = [
            "max_tokens": 32,
            "chat_template_kwargs": ["enable_thinking": false],
            "messages": [["content": "Hello", "role": "user"]],
            "model": "gpt-keelog-test",
        ]
        #expect(capture.body == TestHelp.canonical(expectedBody))

        #expect(response.text == "Hello there")
        #expect(response.finishReason == .stop)
        #expect(response.usage == TokenUsage(inputTokens: 7, outputTokens: 9))
    }

    // MARK: chat + schema

    @Test("chat+schema: response_format json_schema strict, system turn first")
    func chatWithSchema() async throws {
        let host = "oa-schema.invalid"
        MockURLProtocol.register(host: host, replies: [Self.completion(#"{"maintenance":[],"parts":[]}"#)])
        defer { MockURLProtocol.unregister(host: host) }

        let response = try await client(host: host).chat(ChatRequest(
            system: "You read boat manuals.",
            messages: [ChatMessage(role: .user, text: "Chunk 3 follows.")],
            schema: MaintenanceChunkSchema.schema,
            maxTokens: 1234))

        let capture = onlyCapture(host)
        let expectedBody: JSONValue = [
            "max_tokens": 1234,
            "chat_template_kwargs": ["enable_thinking": false],
            "messages": [
                ["content": "You read boat manuals.", "role": "system"],
                ["content": "Chunk 3 follows.", "role": "user"],
            ],
            "model": "gpt-keelog-test",
            "response_format": [
                "json_schema": [
                    "name": "maintenance_chunk",
                    "schema": MaintenanceChunkSchema.schema.root,
                    "strict": true,
                ],
                "type": "json_schema",
            ],
        ]
        #expect(capture.body == TestHelp.canonical(expectedBody))
        // Structured payload decoded for the caller:
        #expect(response.json == .object([
            "maintenance": .array([]), "parts": .array([])]))
    }

    // MARK: chat + image

    @Test("chat+image: image_url data URL appended to last user turn")
    func chatWithImage() async throws {
        let host = "oa-image.invalid"
        MockURLProtocol.register(host: host, replies: [Self.completion("a scan")])
        defer { MockURLProtocol.unregister(host: host) }
        let image = ImagePart(data: Data([0x00, 0x01, 0x02, 0xFB]), mediaType: "image/jpeg")

        _ = try await client(host: host).chat(ChatRequest(
            messages: [
                ChatMessage(role: .user, text: "before"),
                ChatMessage(role: .assistant, text: "ok"),
                ChatMessage(role: .user, text: "read this invoice"),
            ],
            images: [image],
            maxTokens: 64))

        let capture = onlyCapture(host)
        let expectedBody: JSONValue = [
            "max_tokens": 64,
            "chat_template_kwargs": ["enable_thinking": false],
            "messages": [
                ["content": "before", "role": "user"],
                ["content": "ok", "role": "assistant"],
                ["content": [
                    ["text": "read this invoice", "type": "text"],
                    ["image_url": ["url": .string(image.dataURL)], "type": "image_url"],
                ], "role": "user"],
            ],
            "model": "gpt-keelog-test",
        ]
        #expect(capture.body == TestHelp.canonical(expectedBody))
    }

    // MARK: chat + pdf

    @Test("chat+pdf: file part with file_data data URL")
    func chatWithPDF() async throws {
        let host = "oa-pdf.invalid"
        MockURLProtocol.register(host: host, replies: [Self.completion("pdf read")])
        defer { MockURLProtocol.unregister(host: host) }
        let pdf = PDFPart(data: Data("%PDF-1.4 fake".utf8), filename: "invoice-9282.pdf")

        _ = try await client(host: host).chat(ChatRequest(
            messages: [ChatMessage(role: .user, text: "extract")],
            pdf: pdf,
            maxTokens: 512))

        let capture = onlyCapture(host)
        let expectedBody: JSONValue = [
            "max_tokens": 512,
            "chat_template_kwargs": ["enable_thinking": false],
            "messages": [["content": [
                ["text": "extract", "type": "text"],
                ["file": [
                    "file_data": .string(pdf.dataURL),
                    "filename": "invoice-9282.pdf",
                ], "type": "file"],
            ], "role": "user"]],
            "model": "gpt-keelog-test",
        ]
        #expect(capture.body == TestHelp.canonical(expectedBody))
    }

    // MARK: web search (Responses API, capability-gated)

    @Test("webSearch requested + capability true → POST /responses with web_search_preview")
    func webSearchResponses() async throws {
        let host = "oa-websearch.invalid"
        MockURLProtocol.register(host: host, replies: [
            .init(status: 200, body: """
            {"id":"resp_1","status":"completed",\
            "output":[{"content":[{"text":"Volvo says 500 h.","type":"output_text"}],\
            "role":"assistant","type":"message"}],\
            "usage":{"input_tokens":11,"output_tokens":5}}
            """),
        ])
        defer { MockURLProtocol.unregister(host: host) }

        let response = try await client(host: host, capabilities: Capabilities(webSearch: true))
            .chat(ChatRequest(
                system: "Look it up.",
                messages: [ChatMessage(role: .user, text: "service interval?")],
                maxTokens: 256,
                webSearch: true))

        let capture = onlyCapture(host)
        #expect(capture.url == "https://\(host)/v1/responses")
        let expectedBody: JSONValue = [
            "instructions": "Look it up.",
            "input": [["content": [
                ["text": "service interval?", "type": "input_text"],
            ], "role": "user"]],
            "max_output_tokens": 256,
            "model": "gpt-keelog-test",
            "tools": [["type": "web_search_preview"]],
        ]
        #expect(capture.body == TestHelp.canonical(expectedBody))
        #expect(response.text == "Volvo says 500 h.")
        #expect(response.usage == TokenUsage(inputTokens: 11, outputTokens: 5))
    }

    @Test("webSearch without capability flag → plain chat, logged fallback")
    func webSearchWithoutCapability() async throws {
        let host = "oa-websearch-off.invalid"
        MockURLProtocol.register(host: host, replies: [Self.completion("no browsing")])
        defer { MockURLProtocol.unregister(host: host) }
        let logs = LogCapture()

        _ = try await client(host: host, logSink: logs.sink).chat(ChatRequest(
            messages: [ChatMessage(role: .user, text: "search please")],
            maxTokens: 64, webSearch: true))

        let capture = onlyCapture(host)
        #expect(capture.url == "https://\(host)/v1/chat/completions")
        #expect(capture.jsonBody?["tools"] == nil)
        #expect(logs.all.contains("capability flag is false"))
    }

    @Test("Responses API truncation: status incomplete + max_output_tokens → .length")
    func responsesTruncated() async throws {
        let host = "oa-resp-length.invalid"
        MockURLProtocol.register(host: host, replies: [
            .init(status: 200, body: """
            {"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},\
            "output":[{"content":[{"text":"partial…","type":"output_text"}],"type":"message"}]}
            """),
        ])
        defer { MockURLProtocol.unregister(host: host) }
        let response = try await client(host: host, capabilities: Capabilities(webSearch: true))
            .chat(ChatRequest(
                messages: [ChatMessage(role: .user, text: "q")],
                maxTokens: 8, webSearch: true))
        #expect(response.finishReason == .length)
    }

    // MARK: listModels

    @Test("listModels: GET /models with bearer, parses data[]")
    func listModels() async throws {
        let host = "oa-models.invalid"
        MockURLProtocol.register(host: host, replies: [
            .init(status: 200, body: """
            {"data":[\
            {"created":1735689600,"id":"gpt-keelog","object":"model","owned_by":"openai"},\
            {"created":1704067200,"id":"gpt-mini","object":"model","owned_by":"openai"}],\
            "object":"list"}
            """),
        ])
        defer { MockURLProtocol.unregister(host: host) }

        let models = try await client(host: host).listModels()
        let capture = onlyCapture(host)
        #expect(capture.method == "GET")
        #expect(capture.url == "https://\(host)/v1/models")
        #expect(capture.body == nil)
        #expect(capture.header("authorization") == "Bearer sk-ope...real")
        #expect(models == [
            ModelInfo(id: "gpt-keelog",
                      created: Date(timeIntervalSince1970: 1_735_689_600),
                      owner: "openai"),
            ModelInfo(id: "gpt-mini",
                      created: Date(timeIntervalSince1970: 1_704_067_200),
                      owner: "openai"),
        ])
    }

    // MARK: finish_reason mapping + tolerant parsing

    @Test("finish_reason mapping: stop/length/content_filter/unknown")
    func finishReasonMapping() async throws {
        let host = "oa-finish.invalid"
        MockURLProtocol.register(host: host, replies: [
            Self.completion("a", reason: "length"),
            Self.completion("b", reason: "content_filter"),
            Self.completion("c", reason: "insufficient_system_score"),
        ])
        defer { MockURLProtocol.unregister(host: host) }
        let c = client(host: host)
        let req = ChatRequest(messages: [ChatMessage(role: .user, text: "x")], maxTokens: 8)
        #expect(try await c.chat(req).finishReason == .length)
        #expect(try await c.chat(req).finishReason == .contentFilter)
        #expect(try await c.chat(req).finishReason == .unknown)
    }

    @Test("structured content delivered fenced still parses into response.json")
    func fencedStructuredContent() async throws {
        let host = "oa-fenced.invalid"
        MockURLProtocol.register(host: host, replies: [
            Self.completion("```json\n{\"a\":1}\n```"),
        ])
        defer { MockURLProtocol.unregister(host: host) }
        let response = try await client(host: host).chat(ChatRequest(
            messages: [ChatMessage(role: .user, text: "x")],
            schema: InvoiceExtractionSchema.schema, maxTokens: 32))
        #expect(response.json == .object(["a": .int(1)]))
    }

    @Test("undecodable success body → .server with excerpt, no crash")
    func undecodableEnvelope() async throws {
        let host = "oa-garbage.invalid"
        MockURLProtocol.register(host: host, replies: [
            .init(status: 200, body: "<html>proxy error</html>"),
        ])
        defer { MockURLProtocol.unregister(host: host) }
        await TestHelp.expectKeelogError("provider.server", matching: { error in
            if case .provider(.server(200, let m)) = error,
               m.contains("Unreadable reply") { return true }
            return false
        }) {
            _ = try await self.client(host: host).chat(
                ChatRequest(messages: [ChatMessage(role: .user, text: "x")], maxTokens: 8))
        }
    }

    @Test("ProviderWire defaults match the §10 table")
    func wireDefaults() {
        #expect(ProviderWire.defaultOpenAIBaseURL.absoluteString == "https://api.openai.com/v1")
        #expect(ProviderWire.defaultAnthropicBaseURL.absoluteString
                == "https://api.anthropic.com")
    }
}

extension String {
    /// Minimal JSON string escaping for embedding canned content.
    fileprivate var jsonString: String {
        let escaped = replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }
}
