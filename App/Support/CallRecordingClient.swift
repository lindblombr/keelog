import Foundation
import KeelogAI
import KeelogPersistence

/// WI-014 (FR-8 trust screen): the single write path into the rolling call
/// log. Every provider chat the App makes goes through this wrapper, and
/// what it stores is a SUMMARY — counts and sizes standing in for the
/// content, a fixed line standing in for the instructions — never the
/// request, never a secret (`CallLogRepo` redacts again on the way in).
///
/// Failed attempts are logged too: "what left my Mac" includes the bytes
/// of a call that failed, with no price (nothing useful came back).
struct CallRecordingClient: ProviderClient {
    enum Purpose: Sendable {
        case invoice, manual, lookup, settingsTest, matching

        /// Plain-language row title (glossary-safe).
        var label: String {
            switch self {
            case .invoice: UserCopy.purposeInvoice
            case .manual: UserCopy.purposeManual
            case .lookup: UserCopy.purposeLookup
            case .settingsTest: UserCopy.purposeSettingsTest
            case .matching: UserCopy.purposeMatching
            }
        }

        /// The fixed summary line that stands in for the instructions
        /// actually sent (the raw text is never stored).
        var systemSummary: String {
            switch self {
            case .invoice: UserCopy.systemSummaryInvoice
            case .manual: UserCopy.systemSummaryManual
            case .lookup: UserCopy.systemSummaryLookup
            case .settingsTest: UserCopy.systemSummarySettingsTest
            case .matching: UserCopy.systemSummaryMatching
            }
        }
    }

    let inner: any ProviderClient
    let purpose: Purpose
    /// Endpoint label — non-secret config (§10).
    let helperLabel: String
    let defaultModelName: String?
    let log: CallLogRepo

    func chat(_ req: ChatRequest) async throws -> ChatResponse {
        let model = req.model ?? defaultModelName
        let summary = Self.userSummary(of: req)
        do {
            let response = try await inner.chat(req)
            await record(
                req: req, summary: summary, model: model,
                cost: HelperCostEstimate.estimateUSD(
                    model: model,
                    inputTokens: response.usage?.inputTokens,
                    outputTokens: response.usage?.outputTokens
                )
            )
            return response
        } catch {
            await record(req: req, summary: summary, model: model, cost: nil)
            throw error
        }
    }

    func listModels() async throws -> [ModelInfo] { try await inner.listModels() }
    func probe() async throws -> Capabilities { try await inner.probe() }

    /// "1 document (as a PDF), 3 page pictures, about 3,200 characters."
    static func userSummary(of req: ChatRequest) -> String {
        let characters = req.messages.reduce(0) { $0 + $1.text.count }
        return UserCopy.sentSummary(
            hasPDF: req.pdf != nil,
            pictures: req.images.count,
            characters: characters
        )
    }

    private func record(
        req: ChatRequest, summary: String, model: String?, cost: Double?
    ) async {
        let attachments = req.images.count + (req.pdf == nil ? 0 : 1)
        try? await log.record(CallLogRepo.Entry(
            helper: helperLabel,
            purpose: purpose.label,
            systemSummary: purpose.systemSummary,
            userSummary: summary,
            attachmentCount: attachments,
            estimatedCostUSD: cost
        ))
    }
}
