import Foundation
import KeelogAI
import os
import KeelogDomain
import KeelogKeychain
import KeelogPersistence
import Observation

/// WI-014 (FR-8): the brain of Settings ▸ "AI helper". Headless by design
/// — every button on that screen calls a method here, so the hosted
/// walkthrough tests drive the real flow (and count the steps for the
/// card's ≤5-step AC) without any UI.
///
/// Secret rule (CONTEXT rule 5): the access code is typed straight into
/// `SecretStore` (account = endpoint id) and registered with
/// `SecretRedaction`; the view-model keeps at most the typed text in RAM
/// while the screen is open, clears it on save, and never echoes it into
/// any state, log row, or copy string.
@MainActor
@Observable
final class AIHelperViewModel {
    /// So the copy's promise ("wrote the details to the system log") is
    /// kept. KeychainError descriptions carry OSStatus + operation only —
    /// never secret material (SecretRedaction guards the boundary anyway).
    static let logger = Logger(subsystem: "com.keelog.app", category: "ai-helper")

    struct ConfirmedModel: Identifiable, Equatable, Hashable {
        let id: String
        let displayName: String
        let tag: String?
    }

    enum TestState: Equatable {
        case idle
        case testing
        /// Connected; the dropdown options (probe ∩ presets, tags shown).
        case connected([ConfirmedModel])
        /// One-paragraph, plain-language fix-it (§14 mapping). Never a code.
        case failed(String)
    }

    private let providerSettings: ProviderSettingsService
    private let secrets: any SecretStore
    private let callLog: CallLogRepo

    /// Test seam: build the client the Test button talks to. Production
    /// wiring (AppContainer) builds the real wire client for the endpoint;
    /// hosted tests inject stubbed/typed-failure clients here.
    var clientFactory: (@Sendable (ProviderEndpoint, String) -> any ProviderClient)?

    // MARK: Observable state

    var endpoints: [ProviderEndpoint] = []
    var defaultEndpointId: UUID?
    var accessCodeDraft = ""
    /// True when a code is already stored for the selected endpoint
    /// (shown as "Saved on this Mac" — the code itself never round-trips
    /// to the UI).
    var secretStored = false
    var testState: TestState = .idle
    var defaultModel: String?
    var fasterModel: String?
    var availableModels: [ConfirmedModel] = []
    /// Whether the helper could confirm the live model list.
    var modelsConfirmedLive = false
    /// True while the selector is re-fetching the live list; the current
    /// choices stay visible until the new list (or an honest error) arrives.
    var modelsRefreshing = false

    // Disclosure screen feed.
    var recentCalls: [CallLogRepo.Entry] = []
    var callStats: CallLogRepo.Stats?

    init(
        providerSettings: ProviderSettingsService,
        secrets: any SecretStore,
        callLog: CallLogRepo
    ) {
        self.providerSettings = providerSettings
        self.secrets = secrets
        self.callLog = callLog
    }

    var presets: [EndpointPreset] { ProviderPresets.all }

    var selectedEndpoint: ProviderEndpoint? {
        endpoints.first { $0.id == defaultEndpointId }
    }

    var hasAnySetup: Bool { endpoints.contains { $0.enabled } && secretStored }

    // MARK: - Load

    func load() async {
        endpoints = (try? await providerSettings.list()) ?? []
        defaultEndpointId = try? await providerSettings.defaultEndpointId()
        // A default endpoint that no longer exists falls back to the
        // first enabled one so the picker isn't blank.
        if defaultEndpointId == nil || selectedEndpoint == nil {
            defaultEndpointId = endpoints.first(where: \.enabled)?.id
        }
        defaultModel = try? await providerSettings.defaultModel()
        fasterModel = try? await providerSettings.visionModel()
        secretStored = await hasStoredSecret()
        if testState == .idle, let endpoint = selectedEndpoint {
            let effective = await providerSettings.effectiveEndpoint(endpoint)
            availableModels = presetModels(for: effective)
        }
    }

    private func hasStoredSecret() async -> Bool {
        guard let id = defaultEndpointId else { return false }
        let value = try? await secrets.get(account: id.uuidString)
        return (value?.isEmpty == false)
    }

    // MARK: - Choosing a helper (step 1-2 of the ≤5-step AC)

