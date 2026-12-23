import Foundation
import KeelogDomain
import KeelogKeychain
import os

/// Typed keys for `ProviderSettingsService` (WI-005 card, section folded
/// into WI-004). `KeelogDomain.SettingsKey` carries the two domain-level
/// keys (`currentVesselId`, `askEveryImport`); the provider keys are
/// persistence-level and share the same `settings` table. Raw values are
/// the stored key strings — additive only, never renamed (§5 note).
public enum ProviderSettingsKeys: String, Codable, Sendable, CaseIterable {
    case defaultEndpointId = "defaultEndpointId"
    case defaultModel = "defaultModel"
    case visionModel = "visionModel"
    case askEveryImport = "askEveryImport"
    case currentVesselId = "currentVesselId"
    case learnWebLookupAllowed = "learnWebLookupAllowed"
}

/// Validation failures for endpoint CRUD (URLs are non-secret config —
/// §10 — so echoing one back is safe).
public enum ProviderSettingsError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Not a parseable absolute http(s) URL with a host.
    case invalidBaseURL(String)
    /// Cleartext `http://` without the explicit `allow_insecure` flag
    /// (design FR-8; the flag must be set at create/update time).
    case insecureHTTPNotAllowed
    /// No `provider_endpoints` row with that id.
    case endpointNotFound(String)

    public var description: String {
        switch self {
        case let .invalidBaseURL(url): "invalid endpoint base URL: \(url)"
        case .insecureHTTPNotAllowed:
            "cleartext http endpoints require the explicit allow-insecure flag"
        case let .endpointNotFound(id): "no provider endpoint with id \(id)"
        }
    }
}

/// What happened when an endpoint was deleted: the row is gone and the
/// Keychain half was (or wasn't) removed — §10's "couldn't remove key"
/// warning path reads `secretDeleteFailed`, never any key material.
public struct EndpointDeletionReport: Sendable, Equatable {
    public var endpointDeleted: Bool
    public var secretRemoved: Bool
    public var secretDeleteFailed: Bool

    public init(endpointDeleted: Bool, secretRemoved: Bool, secretDeleteFailed: Bool) {
        self.endpointDeleted = endpointDeleted
        self.secretRemoved = secretRemoved
        self.secretDeleteFailed = secretDeleteFailed
    }
}

// MARK: - Preset data shapes (persistence-side)
//
// TYPE BOUNDARY (orchestrator ruling, wave 3): `ModelInfo` and
// `Capabilities` belong to KeelogAI. These are plain persistence-side data
// carriers with the same *fields*; the App lane maps them onto the AI
// types at wiring time. This package never imports KeelogAI.

/// Per-model capability flags for a starter model (docs/01 FR-8 tags need
/// the flags; live values are reconciled by the WI-006 probe).
public struct PresetModelFlags: Sendable, Hashable {
    public var vision: Bool?
    public var pdf: Bool?
    public var webSearch: Bool?
    public var listModels: Bool?

    public init(vision: Bool? = nil, pdf: Bool? = nil, webSearch: Bool? = nil, listModels: Bool? = nil) {
        self.vision = vision
        self.pdf = pdf
        self.webSearch = webSearch
        self.listModels = listModels
    }
}

/// One curated starter model: wire id, display name, optional friendly tag
/// ("Best for reading documents", "Fastest", "Cheapest" — docs/01 FR-8),
/// and capability flags. Maps 1:1 onto KeelogAI's ModelInfo at wiring time:
/// `ModelInfo(id: id, displayName: displayName, tag: tagString, …)`.
public struct PresetModel: Sendable, Hashable, Identifiable {
    public var id: String
    public var displayName: String
    public var tagString: String?
    public var capabilities: PresetModelFlags

    public init(
        id: String,
        displayName: String,
        tagString: String? = nil,
        capabilities: PresetModelFlags = PresetModelFlags()
    ) {
        self.id = id
        self.displayName = displayName
        self.tagString = tagString
        self.capabilities = capabilities
    }
}

