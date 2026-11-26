import Foundation
import KeelogAI
import KeelogDomain
import KeelogPersistence
import KeelogPipelines
import UniformTypeIdentifiers

/// Error → plain-language copy table (architecture §14). Every
/// user-facing sentence in the app lives here or in a view's static copy,
/// and obeys the design §3 glossary: the words model / LLM / prompt /
/// token / API key / endpoint never appear outside Advanced settings.
enum UserCopy {
    /// FR-2 accepted file types for `.fileImporter` / drop checks.
    static let importAllowedTypes: [UTType] = DocumentStore.supportedTypes

    // MARK: - Job panel copy

    static func jobTitle(_ kind: JobRecord.Kind) -> String {
        switch kind {
        case .invoiceExtract: "Reading invoice"
        case .manualLearn: "Learning vessel features"
        case .scheduleLookup: "Looking up maintenance info"
        }
    }

    static func jobStateLabel(_ state: JobRecord.State) -> String {
        switch state {
        case .queued: "Waiting its turn"
        case .running: "Working"
        case .paused: "Paused"
        case .done: "Done"
        case .failed: "Couldn’t finish"
        case .cancelled: "Cancelled"
        }
    }

    /// "34/212 pages" style progress line; nil when the total is unknown.
    static func jobProgress(_ job: JobRecord) -> String? {
        guard job.progressTotal > 0 else { return job.progressDone > 0 ? "\(job.progressDone) done" : nil }
        return "\(job.progressDone)/\(job.progressTotal)"
    }

    // MARK: - Import outcome copy (FR-2)

    static func importOutcomeNotice(_ outcome: ImportOutcome) -> String {
        switch outcome {
        case .imported:
            return ""   // imports speak through the queues they populate, not a banner
        case let .duplicateOf(_, filename, vesselName, importedAt):
            let when = mediumDate(importedAt)
            if let vesselName, !vesselName.isEmpty {
                // FR-2's exact shape: "Already imported (in Vessel, date)".
                return "Already imported (in \(vesselName), \(when)) — “\(filename)”"
            } else {
                return "Already imported (\(when)) — “\(filename)”"
            }
        case let .unsupported(reason):
            switch reason {
            case "folder": return "Keelog can’t read a folder — drop document files instead."
            case "missing": return "Keelog couldn’t find that file."
            default: return "Keelog can’t read “\(reason)” files. It accepts PDF, JPEG, PNG, TIFF and HEIC."
            }
        case let .failed(message):
            return message
        }
    }

    // MARK: - §14 error taxonomy → copy

    static func errorCopy(for error: Error) -> String {
        switch error {
        case let keelog as KeelogPersistence.KeelogError:
            return persistenceCopy(keelog)
        case let keelog as KeelogAI.KeelogError:
            return aiCopy(keelog)
        case let intake as IntakeError:
            switch intake {
            case .unknownVessel: return "That boat doesn’t exist anymore."
            case .unknownDocument: return "That saved document couldn’t be found."
            }
        case let migration as MigrationError:
            switch migration {
            case .databaseFromFuture:
                return "This data file was made by a newer version of Keelog. Please update Keelog."
            case .nonContiguousRegistry, .duplicateVersion:
                return storageProblem
            }
        default:
            return "Something went wrong. Keelog wrote the details to the system log."
        }
    }

    private static func persistenceCopy(_ error: KeelogPersistence.KeelogError) -> String {
        switch error {
        case .duplicate: return "You’ve already imported that."
        case .needsVessel: return "Pick which boat this belongs to first."
        case .noProviderConfigured: return noHelper
        case .provider(let failure): return providerCopy(failure)
        case .unparseable: return "Keelog couldn’t read the answer. The document is saved — try again."
        case .storage, .storageCorrupt: return storageProblem
        case let .unsupportedFormat(what):
            return "Keelog can’t read “\(what)” files. It accepts PDF, JPEG, PNG, TIFF and HEIC."
        }
    }