    /// One tap on a starter card: install the preset on first use, then
    /// make it the working helper. Any previously entered code stays in
    /// the Keychain under that endpoint's account.
    func choose(_ preset: EndpointPreset) async {
        let existing = endpoints.first { $0.baseUrl == preset.baseUrl && $0.wire == preset.wire }
        do {
            let endpoint: ProviderEndpoint
            if let existing {
                endpoint = existing
            } else {
                endpoint = try await providerSettings.install(preset: preset)
                endpoints.append(endpoint)
                try await providerSettings.setDefaultModel(preset.recommendedDefaultModelId)
                defaultModel = preset.recommendedDefaultModelId
            }
            try await providerSettings.setDefaultEndpointId(endpoint.id)
            defaultEndpointId = endpoint.id
            testState = .idle
            availableModels = presetModels(for: endpoint)
            modelsConfirmedLive = false
            accessCodeDraft = ""
            secretStored = await hasStoredSecret()
        } catch {
            testState = .failed(UserCopy.errorCopy(for: error))
        }
    }

    /// Switch which helper is the working one (menu bar / picker).
    func selectEndpoint(_ id: UUID?) async {
        defaultEndpointId = id
        try? await providerSettings.setDefaultEndpointId(id)
        let endpoint = selectedEndpoint
        defaultModel = endpoint?.defaultModel
        fasterModel = endpoint?.visionModel
        try? await providerSettings.setDefaultModel(endpoint?.defaultModel)
        try? await providerSettings.setVisionModel(endpoint?.visionModel)
        testState = .idle
        availableModels = endpoint.map { presetModels(for: $0) } ?? []
        modelsConfirmedLive = false
        accessCodeDraft = ""
        secretStored = await hasStoredSecret()
    }

    // MARK: - The access code (step 3)

    /// Straight from the SecureField into the Keychain — never stored on
    /// disk, never echoed back. Registering with `SecretRedaction` means
    /// even an accidental echo elsewhere gets `[REDACTED]` treatment.
    func saveAccessCode() async {
        let code = accessCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endpoint = selectedEndpoint, !code.isEmpty else {
            testState = .failed(UserCopy.aiHelperCodeNeeded)
            return
        }
        do {
            try await secrets.set(code, account: endpoint.id.uuidString)
            SecretRedaction.shared.register(secret: code, account: endpoint.id.uuidString)
            accessCodeDraft = ""
            secretStored = true
            testState = .idle
        } catch {
            let accountID = endpoint.id.uuidString
            let why = String(describing: error)
            Self.logger.error("access-code save failed account=\(accountID, privacy: .public) error=\(why, privacy: .public)")
            testState = .failed(UserCopy.errorCopy(for: error))
        }
    }

    // MARK: - Test (step 4)

    /// Ping + model list against the selected helper. Success flips the
    /// UI to "✓ Connected" plus the model dropdown; every failure maps to
    /// ONE plain-language paragraph from §14 (never an error code, never
    /// the raw message). The check itself lands in the call log.
    func runTest() async {
        guard let selected = selectedEndpoint else {
            testState = .failed(UserCopy.aiHelperPickHelper)
            return
        }
        let endpoint = await providerSettings.effectiveEndpoint(selected)
        let stored = try? await secrets.get(account: endpoint.id.uuidString)
        let code = accessCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (stored ?? "")
            : accessCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else {
            testState = .failed(UserCopy.aiHelperCodeNeeded)
            return
        }
        guard let factory = clientFactory else {
            testState = .failed(UserCopy.storageProblem)
            return
        }
        testState = .testing
        let client = CallRecordingClient(
            inner: factory(endpoint, code),
            purpose: .settingsTest,
            helperLabel: endpoint.label,
            defaultModelName: endpoint.defaultModel,
            log: callLog
        )
        // No model name → the server 400/404s on an empty model and the
        // owner sees a wall of model IDs (user repro 2026-11-26). A first
        // Test seeds the endpoint's default from the helper's own list, so
        // the ping has a name to ask for AND every later call (including
        // background jobs) has a model to use.
        var pingModel = endpoint.defaultModel
        if pingModel?.isEmpty == true || pingModel == nil {
            if let first = try? await client.listModels().first {
                pingModel = first.id
                var seeded = endpoint
                seeded.defaultModel = first.id
                try? await providerSettings.update(seeded)
                defaultModel = first.id
            }
        }
        let ping = ChatRequest(
            messages: [ChatMessage(role: .user, text: "ping")],
            maxTokens: 16,
            model: pingModel
        )
        do {
            // An empty body is still a successful round trip: reasoning-
            // budget models can spend the whole (tiny) ping allowance on
            // hidden thinking (same omlx behavior the Python prototype
            // documented). Connectivity/acceptance is what this button
            // proves; content quality surfaces at extraction time.
            _ = try await client.chat(ping)
        } catch {
            // §14: one paragraph the owner can act on — and for the
            // interactive test, with the actual reason (no retry is coming,
            // so the generic job copy would be a lie). Log it too so
            // "check the system log" is a real path.
            let helperName = endpoint.label
            let why = String(describing: error)
            Self.logger.error("helper test failed name=\(helperName, privacy: .public) error=\(why, privacy: .public)")
            testState = .failed(UserCopy.testFailure(error))
            accessCodeDraft = ""
            return
        }
        // Live list reconciles the starter options (probe ∩ presets).
        do {
            let live = try await client.listModels()
            await applyLiveModels(live, endpoint: endpoint)
        } catch {
            let why = String(describing: error)
            let helperName = endpoint.label
            Self.logger.error("helper choices failed helper=\(helperName, privacy: .public) error=\(why, privacy: .public)")
            testState = .failed(UserCopy.testFailure(error))
        }
        accessCodeDraft = ""
        secretStored = true
    }

