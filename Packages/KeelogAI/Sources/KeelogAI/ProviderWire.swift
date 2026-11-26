import Foundation

/// Wire factories (architecture §10):
/// `ProviderWire.openAI(cfg)` / `ProviderWire.anthropic(cfg)` hand pipelines
/// an `any ProviderClient` — provider churn stays inside this module.
public enum ProviderWire {
    /// §10 defaults table.
    public static let defaultOpenAIBaseURL = URL(string: "https://api.openai.com/v1")!
    public static let defaultAnthropicBaseURL = URL(string: "https://api.anthropic.com")!

    public static func openAI(
        _ cfg: ProviderConfig,
        session: URLSession? = nil,
        sleeper: ProviderTransport.Sleeper? = nil,
        logSink: ProviderTransport.LogSink? = nil
    ) -> any ProviderClient {
        OpenAIClient(config: cfg, session: session, sleeper: sleeper, logSink: logSink)
    }

    public static func anthropic(
        _ cfg: ProviderConfig,
        session: URLSession? = nil,
        sleeper: ProviderTransport.Sleeper? = nil,
        logSink: ProviderTransport.LogSink? = nil
    ) -> any ProviderClient {
        AnthropicClient(config: cfg, session: session, sleeper: sleeper, logSink: logSink)
    }

    /// Convenience: build a config for the §10 preset base URLs.
    public static func openAIConfig(apiKey: String, defaultModel: String) -> ProviderConfig {
        ProviderConfig(baseURL: defaultOpenAIBaseURL, apiKey: apiKey, defaultModel: defaultModel)
    }

    public static func anthropicConfig(apiKey: String, defaultModel: String) -> ProviderConfig {
        ProviderConfig(baseURL: defaultAnthropicBaseURL, apiKey: apiKey, defaultModel: defaultModel)
    }
}