    private static func aiCopy(_ error: KeelogAI.KeelogError) -> String {
        switch error {
        case .duplicate: return "You’ve already imported that."
        case .needsVessel: return "Pick which boat this belongs to first."
        case .noProviderConfigured: return noHelper
        case .provider(let failure):
            switch failure {
            case .unauthorized: return "The access code wasn’t accepted. Double-check it in Settings ▸ AI Helper."
            case .rateLimited: return "Your AI helper is busy right now — Keelog will try again shortly."
            case .server: return "Your AI helper had trouble answering. Keelog will keep trying."
            case .transport: return "Keelog couldn’t reach your AI helper. It’ll keep trying when the connection is back."
            case .truncated: return "The answer came back cut off — Keelog saved the document and will retry."
            }
        case .unparseable: return "Keelog couldn’t read the answer. The document is saved — try again."
        case .storage: return storageProblem
        case let .unsupportedFormat(what):
            return "Keelog can’t read “\(what)” files. It accepts PDF, JPEG, PNG, TIFF and HEIC."
        }
    }

    private static func providerCopy(_ failure: KeelogPersistence.KeelogError.ProviderFailure) -> String {
        switch failure {
        case .unauthorized: return "The access code wasn’t accepted. Double-check it in Settings ▸ AI Helper."
        case .rateLimited: return "Your AI helper is busy right now — Keelog will try again shortly."
        case .server: return "Your AI helper had trouble answering. Keelog will keep trying."
        case .transport: return "Keelog couldn’t reach your AI helper. It’ll keep trying when the connection is back."
        case .truncated: return "The answer came back cut off — Keelog saved the document and will retry."
        }
    }

    private static let noHelper =
        "Keelog can’t read documents on its own yet. Paste an access code in Settings ▸ AI Helper to turn that on."
    private static let storageProblem =
        "Keelog hit a storage problem. Your data is safe — please try again."

    private static func mediumDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    // MARK: - Work history copy (WI-011, FR-4)

    /// "≈412 h at service" / "hours unknown" — never a fabricated 0
    /// (FR-5 acceptance). Whole readings drop the decimal.
    static func hoursAtServiceText(_ hours: Double?) -> String {
        guard let hours else { return "hours unknown" }
        let value = hours == hours.rounded()
            ? String(Int(hours))
            : String(format: "%.1f", hours)
        return "≈\(value) h at service"
    }

    /// Source badge words (design §3: plain language, no internals).
    static func sourceBadge(_ source: WorkItem.Source) -> String {
        switch source {
        case .extraction: "From a document"
        case .manual: "You added this"
        case .estimateConfirmed: "From an estimate"
        }
    }

    /// Row state in owner words (never the raw lifecycle spellings).
    static func stateLabel(_ state: WorkItem.State) -> String {
        switch state {
        case .draft: "Draft — not counted yet"
        case .needsReview: "Waiting for your tap in Review"
        case .confirmed: "Counted work"
        case .rejected: "Discarded — never counted"
        case .excludedBookkeeping: "Bookkeeping — not maintenance"
        case .pendingEstimate: "Estimate — not work yet"
        }
    }

    static func historyMoney(_ amount: Double?) -> String {
        guard let amount else { return "—" }
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        return formatter.string(from: NSNumber(value: amount)) ?? "$\(amount)"
    }

    /// Group header for the by-day grouping. Formatted from UTC
    /// components: work dates are stored as UTC days, and a local-time
    /// formatter would show the day before west of Greenwich.
    /// MainActor-only with cached formatters: the by-date grouping of a
    /// 10k-row history calls this thousands of times per interaction.
    @MainActor private static let dayTitleFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    @MainActor static func dayTitle(_ date: Date) -> String {
        dayTitleFormatter.string(from: date)
    }

    @MainActor private static let dayAndTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    @MainActor private static func dayAndTime(_ date: Date) -> String {
        dayAndTimeFormatter.string(from: date)
    }

    // Status lines for the panes.

    static let historyLoadFailed =
        "Keelog couldn’t load the history right now. Your data is safe — try again in a moment."
    static let historySaveFailed =
        "That change didn’t stick. Keelog wrote the details to the system log — please try again."
    static let categoryRejected =
        "That category name didn’t work — try a short one."
    static let transitionNotPossible =
        "That reclassification isn’t available for this row."