    // MARK: - Model choices (step 5)

    /// Re-fetch the selected helper's live choices. The selector calls this
    /// every time it opens so an old preset list is never presented as fresh.
    func refreshModels() async {
        guard let selected = selectedEndpoint else {
            testState = .failed(UserCopy.aiHelperPickHelper)
            return
        }
        let endpoint = await providerSettings.effectiveEndpoint(selected)
        let stored = try? await secrets.get(account: endpoint.id.uuidString)
        let code = accessCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (stored ?? "")
            : accessCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else {
            testState = .failed(UserCopy.aiHelperCodeNeeded)
            return
        }
        guard let factory = clientFactory else {
            testState = .failed(UserCopy.storageProblem)
            return
        }
        modelsRefreshing = true
        defer { modelsRefreshing = false }
        let client = CallRecordingClient(
            inner: factory(endpoint, code),
            purpose: .settingsTest,
            helperLabel: endpoint.label,
            defaultModelName: endpoint.defaultModel,
            log: callLog
        )
        do {
            let live = try await client.listModels()
            await applyLiveModels(live, endpoint: endpoint)
            accessCodeDraft = ""
            secretStored = true
        } catch {
            let why = String(describing: error)
            let helperName = endpoint.label
            Self.logger.error("choice refresh failed helper=\(helperName, privacy: .public) error=\(why, privacy: .public)")
            testState = .failed(UserCopy.testFailure(error))
            accessCodeDraft = ""
        }
    }

    func setDefaultModel(_ id: String?) async {
        defaultModel = id
        try? await providerSettings.setDefaultModel(id)
        guard let id, var endpoint = selectedEndpoint else { return }
        endpoint.defaultModel = id
        if let updated = try? await providerSettings.update(endpoint),
           let index = endpoints.firstIndex(where: { $0.id == updated.id })
        {
            endpoints[index] = updated
        }
    }

    /// Pages-as-pictures mode can route to a faster/cheaper option —
    /// stored as the endpoint's picture-mode pick.
    func setFasterModel(_ id: String?) async {
        fasterModel = id
        try? await providerSettings.setVisionModel(id)
        guard let id, var endpoint = selectedEndpoint else { return }
        endpoint.visionModel = id
        if let updated = try? await providerSettings.update(endpoint),
           let index = endpoints.firstIndex(where: { $0.id == updated.id })
        {
            endpoints[index] = updated
        }
    }

    // MARK: - Advanced endpoint CRUD (Advanced sheet)

    /// Live validation feedback for the address field: nil ⇒ would be
    /// accepted; otherwise the plain-language complaint.
    func addressProblem(for raw: String, allowInsecure: Bool) -> String? {
        do {
            _ = try ProviderSettingsService.normalizedBaseURL(raw, allowInsecure: allowInsecure)
            return nil
        } catch let error as ProviderSettingsError {
            switch error {
            case .invalidBaseURL: return UserCopy.advAddressInvalid
            case .insecureHTTPNotAllowed: return UserCopy.advAddressNeedsInsecureFlag
            case .endpointNotFound: return nil
            }
        } catch {
            return UserCopy.advAddressInvalid
        }
    }

