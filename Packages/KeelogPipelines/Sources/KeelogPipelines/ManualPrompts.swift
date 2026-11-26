import Foundation
import KeelogAI
import KeelogDomain

/// Prompts + version for manual learning (architecture §7; card: prompts
/// versioned like `InvoicePrompts`). `promptVersion` is stored inside
/// `documents.raw_extraction` with every payload (§12 / docs/04 §5.3), and
/// the manual stub recordings are regenerated from these exact strings
/// (`Packages/KeelogEvalKit/scripts/make_manual_stub_recordings.swift`),
/// so a prompt edit without regeneration shows up as a loud fixture miss.
public enum ManualPrompts {
    /// Bump on ANY prompt/schema-text change (docs/04 §5.3).
    public static let promptVersion = "manual-learn.v1"
    public static let lookupPromptVersion = "schedule-lookup.v1"

    /// Per-chunk maintenance pass (arch §7 step 3, schema
    /// `maintenance_chunk`). The quote rule is the anti-hallucination
    /// spine (FR-6/L3): verbatim or the draft lands flagged.
    public static func chunkSystemPrompt(vesselName: String?, systems: [SystemNode]) -> String {
        let systemList = systems.map { "\($0.kind.rawValue): \($0.name)" }.joined(separator: ", ")
        return """
        You read one chunk of a boat owner's manual for Keelog (\(promptVersion)), \
        a maintenance logbook. The boat's systems: [\(systemList.isEmpty ? "none configured" : systemList)].
        Rules:
        - Return EVERY maintenance-schedule statement in this chunk (interval or \
        "periodically" style), none invented, none merged.
        - quote: the VERBATIM sentence the interval came from, exactly as printed.
        - page: the 1-based "Page N:" marker the sentence appears under.
        - system: which boat system the sentence refers to (name the kind \
        plainly, e.g. "port engine", "generator", "transmission").
        - interval: split what the sentence states into months / engine hours / \
        calendar month (1-12). When a sentence gives both an hours bound and a \
        time bound ("every 100 operating hours or annually"), fill BOTH \
        (hours 100, months 12). If the sentence states NO interval \
        ("test periodically"), all three stay null — do not guess one.
        - parts: every part number the chunk prints, with its name and page.
        Output ONLY the complete JSON document matching the schema — no prose, no fences.
        """
    }

    public static var chunkUserInstruction: String {
        "List every maintenance-schedule statement and part in this manual chunk, quoting verbatim."
    }

    /// Opt-in web lookup for items the manual left open (arch §7 step 5).
    public static func lookupSystemPrompt(vesselName: String?, make: String?, model: String?) -> String {
        let boat = [make, model].compactMap { $0 }.joined(separator: " ")
        return """
        You look up ONE maintenance interval for a boat item the owner's manual \
        left unspecified (\(lookupPromptVersion)). \(vesselName.map { "The boat is \"\($0)\". " } ?? "")\
        \(boat.isEmpty ? "" : "Make/model: \(boat). ")
        Rules:
        - Search the web and report the interval ONLY if a source states it plainly; \
        include the source's url, a plain sourceName, and a one-sentence note \
        saying what it says. No source, no interval: return null interval and \
        null url — that is a valid, expected answer.
        - Never invent an interval from general familiarity.
        Output ONLY the complete JSON document matching the schema — no prose, no fences.
        """
    }

    public static func lookupUserInstruction(title: String, systemName: String?) -> String {
        "Maintenance item: \"\(title)\"\(systemName.map { " (system: \($0))" } ?? "") — what interval does a reputable source state?"
    }
}

// MARK: - Plain-language copy (Jobs panel / review queue; glossary-scanned)

/// User-visible strings for the learning flow. Same vocabulary rules as
/// `ExtractionCopy` — the glossary scan test reads this file too.
public enum ManualCopy {
    public static let noHelper = ExtractionCopy.noHelper
    public static let needsBoat = ExtractionCopy.needsBoat
    public static let couldNotOpenFile = ExtractionCopy.couldNotOpenFile
    public static let couldNotRead =
        "Keelog couldn’t read the schedule pages in this manual. Your boat is untouched — you can retry from the Jobs list."
    public static let noPages =
        "Keelog couldn’t read any pages of this manual, so there was nothing to learn."
    public static let webHelperNeeded =
        "Looking things up on the internet needs an AI helper that can search. Pick one in Settings ▸ AI Helper, or retry without internet lookup."
    public static let quoteNotVerified = "quote not verified"
    public static let readPages = "Reading the manual"
    public static let learning = "Learning the schedule pages"
    public static let drafting = "Saving drafts for your review"
    public static let lookingUp = "Looking up the items the manual left open"
}