    static func editSaved() -> String { "Saved. Your edit is what Keelog keeps." }
    static func workLogged(_ description: String) -> String {
        "Logged “\(description)” — thanks for keeping the book straight."
    }
    static func workDeleted(_ description: String) -> String {
        "Deleted “\(description)” from the history."
    }
    static func workRestored(_ description: String) -> String {
        "Brought “\(description)” back."
    }
    static func movedToNotCounted(_ description: String) -> String {
        "“\(description)” now sits under “Not counted as maintenance”."
    }

    /// "Show what Keelog read" headline for a hand-logged row (L11).
    @MainActor
    static func readByYou(_ date: Date) -> String {
        "You added this by hand on \(dayAndTime(date)) — nothing was read from a document."
    }

    /// …and for a row that came out of a document.
    static func readFromDocument(who: String, page: Int?) -> String {
        let where_ = page.map { "page \($0) of" } ?? "somewhere in"
        return "Keelog read this from \(where_) \(who)."
    }

    // MARK: - Engine hours copy (WI-009, FR-5)

    /// The card's literal reset note — stored verbatim on the reading so
    /// the hour log itself explains the drop later.
    static let meterResetNote = "meter replaced/reset"

    /// Hours shown with one decimal + unit, the plausibility-copy form
    /// ("412.0 h"). Dates render as the stored UTC day.
    static func meterReadingText(_ hours: Double) -> String {
        String(format: "%.1f h", hours)
    }

    @MainActor static func meterReadingDateText(_ date: Date) -> String {
        HistoryViewModel.dayKeyFormatter.string(from: date)
    }

    /// The amber question (design FR-5): lower-than-previous is never
    /// accepted silently — the answer decides what lands.
    @MainActor static func plausibilityWarning(hours: Double, on date: Date) -> String {
        "Lower than your last reading (\(meterReadingText(hours)) on "
            + "\(meterReadingDateText(date))) — meter reset?"
    }

    /// Equal is fine, but say so — a meter that never moves is worth a
    /// second look.
    @MainActor static func plausibilityEqualNote(hours: Double, on date: Date) -> String {
        "Same as your last reading (\(meterReadingText(hours)) on "
            + "\(meterReadingDateText(date))) — fine if the meter hasn't moved."
    }

    /// Source badge words for an hour row (§3 glossary, plain language).
    static func hourSourceBadge(_ source: HourEntry.Source) -> String {
        switch source {
        case .manual: "You added this"
        case .extracted: "From a document"
        }
    }

    static let hoursLoadFailed =
        "Keelog couldn’t load your hour log right now. Your data is safe — try again in a moment."
    static let hoursSaveFailed =
        "That reading didn’t stick. Keelog wrote the details to the system log — please try again."

    static func readingLogged(_ reading: String, _ systemName: String) -> String {
        "Logged \(reading) h on \(systemName) — the hour log and history keep up."
    }
    static func hoursEditSaved() -> String { "Saved. Your reading is what Keelog keeps." }
    static func readingDeleted(_ reading: String, _ systemName: String) -> String {
        "Deleted the \(reading) h reading on \(systemName)."
    }
    static func readingConfirmed(_ reading: String, _ systemName: String) -> String {
        "Confirmed \(reading) h on \(systemName) — it counts now."
    }
    static func proposalDismissed(_ reading: String, _ systemName: String) -> String {
        "Dismissed the \(reading) h suggestion for \(systemName) — it never counts."
    }
    static func readingsConfirmed(_ count: Int) -> String {
        "Confirmed \(count) reading\(count == 1 ? "" : "s") — they count now."
    }

    /// Batch button label ("Confirm 3 new readings from Invoice 9396")
    /// with the plain-language fallback when no document name is known.
    static func confirmReadingsLabel(count: Int, from source: String?) -> String {
        guard let source else { return "Confirm \(count) new readings" }
        return "Confirm \(count) new reading\(count == 1 ? "" : "s") from \(source)"
    }
}
