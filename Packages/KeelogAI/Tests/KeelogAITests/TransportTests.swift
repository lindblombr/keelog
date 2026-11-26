import Foundation
import KeelogKeychain
import Testing
@testable import KeelogAI

/// Transport contract tests (docs/04 §4.2): status→`KeelogError` mapping,
/// retry counts/backoff timing via injected clock, Retry-After honoring,
/// insecure-URL pre-flight refusal, header redaction (sentinel scan).
@Suite("Transport: retry, mapping, refusal, redaction")
struct TransportTests {
    private func makeClient(
        host: String,
        apiKey: String = "sk-tran...tion",
        allowInsecure: Bool = false,
        scheme: String = "https",
        path: String = "/v1",
        sleeper: ProviderTransport.Sleeper? = nil,
        logSink: ProviderTransport.LogSink? = nil
    ) -> OpenAIClient {
        OpenAIClient(
            config: ProviderConfig(
                baseURL: URL(string: "\(scheme)://\(host)\(path)")!,
                apiKey: apiKey,
                defaultModel: "gpt-test",
                allowInsecure: allowInsecure),
            session: TestHelp.mockSession(),
            sleeper: sleeper,
            logSink: logSink)
    }

    private var helloRequest: ChatRequest {
        ChatRequest(messages: [ChatMessage(role: .user, text: "Hello")], maxTokens: 32)
    }

    private static let okReply = MockURLProtocol.Reply(
        status: 200,
        body: """
        {"choices":[{"finish_reason":"stop","message":{"content":"Hi","role":"assistant"}}], \
        "model":"gpt-test","usage":{"completion_tokens":1,"prompt_tokens":1,"total_tokens":2}}
        """)

    // MARK: Status mapping (no retry for 4xx)

