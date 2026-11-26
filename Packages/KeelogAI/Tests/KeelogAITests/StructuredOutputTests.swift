import Foundation
import Testing
@testable import KeelogAI

/// §12 structured-output policy tests: happy paths (plain/fenced/bare-array/
/// prose-wrapped), truncation ⇒ ONE repair retry (doubled maxTokens) ⇒
/// hard error with raw attached — never partial.
@Suite("StructuredOutput §12 policy")
struct StructuredOutputTests {
    struct Item: Decodable, Equatable { let name: String }
    struct Box: Decodable, Equatable { let items: [Item] }

    private let baseRequest = ChatRequest(
        system: "Extract.",
        messages: [ChatMessage(role: .user, text: "doc")],
        maxTokens: 100)

    private func stub(_ responses: [StubProvider.StubResponse]) -> StubProvider {
        StubProvider(fixtures: responses.map {
            StubProvider.FixtureExchange(response: $0)
        })
    }

    // MARK: Happy paths

    @Test("plain object JSON decodes")
    func plainObject() async throws {
        let provider = stub([.init(text: #"{"items":[{"name":"oil","qty":1}]}"#)])
        let box = try await StructuredOutput.run(
            baseRequest, via: provider, as: Box.self, itemsKey: "items")
        #expect(box == Box(items: [Item(name: "oil")]))
        #expect(await provider.chatCalls().count == 1)
    }

    @Test("```json fenced payload decodes (L9 wrapper noise)")
    func fenced() async throws {
        let provider = stub([.init(text: "```json\n{\"items\":[{\"name\":\"filter\"}]}\n```")])
        let box = try await StructuredOutput.run(
            baseRequest, via: provider, as: Box.self, itemsKey: "items")
        #expect(box == Box(items: [Item(name: "filter")]))
    }

    @Test("bare array normalized to {items:[…]} — both accepted (L9)")
    func bareArray() async throws {
        let provider = stub([.init(text: #"[{"name":"impeller"}]"#)])
        let box = try await StructuredOutput.run(
            baseRequest, via: provider, as: Box.self, itemsKey: "items")
        #expect(box == Box(items: [Item(name: "impeller")]))
    }

    @Test("wrapped object normalized DOWN to bare array when model wraps")
    func wrappedArray() async throws {
        let provider = stub([.init(text: #"{"items":[{"name":"zinc"}]}"#)])
        let items = try await StructuredOutput.run(
            baseRequest, via: provider, as: [Item].self, itemsKey: "items")
        #expect(items == [Item(name: "zinc")])
    }

    @Test("extra prose around the payload still parses")
    func proseWrapper() async throws {
        let provider = stub([.init(
            text: "Sure! Here you go:\n```json\n{\"items\":[{\"name\":\"belt\"}]}\n```\nHope that helps!")])
        let box = try await StructuredOutput.run(
            baseRequest, via: provider, as: Box.self, itemsKey: "items")
        #expect(box == Box(items: [Item(name: "belt")]))
    }

    @Test("adapter-decoded json preferred over prose text")
    func jsonPreferred() throws {
        let response = ChatResponse(
            text: "chatter…",
            json: .object(["items": .array([.object(["name": .string("via json")])])]),
            finishReason: .stop)
        let box = try StructuredOutput.decode(response, as: Box.self, itemsKey: "items")
        #expect(box == Box(items: [Item(name: "via json")]))
    }

    // MARK: Truncation — hard error, ONE repair retry, never partial

    @Test("truncated then repaired: exactly 2 calls, doubled maxTokens, stricter instruction")
    func truncatedThenRepaired() async throws {
        let provider = stub([
            .init(text: #"{"items":[{"name":"o"#, finishReason: .length),
            .init(text: #"{"items":[{"name":"ok"}]}"#),
        ])
        let box = try await StructuredOutput.run(
            baseRequest, via: provider, as: Box.self, itemsKey: "items")
        #expect(box == Box(items: [Item(name: "ok")]))
        let calls = await provider.chatCalls()
        #expect(calls.count == 2)
        #expect(calls[1].maxTokens == 200)          // doubled
        #expect(calls[0].maxTokens == 100)
        #expect(calls[1].system?.contains("Output ONLY the complete JSON") == true)
        #expect(calls[1].system?.hasPrefix("Extract.") == true) // appended, not replaced
    }

    @Test("truncated twice → .provider(.truncated) with raw attached, exactly 2 calls")
    func truncatedTwiceHardFails() async throws {
        let provider = stub([
            .init(text: #"{"items":[{"name":"a"#, finishReason: .length),
            .init(text: #"{"items":[{"name":"ab"#, finishReason: .length),
        ])
        var thrown: KeelogError?
        do {
            _ = try await StructuredOutput.run(
                baseRequest, via: provider, as: Box.self, itemsKey: "items")
        } catch let error as KeelogError {
            thrown = error
        }
        guard case .provider(.truncated(let raw))? = thrown else {
            Issue.record("expected .provider(.truncated), got \(String(describing: thrown))")
            return
        }
        #expect(raw == #"{"items":[{"name":"ab"#)   // LAST raw attached
        #expect(await provider.chatCalls().count == 2) // exactly one repair
    }

    @Test("parseable-but-truncated still hard-fails (no partial salvage)")
    func truncationNeverPartial() async throws {
        // Even valid JSON arriving with finishReason == .length is refused:
        let response = ChatResponse(
            text: #"{"items":[{"name":"sneaky"}]}"#,
            json: .object(["items": .array([.object(["name": .string("sneaky")])])]),
            finishReason: .length)
        await #expect(throws: KeelogError.self) {
            _ = try StructuredOutput.decode(response, as: Box.self, itemsKey: "items")
        }
    }

    @Test("unbalanced JSON with finish .stop reads as cut-off → repaired once")
    func unbalancedTreatedAsTruncation() async throws {
        let provider = stub([
            .init(text: "Here is the JSON: {\"items\": ["),  // unbalanced
            .init(text: "{\"items\":[{\"name\":\"hose\"}]}"),
        ])
        let box = try await StructuredOutput.run(
            baseRequest, via: provider, as: Box.self, itemsKey: "items")
        #expect(box == Box(items: [Item(name: "hose")]))
        #expect(await provider.chatCalls().count == 2)
    }

    // MARK: Unparseable + non-retryable paths

    @Test("prose with no JSON at all → one repair → .unparseable(raw of 2nd)")
    func unparseableHardFails() async throws {
        let provider = stub([
            .init(text: "I cannot read this invoice, sorry."),
            .init(text: "Still cannot read it."),
        ])
        var thrown: KeelogError?
        do {
            _ = try await StructuredOutput.run(
                baseRequest, via: provider, as: Box.self, itemsKey: "items")
        } catch let error as KeelogError {
            thrown = error
        }
        guard case .unparseable(let raw)? = thrown else {
            Issue.record("expected .unparseable, got \(String(describing: thrown))")
            return
        }
        #expect(raw == "Still cannot read it.")
        #expect(await provider.chatCalls().count == 2)
    }

    @Test("wrong shape twice → .unparseable; repair retry happens exactly once")
    func wrongShapeHardFails() async throws {
        let provider = stub([
            .init(text: #"{"not_the_schema":{"name":"x"}}"#),
            .init(text: #"{"also_wrong":true}"#),
        ])
        await TestHelp.expectKeelogError("unparseable", matching: { e in
            if case .unparseable = e { return true }
            return false
        }) {
            _ = try await StructuredOutput.run(
                baseRequest, via: provider, as: Box.self, itemsKey: "items")
        }
        #expect(await provider.chatCalls().count == 2)
    }

    @Test("transport failure is NOT a repair-retry case (propagates immediately)")
    func transportErrorNotRetriedByPolicy() async throws {
        let provider = StubProvider(fixtures: []) // no fixture → throws
        await TestHelp.expectKeelogError("provider.transport", matching: { e in
            if case .provider(.transport) = e { return true }
            return false
        }) {
            _ = try await StructuredOutput.run(
                baseRequest, via: provider, as: Box.self, itemsKey: "items")
        }
        #expect(await provider.chatCalls().count == 1)
    }

    @Test("invariant hook runs on success and its throw short-circuits (§12 flags)")
    func invariantHook() async throws {
        let provider = stub([.init(text: #"{"items":[{"name":"bad"}]}"#)])
        await TestHelp.expectKeelogError("duplicate", matching: { e in
            if case .duplicate = e { return true }
            return false
        }) {
            _ = try await StructuredOutput.run(
                baseRequest, via: provider, as: Box.self, itemsKey: "items",
                invariants: { box in
                    if box.items.first?.name == "bad" {
                        throw KeelogError.duplicate(what: "hook")
                    }
                })
        }
        #expect(await provider.chatCalls().count == 1) // no retry for invariant errors
    }

    // MARK: Small units

    @Test("stripFences handles ``` and ```json plus surrounding whitespace")
    func stripFences() {
        #expect(StructuredOutput.stripFences("```json\n{\"a\":1}\n```") == "{\"a\":1}")
        #expect(StructuredOutput.stripFences("```\n[1,2]\n```") == "[1,2]")
        #expect(StructuredOutput.stripFences("  plain  ") == "plain")
    }

    @Test("extractJSONFragment stops at balanced close, ignores brace in string")
    func extractBalanced() {
        #expect(StructuredOutput.extractJSONFragment(
            from: #"pre {"a":"} still inside"} post"#)
            == #"{"a":"} still inside"}"#)
        #expect(StructuredOutput.extractJSONFragment(from: "no json here") == nil)
        #expect(StructuredOutput.extractJSONFragment(from: "{\"open\":1") == nil)
    }
}
