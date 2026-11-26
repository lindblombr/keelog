import Foundation
import KeelogAI

/// Honest dollar estimates for the "What Keelog sends" screen (WI-014).
/// Prices are the *published* per-million-token rates of the starter
/// models (USD). Unknown models fall back to the mid tier — and because
/// model pricing is only ever shown as "about $X", an estimate is exactly
/// that: the card forbids presenting these as bills.
enum HelperCostEstimate {
    /// (input $/Mtok, output $/Mtok)
    private static let pricing: [String: (Double, Double)] = [
        "claude-opus-4-1": (15, 75),
        "claude-sonnet-4": (3, 15),
        "claude-3-5-haiku-latest": (0.80, 4),
        "claude-3-5-haiku-20241022": (0.80, 4),
        "gpt-4o": (2.50, 10),
        "gpt-4o-mini": (0.15, 0.60),
        "gpt-4.1-mini": (0.40, 1.60),
    ]
    /// Unknown model ⇒ mid-tier guess, always labelled "about".
    private static let fallback: (Double, Double) = (3, 15)

    static func estimateUSD(model: String?, inputTokens: Int?, outputTokens: Int?) -> Double? {
        guard let inputTokens, let outputTokens else { return nil }
        let rates = model.flatMap { model in
            pricing[model] ?? pricing.first { model.hasPrefix($0.key) }?.value
        } ?? fallback
        let input = Double(inputTokens) / 1_000_000 * rates.0
        let output = Double(outputTokens) / 1_000_000 * rates.1
        return ((input + output) * 100).rounded() / 100   // to the cent
    }
}
