import Foundation
import Testing

@testable import Keelog
import KeelogAI
import KeelogDomain
import KeelogKeychain
import KeelogPersistence

/// WI-014 hosted: Settings ▸ AI helper end-to-end through the real view-
/// model (the same code the buttons call). Produces the AC-2 step-count
/// tables for both starter presets (screenshots stay blocked-by-session
/// — these tables are the ruling-(d) evidence), covers the Test button's
/// happy / rejected-code / insecure variants against stub clients, and
/// the sentinel test proving the access code never leaves `SecretStore`
/// (never in settings, endpoints, or the call log).
@Suite("WI-014 AI helper settings (hosted)")
struct AIHelperSettingsTests {
    private struct Rig {
        var db: SQLDB
        var service: ProviderSettingsService
        var secrets: InMemorySecretStore
        var callLog: CallLogRepo
        var vm: AIHelperViewModel
    }

    @MainActor
    private static func makeRig() async throws -> Rig {
        let db = try SQLDB.openMemory()
        try await db.migrate()
        let secrets = InMemorySecretStore()
        let service = ProviderSettingsService(db: db, secrets: secrets)
        let callLog = CallLogRepo(db: db)
        return Rig(
            db: db, service: service, secrets: secrets, callLog: callLog,
            vm: AIHelperViewModel(providerSettings: service, secrets: secrets, callLog: callLog)
        )
    }

    // MARK: Stub clients (zero network — every variant is scripted)

    // MARK: - AC-2: both starter presets, ≤5 steps to ✓

    @MainActor
    @Test("AC-2 table: Anthropic preset reaches ✓ Connected in ≤5 steps")
    func anthropicSetupWalkthrough() async throws {
        let t = try await Self.makeRig()
        var table: [(step: Int, action: String)] = []
        func step(_ n: Int, _ what: String) { table.append((n, what)) }

        step(1, "Open Settings — the AI helper section loads")
        await t.vm.load()
        #expect(t.vm.endpoints.isEmpty)                 // fresh install

        step(2, "Tap “Claude”")
        await t.vm.choose(ProviderPresets.anthropic)
        #expect(t.vm.selectedEndpoint?.label == "Anthropic")

        step(3, "Paste the access code, tap “Save the code”")
        t.vm.accessCodeDraft = "sk-ant-demo-0001"
        await t.vm.saveAccessCode()
        #expect(t.vm.secretStored)

        step(4, "Tap “Test the connection”")
        t.vm.clientFactory = { _, _ in
            PingOKClient(models: [ModelInfo(id: "claude-opus-4-1"), ModelInfo(id: "claude-sonnet-4")])
        }
        await t.vm.runTest()
        guard case let .connected(models) = t.vm.testState else {
            Issue.record("expected .connected, got \(t.vm.testState)")
            return
        }
        // Probe ∩ presets, tags carried.
        #expect(models.map(\.id) == ["claude-opus-4-1", "claude-sonnet-4"])
        #expect(models.first?.tag == ProviderPresets.tagBestForDocuments)
        #expect(t.vm.defaultModel == "claude-opus-4-1")

        step(5, "Pick the reading helper you want (default kept from the ✓)")
        await t.vm.setDefaultModel("claude-sonnet-4")
        #expect(try await t.service.defaultModel() == "claude-sonnet-4")

        print("AC-2 walkthrough — Anthropic preset:")
        for row in table { print("  step \(row.step) | \(row.action)") }
        print("  total steps: \(table.count) (AC: ≤5)")
    }

    @MainActor
    @Test("AC-2 table: OpenAI preset reaches ✓ Connected in ≤5 steps")
    func openAISetupWalkthrough() async throws {
        let t = try await Self.makeRig()
        await t.vm.load()
        await t.vm.choose(ProviderPresets.openAI)
        #expect(t.vm.selectedEndpoint?.label == "OpenAI")
        t.vm.accessCodeDraft = "sk-openai-demo-0002"
        await t.vm.saveAccessCode()
        t.vm.clientFactory = { _, _ in
            PingOKClient(models: [ModelInfo(id: "gpt-4o-mini"), ModelInfo(id: "gpt-5")])
        }
        await t.vm.runTest()
        guard case let .connected(models) = t.vm.testState else {
            Issue.record("expected .connected, got \(t.vm.testState)")
            return
        }
        // Intersection keeps only preset ids the live list confirmed;
        // "gpt-5" isn't a preset option and must not appear.
        #expect(models.map(\.id) == ["gpt-4o-mini"])
        #expect(t.vm.modelsConfirmedLive)
        #expect(t.vm.defaultModel == "gpt-4o-mini")
        print("AC-2 walkthrough — OpenAI preset: 5 steps "
            + "(load ▸ tap OpenAI ▸ paste+save ▸ Test ▸ pick) — same table as Anthropic")
    }

