import Foundation
import Testing

@testable import Keelog
import KeelogAI
import KeelogDomain
import KeelogKeychain
import KeelogPersistence

/// Hosted: the volatile troubleshooting tape that feeds the Activity Log
/// window. Covers the store's ring/clear contract and the two rules the
/// window depends on: everything reaching the tape is redacted (CONTEXT
/// rule 5), and a failed helper call surfaces one helper-lane line with
/// the honest failure digest (mirroring how the call log records failures).
@Suite("Activity tape (hosted)")
struct ActivityTapeTests {

    // MARK: (a) ring buffer + clear

    @Test("cap keeps the newest lines oldest-dropped, clear empties")
    func ringBufferAndClear() async {
        let tape = ActivityStore(capacity: 3, redaction: SecretRedaction())
        for n in 1...5 {
            await tape.append(lane: .jobs, message: "tape line number \(n)")
        }
        let kept = await tape.entries()
        #expect(kept.map(\.message) == [
            "tape line number 3", "tape line number 4", "tape line number 5",
        ])
        #expect(kept.allSatisfy { $0.lane == .jobs })

        await tape.clear()
        let after = await tape.entries()
        #expect(after.isEmpty)
    }

    // MARK: (b) redaction on the way in

    @Test("a registered access code comes back [REDACTED] from the tape")
    func appendRedactsRegisteredSecret() async {
        // Sentinel shaped like a real provider key but fake by
        // construction (same shape the Keychain lane's sentinel uses).
        let sentinel = "***\(UUID().uuidString)"
        SecretRedaction.shared.register(sentinel)
        defer { SecretRedaction.shared.unregister(sentinel) }

        let tape = ActivityStore()   // production default: shared registry
        await tape.append(
            lane: .helper,
            message: "helper rejected the request, code \(sentinel) was in the header"
        )
        let entries = await tape.entries()
        #expect(entries.count == 1)
        let line = try? #require(entries.first)
        #expect(line?.message.contains(sentinel) == false)
        #expect(line?.message.contains(SecretRedaction.placeholder) == true)
        // The tape stays readable: only the secret is gone.
        #expect(line?.message.contains("rejected the request") == true)
    }

    // MARK: helper lane: a REQUEST OUT line and a RESPONSE BACK line

    private struct FailOnceClient: ProviderClient {
        func chat(_ req: ChatRequest) async throws -> ChatResponse {
            throw KeelogAI.KeelogError.provider(.server(status: 500, message: "the helper said no"))
        }
        func listModels() async throws -> [ModelInfo] { [] }
        func probe() async throws -> Capabilities { Capabilities() }
    }

    @Test("a helper call puts REQUEST OUT + RESPONSE BACK on the tape (failure digest redacted)")
    func failedHelperCallHitsTape() async throws {
        let db = try SQLDB.openMemory()
        try await db.migrate()
        let tape = ActivityStore()   // fresh instance, never the singleton
        let client = CallRecordingClient(
            inner: FailOnceClient(),
            purpose: .settingsTest,
            helperLabel: "Test helper",
            defaultModelName: "fake",
            log: CallLogRepo(db: db),
            activity: tape
        )
        let req = ChatRequest(messages: [ChatMessage(role: .user, text: "hello")])
        await #expect(throws: (any Error).self) {
            _ = try await client.chat(req)
        }

        let entries = await tape.entries()
        #expect(entries.count == 2)
        let out = try #require(entries.first)
        let back = try #require(entries.last)
        #expect(out.lane == .helper && back.lane == .helper)
        // REQUEST OUT: which helper, which purpose, the rough wire size,
        // and — for an unversioned check — that it says so honestly.
        #expect(out.message.contains("Helper request out"))
        #expect(out.message.contains("A test check from Settings"))
        #expect(out.message.contains("Test helper"))
        #expect(out.message.contains("bytes out"))
        #expect(out.message.contains("unversioned check"))
        // RESPONSE BACK: the failure digest the transport carried back,
        // the endpoint and the ms it took.
        #expect(back.message.contains("Helper response back"))
        #expect(back.message.contains("no answer after"))
        #expect(back.message.contains("Test helper"))
        #expect(back.message.contains("the helper said no"))
        #expect(back.message.contains("ms"))

        // And the durable call log still got its own row (tape ≠ call log,
        // both are written — the tape never replaces it).
        let rows = try await CallLogRepo(db: db).recent(limit: 10)
        #expect(rows.count == 1)
    }
}
