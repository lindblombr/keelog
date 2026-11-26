import Foundation
import Testing
@testable import KeelogAI

/// CapabilityProbe + `probe()` semantics: ping/listModels verified live,
/// vision only via explicit opt-in call, failures flip flags false and are
/// never fatal.
@Suite("CapabilityProbe")
struct CapabilityProbeTests {
    @Test("1×1 PNG probe constant is a real decodable PNG")
    func onePixelPNG() {
        let png = CapabilityProbe.onePixelPNG
        #expect(png.mediaType == "image/png")
        #expect([UInt8]([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            == [UInt8](png.data.prefix(8)))
    }

    @Test("ping true on non-empty reply, false on error (never throws)")
    func ping() async {
        let ok = StubProvider(fixtures: [.init(response: .init(text: "pong"))])
        #expect(await CapabilityProbe().ping(ok))
        let dead = StubProvider(fixtures: []) // throws .transport
        #expect(await !CapabilityProbe().ping(dead))
        let blank = StubProvider(fixtures: [.init(response: .init(text: "   "))])
        #expect(await !CapabilityProbe().ping(blank))
    }

    @Test("listModels probe: nil when endpoint cannot list")
    func listModelsProbe() async {
        let withModels = StubProvider(fixtures: [], models: [ModelInfo(id: "m1")])
        #expect(await CapabilityProbe().listModels(withModels)?.map(\.id) == ["m1"])
    }

    @Test("vision probe (explicit): image part attached, any non-error = true")
    func visionProbe() async throws {
        let provider = StubProvider(fixtures: [
            .init(response: .init(text: "black")),
        ])
        #expect(await CapabilityProbe().probeVision(provider))
        let calls = await provider.chatCalls()
        #expect(calls.count == 1)
        #expect(calls[0].images.count == 1)
        #expect(calls[0].images[0].mediaType == "image/png")
        #expect(calls[0].messages[0].text.lowercased().contains("color"))
    }

    @Test("capabilities(): ping gates all; verifyVision flips only on request")
    func capabilities() async {
        let provider = StubProvider(
            fixtures: [
                .init(response: .init(text: "pong")),   // run 1: ping
                .init(response: .init(text: "black")),  // run 2: ping
                .init(response: .init(text: "black")),  // run 2: vision probe
            ],
            models: [ModelInfo(id: "m1")])
        let caps = await CapabilityProbe().capabilities(
            via: provider, hints: Capabilities(pdf: true, webSearch: true))
        #expect(caps.pdf)          // hints pass through
        #expect(caps.webSearch)    // hints pass through
        #expect(caps.listModels)   // verified live
        #expect(!caps.vision)      // NOT probed implicitly
        // Explicit opt-in flips vision:
        let caps2 = await CapabilityProbe().capabilities(
            via: provider, hints: Capabilities(), verifyVision: true)
        #expect(caps2 == Capabilities(vision: true, listModels: true))
    }

    // MARK: probe() on the real wire clients (mock transport)

    @Test("OpenAI probe(): ping + GET /models only; flags from hints+verification")
    func openAIProbe() async throws {
        let host = "ap-oai.invalid"
        MockURLProtocol.register(host: host, replies: [
            .init(status: 200, body: """
            {"choices":[{"finish_reason":"stop","message":{"content":"pong","role":"assistant"}}]}
            """),
            .init(status: 200, body: #"{"data":[{"id":"gpt-x","object":"model"}]}"#),
        ])
        defer { MockURLProtocol.unregister(host: host) }
        let client = OpenAIClient(
            config: ProviderConfig(
                baseURL: TestHelp.mockBase(host),
                apiKey: "sk-probe", defaultModel: "gpt-x",
                capabilities: Capabilities(vision: true)),
            session: TestHelp.mockSession())
        let caps = try await client.probe()
        #expect(caps.listModels)
        #expect(caps.vision)  // carried from stored hints (not re-verified)
        #expect(!caps.webSearch)
        // Exactly two requests: ping chat + models list — no vision probe:
        let captured = MockURLProtocol.capturedRequests(host: host)
        #expect(captured.count == 2)
        #expect(captured[0].url.hasSuffix("/chat/completions"))
        #expect(captured[1].method == "GET")
        #expect(captured[1].url.hasSuffix("/models"))
    }

    @Test("probe() when the endpoint rejects: all false, no throw (non-fatal)")
    func probeFailureNonFatal() async throws {
        let host = "ap-dead.invalid"
        MockURLProtocol.register(host: host, replies: [
            .init(status: 401, body: "no"),
        ])
        defer { MockURLProtocol.unregister(host: host) }
        let client = OpenAIClient(
            config: ProviderConfig(
                baseURL: TestHelp.mockBase(host),
                apiKey: "sk-dead", defaultModel: "m",
                capabilities: Capabilities(vision: true, pdf: true)),
            session: TestHelp.mockSession())
        let caps = try await client.probe()
        #expect(caps == Capabilities()) // ping failed ⇒ nothing trusted, hints dropped
        #expect(MockURLProtocol.capturedRequests(host: host).count == 1)
    }

    @Test("Anthropic probe() happy path uses /v1/models")
    func anthropicProbe() async throws {
        let host = "ap-an.invalid"
        MockURLProtocol.register(host: host, replies: [
            .init(status: 200, body: """
            {"content":[{"text":"pong","type":"text"}],"stop_reason":"end_turn"}
            """),
            .init(status: 200, body: """
            {"data":[{"display_name":"C","id":"claude-x","type":"model"}]}
            """),
        ])
        defer { MockURLProtocol.unregister(host: host) }
        let client = AnthropicClient(
            config: ProviderConfig(
                baseURL: TestHelp.mockBase(host, path: ""),
                apiKey: "sk-ant-probe", defaultModel: "claude-x"),
            session: TestHelp.mockSession())
        let caps = try await client.probe()
        #expect(caps.listModels)
        let captured = MockURLProtocol.capturedRequests(host: host)
        #expect(captured.count == 2)
        #expect(captured[1].url.hasSuffix("/v1/models"))
    }
}