    /// Create or update a hand-configured endpoint. Returns the saved
    /// endpoint (also made the default) or nil with `testState.failed`.
    @discardableResult
    func saveAdvanced(
        editing existing: ProviderEndpoint?,
        label: String,
        wire: ProviderEndpoint.WireFormat,
        baseUrl raw: String,
        allowInsecure: Bool,
        modelId: String?
    ) async -> ProviderEndpoint? {
        do {
            let model = modelId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let endpoint: ProviderEndpoint
            if var existing {
                existing.label = label.isEmpty ? existing.label : label
                existing.wire = wire
                existing.baseUrl = raw
                existing.allowInsecure = allowInsecure
                existing.enabled = true
                if let model, !model.isEmpty { existing.defaultModel = model }
                endpoint = try await providerSettings.update(existing)
                if let index = endpoints.firstIndex(where: { $0.id == endpoint.id }) {
                    endpoints[index] = endpoint
                }
            } else {
                endpoint = try await providerSettings.create(
                    label: label.isEmpty ? "My helper" : label,
                    wire: wire,
                    baseUrl: raw,
                    allowInsecure: allowInsecure,
                    defaultModel: (model?.isEmpty == false) ? model : nil
                )
                endpoints.append(endpoint)
            }
            try await providerSettings.setDefaultEndpointId(endpoint.id)
            defaultEndpointId = endpoint.id
            testState = .idle
            accessCodeDraft = ""
            secretStored = await hasStoredSecret()
            return endpoint
        } catch let error as ProviderSettingsError {
            // The §14 rule: the owner gets the sentence that names the
            // fix, never the enum. Address problems map to the live
            // field copy; everything else keeps the generic line.
            switch error {
            case .invalidBaseURL: testState = .failed(UserCopy.advAddressInvalid)
            case .insecureHTTPNotAllowed: testState = .failed(UserCopy.advAddressNeedsInsecureFlag)
            case .endpointNotFound: testState = .failed(UserCopy.errorCopy(for: error))
            }
            return nil
        } catch {
            testState = .failed(UserCopy.errorCopy(for: error))
            return nil
        }
    }

    /// Row delete + Keychain purge in one confirm (WI-005 rule: the row
    /// goes even if the Keychain half fails — but the owner hears about
    /// that honestly).
    func delete(endpoint id: UUID) async {
        do {
            let report = try await providerSettings.deleteEndpoint(id: id)
            endpoints = (try? await providerSettings.list()) ?? []
            if defaultEndpointId == id {
                defaultEndpointId = endpoints.first(where: \.enabled)?.id
                try await providerSettings.setDefaultEndpointId(defaultEndpointId)
                if defaultEndpointId == nil {
                    testState = .idle
                    availableModels = []
                }
            }
            secretStored = await hasStoredSecret()
            if report.secretDeleteFailed {
                testState = .failed(UserCopy.advDeleteSecretWarn)
            } else {
                testState = .idle
            }
        } catch {
            testState = .failed(UserCopy.errorCopy(for: error))
        }
    }

    // MARK: - Disclosure screen

    func refreshDisclosure() async {
        recentCalls = (try? await callLog.recent(limit: 3)) ?? []
        callStats = try? await callLog.stats()
    }

    // MARK: - Helpers

    /// Reconcile a successful live list response for both the Test button
    /// and selector refresh. An empty response is an honest failure, not a
    /// reason to show the old preset choices again.
    private func applyLiveModels(_ live: [ModelInfo], endpoint: ProviderEndpoint) async {
        if live.isEmpty {
            modelsConfirmedLive = false
            availableModels = []
            testState = .failed(UserCopy.aiHelperNoModels)
            return
        }
        modelsConfirmedLive = true
        let confirmed = presetModels(for: endpoint, live: live)
        availableModels = confirmed
        let ids = confirmed.map(\.id)
        let currentValid = defaultModel.map { ids.contains($0) } ?? false
        if !currentValid {
            let preset = presets.first { $0.baseUrl == endpoint.baseUrl }
            let pick = preset?.recommendedDefaultModelId.flatMap { ids.contains($0) ? $0 : nil }
                ?? confirmed.first?.id
            await setDefaultModel(pick)
        }
        testState = .connected(confirmed)
    }

    /// Preset options for an endpoint, narrowed to the live list when the
    /// helper could confirm it (probe ∩ presets — the AC's dropdown rule).
    private func presetModels(
        for endpoint: ProviderEndpoint, live: [ModelInfo]? = nil
    ) -> [ConfirmedModel] {
        let preset = presets.first { $0.baseUrl == endpoint.baseUrl }
        if let preset {
            guard let live, !live.isEmpty else {
                return preset.models.map {
                    ConfirmedModel(id: $0.id, displayName: $0.displayName, tag: $0.tagString)
                }
            }
            let liveIDs = Set(live.map(\.id))
            let confirmed = preset.models.filter { liveIDs.contains($0.id) }
            if !confirmed.isEmpty {
                return confirmed.map {
                    ConfirmedModel(id: $0.id, displayName: $0.displayName, tag: $0.tagString)
                }
            }
        }
        // Hand-built endpoint (or nothing confirmed): the wire's own list,
        // without tags — still better than an empty dropdown.
        if let live, !live.isEmpty {
            return live.map {
                ConfirmedModel(id: $0.id, displayName: $0.displayName ?? $0.id, tag: nil)
            }
        }
        if let model = endpoint.defaultModel {
            return [ConfirmedModel(id: model, displayName: model, tag: nil)]
        }
        return []
    }
}
