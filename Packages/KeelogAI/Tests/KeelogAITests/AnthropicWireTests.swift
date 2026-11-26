import Foundation
import Testing
@testable import KeelogAI

/// Anthropic wire contract fixtures (docs/04 §4.2): x-api-key +
/// anthropic-version headers, forced tool_choice structuring, document/image
/// base64 blocks, server-tool web search + beta header, stop_reason mapping.
@Suite("Anthropic wire: captured request fixtures")
struct AnthropicWireTests {
    private func client(
        host: String,
        capabilities: Capabilities? = nil,
        logSink: ProviderTransport.LogSink? = nil
    ) -> AnthropicClient {
        AnthropicClient(
            config: ProviderConfig(
                baseURL: TestHelp.mockBase(host, path: ""),
                apiKey: "sk-ant-test-0123456789",
                defaultModel: "claude-keelog-test",
                capabilities: capabilities),
            session: TestHelp.mockSession(),
            logSink: logSink)
    }

    private static func messages(_ contentJSON: String, stopReason: String = "end_turn")
        -> MockURLProtocol.Reply
    {
        .init(status: 200, body: """
        {"content":\(contentJSON),\
        "id":"msg_1","model":"claude-keelog-test","role":"assistant",\
        "stop_reason":"\(stopReason)","type":"message",\
        "usage":{"input_tokens":12,"output_tokens":6}}
        """)
    }

    private func onlyCapture(_ host: String) -> MockURLProtocol.Captured {
        let captured = MockURLProtocol.capturedRequests(host: host)
        #expect(captured.count == 1)
        return captured[0]
    }

    // MARK: chat-text + headers

    @Test("chat-text: x-api-key + anthropic-version headers, byte-exact body")
    func chatText() async throws {
        let host = "an-text.invalid"
        MockURLProtocol.register(host: host, replies: [
            Self.messages(#"[{"text":"Pong","type":"text"}]"#)])
        defer { MockURLProtocol.unregister(host: host) }

        let response = try await client(host: host).chat(
            ChatRequest(messages: [ChatMessage(role: .user, text: "Hello")], maxTokens: 32))

        let capture = onlyCapture(host)
        #expect(capture.method == "POST")
        #expect(capture.url == "https://\(host)/v1/messages")
        #expect(capture.header("x-api-key") == "sk-ant-test-0123456789")
        #expect(capture.header("anthropic-version") == "2023-06-01")
        #expect(capture.header("authorization") == nil) // wire difference asserted
        #expect(capture.header("anthropic-beta") == nil)
        #expect(capture.header("content-type") == "application/json")
        let expectedBody: JSONValue = [
            "max_tokens": 32,
            "thinking": ["type": "disabled"],
            "messages": [["content": [["text": "Hello", "type": "text"]], "role": "user"]],
            "model": "claude-keelog-test",
        ]
        #expect(capture.body == TestHelp.canonical(expectedBody))
        #expect(response.text == "Pong")
        #expect(response.finishReason == .stop)
        #expect(response.usage == TokenUsage(inputTokens: 12, outputTokens: 6))
    }

    // MARK: structured = forced tool

    @Test("chat+schema: tools[input_schema] + tool_choice forced, system top-level")
    func chatWithSchema() async throws {
        let host = "an-schema.invalid"
        MockURLProtocol.register(host: host, replies: [
            Self.messages(
                #"[{"text":"working","type":"text"},{"id":"tu_1","input":{"maintenance":[],"parts":[]},"name":"maintenance_chunk","type":"tool_use"}]"#,
                stopReason: "tool_use"),
        ])
        defer { MockURLProtocol.unregister(host: host) }

        let response = try await client(host: host).chat(ChatRequest(
            system: "Learn schedules.",
            messages: [ChatMessage(role: .user, text: "chunk")],
            schema: MaintenanceChunkSchema.schema,
            maxTokens: 4096))

        let capture = onlyCapture(host)
        let expectedBody: JSONValue = [
            "max_tokens": 4096,
            "thinking": ["type": "disabled"],
            "messages": [["content": [["text": "chunk", "type": "text"]], "role": "user"]],
            "model": "claude-keelog-test",
            "system": "Learn schedules.",
            "tool_choice": ["name": "maintenance_chunk", "type": "tool"],
            "tools": [[
                "description": .string(MaintenanceChunkSchema.schema.description),
                "input_schema": MaintenanceChunkSchema.schema.root,
                "name": "maintenance_chunk",
            ]],
        ]
        #expect(capture.body == TestHelp.canonical(expectedBody))
        // tool_use input surfaces as structured json; prose stays in text.
        #expect(response.json == .object([
            "maintenance": .array([]), "parts": .array([])]))
        #expect(response.text == "working")
        #expect(response.finishReason == .toolUse)
    }