    // MARK: - Test-button failure variants (§14: one paragraph, never codes)

    @MainActor
    @Test("rejected access code → one plain-language fix-it paragraph")
    func unauthorizedVariant() async throws {
        let t = try await Self.makeRig()
        await t.vm.load()
        await t.vm.choose(ProviderPresets.anthropic)
        t.vm.accessCodeDraft = "sk-ant-wrong-code"
        await t.vm.saveAccessCode()
        t.vm.clientFactory = { _, _ in
            FailingClient(error: .provider(.unauthorized(
                "The access code for this AI helper was rejected. "
                    + "Check the code entered in Settings › AI helper."
            )))
        }
        await t.vm.runTest()
        guard case let .failed(paragraph) = t.vm.testState else {
            Issue.record("expected .failed, got \(t.vm.testState)")
            return
        }
        #expect(paragraph.localizedCaseInsensitiveContains("access code"))
        // Never an HTTP code, never the raw secret.
        #expect(!paragraph.contains("401"))
        #expect(!paragraph.contains("sk-ant-wrong-code"))
    }

    @MainActor
    @Test("cleartext http without the explicit box is refused with named copy")
    func insecureVariant() async throws {
        let t = try await Self.makeRig()
        await t.vm.load()
        // Live field validation says the box is needed…
        #expect(t.vm.addressProblem(for: "http://192.168.1.5:8000/v1", allowInsecure: false)
            == UserCopy.advAddressNeedsInsecureFlag)
        // …and saving anyway is refused (defense in depth).
        let saved = await t.vm.saveAdvanced(
            editing: nil, label: "Home server", wire: .openai,
            baseUrl: "http://192.168.1.5:8000/v1", allowInsecure: false, modelId: "mistral"
        )
        #expect(saved == nil)
        guard case let .failed(paragraph) = t.vm.testState else {
            Issue.record("expected .failed, got \(t.vm.testState)")
            return
        }
        #expect(paragraph == UserCopy.advAddressNeedsInsecureFlag)

        // The box checked, the same address is accepted and kept verbatim.
        #expect(t.vm.addressProblem(for: "http://192.168.1.5:8000/v1", allowInsecure: true) == nil)
        let allowed = await t.vm.saveAdvanced(
            editing: nil, label: "Home server", wire: .openai,
            baseUrl: "http://192.168.1.5:8000/v1", allowInsecure: true, modelId: "mistral"
        )
        #expect(allowed?.allowInsecure == true)
        #expect(allowed?.defaultModel == "mistral")

