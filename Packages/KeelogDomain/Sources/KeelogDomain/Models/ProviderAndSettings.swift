import Foundation

/// `provider_endpoints` table (architecture §5, §10). Non-secret config only
/// — access codes live in the Keychain (KeelogKeychain), never here, never in
/// JSON export (docs/05 §1: provider config deliberately excluded).
public struct ProviderEndpoint: Codable, Sendable, Identifiable, Hashable {
    /// `provider_endpoints.wire`
    public enum WireFormat: String, Codable, Sendable, CaseIterable {
        case anthropic
        case openai
    }

    /// `provider_endpoints.capabilities` JSON leaf: `{vision,pdf,webSearch,listModels}`.
    /// Absent flag = unknown, hence optionals.
    public struct Capabilities: Codable, Sendable, Hashable {
        public var vision: Bool?
        public var pdf: Bool?
        public var webSearch: Bool?
        public var listModels: Bool?

        public init(
            vision: Bool? = nil,
            pdf: Bool? = nil,
            webSearch: Bool? = nil,
            listModels: Bool? = nil
        ) {
            self.vision = vision
            self.pdf = pdf
            self.webSearch = webSearch
            self.listModels = listModels
        }

        enum CodingKeys: String, CodingKey {
            case vision
            case pdf
            case webSearch
            case listModels
        }
    }

    public var id: UUID
    public var label: String
    public var wire: WireFormat
    public var baseUrl: String
    public var enabled: Bool
    /// Cleartext `http://` allowed only while true (design FR-8).
    public var allowInsecure: Bool
    public var defaultModel: String?
    public var visionModel: String?
    public var capabilities: Capabilities?

    public init(
        id: UUID = UUID(),
        label: String,
        wire: WireFormat,
        baseUrl: String,
        enabled: Bool = true,
        allowInsecure: Bool = false,
        defaultModel: String? = nil,
        visionModel: String? = nil,
        capabilities: Capabilities? = nil
    ) {
        self.id = id
        self.label = label
        self.wire = wire
        self.baseUrl = baseUrl
        self.enabled = enabled
        self.allowInsecure = allowInsecure
        self.defaultModel = defaultModel
        self.visionModel = visionModel
        self.capabilities = capabilities
    }

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case wire
        case baseUrl
        case enabled
        case allowInsecure
        case defaultModel
        case visionModel
        case capabilities
    }
}

/// `settings` table keys (architecture §5: `settings(key TEXT PRIMARY KEY,
/// value TEXT)`). Values are stored as TEXT (JSON-encoded when structured).
/// Unknown keys must be ignored by readers (forward compat); new keys are
/// additive, never renames.
public enum SettingsKey: String, Codable, Sendable, CaseIterable {
    /// Currently selected vessel (UUID string).
    case currentVesselId = "currentVesselId"
    /// "Always ask which boat" toggle (FR-1), default true ("askEveryImport", …).
    case askEveryImport = "askEveryImport"
    /// WI-013 optional model-assist matching pass; ABSENT ⇒ false —
    /// the deterministic pass never needs a provider, and suggestions
    /// from the assist path stay unconfirmed by construction.
    case matchingModelAssist = "matchingModelAssist"
    /// WI-014 (FR-8 Flow B): the first-run tour (welcome → "Tell us about
    /// your boat" → drop nudge) finished or was skipped. ABSENT ⇒ false —
    /// a fresh install always sees the welcome; the tour stays
    /// re-showable from the Boat menu afterwards.
    case onboardingCompleted = "onboardingCompleted"
}
