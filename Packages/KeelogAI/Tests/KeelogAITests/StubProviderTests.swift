import Foundation
import Testing
@testable import KeelogAI

/// StubProvider fixture replay + call recording (arch §16 seam that every
/// downstream lane will build on).
@Suite("StubProvider fixture replay")
struct StubProviderTests {
    private var request: ChatRequest {
        ChatRequest(
            system: "extract",
            messages: [ChatMessage(role: .user, text: "invoice text")],
            schema: InvoiceExtractionSchema.schema,
            maxTokens: 512)
    }

    @Test("requestHash fixtures replay deterministically and are reusable")
    func hashMatchReplay() async throws {
        let hash = StubProvider.requestHash(request)
        #expect(hash.count == 64) // sha256 hex
        let provider = StubProvider(fixtures: [
            .init(requestHash: hash, response: .init(text: #"{"ok":true}"#)),
        ])
        let first = try await provider.chat(request)
        let second = try await provider.chat(request) // reusable, not consumed
        #expect(first.text == #"{"ok":true}"#)
        #expect(second.text == first.text)
        #expect(await provider.callCount() == 2)
    }

    @Test("canonical hash is stable for equal requests, differs on change")
    func hashStability() {
        let a = StubProvider.requestHash(request)
        var same = request
        same.messages = [ChatMessage(role: .user, text: "invoice text")]
        #expect(StubProvider.requestHash(same) == a)
        var different = request
        different.maxTokens = 513
        #expect(StubProvider.requestHash(different) != a)
    }

    @Test("requestMatch sequences replay in order, each consumed once")
    func matchSequence() async throws {
        let provider = StubProvider(fixtures: [
            .init(requestMatch: ["\"maxTokens\":100"], response: .init(
                text: "partial", finishReason: .length)),
            .init(requestMatch: ["\"maxTokens\":200"], response: .init(text: "complete")),
        ])
        let first = try await provider.chat(
            ChatRequest(messages: [ChatMessage(role: .user, text: "x")], maxTokens: 100))
        let second = try await provider.chat(
            ChatRequest(messages: [ChatMessage(role: .user, text: "x")], maxTokens: 200))
        #expect(first.finishReason == .length)
        #expect(second.text == "complete")
    }

    @Test("positional fallback: keyless fixtures replay in order, then error")
    func positional() async throws {
        let provider = StubProvider(fixtures: [
            .init(response: .init(text: "one")),
            .init(response: .init(text: "two")),
        ])
        let req = ChatRequest(messages: [ChatMessage(role: .user, text: "?")])
        #expect(try await provider.chat(req).text == "one")
        #expect(try await provider.chat(req).text == "two")
        await TestHelp.expectKeelogError("provider.transport(no fixture)", matching: { e in
            if case .provider(.transport(let m)) = e, m.contains("no fixture") { return true }
            return false
        }) {
            _ = try await provider.chat(req)
        }
    }

    @Test("records calls in order for assertions (incl. listModels/probe)")
    func recordsCalls() async throws {
        let provider = StubProvider(
            fixtures: [.init(response: .init(text: "pong"))],
            models: [ModelInfo(id: "stub-1")],
            capabilities: Capabilities(vision: true, listModels: true))
        _ = try await provider.chat(request)
        _ = try await provider.listModels()
        let caps = try await provider.probe()
        let calls = await provider.calls()
        #expect(calls.count == 3)
        if case .chat(let recorded) = calls[0] {
            #expect(recorded.system == "extract")
            #expect(recorded.schema == InvoiceExtractionSchema.schema)
        } else {
            Issue.record("first call should be chat")
        }
        #expect(calls[1] == .listModels)
        #expect(calls[2] == .probe)
        #expect(caps.vision) // flags come from configuration, deterministic
        #expect(try await provider.listModels().first?.id == "stub-1")
    }

    @Test("loads fixtures from a JSON file (Eval/Fixtures pattern)")
    func fixtureFile() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("keelog-stub-\(UUID().uuidString).json")
        try Data("""
        [{"response": {"text": "{\\"maintenance\\":[],\\"parts\\":[]}", "finishReason": "stop"}}]
        """.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let provider = try StubProvider(fixtureFile: url)
        let response = try await provider.chat(
            ChatRequest(messages: [ChatMessage(role: .user, text: "whatever")]))
        #expect(response.json == nil) // decoded only by StructuredOutput downstream
        #expect(response.text.contains("maintenance"))
    }
}
