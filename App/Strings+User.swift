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
}
