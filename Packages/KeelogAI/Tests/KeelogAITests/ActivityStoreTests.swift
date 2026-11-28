import Foundation
import KeelogKeychain
import Testing
@testable import KeelogAI

/// The volatile troubleshooting tape: ring-buffer behaviour (newest kept,
/// oldest dropped), clear/reset, and the guarantee that every message is
/// redacted on the way in (CONTEXT rule 5) before any window can show it.
@Suite("ActivityStore: ring buffer, clear, redaction on append")
struct ActivityStoreTests {

    @Test("cap drops the oldest lines and keeps chronological order")
    func ringBufferKeepsNewest() async {
        let tape = ActivityStore(capacity: 3, redaction: SecretRedaction())
        for n in 1...5 {
            await tape.append(lane: .app, message: "line \(n)")
        }
        let entries = await tape.entries()
        #expect(entries.map(\.message) == ["line 3", "line 4", "line 5"])
        #expect(entries.map(\.lane) == [.app, .app, .app])
        #expect(Set(entries.map(\.id)).count == 3)
        // Chronological: each line at-or-after its predecessor.
        for i in 1..<entries.count {
            #expect(entries[i].at >= entries[i - 1].at)
        }
    }

    @Test("clear empties the tape for the window's Clear button")
    func clearEmpties() async {
        let tape = ActivityStore(capacity: 4, redaction: SecretRedaction())
        await tape.append(lane: .helper, message: "one line")
        await tape.append(lane: .jobs, message: "another line")
        let before = await tape.entries()
        #expect(before.count == 2)
        await tape.clear()
        let afterClear = await tape.entries()
        #expect(afterClear.isEmpty)
    }

    @Test("reset is the @testable-visible wipe (diagnostics/tests)")
    func resetEmpties() async {
        let tape = ActivityStore(capacity: 4, redaction: SecretRedaction())
        await tape.append(lane: .jobs, message: "queued job line")
        await tape.reset()
        let afterReset = await tape.entries()
        #expect(afterReset.isEmpty)
    }

    @Test("a registered secret never survives the trip through append")
    func appendRedacts() async throws {
        let redaction = SecretRedaction()
        // Fake-by-construction sentinel in the shape the contract tests use.
        let secret = "***...\(UUID().uuidString.prefix(8))"
        redaction.register(secret)
        let tape = ActivityStore(capacity: 10, redaction: redaction)

        await tape.append(
            lane: .helper,
            message: "POST rejected, header was [x-api-key: \(secret)] and more prose"
        )
        let entries = await tape.entries()
        #expect(entries.count == 1)
        let line = try #require(entries.first)
        #expect(!line.message.contains(secret))
        #expect(line.message.contains(SecretRedaction.placeholder))
        // Non-secret context survives — the tape stays readable.
        #expect(line.message.contains("more prose"))
    }

    @Test("default store wires the process-wide redaction registry")
    func defaultRedactionIsSharedRegistry() async {
        let sentinel = "***\(UUID().uuidString)"
        SecretRedaction.shared.register(sentinel)
        defer { SecretRedaction.shared.unregister(sentinel) }

        let tape = ActivityStore()  // default redaction = .shared
        await tape.append(lane: .app, message: "job said: \(sentinel) is the code")
        let entries = await tape.entries()
        #expect(entries.count == 1)
        #expect(entries[0].message.contains(sentinel) == false)
        #expect(entries[0].message.contains(SecretRedaction.placeholder))
    }
}