        // Garbage input names the fix.
        #expect(t.vm.addressProblem(for: "not an address", allowInsecure: false)
            == UserCopy.advAddressInvalid)
    }

    // MARK: - Sentinel: the code never leaves SecretStore

    @MainActor
    @Test("sentinel: the access code exists only in SecretStore")
    func sentinelNeverLeaks() async throws {
        let sentinel = "sk-sentine..."
        let t = try await Self.makeRig()
        await t.vm.load()
        await t.vm.choose(ProviderPresets.anthropic)
        t.vm.accessCodeDraft = sentinel
        await t.vm.saveAccessCode()
        #expect(try await t.secrets.get(account: try #require(t.vm.defaultEndpointId).uuidString)
            == sentinel)                       // Keychain half: exactly there

        // A failed Test whose error text ECHOES the sentinel — the copy
        // shown to the owner must still not contain it.
        t.vm.clientFactory = { _, _ in
            FailingClient(error: .provider(.transport("server saw \(sentinel)")))
        }
        await t.vm.runTest()
        guard case let .failed(paragraph) = t.vm.testState else {
            Issue.record("expected .failed"); return
        }
        #expect(!paragraph.contains(sentinel))
        #expect(!t.vm.accessCodeDraft.contains(sentinel))   // draft cleared

        // Whole database, all tables: settings rows, endpoint rows, call
        // log — no trace of the sentinel anywhere.
        let settings = try await SettingsRepo(db: t.db).all()
        #expect(!settings.values.contains(sentinel))
        for row in try await t.db.rows("SELECT * FROM provider_endpoints;") {
            #expect(!row.values.map(String.init(describing:)).joined().contains(sentinel))
        }
        for entry in try await t.callLog.recent(limit: 10) {
            let all = [entry.helper, entry.purpose, entry.systemSummary, entry.userSummary]
            #expect(!all.contains(sentinel))
        }
        // And the outgoing request itself never carried it.
        let sent = (await FailingStorage.lastRequest) ?? ""
        #expect(!sent.contains(sentinel))
    }

    // MARK: - Call log written through the real Test flow

    @MainActor
    @Test("the Test check lands on the rolling call log with a cost estimate")
    func testCallIsLogged() async throws {
        let t = try await Self.makeRig()
        await t.vm.load()
        await t.vm.choose(ProviderPresets.anthropic)
        t.vm.accessCodeDraft = "sk-ant-demo-0003"
        await t.vm.saveAccessCode()
        t.vm.clientFactory = { _, _ in
            PingOKClient(models: ProviderPresets.anthropic.models.map { ModelInfo(id: $0.id) })
        }
        await t.vm.runTest()
        // The live list confirms the preset choices; the call is still logged.
        #expect(t.vm.testState == .connected(
            ProviderPresets.anthropic.models.map {
                AIHelperViewModel.ConfirmedModel(
                    id: $0.id, displayName: $0.displayName, tag: $0.tagString
                )
            }
        ))
        let recent = try await t.callLog.recent(limit: 3)
        let row = try #require(recent.first)
        #expect(row.purpose == UserCopy.purposeSettingsTest)
        #expect(row.helper == "Anthropic")
        #expect(row.userSummary == UserCopy.sentSummary(hasPDF: false, pictures: 0, characters: 4))
        #expect(row.estimatedCostUSD == 0.0)   // 5 in / 2 out on Opus ≈ a quarter of a cent
    }

    /// A mis-built helper label carrying a registered secret persists as
    /// `[REDACTED]` — the disclosure fixture rule, one layer up from the
    /// repo test.
    @MainActor
    @Test("recording client redacts registered secrets out of summary fields")
    func recordingClientRedacts() async throws {
        let sentinel = "sk-sentine..."
        let t = try await Self.makeRig()
        SecretRedaction.shared.register(sentinel)
        defer { SecretRedaction.shared.unregister(sentinel) }
        let client = CallRecordingClient(
            inner: PingOKClient(models: []),
            purpose: .invoice,
            helperLabel: "Anthropic (\(sentinel))",
            defaultModelName: "claude-opus-4-1",
            log: t.callLog
        )
        _ = try await client.chat(ChatRequest(messages: [ChatMessage(role: .user, text: "read")]))
        let row = try #require(try await t.callLog.recent(limit: 1).first)
        #expect(!row.helper.contains(sentinel))
        #expect(row.helper.contains(SecretRedaction.placeholder))
    }
    @MainActor
    @Test("model picker updates the endpoint row used by jobs")
    func modelPickerUpdatesEndpointRow() async throws {
        let t = try await Self.makeRig()
        await t.vm.load()
        await t.vm.choose(ProviderPresets.anthropic)
        await t.vm.setDefaultModel("claude-sonnet-4")

        let endpoint = try #require(t.vm.selectedEndpoint)
        let stored = try #require(await t.service.fetch(id: endpoint.id))
        #expect(stored.defaultModel == "claude-sonnet-4")
        #expect(try await t.service.defaultModel() == "claude-sonnet-4")
    }
    @MainActor
    @Test("picture picker updates the endpoint row used by jobs")
    func picturePickerUpdatesEndpointRow() async throws {
        let t = try await Self.makeRig()
        await t.vm.load()
        await t.vm.choose(ProviderPresets.anthropic)
        await t.vm.setFasterModel("claude-sonnet-4")

        let endpoint = try #require(t.vm.selectedEndpoint)
        let stored = try #require(await t.service.fetch(id: endpoint.id))
        #expect(stored.visionModel == "claude-sonnet-4")
        #expect(try await t.service.visionModel() == "claude-sonnet-4")
    }
    @MainActor
    @Test("switching helpers uses the new endpoint's saved model")
    func switchingHelpersUsesSavedModel() async throws {
        let t = try await Self.makeRig()
        await t.vm.load()
        await t.vm.choose(ProviderPresets.anthropic)
        await t.vm.setDefaultModel("first-model")
        let second = try await t.service.install(preset: ProviderPresets.openAI)
        await t.vm.load()
        t.vm.testState = .connected([])

        await t.vm.selectEndpoint(second.id)
        #expect(t.vm.defaultModel == second.defaultModel)
        #expect(try await t.service.defaultModel() == second.defaultModel)
        #expect(t.vm.testState == .idle)
    }

    @MainActor
    @Test("load uses the global selection for initial model choices")
    func loadUsesGlobalModelForInitialChoices() async throws {
        let t = try await Self.makeRig()
        let endpoint = try await t.service.create(
            label: "Bigmac", wire: .openai, baseUrl: "https://bigmac.local/v1",
            defaultModel: "endpoint-old"
        )
        try await t.service.setDefaultEndpointId(endpoint.id)
        try await t.service.setDefaultModel("global-model")

        await t.vm.load()
        #expect(t.vm.availableModels.map(\.id) == ["global-model"])
    }

    @MainActor
    @Test("test button uses the global model selection")
    func testButtonUsesGlobalModelSelection() async throws {
        let t = try await Self.makeRig()
        await t.vm.load()
        await t.vm.choose(ProviderPresets.anthropic)
        t.vm.accessCodeDraft = "«redacted:sk-…»"
        await t.vm.saveAccessCode()
        try await t.service.setDefaultModel("claude-sonnet-4")
        t.vm.clientFactory = { _, _ in ModelCapturingClient(models: []) }

        await t.vm.runTest()
        #expect(await FailingStorage.lastRequestModel == "claude-sonnet-4")
    }

    @MainActor
    @Test("selector refresh replaces stale model choices")
    func selectorRefreshReplacesStaleModels() async throws {
        let t = try await Self.makeRig()
        await t.vm.load()
        await t.vm.choose(ProviderPresets.anthropic)
        t.vm.accessCodeDraft = "sk-test"
        await t.vm.saveAccessCode()
        let store = ModelListStore([ModelInfo(id: "old-model")])
        t.vm.clientFactory = { _, _ in StoreClient(store: store) }

        await t.vm.refreshModels()
        #expect(t.vm.availableModels.map(\.id) == ["old-model"])

        await store.set([ModelInfo(id: "new-model")])
        await t.vm.refreshModels()
        #expect(t.vm.availableModels.map(\.id) == ["new-model"])
    }

    @MainActor
    @Test("selector refresh replaces a model that disappeared")
    func selectorRefreshReplacesMissingDefault() async throws {
        let t = try await Self.makeRig()
        await t.vm.load()
        await t.vm.choose(ProviderPresets.anthropic)
        t.vm.accessCodeDraft = "sk-test"
        await t.vm.saveAccessCode()
        let store = ModelListStore([ModelInfo(id: "old-model")])
        t.vm.clientFactory = { _, _ in StoreClient(store: store) }
        await t.vm.refreshModels()
        await t.vm.setDefaultModel("old-model")

        await store.set([ModelInfo(id: "new-model")])
        await t.vm.refreshModels()
        #expect(t.vm.defaultModel == "new-model")
        #expect(try await t.service.defaultModel() == "new-model")
        let endpoint = try #require(t.vm.selectedEndpoint)
        let stored = try #require(await t.service.fetch(id: endpoint.id))
        #expect(stored.defaultModel == "new-model")
    }

    @MainActor
    @Test("selector refresh does not revive presets for an empty live list")
    func selectorRefreshDoesNotRevivePresets() async throws {
        let t = try await Self.makeRig()
        await t.vm.load()
        await t.vm.choose(ProviderPresets.anthropic)
        t.vm.accessCodeDraft = "sk-test"
        await t.vm.saveAccessCode()
        let store = ModelListStore([])
        t.vm.clientFactory = { _, _ in StoreClient(store: store) }

        await t.vm.refreshModels()
        #expect(t.vm.availableModels.isEmpty)
        guard case .failed = t.vm.testState else {
            Issue.record("Expected an honest refresh failure, got \(t.vm.testState)")
            return
        }
    }

    @MainActor
    @Test("test button does not revive presets for an empty live list")
    func testButtonDoesNotRevivePresets() async throws {
        let t = try await Self.makeRig()
        await t.vm.load()
        await t.vm.choose(ProviderPresets.anthropic)
        t.vm.accessCodeDraft = "sk-test"
        await t.vm.saveAccessCode()
        t.vm.clientFactory = { _, _ in PingOKClient(models: []) }

        await t.vm.runTest()
        #expect(t.vm.availableModels.isEmpty)
        guard case .failed = t.vm.testState else {
            Issue.record("Expected an honest test failure, got \(t.vm.testState)")
            return
        }
    }
}