/// A one-tap starter endpoint: label, wire, base URL, endpoint-level
/// capabilities, recommended defaults, and the curated model list.
public struct EndpointPreset: Sendable, Hashable {
    public var label: String
    public var wire: ProviderEndpoint.WireFormat
    public var baseUrl: String
    public var capabilities: ProviderEndpoint.Capabilities?
    public var recommendedDefaultModelId: String?
    public var recommendedVisionModelId: String?
    public var models: [PresetModel]

    public init(
        label: String,
        wire: ProviderEndpoint.WireFormat,
        baseUrl: String,
        capabilities: ProviderEndpoint.Capabilities? = nil,
        recommendedDefaultModelId: String? = nil,
        recommendedVisionModelId: String? = nil,
        models: [PresetModel]
    ) {
        self.label = label
        self.wire = wire
        self.baseUrl = baseUrl
        self.capabilities = capabilities
        self.recommendedDefaultModelId = recommendedDefaultModelId
        self.recommendedVisionModelId = recommendedVisionModelId
        self.models = models
    }
}

/// Curated starter presets (docs/01 FR-8, §10 defaults). Model IDs are the
/// editable *starter suggestions* of a fresh install — the WI-006 probe
/// reconciles them against the live `listModels` feed.
public enum ProviderPresets: Sendable {
    /// Friendly tag strings (docs/01 FR-8 copy).
    public static let tagBestForDocuments = "Best for reading documents"
    public static let tagFastest = "Fastest"
    public static let tagCheapest = "Cheapest"

    public static let anthropic = EndpointPreset(
        label: "Anthropic",
        wire: .anthropic,
        baseUrl: "https://api.anthropic.com",
        capabilities: .init(vision: true, pdf: true, webSearch: true, listModels: true),
        recommendedDefaultModelId: "claude-opus-4-1",
        recommendedVisionModelId: "claude-opus-4-1",
        models: [
            PresetModel(
                id: "claude-opus-4-1",
                displayName: "Claude Opus 4.1",
                tagString: tagBestForDocuments,
                capabilities: .init(vision: true, pdf: true, webSearch: true, listModels: true)
            ),
            PresetModel(
                id: "claude-sonnet-4",
                displayName: "Claude Sonnet 4",
                tagString: tagFastest,
                capabilities: .init(vision: true, pdf: true, webSearch: true, listModels: true)
            ),
            PresetModel(
                id: "claude-3-5-haiku-latest",
                displayName: "Claude Haiku 3.5",
                tagString: tagCheapest,
                capabilities: .init(vision: true, pdf: false, webSearch: true, listModels: true)
            ),
        ]
    )

    public static let openAI = EndpointPreset(
        label: "OpenAI",
        wire: .openai,
        baseUrl: "https://api.openai.com/v1",
        capabilities: .init(vision: true, pdf: true, webSearch: true, listModels: true),
        recommendedDefaultModelId: "gpt-4o",
        recommendedVisionModelId: "gpt-4o",
        models: [
            PresetModel(
                id: "gpt-4o",
                displayName: "GPT-4o",
                tagString: tagBestForDocuments,
                capabilities: .init(vision: true, pdf: true, webSearch: true, listModels: true)
            ),
            PresetModel(
                id: "gpt-4.1-mini",
                displayName: "GPT-4.1 mini",
                tagString: tagFastest,
                capabilities: .init(vision: true, pdf: true, webSearch: true, listModels: true)
            ),
            PresetModel(
                id: "gpt-4o-mini",
                displayName: "GPT-4o mini",
                tagString: tagCheapest,
                capabilities: .init(vision: true, pdf: false, webSearch: true, listModels: true)
            ),
        ]
    )

    public static let all: [EndpointPreset] = [anthropic, openAI]
}

