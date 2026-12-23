import Foundation
import KeelogAI
import KeelogDomain
import KeelogKeychain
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
        case .partEnrich: "Drafting a part description"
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
    /// The unit follows the job kind — manual learning reports progress in
    /// PAGES (WI-012 contract), online lookups in items.
    static func jobProgress(_ job: JobRecord) -> String? {
        let unit: String? = switch job.kind {
        case .manualLearn: " pages"
        case .scheduleLookup: " items"
        case .partEnrich: " parts"
        case .invoiceExtract: nil
        }
        guard job.progressTotal > 0 else { return job.progressDone > 0 ? "\(job.progressDone) done" : nil }
        return "\(job.progressDone)/\(job.progressTotal)\(unit ?? "")"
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
        case let keychain as KeychainError:
            switch keychain {
            case .itemNotFound:
                return "That saved access code is gone. Paste it again."
            case .invalidData:
                return "That saved access code was damaged. Paste it again."
            case .unexpectedStatus:
                return keychainSaveFailed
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

    /// Copy for the interactive Test button. Unlike a background job there
    /// is no retry coming, so the generic "it'll keep trying" sentences are
    /// not just unhelpful — they're false (user feedback 2026-11-26: "zero
    /// clue as to what's wrong"). These carry the error's own diagnostic.
    static func testFailure(_ error: Error) -> String {
        if let keelog = error as? KeelogAI.KeelogError {
            switch keelog {
            case .provider(let failure):
                switch failure {
                case .unauthorized:
                    return "Your helper got the message but didn't accept the access code. Re-paste it in Settings ▸ AI helper and save it again."
                case .rateLimited:
                    return "Your helper is busy right now. Try the test again in a minute."
                case .server(let status, _):
                    return "Your helper answered, but reported a problem (status code \(status)). If this helper doesn’t speak the protocol you picked, change “It speaks” in Advanced connection…"
                case .transport(let reason):
                    // The reason strings are produced by our own transport
                    // policy, but error payloads can echo server text, and
                    // server bodies can echo the access code back (the hosted
                    // sentinel test proves this boundary stays shut): scrub
                    // any registered secret before it reaches the screen.
                    return "Keelog couldn’t reach your helper: "
                        + SecretRedaction.shared.redact(reason)
                case .truncated:
                    return "Your helper answered but ran out of room before finishing. Try the test again."
                }
            case .noProviderConfigured:
                return aiHelperPickHelper
            default:
                return errorCopy(for: error)
            }
        }
        return errorCopy(for: error)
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
    static let storageProblem =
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

    static func historyMoney(_ amount: Double?) -> String { money(amount) }

    /// WI-014 ruling: ONE money helper for every dollar the owner sees
    /// (USD v1 — per-device currencies stay out of scope for v1).
    static func money(_ amount: Double?) -> String {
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

    // MARK: - Manual learning copy (WI-012b, FR-6)

    static func manualKindBadge(_ manualKind: VesselDocument.ManualKind?) -> String {
        switch manualKind {
        case .owner: "Owner's manual"
        case .engine: "Engine manual"
        case .generator: "Generator manual"
        case .parts: "Parts manual"
        case .wiring: "Wiring diagram"
        case .other, .none: "Manual"
        }
    }

    /// Status pill for a manual in the Manuals list (learning-flavoured —
    /// invoice rows keep their own review wording elsewhere).
    static func manualStatusBadge(_ status: VesselDocument.DocumentStatus) -> String {
        switch status {
        case .pending: "Ready to learn"
        case .queued: "Queued for learning"
        case .running: "Learning now"
        case .needsReview: "Drafts waiting for you"
        case .done: "Learned"
        case .failed: "Couldn't finish learning"
        case .refusedDuplicate: "Already imported"
        }
    }

    /// Offline cost-estimate chip, built from the page count alone
    /// (rounds ≈ the chunked-read windows the background job will use).
    static func costEstimateChip(pages: Int, rounds: Int) -> String {
        "About \(pages) page\(pages == 1 ? "" : "s") — expect roughly \(rounds) read\(rounds == 1 ? "" : "s") by your AI helper"
    }

    static let manualLearnIntro =
        "Keelog will read this manual in the background and draft maintenance schedules from it. Nothing changes on your boat list until you tap — every suggestion waits for you in Review."

    // MARK: - Variant scoping (multi-product manuals, Learn sheet)

    /// Progress line while the coverage check runs when the sheet opens.
    static let scopeCheckingNote =
        "Checking what this manual covers…"
    /// The question behind the picker, in owner voice.
    static func variantQuestion(vesselName: String) -> String {
        "This manual covers more than one engine. Which one is on your \(vesselName)?"
    }
    /// Escape hatch: keep everything the manual says, no filtering.
    static let variantAllOption =
        "All of it — keep everything"
    /// One-line note when a saved scope is driving a (re-)learn.
    static func scopedLearningNote(variant: String) -> String {
        "Learning only for: \(variant)"
    }

    /// FR-6 plain disclosure shown next to the (default-off) opt-in.
    static let webLookupToggleLabel =
        "Also look things up online if the manual doesn't say"
    static let webLookupDisclosure =
        "Keelog only searches the internet for items the manual leaves blank, and only with an AI helper that can search. Every online suggestion shows where it was found and still waits for your tap."
    static let webLookupUnavailable =
        "Online lookup needs an AI helper that can search the internet — the helper you chose can't. Pick one in Settings ▸ AI Helper, or start without online lookup."

    static let learnQueuedNote =
        "Learning queued — watch the Jobs tab for page-by-page progress."
    static let needsBoatFirst =
        "That manual needs a boat first — pick which boat it belongs to."
    static let manualsLoadFailed =
        "Keelog couldn't load your manuals right now. Your files are safe — try again in a moment."

    static func learnFoundItems(_ count: Int) -> String {
        guard count > 0 else {
            return "Keelog read this manual but found no maintenance schedule to draft."
        }
        return "Keelog found \(count) maintenance item\(count == 1 ? "" : "s") in this manual — check them in the Review tab."
    }

    static func learnProgressText(_ done: Int, _ total: Int) -> String {
        "\(done)/\(total) pages"
    }

    // MARK: - Maintenance review queue copy (WI-012b, FR-6)

    /// Basis badge words (design FR-6: "Manual / Online / You").
    static func maintenanceBasisBadge(_ basis: MaintenanceItem.Basis) -> String {
        switch basis {
        case .manual: "From the manual"
        case .web: "From online lookup"
        case .user: "You added this"
        case .modelInferred: "Suggested — check the source"
        }
    }

    static let quoteNotVerifiedBanner =
        "Keelog couldn't find these words in the manual — please double-check before accepting."
    static let informedConfirmToggleLabel =
        "This quote wasn't found in the manual — are you sure you want to keep it anyway?"
    static let informedConfirmBlockedNote =
        "Tick the “are you sure” box first — Keelog never accepts an unverified quote without that tap."
    static let unverifiedBadge = "unverified"

    static let maintenanceGroupManual = "From your manual"
    static let maintenanceGroupWeb = "From online lookup"
    static let maintenanceGroupOther = "Other suggestions"
    static let maintenanceGroupAccepted = "Accepted — part of your maintenance plan"
    static let maintenanceLoadFailed =
        "Keelog couldn't load the maintenance suggestions right now. Your data is safe — try again in a moment."
    static let noTriggerWarning =
        "No schedule trigger yet — add months, engine hours, or a month of the year so Keelog knows when it's due."

    static func bulkAcceptLabel(_ count: Int) -> String {
        "Accept all \(count) verified manual item\(count == 1 ? "" : "s")"
    }

    static func maintenanceAccepted(_ count: Int) -> String {
        "Accepted \(count) maintenance item\(count == 1 ? "" : "s") — they're in your plan now."
    }
    static func maintenanceDiscarded(_ title: String) -> String {
        "Discarded “\(title)” — it stays marked as discarded and never schedules anything."
    }
    static let maintenanceTriggerSaved = "Saved — that trigger is what Keelog will use."
    static let maintenanceTriggerInvalid =
        "Those numbers didn't look right — use positive months or hours, and a month between January and December."
    static func openManualPage(_ page: Int?) -> String {
        page.map { "Manual p.\($0)" } ?? "Open the manual"
    }

    // MARK: - First-run tour copy (WI-014, design §5 Flow B)

    static let welcomeTitle = "Welcome to Keelog"
    static let welcomeBody =
        "Keelog keeps your boat's maintenance straight: drop in an invoice and it drafts the work, or type it in yourself. Nothing counts until you tap to accept it."
    static let welcomeStart = "Tell us about your boat"
    static let welcomeSkip = "Skip — I'll set things up as I go"
    static let aboutBoatTitle = "Tell us about your boat"
    static let aboutBoatNamePrompt = "What's the boat called?"
    static let aboutBoatNamePlaceholder = "Boat name (e.g. Dawn Treader)"
    static let aboutBoatYearPrompt = "Year built (optional)"
    static let aboutBoatEnginesPrompt = "What's on board? Tap what applies — you can rename anything."
    static let aboutBoatCreate = "Create my boat"
    static let aboutBoatAddLater = "I'll add a boat later"
    static let onboardingNameNeeded =
        "Every boat needs a name — even \"My Boat\" works, and you can change it any time."
    static let onboardingYearNeeded =
        "That year didn't look right — use digits, like 2007, or leave it blank."
    static let dropNudgeTitle = "Got invoices or manuals?"
    static let dropNudgeBody =
        "Drag any PDF or photo of a bill right onto this window — Keelog saves it and asks which boat it's for. Or use File ▸ Import Invoice… Everything works without any smart setup too: you can log work by hand any time."
    static let dropNudgeDone = "Got it — take me in"

    // MARK: - Boat management copy (WI-014, FR-1)

    static let boatsTitle = "Your boats"
    static let boatsAdd = "Add a boat"
    static let boatsCurrentBadge = "In use now"
    static let boatsNoneYet =
        "No boats yet. Add one, or drop an invoice in — Keelog will ask who it belongs to."
    static let boatsArchivedSection = "Put away (archived)"
    static let boatsArchiveConfirmTitle = "Put this boat away?"
    static func boatsArchiveConfirmBody(_ name: String) -> String {
        "\u{201C}\(name)\u{201D} and its history stay saved — they just step out of the way until you bring the boat back."
    }
    static let boatsArchiveAction = "Put away"
    static let boatsKeepAction = "Keep in use"
    static let boatsRestoreAction = "Bring back"
    static func boatsArchivedNotice(_ name: String) -> String {
        "\u{201C}\(name)\u{201D} is put away. Bring it back any time from the bottom of the Boats list."
    }
    static func boatsRestoredNotice(_ name: String) -> String {
        "\u{201C}\(name)\u{201D} is back in use."
    }
    static func boatsSwitchedNotice(_ name: String) -> String {
        "Now working on \u{201C}\(name)\u{201D} — every list follows this boat."
    }
    static let boatEditorCreateTitle = "New boat"
    static let boatEditorEditTitle = "Edit boat"
    static let boatEditorNamePrompt = "Boat name"
    static let boatEditorMakePrompt = "Maker (optional)"
    static let boatEditorModelPrompt = "Model (optional)"
    static let boatEditorYearPrompt = "Year built (optional)"
    static let boatEditorHullPrompt = "Hull ID (optional)"
    static let boatEditorNotesPrompt = "Notes (optional)"
    static let boatEditorEnginesPrompt = "Systems on board"
    static let boatEditorAddSystem = "Add a system"
    static let aboutBoatSystemsLater = "Add, rename or remove any of these later under Boat settings — engines, gensets, hull, anything you maintain by."
    static let boatEditorSystemNameNeeded = "Every system needs a name — or remove the blank one."
    static let boatEditorSystemStillUsed = "still has history recorded against it — move that work to another system first."
    static let boatEditorSystemsEmpty = "No systems yet. Add the ones this boat actually has — engines, gensets, hull, electrical, whatever you maintain by. None is required."
    static func boatEditorKindLabel(_ kind: KeelogDomain.SystemNode.SystemKind) -> String {
        switch kind {
        case .engine: return "Engine"
        case .genset: return "Genset"
        case .drivetrain: return "Drivetrain"
        case .hull: return "Hull & bottom"
        case .electrical: return "Electrical"
        case .fuel: return "Fuel"
        case .steering: return "Steering"
        case .safety: return "Safety"
        case .other: return "Other"
        }
    }
    static let boatEditorSave = "Save"
    static let boatEditorCancel = "Cancel"
    static func boatEditorCreated(_ name: String) -> String {
        "\u{201C}\(name)\u{201D} is on the books. Its systems show up everywhere work gets logged."
    }
    static let boatEditorSaved = "Saved. Your edits are what Keelog keeps."
    static let boatEditorNameNeeded =
        "Every boat needs a name — even \"My Boat\" works, and you can change it any time."
    static let boatEditorYearNeeded =
        "That year didn't look right — use digits, like 2007, or leave it blank."

    /// VoiceOver: the per-boat row actions read as sentences, not icons.
    static func boatsUseButton(_ name: String) -> String { "Use “\(name)” from now on" }
    static func boatsEditButton(_ name: String) -> String { "Edit “\(name)”" }
    static func boatsArchiveButton(_ name: String) -> String { "Put “\(name)” away" }

    // MARK: - WI-014: Settings ▸ AI helper

    static let aiHelperIntro =
        "Keelog can read your invoices and manuals with an AI helper — a service you sign up for and pay for directly, like an email provider. Keelog works fully without one; you’d just type things in yourself."
    static let keychainSaveFailed =
        "Keelog couldn’t store your access code in this Mac’s Keychain. "
        + "Keelog wrote the details to the system log — please try again."
    static let aiHelperWhoTitle = "Who’s your helper?"
    static let aiHelperCodePrompt = "Paste it here"
    static let advNamePrompt = "My helper"
    static let aiHelperCodeTitle = "Access code"
    static let aiHelperCodeHint =
        "Paste the code you were given when you signed up. It lives in this Mac’s Keychain — never in Keelog’s files, never in anything Keelog exports."
    static let aiHelperCodeSaved = "Saved on this Mac ✓"
    static let aiHelperSaveCodeButton = "Save the code"
    static let aiHelperTestButton = "Test the connection"
    static let aiHelperTestingLabel = "Checking…"
    static let aiHelperConnectedLabel = "✓ Connected"
    static let aiHelperBestTitle = "Best for reading"
    static let aiHelperBestHint = "Used when Keelog reads your documents."
    static let aiHelperFasterTitle = "Reading pages as pictures"
    static let aiHelperFasterHint =
        "When pages must be read as pictures, Keelog can use a quicker, cheaper option instead."
    static let aiHelperUnconfirmedHint =
        "Keelog couldn’t check your helper’s own list just now, so these are its usual picks."
    static let aiHelperNoModels =
        "No reading choices came back just now. Check the helper and try again."
    static let aiHelperAdvancedLink = "Advanced connection…"
    static let aiHelperWhatSendsLink = "What Keelog sends…"
    static let aiHelperCodeNeeded = "Paste your access code here first."
    static let aiHelperPickHelper =
        "Choose who your helper is first — Claude, OpenAI, or an advanced connection."

    // The call-log purposes and their standing summary lines (the raw
    // instructions are never stored — design FR-8).
    static let purposeInvoice = "Reading an invoice"
    static let purposeManual = "Learning from a manual"
    static let purposeLookup = "Looking up service schedules"
    static let purposeSettingsTest = "A test check from Settings"
    static let purposeMatching = "Checking whether work fits the schedule"
    static let purposePartOffers = "Looking up offers for a part"
    static let purposePartEnrich = "Drafting a part description"
    static let systemSummaryMatching =
        "Keelog’s standing instructions for pairing work you did with the maintenance schedule."
    /// The version token lives here on purpose: the call log then reads
    /// self-describing ("what instructions went out?") without ever
    /// storing the instructions themselves (design FR-8).
    static let systemSummaryPartOffers =
        "Keelog’s standing instructions for finding current offers for a part online (part-offers.v3)."
    static let systemSummaryPartEnrich =
        "Keelog’s standing instructions for writing a plain-language part description (part-enrich.v3)."
    /// The fallback path (helper can't search): the call log says so in
    /// plain words, with Keelog's own lookup line and the v2 token —
    /// the Activity Log then shows the difference from a searching helper.
    static func systemSummaryPartOffersWebRead(_ lookup: String) -> String {
        "Keelog looked up web pages itself (\(lookup)) and the helper only read what Keelog fetched (part-offers.v3)."
    }
    static func systemSummaryPartEnrichWebRead(_ lookup: String) -> String {
        "Keelog looked up web pages itself (\(lookup)) and the helper only read what Keelog fetched (part-enrich.v3)."
    }
    static let systemSummaryInvoice =
        "Keelog’s standing instructions for turning an invoice into a work list."
    static let systemSummaryManual =
        "Keelog’s standing instructions for finding systems and service intervals in a manual."
    static let systemSummaryLookup =
        "Keelog’s standing instructions for matching work to service schedules."
    static let systemSummarySettingsTest =
        "A short test check — no boat documents were sent."

    /// Counts and sizes standing in for actual content on the trust
    /// screen ("1 document… 3 page pictures… about 3,200 characters").
    static func sentSummary(hasPDF: Bool, pictures: Int, characters: Int) -> String {
        var parts: [String] = []
        if hasPDF { parts.append("your document (as a PDF)") }
        if pictures > 0 { parts.append("\(pictures) page picture\(pictures == 1 ? "" : "s")") }
        if characters > 0 { parts.append("about \(characters) characters of text") }
        return parts.isEmpty ? "a short message" : parts.joined(separator: ", ")
    }

    // MARK: - WI-014: "What Keelog sends" (the trust screen)

    static let whatSendsTitle = "What Keelog sends"
    static let whatSendsIntro =
        "The honest list: what leaves this Mac when Keelog works with your helper. Nothing leaves unless you set a helper up and import something — and never before you hit import."
    static let whatSendsSecretLine =
        "Your access code stays in this Mac’s Keychain. Keelog never writes it into its data, its exports, or its logs — not even on this screen."
    static let whatSendsRetention = "This list only remembers the last 30 days."
    static let whatSendsEmpty = "No calls yet — nothing has been sent."
    static let whatSendsInstructionsWord = "Instructions sent:"
    static let whatSendsContentWord = "Content:"
    static func whatSendsSummary(calls: Int, attachments: Int) -> String {
        "In the last 30 days: \(calls) call\(calls == 1 ? "" : "s"), "
            + "\(attachments) document\(attachments == 1 ? "" : "s") or page picture\(attachments == 1 ? "" : "s")"
    }
    static func whatSendsCostLine(_ money: String?) -> String {
        money.map { "Cost so far: about \($0) — estimates from published prices, not a bill." }
            ?? "Cost so far: Keelog couldn’t price these calls."
    }
    static func whatSendsAboutCost(_ money: String) -> String { "about \(money)" }
    static let whatSendsFooter =
        "Keelog sends your documents and notes to your helper — that’s the point of it. It sends them to nobody else, and never your access code."

    // MARK: - WI-014: Advanced connection sheet

    // (This sheet is the glossary allowlist, but the copy stays plain
    // anyway — only strings that genuinely need technical words live as
    // literals inside the sheet file itself.)
    static let advTitle = "Advanced connection"
    static let advIntro =
        "For helpers that aren’t in the list above — a company portal, or something running on your own network."
    static let advNameTitle = "Name it"
    static let advTalksTitle = "Which way it talks to Keelog"
    static let advTalksAnthropic = "The Anthropic way"
    static let advTalksOpenAI = "The OpenAI way"
    static let advAddressTitle = "Server address"
    static let advInsecureTitle = "Allow an unencrypted local address"
    static let advInsecureWarning =
        "Unencrypted means anyone on the same network could read what’s sent. Only use this for a server you run yourself, at home."
    static let advHelperNameTitle = "What to call your helper"
    static let advHelperNameHint = "Exactly as your server names it, if you know it."
    static let advSaveButton = "Save this connection"
    static let advAddButton = "Add a connection"
    static let advExistingTitle = "Hand-built connections"
    static let advDeleteButton = "Remove"
    static let advDeleteConfirmTitle = "Remove this connection?"
    static let advDeleteConfirmBody =
        "Keelog will forget the connection and remove its access code from the Keychain. Your other helpers stay as they are."
    static let advDeleteConfirmAction = "Remove it"
    static let advDeleteSecretWarn =
        "Keelog removed the connection, but couldn’t remove its access code from the Keychain. If that worries you, open the Keychain Access app and remove it there."
    static let advAddressInvalid =
        "That address won’t work — it needs to start with http:// or https:// and include a real name."
    static let advAddressNeedsInsecureFlag =
        "An http:// (unencrypted) address needs the box below checked first."

    // MARK: - WI-014: Jobs waiting-to-retry + menu

    static let waitingToRetryChip = "Waiting to retry"
    static let jobsMenuTitle = "Jobs"
    static let jobsMenuEmpty = "No jobs right now"
    static let jobsMenuOpen = "Open Jobs"

    /// Sentence for the retry chip's VoiceOver label.
    static func waitingToRetryLabel(seconds: Int) -> String {
        "The helper was busy. Keelog is waiting \(seconds) seconds before trying again."
    }

    // MARK: - Deleting a job row (usability wave)

    static let jobDeleteAction = "Delete"
    static let jobDeleteContextMenu = "Delete job row"
    static let jobCancelThenDeleteAction = "Cancel then delete"
    static let jobDeleteConfirmButton = "Delete job row"
    static let jobStopAndDeleteConfirmButton = "Stop it, then delete"
    static let jobDeleteKeepButton = "Keep it"

    static func jobDeleteDialogTitle(kind: String, state: String) -> String {
        "Delete “\(kind) — \(state)”?"
    }

    static func jobDeleteDialogBody(kind: String, state: String) -> String {
        "This clears the “\(kind) — \(state)” row from the list. Anything it already "
            + "saved — drafted work, hours readings, findings — stays exactly where "
            + "it is, and your helper-call history stays too. Only the job row goes."
    }

    static func jobDeleteLiveDialogBody(kind: String, state: String) -> String {
        "Keelog stops the “\(kind) — \(state)” job first and removes the row only "
            + "once it has settled — never mid-run. Anything it already saved stays "
            + "exactly where it is, and your helper-call history stays too."
    }

    static let jobRowDeleted =
        "Removed that job from the list — what it already saved stays in place."
    static let jobRowCancelledAndDeleted =
        "Stopped it and removed the row — what it already saved stays in place."
    static let jobRowStillSettling =
        "It's still finishing what it started, so nothing was deleted. "
            + "Try “Cancel then delete” again in a moment."
    static let jobRowNotDeletable =
        "Nothing was deleted — the job was still working, or had already left the list."

    // MARK: - Reaching a manual's drafts (usability wave)

    static func docsManualReviewAction(count: Int) -> String {
        count == 1 ? "Review 1 draft →" : "Review \(count) drafts →"
    }

    /// Banner over the review queue while it's filtered to one manual's
    /// drafts (opened from the manual row's action).
    static func reviewFilterBanner(manual: String, count: Int) -> String {
        "Showing only the drafts from “\(manual)” — \(count == 1 ? "1 waiting" : "\(count) waiting")."
    }

    static let reviewFilterUnknownManual =
        "Showing only the drafts from one manual — it isn't in the list any more."
    static let reviewClearFilter = "Show everything again"

    // MARK: - Deleting a schedule item (usability wave)

    static let statusScheduleDeleteAction = "Delete schedule item"

    static func statusScheduleDeleteTitle(name: String) -> String {
        "Delete “\(name)” from the schedule?"
    }
    static let statusScheduleDeletedNotice =
        "Removed from the schedule — nothing you already logged was touched."
    static func statusScheduleDeleteFailed(message: String) -> String {
        "Couldn't remove it: \(message)"
    }

    /// TRUE about what happens to history: the plan goes, the logs and
    /// the hours stay exactly where they are.
    static func statusScheduleDeleteBody(name: String) -> String {
        "The schedule stops planning “\(name)”. Every log of this work you've "
            + "already written stays untouched in History, and the hours you "
            + "recorded stay too. Only the plan goes — to put it back, add the "
            + "item again from the manual or Work & History."
    }

    // MARK: - Closing the "not scheduled" states (usability wave)

    static func statusMeterBaselineAction(hours: String) -> String {
        "Start from current meter (\(hours) h)"
    }

    static func statusMeterBaselineDone(system: String, hours: String) -> String {
        "Baseline set from the latest meter reading for \(system) (\(hours) h) — "
            + "the schedule is working out where it lands now."
    }

    static let statusMeterBaselineNoReading =
        "That reading isn't there any more — add one under Hours to get started."
    static let statusMeterAddAction = "Add meter reading…"
    static let statusLogThisWorkAction = "Log this work →"

    // MARK: - Activity Log (troubleshooting tape window)

    static let activityLogWindowTitle = "Activity Log"
    static let activityLogMenuTitle = "Activity Log…"
    static let activityLogFilterAll = "All"
    static let activityLogAutoScroll = "Auto-scroll"
    static let activityLogClear = "Clear"
    static let activityLogCopySelected = "Copy Selected"
    static let activityLogEmpty = "Nothing on the tape yet"
    static let activityLogEmptyDetail =
        "Keelog writes short troubleshooting notes here while it works with your helper."

    /// Lane filter labels (jobs / helper / app).
    static func activityLaneLabel(_ lane: ActivityStore.Lane) -> String {
        switch lane {
        case .jobs: "Jobs"
        case .helper: "Helper"
        case .app: "App"
        }
    }

    // MARK: - WI-014: Export / Import vessel data (File menu)

    static let exportMenuTitle = "Export Vessel Data…"
    static let importMenuTitle = "Import Vessel Data…"
    static let exportSheetTitle = "Your export is ready"
    static let exportIncludesLine =
        "One file with every boat: its systems, work, hours, schedule, parts and documents."
    static func exportSizeLine(_ bytes: Int) -> String {
        let megabytes = Double(bytes) / (1024 * 1024)
        return "File size: about \(String(format: "%.1f", megabytes)) MB."
    }
    static func exportUnassignedNote(_ count: Int) -> String {
        count == 1
            ? "1 document had no boat yet, so it isn’t in this file."
            : "\(count) documents had no boat yet, so they aren’t in this file."
    }
    static func exportNullExtractionNote(_ count: Int) -> String {
        count == 1
            ? "1 document’s first-draft reading couldn’t be written in the file’s format; the document itself is in the file."
            : "\(count) documents’ first-draft readings couldn’t be written in the file’s format; the documents themselves are in the file."
    }
    static func exportMissingFileNote(_ count: Int) -> String {
        count == 1
            ? "1 document’s stored file was missing, so only its notes are in the file."
            : "\(count) documents’ stored files were missing, so only their notes are in the file."
    }
    static let exportSaveButton = "Choose where to save…"
    static func exportSavedNotice(_ name: String) -> String {
        "Saved: \(name)"
    }
    static let exportCancelButton = "Close"

    static let importSheetTitle = "Before importing, check the plan"
    static let importModeTitle = "What to do with matches"
    static let importModeMerge = "Add alongside what’s here"
    static let importModeReplace = "Replace matching boats’ records"
    static let importReplaceWarning =
        "Replace clears the current records for every boat in this file before bringing its copy in. Nothing you keep gets touched."
    static let importPlanningLabel = "Checking the file…"
    static func importCountsLine(_ entity: String, _ added: Int, _ skipped: Int, _ rejected: Int) -> String {
        "\(entity): \(added) to add, \(skipped) already here, \(rejected) that can’t go in"
    }
    static let importEmptyPlan = "This file has nothing new to bring in."
    static func importSkippedLine(_ reason: String) -> String { "Skipped — \(reason)" }
    static func importRejectedLine(_ reason: String) -> String { "Can’t import — \(reason)" }
    static let importCommitButton = "Import into Keelog"
    static let importCommitBlockedNote =
        "Keelog won’t import until the problems above are sorted out. Closing changes nothing."
    static let importCancelButton = "Cancel — nothing will change"
    static func importDoneNotice(_ summary: String) -> String {
        "Imported: \(summary)"
    }
    static let importDoneButton = "Done"
    static func importFailureNote(_ reason: String) -> String {
        "The import hit a problem and nothing was changed: \(reason)"
    }

    // MARK: - WI-014: VoiceOver sentences (settings + review)

    static let aiHelperCodeVoiceOver =
        "The access code for your helper. Paste it here — Keelog keeps it on this Mac."
    static let aiHelperTestVoiceOver =
        "Checks the connection to your helper, then shows what it can do."
    static let aiHelperDefaultVoiceOver =
        "Which helper Keelog uses for reading. The first one is the recommendation."
    static func reviewRowMaintenanceVoiceOver(counted: Bool) -> String {
        counted
            ? "This line is counted as maintenance. Tap to stop counting it."
            : "This line isn’t counted as maintenance. Tap to count it."
    }
}