/// Scripted success client: a tiny ping reply plus a fixed model list.
private struct PingOKClient: ProviderClient {
    let models: [ModelInfo]
    func chat(_ req: ChatRequest) async throws -> ChatResponse {
        ChatResponse(
            text: "pong", json: nil, finishReason: .stop,
            usage: TokenUsage(inputTokens: 5, outputTokens: 2)
        )
    }
    func listModels() async throws -> [ModelInfo] { models }
    func probe() async throws -> Capabilities { Capabilities(listModels: true) }
}

/// Captures the model used by the ping request.
private struct ModelCapturingClient: ProviderClient {
    let models: [ModelInfo]
    func chat(_ req: ChatRequest) async throws -> ChatResponse {
        await FailingStorage.setModel(req.model)
        return ChatResponse(
            text: "pong", json: nil, finishReason: .stop,
            usage: TokenUsage(inputTokens: 5, outputTokens: 2)
        )
    }
    func listModels() async throws -> [ModelInfo] { models }
    func probe() async throws -> Capabilities { Capabilities(listModels: true) }
}

/// Throwing client + last-request recorder (test-local).
private struct FailingClient: ProviderClient {
    let error: KeelogAI.KeelogError
    func chat(_ req: ChatRequest) async throws -> ChatResponse {
        await FailingStorage.setSent(req.messages.map(\.text).joined(separator: " "))
        throw error
    }
    func listModels() async throws -> [ModelInfo] { [] }
    func probe() async throws -> Capabilities { Capabilities() }
}