/// Non-secret endpoint configuration service over `provider_endpoints` +
/// `settings` (architecture §10; WI-005 card section folded into WI-004).
/// API keys live in the KeelogKeychain half only — deleting an endpoint
/// removes its secret via the injected ``SecretStore`` (account = endpoint
/// id), never the other way around.
public struct ProviderSettingsService: Sendable {
    public let db: SQLDB
    public let settings: SettingsRepo
    public let secrets: any SecretStore

    public init(db: SQLDB, secrets: any SecretStore) {
        self.db = db
        self.settings = SettingsRepo(db: db)
        self.secrets = secrets
    }

    private static let log = Logger(subsystem: "com.keelog.app", category: "provider-settings")

    private static let columns =
        "id, label, wire, base_url, enabled, allow_insecure, default_model,"
            + " vision_model, capabilities"

    // MARK: - Base URL rules

    /// Trim, strip trailing slashes, validate. Cleartext `http://` is
    /// refused unless `allowInsecure` is explicitly true (FR-8).
    public static func normalizedBaseURL(_ raw: String, allowInsecure: Bool) throws -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text = String(text.dropLast()) }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              url.host?.isEmpty == false,
              !text.contains(" ")
        else {
            throw ProviderSettingsError.invalidBaseURL(raw)
        }
        switch scheme {
        case "https":
            return text
        case "http":
            guard allowInsecure else { throw ProviderSettingsError.insecureHTTPNotAllowed }
            return text
        default:
            throw ProviderSettingsError.invalidBaseURL(raw)
        }
    }

    // MARK: - Endpoint CRUD

    /// Create + persist an endpoint. `baseUrl` goes through
    /// ``normalizedBaseURL(_:allowInsecure:)`` before it hits the row.
    @discardableResult
    public func create(
        label: String,
        wire: ProviderEndpoint.WireFormat,
        baseUrl: String,
        allowInsecure: Bool = false,
        enabled: Bool = true,
        defaultModel: String? = nil,
        visionModel: String? = nil,
        capabilities: ProviderEndpoint.Capabilities? = nil
    ) async throws -> ProviderEndpoint {
        let normalized = try Self.normalizedBaseURL(baseUrl, allowInsecure: allowInsecure)
        let endpoint = ProviderEndpoint(
            label: label,
            wire: wire,
            baseUrl: normalized,
            enabled: enabled,
            allowInsecure: allowInsecure,
            defaultModel: defaultModel,
            visionModel: visionModel,
            capabilities: capabilities
        )
        try await Self.write(db, endpoint: endpoint, insert: true)
        Self.log.info("endpoint created: \(Self.redact(endpoint.label), privacy: .public)")
        return endpoint
    }

    /// Materialize a preset as a real endpoint row (§10 defaults).
    @discardableResult
    public func install(preset: EndpointPreset) async throws -> ProviderEndpoint {
        try await create(
            label: preset.label,
            wire: preset.wire,
            baseUrl: preset.baseUrl,
            defaultModel: preset.recommendedDefaultModelId,
            visionModel: preset.recommendedVisionModelId,
            capabilities: preset.capabilities
        )
    }

    @discardableResult
    public func update(_ endpoint: ProviderEndpoint) async throws -> ProviderEndpoint {
        var stored = endpoint
        stored.baseUrl = try Self.normalizedBaseURL(endpoint.baseUrl, allowInsecure: endpoint.allowInsecure)
        let changed = try await Self.write(db, endpoint: stored, insert: false)
        guard changed else { throw ProviderSettingsError.endpointNotFound(endpoint.id.uuidString) }
        return stored
    }

    public func fetch(id: UUID) async throws -> ProviderEndpoint? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM provider_endpoints WHERE id = ?;",
            params: [id.uuidString]
        ).first
        return try row.map(Self.endpoint)
    }

    /// Settings screen order: enabled first, then label.
    public func list() async throws -> [ProviderEndpoint] {
        let rows = try await db.rows(
            "SELECT " + Self.columns + " FROM provider_endpoints"
                + " ORDER BY enabled DESC, label ASC, id ASC;"
        )
        return try rows.map(Self.endpoint)
    }

    public func firstEnabled() async throws -> ProviderEndpoint? {
        try await list().first { $0.enabled }
    }

    /// Row delete + Keychain cleanup in one step: `SecretStore.delete` with
    /// the endpoint id as account (§10). The row is deleted even when the
    /// secret removal fails — that failure is *reported* (warning path),
    /// it must not strand a dead endpoint in the table.
    public func deleteEndpoint(id: UUID) async throws -> EndpointDeletionReport {
        let deleted = try await db.runReturningChanges(
            "DELETE FROM provider_endpoints WHERE id = ?;",
            params: [id.uuidString]
        ) > 0
        var removed = false
        var failed = false
        do {
            try secrets.delete(account: id.uuidString)
            removed = true
        } catch {
            failed = true
            // KeychainError descriptions carry OSStatus codes, never key
            // material; redact anyway (CONTEXT rule 5 belt-and-braces).
            Self.log.warning("couldn't remove key for endpoint \(id.uuidString, privacy: .public): \(Self.redact(String(describing: error)), privacy: .public)")
        }
        return EndpointDeletionReport(
            endpointDeleted: deleted,
            secretRemoved: removed,
            secretDeleteFailed: failed
        )
    }

    // MARK: - Typed settings (WI-005 card key list)

    public func defaultEndpointId() async throws -> UUID? {
        try await settings.uuid(forKey: ProviderSettingsKeys.defaultEndpointId.rawValue)
    }

    public func setDefaultEndpointId(_ id: UUID?) async throws {
        try await settings.setUUID(ProviderSettingsKeys.defaultEndpointId.rawValue, to: id)
    }

    public func defaultModel() async throws -> String? {
        try await settings.string(forKey: ProviderSettingsKeys.defaultModel.rawValue)
    }

    /// Applies the global picker values to an endpoint for job-time and
    /// Settings Test construction. A missing global value leaves the
    /// endpoint's own default intact.
    public func effectiveEndpoint(_ endpoint: ProviderEndpoint) async -> ProviderEndpoint {
        var resolved = endpoint
        if let model = try? await defaultModel() { resolved.defaultModel = model }
        if let vision = try? await visionModel() { resolved.visionModel = vision }
        return resolved
    }

    public func setDefaultModel(_ model: String?) async throws {
        try await settings.setString(ProviderSettingsKeys.defaultModel.rawValue, to: model)
    }

    public func visionModel() async throws -> String? {
        try await settings.string(forKey: ProviderSettingsKeys.visionModel.rawValue)
    }

    public func setVisionModel(_ model: String?) async throws {
        try await settings.setString(ProviderSettingsKeys.visionModel.rawValue, to: model)
    }

    public func askEveryImport() async throws -> Bool {
        try await settings.askEveryImport()
    }

    public func setAskEveryImport(_ ask: Bool) async throws {
        try await settings.setAskEveryImport(ask)
    }

    public func currentVesselId() async throws -> UUID? {
        try await settings.currentVesselId()
    }

    public func setCurrentVesselId(_ vesselID: UUID?) async throws {
        try await settings.setCurrentVesselId(vesselID)
    }

    /// §7 schedule-lookup opt-in — default false (web lookups are
    /// explicitly opt-in).
    public func learnWebLookupAllowed() async throws -> Bool {
        try await settings.bool(
            forKey: ProviderSettingsKeys.learnWebLookupAllowed.rawValue,
            default: false
        )
    }

    public func setLearnWebLookupAllowed(_ allowed: Bool) async throws {
        try await settings.setBool(
            ProviderSettingsKeys.learnWebLookupAllowed.rawValue,
            to: allowed
        )
    }

    // MARK: - Row mapping

    @discardableResult
    private static func write(_ db: SQLDB, endpoint: ProviderEndpoint, insert: Bool) async throws -> Bool {
        let capabilitiesJSON = try encodeCapabilities(endpoint.capabilities, id: endpoint.id)
        if insert {
            try await db.run(
                "INSERT INTO provider_endpoints(id, label, wire, base_url, enabled,"
                    + " allow_insecure, default_model, vision_model, capabilities)"
                    + " VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?);",
                params: [
                    endpoint.id.uuidString, endpoint.label, endpoint.wire.rawValue,
                    endpoint.baseUrl, endpoint.enabled, endpoint.allowInsecure,
                    endpoint.defaultModel, endpoint.visionModel, capabilitiesJSON,
                ]
            )
            return true
        }
        return try await db.runReturningChanges(
            "UPDATE provider_endpoints SET label = ?, wire = ?, base_url = ?, enabled = ?,"
                + " allow_insecure = ?, default_model = ?, vision_model = ?, capabilities = ?"
                + " WHERE id = ?;",
            params: [
                endpoint.label, endpoint.wire.rawValue, endpoint.baseUrl, endpoint.enabled,
                endpoint.allowInsecure, endpoint.defaultModel, endpoint.visionModel,
                capabilitiesJSON, endpoint.id.uuidString,
            ]
        ) > 0
   }

    /// `{vision,pdf,webSearch,listModels}` leaf JSON (§5); unknown (nil)
    /// flags are omitted so "not probed yet" ≠ "false".
    static func encodeCapabilities(
        _ capabilities: ProviderEndpoint.Capabilities?,
        id: UUID
    ) throws -> String? {
        guard let capabilities else { return nil }
        var flags: [String: Bool] = [:]
        if let vision = capabilities.vision { flags["vision"] = vision }
        if let pdf = capabilities.pdf { flags["pdf"] = pdf }
        if let webSearch = capabilities.webSearch { flags["webSearch"] = webSearch }
        if let listModels = capabilities.listModels { flags["listModels"] = listModels }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let text = String(data: try encoder.encode(flags), encoding: .utf8) else {
            throw KeelogError.storage(detail: "capabilities not UTF-8 encodable")
        }
        _ = id
        return text
    }

    static func decodeCapabilities(_ row: SQLDB.Row, id: String) throws -> ProviderEndpoint.Capabilities? {
        guard let text = try row.optionalText("capabilities", rowID: id) else { return nil }
        guard let data = text.data(using: .utf8),
              let flags = try? JSONDecoder().decode([String: Bool].self, from: data)
        else {
            throw KeelogError.storageCorrupt(id: id)
        }
        return ProviderEndpoint.Capabilities(
            vision: flags["vision"],
            pdf: flags["pdf"],
            webSearch: flags["webSearch"],
            listModels: flags["listModels"]
        )
    }

    static func endpoint(_ row: SQLDB.Row) throws -> ProviderEndpoint {
        let rowID = row.rowID()
        return ProviderEndpoint(
            id: try row.requireUUID("id", rowID: rowID),
            label: try row.requireText("label", rowID: rowID),
            wire: try row.requireEnum("wire", rowID: rowID, as: ProviderEndpoint.WireFormat.self),
            baseUrl: try row.requireText("base_url", rowID: rowID),
            enabled: try row.requireBool("enabled", rowID: rowID),
            allowInsecure: try row.requireBool("allow_insecure", rowID: rowID),
            defaultModel: try row.optionalText("default_model", rowID: rowID),
            visionModel: try row.optionalText("vision_model", rowID: rowID),
            capabilities: try decodeCapabilities(row, id: rowID)
        )
    }

    /// Every string this type logs passes through the shared redactor.
    static func redact(_ message: String) -> String {
        SecretRedaction.shared.redact(message)
    }
}