    // MARK: image + document blocks

    @Test("chat+image: base64 image block after text")
    func chatWithImage() async throws {
        let host = "an-image.invalid"
        MockURLProtocol.register(host: host, replies: [Self.messages(#"[]"#)])
        defer { MockURLProtocol.unregister(host: host) }
        let image = ImagePart(data: Data([0xFF, 0xD8, 0xFF]), mediaType: "image/jpeg")

        _ = try await client(host: host).chat(ChatRequest(
            messages: [ChatMessage(role: .user, text: "look")],
            images: [image], maxTokens: 16))

        let capture = onlyCapture(host)
        let expectedBody: JSONValue = [
            "max_tokens": 16,
            "thinking": ["type": "disabled"],
            "messages": [["content": [
                ["text": "look", "type": "text"],
                ["source": [
                    "data": .string(image.data.base64EncodedString()),
                    "media_type": "image/jpeg",
                    "type": "base64",
                ], "type": "image"],
            ], "role": "user"]],
            "model": "claude-keelog-test",
        ]
        #expect(capture.body == TestHelp.canonical(expectedBody))
    }

    @Test("chat+pdf: document base64 block with title")
    func chatWithPDF() async throws {
        let host = "an-pdf.invalid"
        MockURLProtocol.register(host: host, replies: [Self.messages(#"[]"#)])
        defer { MockURLProtocol.unregister(host: host) }
        let pdf = PDFPart(data: Data("%PDF-1.7 fake".utf8), filename: "manual-ch3.pdf")

        _ = try await client(host: host).chat(ChatRequest(
            messages: [ChatMessage(role: .user, text: "learn")],
            pdf: pdf, maxTokens: 16))

        let capture = onlyCapture(host)
        let expectedBody: JSONValue = [
            "max_tokens": 16,
            "thinking": ["type": "disabled"],
            "messages": [["content": [
                ["text": "learn", "type": "text"],
                ["source": [
                    "data": .string(pdf.data.base64EncodedString()),
                    "media_type": "application/pdf",
                    "type": "base64",
                ], "title": "manual-ch3.pdf", "type": "document"],
            ], "role": "user"]],
            "model": "claude-keelog-test",
        ]
        #expect(capture.body == TestHelp.canonical(expectedBody))
    }

    // MARK: web search server tool + beta header

    @Test("webSearch requested + capability true → server tool + beta header")
    func webSearch() async throws {
        let host = "an-websearch.invalid"
        MockURLProtocol.register(host: host, replies: [
            Self.messages(#"[{"text":"found it","type":"text"}]"#),
        ])
        defer { MockURLProtocol.unregister(host: host) }

        _ = try await client(host: host, capabilities: Capabilities(webSearch: true))
            .chat(ChatRequest(
                messages: [ChatMessage(role: .user, text: "interval online?")],
                maxTokens: 256, webSearch: true))

        let capture = onlyCapture(host)
        #expect(capture.header("anthropic-beta") == "web-search-2025-03-05")
        #expect(capture.header("x-api-key") == "sk-ant-test-0123456789")
        let expectedBody: JSONValue = [
            "max_tokens": 256,
            "thinking": ["type": "disabled"],
            "messages": [["content": [
                ["text": "interval online?", "type": "text"],
            ], "role": "user"]],
            "model": "claude-keelog-test",
            "tools": [["name": "web_search", "type": "web_search_20250305"]],
        ]
        #expect(capture.body == TestHelp.canonical(expectedBody))
    }

    @Test("webSearch without capability → no beta header, no server tool")
    func webSearchGatedOff() async throws {
        let host = "an-websearch-off.invalid"
        MockURLProtocol.register(host: host, replies: [Self.messages(#"[{"text":"x","type":"text"}]"#)])
        defer { MockURLProtocol.unregister(host: host) }

        _ = try await client(host: host).chat(ChatRequest(
            messages: [ChatMessage(role: .user, text: "q")],
            maxTokens: 8, webSearch: true))

        let capture = onlyCapture(host)
        #expect(capture.header("anthropic-beta") == nil)
        #expect(capture.jsonBody?["tools"] == nil)
    }

    // MARK: listModels

    @Test("listModels: GET /v1/models with x-api-key, parses display names")
    func listModels() async throws {
        let host = "an-models.invalid"
        MockURLProtocol.register(host: host, replies: [
            .init(status: 200, body: """
            {"data":[\
            {"created_at":"2024-06-20T00:00:00Z","display_name":"Claude Keelog","id":"claude-keelog","type":"model"}],\
            "has_more":false,"object":"list"}
            """),
        ])
        defer { MockURLProtocol.unregister(host: host) }

        let models = try await client(host: host).listModels()
        let capture = onlyCapture(host)
        #expect(capture.method == "GET")
        #expect(capture.url == "https://\(host)/v1/models")
        #expect(capture.header("x-api-key") == "sk-ant-test-0123456789")
        #expect(capture.header("anthropic-version") == "2023-06-01")
        #expect(models.count == 1)
        #expect(models[0].id == "claude-keelog")
        #expect(models[0].displayName == "Claude Keelog")
        #expect(models[0].owner == "model")
        #expect(models[0].created != nil)
    }

    // MARK: stop_reason mapping

    @Test("stop_reason mapping: end_turn/max_tokens/tool_use/stop_sequence/pause_turn")
    func stopReasonMapping() {
        #expect(AnthropicClient.mapStopReason("end_turn") == .stop)
        #expect(AnthropicClient.mapStopReason("stop_sequence") == .stop)
        #expect(AnthropicClient.mapStopReason("max_tokens") == .length)
        #expect(AnthropicClient.mapStopReason("tool_use") == .toolUse)
        #expect(AnthropicClient.mapStopReason("pause_turn") == .unknown)
        #expect(AnthropicClient.mapStopReason(nil) == .unknown)
    }

    @Test("truncated wire reply maps to .length end-to-end")
    func truncatedEndToEnd() async throws {
        let host = "an-length.invalid"
        MockURLProtocol.register(host: host, replies: [
            Self.messages(#"[{"text":"{\"items\":[","type":"text"}]"#, stopReason: "max_tokens"),
        ])
        defer { MockURLProtocol.unregister(host: host) }
        let response = try await client(host: host).chat(
            ChatRequest(messages: [ChatMessage(role: .user, text: "x")], maxTokens: 8))
        #expect(response.finishReason == .length)
        #expect(response.text == "{\"items\":[")
    }

    // MARK: base-URL convention

    @Test("base ending in /v1 does not double the path (user repro 2026-11-26)")
    func baseWithV1NoDoubling() async throws {
        let host = "an-v1base.invalid"
        MockURLProtocol.register(host: host, replies: [
            Self.messages(#"[{"text":"Pong","type":"text"}]"#)])
        defer { MockURLProtocol.unregister(host: host) }

        let client = AnthropicClient(
            config: ProviderConfig(
                baseURL: TestHelp.mockBase(host, path: "/v1"),   // the `…/v1` convention users type
                apiKey: "«redacted:sk-…»",
                defaultModel: "claude-keelog-test"),
            session: TestHelp.mockSession())
        _ = try await client.chat(
            ChatRequest(messages: [ChatMessage(role: .user, text: "ping")], maxTokens: 8))

        let capture = onlyCapture(host)
        #expect(capture.url == "https://\(host)/v1/messages")   // NOT /v1/v1/messages
    }
}