// MARK: - Job-time resolution (user bug 2026-11-26)

@Suite("Job-time helper resolution (hosted)")
struct ResolveHelperTests {
    @MainActor
    @Test("an enabled preset without a code must not shadow the endpoint that has one")
    func presetWithoutCodeDoesNotShadow() async throws {
        let db = try SQLDB.openMemory()
        try await db.migrate()
        let secrets = InMemorySecretStore()
        let service = ProviderSettingsService(db: db, secrets: secrets)
        // Untouched OpenAI preset: enabled, first in list order, NO code.
        _ = try await service.install(preset: ProviderPresets.openAI)
        // The endpoint the owner actually configured (installed second).
        let custom = try await service.install(preset: ProviderPresets.anthropic)
        try await secrets.set("sk-ant-has-code", account: custom.id.uuidString)
        try await service.setDefaultEndpointId(custom.id)

        let resolved = await AppContainer.resolveHelper(settings: service, secrets: secrets)
        #expect(resolved?.endpoint.id == custom.id)

        // And even with no explicit default, the endpoint holding a code wins.
        try await service.setDefaultEndpointId(nil)
        let again = await AppContainer.resolveHelper(settings: service, secrets: secrets)
        #expect(again?.endpoint.id == custom.id)

        // No endpoint has a code at all -> nil (honest "no helper" path).
        try await secrets.delete(account: custom.id.uuidString)
        let none = await AppContainer.resolveHelper(settings: service, secrets: secrets)
        #expect(none == nil)
    }

    @MainActor
    @Test("job-time resolution honors the global model selection")
    func jobTimeUsesGlobalModelSelection() async throws {
        let db = try SQLDB.openMemory()
        try await db.migrate()
        let secrets = InMemorySecretStore()
        let service = ProviderSettingsService(db: db, secrets: secrets)
        let endpoint = try await service.install(preset: ProviderPresets.anthropic)
        try await secrets.set("«redacted:sk-…»", account: endpoint.id.uuidString)
        try await service.setDefaultEndpointId(endpoint.id)
        try await service.setDefaultModel("claude-sonnet-4")

        let resolved = await AppContainer.resolveHelper(settings: service, secrets: secrets)
        #expect(resolved?.endpoint.defaultModel == "claude-sonnet-4")
    }
}

private actor ModelListStore {
    private var models: [ModelInfo]
    init(_ models: [ModelInfo]) { self.models = models }
    func set(_ models: [ModelInfo]) { self.models = models }
    func list() -> [ModelInfo] { models }
}

private struct StoreClient: ProviderClient {
    let store: ModelListStore
    func chat(_ req: ChatRequest) async throws -> ChatResponse {
        ChatResponse(
            text: "pong", json: nil, finishReason: .stop,
            usage: TokenUsage(inputTokens: 5, outputTokens: 2)
        )
    }
    func listModels() async throws -> [ModelInfo] { await store.list() }
    func probe() async throws -> Capabilities { Capabilities(listModels: true) }
}

private actor FailingStorage {
    // Single writer (the scripted client) + read after the awaited test
    // call — safe in practice; the annotation just tells Swift 6.
    nonisolated(unsafe) static var sent: String?
    nonisolated(unsafe) static var lastModel: String?
    static func setSent(_ value: String) { sent = value }
    static func setModel(_ value: String?) { lastModel = value }
    static var lastRequest: String? { sent }
    static var lastRequestModel: String? { lastModel }
}
