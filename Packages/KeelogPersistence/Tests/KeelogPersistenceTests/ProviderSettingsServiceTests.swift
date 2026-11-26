import Foundation
import Testing

@testable import KeelogPersistence
import KeelogDomain
import KeelogKeychain

@Suite("ProviderSettingsService")
struct ProviderSettingsServiceTests {
    private func makeService() async throws -> (ProviderSettingsService, InMemorySecretStore) {
        let db = try await migratedMemoryDB()
        let secrets = InMemorySecretStore()
        return (ProviderSettingsService(db: db, secrets: secrets), secrets)
    }

    // MARK: Base URL rules

    @Test("base URL normalization: trim + trailing slashes stripped")
    func normalization() throws {
        #expect(try ProviderSettingsService.normalizedBaseURL("  https://api.openai.com/v1///  ", allowInsecure: false) == "https://api.openai.com/v1")
        #expect(try ProviderSettingsService.normalizedBaseURL("https://api.anthropic.com", allowInsecure: false) == "https://api.anthropic.com")
        // path segments are preserved; only trailing slashes go
        #expect(try ProviderSettingsService.normalizedBaseURL("https://proxy.local/llm/", allowInsecure: false) == "https://proxy.local/llm")
    }

    @Test("invalid URLs refused; cleartext http needs the explicit flag")
    func urlValidation() throws {
        #expect(throws: ProviderSettingsError.invalidBaseURL("not a url")) {
            try ProviderSettingsService.normalizedBaseURL("not a url", allowInsecure: true)
        }
        #expect(throws: ProviderSettingsError.invalidBaseURL("ftp://host")) {
            try ProviderSettingsService.normalizedBaseURL("ftp://host", allowInsecure: true)
        }
        #expect(throws: ProviderSettingsError.invalidBaseURL("https://")) {
            try ProviderSettingsService.normalizedBaseURL("https://", allowInsecure: true)
        }
        #expect(throws: ProviderSettingsError.insecureHTTPNotAllowed) {
            try ProviderSettingsService.normalizedBaseURL("http://192.168.1.9:11434/v1", allowInsecure: false)
        }
        #expect(try ProviderSettingsService.normalizedBaseURL("http://192.168.1.9:11434/v1", allowInsecure: true) == "http://192.168.1.9:11434/v1")
    }

    @Test("create persists normalized URL and insecure refusal reaches the service")
    func createValidation() async throws {
        let (service, _) = try await makeService()
        let endpoint = try await service.create(
            label: "Ollama (LAN)", wire: .openai,
            baseUrl: "http://192.168.1.9:11434/v1/", allowInsecure: true,
            defaultModel: "llama3"
        )
        let fetched = try await #require(service.fetch(id: endpoint.id))
        #expect(fetched.baseUrl == "http://192.168.1.9:11434/v1")
        #expect(fetched.allowInsecure)

        await #expect(throws: ProviderSettingsError.insecureHTTPNotAllowed) {
            _ = try await service.create(label: "Bad", wire: .openai, baseUrl: "http://evil.local")
        }
        #expect(try await service.list().count == 1)
    }

    @Test("update re-validates, normalizes, and 404s on missing rows")
    func updateAndMissing() async throws {
        let (service, _) = try await makeService()
        var endpoint = try await service.create(
            label: "Anthropic", wire: .anthropic, baseUrl: "https://api.anthropic.com/"
        )
        endpoint.baseUrl = "https://cnf.anthropic.com/v1/"
        endpoint.defaultModel = "claude-opus-4-1"
        let saved = try await service.update(endpoint)
        #expect(saved.baseUrl == "https://cnf.anthropic.com/v1")
        #expect(try await service.fetch(id: endpoint.id)?.defaultModel == "claude-opus-4-1")

        var ghost = endpoint
        ghost.id = UUID()
        await #expect(throws: ProviderSettingsError.endpointNotFound(ghost.id.uuidString)) {
            _ = try await service.update(ghost)
        }
    }

    // MARK: Presets

    @Test("presets compile with §10 defaults, tagged starter models, flags")
    func presets() async throws {
        let all = ProviderPresets.all
        #expect(all.count == 2)
        let anthropic = ProviderPresets.anthropic
        let openAI = ProviderPresets.openAI
        #expect(anthropic.baseUrl == "https://api.anthropic.com") // §10 Defaults row
        #expect(openAI.baseUrl == "https://api.openai.com/v1")
        #expect(anthropic.wire == .anthropic)
        #expect(openAI.wire == .openai)

        for preset in all {
            #expect(preset.capabilities?.listModels == true)
            #expect(preset.models.count >= 3)
            let tags = Set(preset.models.compactMap(\.tagString))
            #expect(tags.contains(ProviderPresets.tagBestForDocuments))
            #expect(tags.contains(ProviderPresets.tagFastest))
            #expect(tags.contains(ProviderPresets.tagCheapest))
            #expect(preset.models.contains { $0.id == preset.recommendedDefaultModelId })
        }
        // Cheapest models keep vision but not necessarily PDF support —
        // shape check, values are starter suggestions reconciled by WI-006.
        #expect(anthropic.models.last?.capabilities.pdf == false)

        // Installing a preset materializes a real row with recommended defaults.
        let (service, _) = try await makeService()
        let installed = try await service.install(preset: openAI)
        let fetched = try await #require(service.fetch(id: installed.id))
        #expect(fetched.label == "OpenAI")
        #expect(fetched.baseUrl == "https://api.openai.com/v1")
        #expect(fetched.defaultModel == "gpt-4o")
        #expect(fetched.capabilities?.vision == true)
    }

    // MARK: Capabilities column JSON

    @Test("capabilities leaf JSON round-trips; unset flags are omitted, not false")
    func capabilitiesStorage() async throws {
        let (service, _) = try await makeService()
        let db = service.db
        let endpoint = try await service.create(
            label: "Proxy", wire: .openai, baseUrl: "https://proxy.local/v1",
            capabilities: ProviderEndpoint.Capabilities(vision: true, pdf: nil, webSearch: false, listModels: true)
        )
        let raw = try await #require(db.scalar("SELECT capabilities FROM provider_endpoints WHERE id = ?;", endpoint.id.uuidString))
        let text = try #require(raw.textValue)
        #expect(!text.contains("\"pdf\""), "unset flag must be omitted: \(text)")
        #expect(text.contains("\"vision\":true"))
        let fetched = try await #require(service.fetch(id: endpoint.id))
        #expect(fetched.capabilities?.vision == true)
        #expect(fetched.capabilities?.pdf == nil)
        #expect(fetched.capabilities?.webSearch == false)
    }

    // MARK: Endpoint delete ⇒ SecretStore.delete

    @Test("deleteEndpoint removes the row and the Keychain account (endpoint id)")
    func deleteRemovesSecret() async throws {
        let (service, secrets) = try await makeService()
        let endpoint = try await service.create(
            label: "Anthropic", wire: .anthropic, baseUrl: "https://api.anthropic.com"
        )
        let account = endpoint.id.uuidString
        try secrets.set("sk-ant-super-secret-123", account: account)
        #expect(try secrets.get(account: account) != nil)

        let report = try await service.deleteEndpoint(id: endpoint.id)
        #expect(report.endpointDeleted)
        #expect(report.secretRemoved)
        #expect(!(report.secretDeleteFailed))
        #expect(try secrets.get(account: account) == nil, "WI-005 card: endpoint delete ⇒ SecretStore.delete")
        #expect(try await service.fetch(id: endpoint.id) == nil)

        // Deleting a never-existing endpoint: no secret, flagged not-deleted.
        let missing = try await service.deleteEndpoint(id: UUID())
        #expect(!(missing.endpointDeleted))
    }

    @Test("secret-removal failure is reported, the row is still deleted (§10 warning path)")
    func deleteWithFailingSecretStore() async throws {
        let db = try await migratedMemoryDB()
        let service = ProviderSettingsService(db: db, secrets: FailingSecretStore())
        let endpoint = try await service.create(
            label: "Anthropic", wire: .anthropic, baseUrl: "https://api.anthropic.com"
        )
        let report = try await service.deleteEndpoint(id: endpoint.id)
        #expect(report.endpointDeleted)
        #expect(!(report.secretRemoved))
        #expect(report.secretDeleteFailed)
        #expect(try await service.fetch(id: endpoint.id) == nil)
    }

    // MARK: Typed settings keys

    @Test("all six WI-005 settings keys read/write with their defaults")
    func settingsKeys() async throws {
        let (service, _) = try await makeService()
        // Defaults
        #expect(try await service.defaultEndpointId() == nil)
        #expect(try await service.defaultModel() == nil)
        #expect(try await service.visionModel() == nil)
        #expect(try await service.askEveryImport() == true)
        #expect(try await service.currentVesselId() == nil)
        #expect(try await service.learnWebLookupAllowed() == false, "web lookups are opt-in (§7)")

        let endpoint = try await service.create(
            label: "OpenAI", wire: .openai, baseUrl: "https://api.openai.com/v1"
        )
        let vessel = UUID()
        try await service.setDefaultEndpointId(endpoint.id)
        try await service.setDefaultModel("gpt-4o")
        try await service.setVisionModel("gpt-4o")
        try await service.setAskEveryImport(false)
        try await service.setCurrentVesselId(vessel)
        try await service.setLearnWebLookupAllowed(true)

        #expect(try await service.defaultEndpointId() == endpoint.id)
        #expect(try await service.defaultModel() == "gpt-4o")
        #expect(try await service.visionModel() == "gpt-4o")
        #expect(try await service.askEveryImport() == false)
        #expect(try await service.currentVesselId() == vessel)
        #expect(try await service.learnWebLookupAllowed() == true)

        // firstEnabled helper (§10: the app uses the first enabled endpoint).
        let active = try await #require(service.firstEnabled())
        #expect(active.id == endpoint.id)
    }
}
