import Foundation
import KeelogAI
import KeelogKeychain
import KeelogPersistence
import KeelogPipelines

/// WI-014 (FR-8 trust screen): the single write path into the rolling call
/// log. Every provider chat the App makes goes through this wrapper, and
/// what it stores is a SUMMARY — counts and sizes standing in for the
/// content, a fixed line standing in for the instructions — never the
/// request, never a secret (`CallLogRepo` redacts again on the way in).
///
/// Failed attempts are logged too: "what left my Mac" includes the bytes
/// of a call that failed, with no price (nothing useful came back).
///
/// Each call puts TWO volatile lines on the in-memory ActivityStore tape
/// (job-state changes live on the queue's jobs lane; this is the helper
/// lane): one REQUEST OUT line when the bytes leave, one RESPONSE BACK
/// line when the answer (or the failure) lands — endpoint, answering
/// name, instruction version, sizes, duration, and on failure the
/// redacted reply head. The tape is memory-only troubleshooting — the
/// durable record stays the call-log table written above.
struct CallRecordingClient: ProviderClient {
    enum Purpose: Sendable {
        case invoice, manual, lookup, settingsTest, matching, partOffers, partEnrich

        /// Plain-language row title (glossary-safe).
        var label: String {
            switch self {
            case .invoice: UserCopy.purposeInvoice
            case .manual: UserCopy.purposeManual
            case .lookup: UserCopy.purposeLookup
            case .settingsTest: UserCopy.purposeSettingsTest
            case .matching: UserCopy.purposeMatching
            case .partOffers: UserCopy.purposePartOffers
            case .partEnrich: UserCopy.purposePartEnrich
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
            case .partOffers: UserCopy.systemSummaryPartOffers
            case .partEnrich: UserCopy.systemSummaryPartEnrich
            }
        }

        /// The summary when Keelog browsed the web itself and this helper
        /// only read the fetched pages (nil = no such variant).
        var webReadSystemSummary: ((String) -> String)? {
            switch self {
            case .partOffers: UserCopy.systemSummaryPartOffersWebRead
            case .partEnrich: UserCopy.systemSummaryPartEnrichWebRead
            default: nil
            }
        }

        /// The versioned-instructions token for the REQUEST OUT tape line
        /// (usability wave). Mirrors the version tokens the call-log
        /// summary lines already carry; nil = the call's standing
        /// instructions aren't version-tracked (a Settings test check, a
        /// pairing check) and the tape line says so honestly.
        var instructionsVersion: String? {
            switch self {
            case .invoice: InvoicePrompts.promptVersion
            case .manual: ManualPrompts.promptVersion
            case .lookup: ManualPrompts.lookupPromptVersion
            case .partOffers: PartPrompts.offersPromptVersion
            case .partEnrich: PartPrompts.enrichPromptVersion
            case .settingsTest, .matching: nil
            }
        }
    }

    let inner: any ProviderClient
    let purpose: Purpose
    /// Endpoint label — non-secret config (§10).
    let helperLabel: String
    let defaultModelName: String?
    let log: CallLogRepo
    /// Volatile troubleshooting tape (memory only). Defaults to the
    /// process-wide store; tests inject a fresh instance for isolation.
    var activity: ActivityStore = .shared