    @Test("401 → typed .unauthorized, single attempt, no retry")
    func unauthorized401() async throws {
        let host = "tr-401.invalid"
        MockURLProtocol.register(host: host, replies: [
            .init(status: 401, body: #"{"error":{"message":"bad key"}}"#),
            Self.okReply, // would wrongly succeed if retried
        ])
        defer { MockURLProtocol.unregister(host: host) }
        let client = makeClient(host: host)
        await TestHelp.expectKeelogError("provider.unauthorized", matching: { error in
            if case .provider(.unauthorized) = error { return true }
            return false
        }) {
            _ = try await client.chat(helloRequest)
        }
        #expect(MockURLProtocol.capturedRequests(host: host).count == 1)
    }

    @Test("403 → .unauthorized as well")
    func unauthorized403() async throws {
        let host = "tr-403.invalid"
        MockURLProtocol.register(host: host, replies: [.init(status: 403, body: "nope")])
        defer { MockURLProtocol.unregister(host: host) }
        let client = makeClient(host: host)
        await TestHelp.expectKeelogError("provider.unauthorized", matching: { error in
            if case .provider(.unauthorized) = error { return true }
            return false
        }) {
            _ = try await client.chat(helloRequest)
        }
    }

    @Test("400 → .server without retrying")
    func badRequestNoRetry() async throws {
        let host = "tr-400.invalid"
        MockURLProtocol.register(host: host, replies: [
            .init(status: 400, body: "bad schema"), Self.okReply,
        ])
        defer { MockURLProtocol.unregister(host: host) }
        let client = makeClient(host: host)
        await TestHelp.expectKeelogError("provider.server(400)", matching: { error in
            if case .provider(.server(status: 400, _)) = error { return true }
            return false
        }) {
            _ = try await client.chat(helloRequest)
        }
        #expect(MockURLProtocol.capturedRequests(host: host).count == 1)
    }

    // MARK: Retry + backoff timing (injected clock)

    @Test("5xx exhausts at 4 attempts with 1/2/4s backoff → .server")
    func fiveHundredBackoffExhausted() async throws {
        let host = "tr-500.invalid"
        MockURLProtocol.register(host: host, replies: (1...4).map { _ in
            .init(status: 503, body: "upstream down")
        })
        defer { MockURLProtocol.unregister(host: host) }
        let recorder = DelayRecorder()
        let client = makeClient(host: host, sleeper: recorder.sleeper())
        await TestHelp.expectKeelogError("provider.server(503)", matching: { error in
            if case .provider(.server(status: 503, _)) = error { return true }
            return false
        }) {
            _ = try await client.chat(helloRequest)
        }
        #expect(MockURLProtocol.capturedRequests(host: host).count == 4)
        #expect(await recorder.delays == [1, 2, 4])
    }

    @Test("429 exhausts → .rateLimited")
    func rateLimitedExhausted() async throws {
        let host = "tr-429-invalid.invalid"
        MockURLProtocol.register(host: host, replies: (1...4).map { _ in
            .init(status: 429, body: "slow down")
        })
        defer { MockURLProtocol.unregister(host: host) }
        let recorder = DelayRecorder()
        let client = makeClient(host: host, sleeper: recorder.sleeper())
        await TestHelp.expectKeelogError("provider.rateLimited", matching: { error in
            if case .provider(.rateLimited) = error { return true }
            return false
        }) {
            _ = try await client.chat(helloRequest)
        }
        #expect(MockURLProtocol.capturedRequests(host: host).count == 4)
        #expect(await recorder.delays == [1, 2, 4])
    }

    @Test("429 Retry-After honored, falls back to backoff without header")
    func retryAfterHonored() async throws {
        let host = "tr-retryafter.invalid"
        MockURLProtocol.register(host: host, replies: [
            .init(status: 429, body: "wait", headers: ["Retry-After": "3"]),
            .init(status: 429, body: "wait again"), // no header → backoff 1s
            Self.okReply,
        ])
        defer { MockURLProtocol.unregister(host: host) }
        let recorder = DelayRecorder()
        let client = makeClient(host: host, sleeper: recorder.sleeper())
        let response = try await client.chat(helloRequest)
        #expect(response.text == "Hi")
        #expect(MockURLProtocol.capturedRequests(host: host).count == 3)
        #expect(await recorder.delays == [3, 2]) // Retry-After(3), then 1/2/4 slot #2
    }

    @Test("Retry-After clamped to the transport ceiling and HTTP-date past → 0")
    func retryAfterClamped() async throws {
        let clamp = ProviderTransport.RetryPolicy().maxRetryAfter
        #expect(clamp == 60)
        let big = HTTPURLResponse(
            url: URL(string: "https://x.invalid")!, statusCode: 429,
            httpVersion: nil, headerFields: ["Retry-After": "3600"])!
        #expect(ProviderTransport.retryAfter(from: big, clamp: clamp) == 60)
        let past = HTTPURLResponse(
            url: URL(string: "https://x.invalid")!, statusCode: 429,
            httpVersion: nil,
            headerFields: ["Retry-After": "Fri, 27 Sep 2024 12:34:56 GMT"])!
        #expect(ProviderTransport.retryAfter(from: past, clamp: clamp) == 0)
    }

    @Test("network timeout retries then succeeds; exhaustion maps to .transport")
    func networkErrors() async throws {
        let host = "tr-net.invalid"
        MockURLProtocol.register(host: host, replies: [
            .init(networkError: URLError(.timedOut)),
            .init(networkError: URLError(.timedOut)),
            Self.okReply,
        ])
        defer { MockURLProtocol.unregister(host: host) }
        let recorder = DelayRecorder()
        let client = makeClient(host: host, sleeper: recorder.sleeper())
        let response = try await client.chat(helloRequest)
        #expect(response.text == "Hi")
        #expect(await recorder.delays == [1, 2])

        let host2 = "tr-net-exhaust.invalid"
        MockURLProtocol.register(host: host2, replies: (1...4).map { _ in
            .init(networkError: URLError(.cannotConnectToHost))
        })
        defer { MockURLProtocol.unregister(host: host2) }
        let recorder2 = DelayRecorder()
        let client2 = makeClient(host: host2, sleeper: recorder2.sleeper())
        await TestHelp.expectKeelogError("provider.transport", matching: { error in
            if case .provider(.transport) = error { return true }
            return false
        }) {
            _ = try await client2.chat(helloRequest)
        }
    }

    // MARK: Insecure pre-flight refusal (§10)

    @Test("http:// refused before any request unless allowInsecure")
    func insecureURLRefusal() async throws {
        let host = "tr-insecure.invalid"
        MockURLProtocol.register(host: host, replies: [Self.okReply])
        defer { MockURLProtocol.unregister(host: host) }

        let client = makeClient(host: host, scheme: "http")
        await TestHelp.expectKeelogError("provider.transport(insecure)", matching: { error in
            if case .provider(.transport(let m)) = error, m.contains("allow-insecure") {
                return true
            }
            return false
        }) {
            _ = try await client.chat(helloRequest)
        }
        // Refusal happened BEFORE the request: nothing was captured.
        #expect(MockURLProtocol.capturedRequests(host: host).isEmpty)

        // Opt-in http works (localhost proxies, arch §10).
        let client2 = makeClient(host: host, allowInsecure: true, scheme: "http")
        let response = try await client2.chat(helloRequest)
        #expect(response.text == "Hi")
        #expect(MockURLProtocol.capturedRequests(host: host).count == 1)
    }

    @Test("unsupported scheme (ftp) refused pre-flight")
    func oddSchemeRefusal() async {
        let client = OpenAIClient(
            config: ProviderConfig(
                baseURL: URL(string: "ftp://tr-ftp.invalid")!,
                apiKey: "sk", defaultModel: "m"))
        await TestHelp.expectKeelogError("provider.transport", matching: { error in
            if case .provider(.transport) = error { return true }
            return false
        }) {
            _ = try await client.chat(self.helloRequest)
        }
    }

    // MARK: Sentinel secret scan (WI-005 pattern, docs/04 §4.2/§4.6)

    @Test("sentinel key never appears in error descriptions, logs, or server-body echoes")
    func sentinelSecretNeverLeaks() async throws {
        let sentinel = "sk-sent...e9f3"
        let host = "tr-sentinel.invalid"
        // Server body deliberately echoes the key (proxy bug class) — the
        // transport must scrub it before it reaches an error or a log line.
        MockURLProtocol.register(host: host, replies: (1...4).map { _ in
            .init(status: 500, body: #"{"error":"invalid did: \(sentinel) rejected at edge"}"#)
        })
        defer { MockURLProtocol.unregister(host: host) }
        defer { SecretRedaction.shared.unregister(sentinel) }
        let logs = LogCapture()
        let client = makeClient(
            host: host, apiKey: sentinel,
            sleeper: DelayRecorder().sleeper(), logSink: logs.sink)

        var thrown: KeelogError?
        do {
            _ = try await client.chat(helloRequest)
        } catch let error as KeelogError {
            thrown = error
        } catch {
            Issue.record("expected KeelogError, got \(error)")
        }
        let description = thrown?.description ?? "<none thrown>"
        let captured = MockURLProtocol.capturedRequests(host: host)

        // The wire itself must carry the key (that is not a leak):
        #expect(captured.first?.header("authorization") == "Bearer \(sentinel)")
        // Everything else must not:
        #expect(!description.contains(sentinel))
        #expect(!logs.all.contains(sentinel))
        // SecretRedaction must know the secret (registration happened at init):
        #expect(KeelogKeychain.SecretRedaction.shared.containsRegisteredSecret(
            "Authorization: Bearer \(sentinel)"))
        #expect(KeelogKeychain.SecretRedaction.shared
            .redact("header dump: Bearer \(sentinel)")
            .contains(SecretRedaction.placeholder))
        // 401 message is plain-language, no echo, no forbidden words:
        let unauthorized = KeelogError.provider(.unauthorized("rejected"))
        #expect(!unauthorized.description.contains(sentinel))
    }

    @Test("unauthorized description stays glossary-safe")
    func unauthorizedMessageCopy() {
        let error = KeelogError.provider(.unauthorized(
            "The access code for this AI helper was rejected."))
        let text = error.description
        #expect(!text.contains("API key"))
        #expect(!text.contains("token"))
    }

    // MARK: Session defaults (card: 30s connect / 300s request)

    @Test("URLSession timeouts: 300s request window (connect covered inside it)")
    func timeoutConfiguration() {
        let config = ProviderTransport.defaultSessionConfiguration()
        #expect(config.timeoutIntervalForRequest == 300)
        #expect(config.timeoutIntervalForResource == 600)
    }
}