    func chat(_ req: ChatRequest) async throws -> ChatResponse {
        // Local named to stay out of the §3 banned vocabulary even inside
        // interpolation source (the glossary scanner reads literals).
        let answeringAs = req.model ?? defaultModelName
        let summary = Self.userSummary(of: req)
        // On the Keelog-browsed path the log line says so, in plain
        // words and with the page count, instead of the fixed one.
        let systemSummary = systemSummary(for: req)
        let lookupTape = req.webLookupSummary.map { " — \($0)" } ?? ""
        // REQUEST OUT — metadata only: endpoint (non-secret config),
        // what the helper answers as, the versioned standing
        // instructions, and the rough size of what leaves the Mac.
        await activity.append(
            lane: .helper,
            message: "Helper request out — \(purpose.label) via \(helperLabel): "
                + "answering as “\(answeringAs ?? "the usual pick")”, "
                + (purpose.instructionsVersion.map { "instructions \($0)" }
                   ?? "unversioned check")
                + ", about \(Self.requestBytes(of: req)) bytes out"
                + lookupTape
        )
        let started = DispatchTime.now().uptimeNanoseconds
        do {
            let response = try await inner.chat(req)
            await record(
                req: req, summary: summary, systemSummary: systemSummary, model: answeringAs,
                cost: HelperCostEstimate.estimateUSD(
                    model: answeringAs,
                    inputTokens: response.usage?.inputTokens,
                    outputTokens: response.usage?.outputTokens
                )
            )
            await activity.append(
                lane: .helper,
                message: "Helper response back — \(purpose.label) via \(helperLabel): "
                    + "answer in \(Self.ms(since: started)) ms, "
                    + "\(response.text.utf8.count) bytes back"
                    + lookupTape
            )
            return response
        } catch {
            await record(
                req: req, summary: summary, systemSummary: systemSummary,
                model: answeringAs, cost: nil
            )
            await activity.append(
                lane: .helper,
                message: "Helper response back — \(purpose.label) via \(helperLabel): "
                    + "no answer after \(Self.ms(since: started)) ms — \(Self.tapeError(error))"
                    + lookupTape
            )
            throw error
        }
    }

    /// Rough wire size of a request as it leaves this Mac: the text and
    /// attachment bytes the adapters will serialize (data-URL form),
    /// plus the instructions head. Labelled "about" on the tape.
    static func requestBytes(of req: ChatRequest) -> Int {
        var bytes = req.system?.utf8.count ?? 0
        for message in req.messages {
            for block in message.blocks {
                switch block {
                case .text(let t): bytes += t.utf8.count
                case .image(let p): bytes += p.dataURL.utf8.count
                case .pdf(let p): bytes += p.dataURL.utf8.count
                }
            }
        }
        for image in req.images { bytes += image.dataURL.utf8.count }
        if let pdf = req.pdf { bytes += pdf.dataURL.utf8.count }
        if let schema = req.schema {
            bytes += (schema.name + schema.description).utf8.count
        }
        return bytes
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

    /// The standing instructions line, replaced on the Keelog-browsed
    /// path so the call log honestly says Keelog read the pages itself.
    func systemSummary(for req: ChatRequest) -> String {
        if let lookup = req.webLookupSummary, let line = purpose.webReadSystemSummary {
            return line(lookup)
        }
        return purpose.systemSummary
    }

    /// One-line, secret-safe failure digest for the tape: the error text
    /// (which already carries whatever reply head the transport captured)
    /// redacted again and clipped, mirroring the queue's raw-head trail.
    /// For the unreadable-answer classes (`.unparseable` / `.truncated`)
    /// the reply itself is appended as a rawHead digest — the same shape
    /// the queue's failJob trail already puts on the jobs lane.
    private static func tapeError(_ error: Error) -> String {
        let raw: String
        if let keelog = error as? KeelogAI.KeelogError {
            raw = keelog.description
        } else if let local = error as? LocalizedError, let text = local.errorDescription {
            raw = text
        } else {
            raw = String(describing: error)
        }
        let safe = SecretRedaction.shared.redact(raw)
        var line = String(safe.prefix(240)).replacingOccurrences(of: "\n", with: " ")
        let replyHead: String? = switch error as? KeelogAI.KeelogError {
        case .unparseable(let reply): reply
        case .provider(.truncated(let reply)): reply
        default: nil
        }
        if let replyHead {
            let head = String(replyHead.prefix(160)).replacingOccurrences(of: "\n", with: " ")
            line += " · replyBytes=\(replyHead.utf8.count) replyHead=\(SecretRedaction.shared.redact(head))"
        }
        return line
    }

    private static func ms(since startUptimeNanos: UInt64) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - startUptimeNanos) / 1_000_000)
    }

    private func record(
        req: ChatRequest, summary: String, systemSummary: String,
        model: String?, cost: Double?
    ) async {
        let attachments = req.images.count + (req.pdf == nil ? 0 : 1)
        try? await log.record(CallLogRepo.Entry(
            helper: helperLabel,
            purpose: purpose.label,
            systemSummary: systemSummary,
            userSummary: summary,
            attachmentCount: attachments,
            estimatedCostUSD: cost
        ))
    }
}
