import Foundation
import KeelogAI
import KeelogDomain

/// Prompts + version for manual learning (architecture §7; card: prompts
/// versioned like `InvoicePrompts`). `promptVersion` is stored inside
/// `documents.raw_extraction` with every payload (§12 / docs/04 §5.3), and
/// the manual stub recordings are regenerated from these exact strings
/// (`swift run --package-path Packages/KeelogEvalKit keelog-manual-recordings`),
/// so a prompt edit without regeneration shows up as a loud fixture miss.
public enum ManualPrompts {
    /// Bump on ANY prompt/schema-text change (docs/04 §5.3).
    /// v2: parts gained a plain `category` shelf label.
    /// v3: exploded-view group/section header lines are never parts —
    /// each part instead carries an optional `group` naming its
    /// enclosing section (schema v7's `parts_group`).
    public static let promptVersion = "manual-learn.v3"
    /// v2: optional variant-scoping line for manuals scoped to one product.
    public static let lookupPromptVersion = "schedule-lookup.v3"
    /// Variant-scope preliminary check (the Learn sheet's coverage probe).
    /// Its own version line — a learn-prompt edit must not invalidate it
    /// and vice versa (each has its own recordings/gate surface).
    public static let scopePromptVersion = "manual-scope.v1"

    /// Shelf labels the parts pass may choose from. Plain words only —
    /// these land in `parts_index.category` and the Parts list, and the
    /// owner reads them (design §3 vocabulary).
    public static let partCategoryExamples =
        "Engine, Genset, Hull, Electrical, Electronics, Batteries, Fuel, Steering, Safety, Plumbing, Deck, Interior, Drive, Other"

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
        - parts: every part number the chunk prints, with its name and page, \
        plus category: one short plain shelf label for where the part lives — \
        e.g. \(partCategoryExamples). Prefer one of those labels; if none \
        fits, use another short plain word (never a sentence).
        - Exploded-view manuals print GROUP/SECTION header lines (for \
        example "Group 1 — Cylinder and Crank Case Group"). Those headers \
        are NOT parts — never emit one as a part. Instead give every part \
        listed under such a header a group: the enclosing group/section \
        title exactly as the manual prints it; null when the part is not \
        listed under one.
        Output ONLY the complete JSON document matching the schema — no prose, no fences.
        """
    }

    public static var chunkUserInstruction: String {
        "List every maintenance-schedule statement and part in this manual chunk, quoting verbatim."
    }

    /// Variant scoping (WI: multi-product manuals): appended to the chunk
    /// system prompt when the owner told Keelog which product in the
    /// manual is theirs. Applies to BOTH lists — maintenance items and
    /// parts — so nothing from a sibling product reaches the review queue.
    public static func scopeInstruction(variant: String) -> String {
        """
        IMPORTANT: This manual covers several products. Only report parts and \
        maintenance items that apply to \(variant). Ignore material specific \
        to the other products — skip their parts numbers, fluids, intervals \
        and procedures entirely.
        """
    }

    /// The Learn sheet's quick coverage probe: one cheap call over the
    /// opening pages only (never the whole manual) answering
    /// `variant_scope` — is this document about one product or several?
    public static func scopeSystemPrompt(
        vesselName: String?, make: String?, model: String?, filename: String
    ) -> String {
        let boat = [vesselName, make, model].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return """
        You decide what one boat document actually covers (\(scopePromptVersion)) \
        for Keelog, a maintenance logbook, before it reads the whole thing. \
        The reader's boat: \(boat.isEmpty ? "not stated" : boat). \
        The document file is named "\(filename)".
        Rules:
        - Look at the file name and the opening pages given below — nothing else.
        - multiVariant: true ONLY when this document covers more than one \
        specific product (several engine choices, several drive choices, or \
        several boat choices) rather than exactly the reader's boat and engine.
        - variants: each distinct product covered, named plainly and briefly \
        exactly as the document prints it (e.g. the engine designations). \
        Never invent one; an empty list is fine.
        - If it is specific to one product, multiVariant is false.
        Output ONLY the complete JSON document matching the schema — no prose, no fences.
        """
    }

    public static func scopeUserInstruction(filename: String, preview: String) -> String {
        "Document: \(filename)\nOpening pages follow — decide coverage only:\n\n\(preview)"
    }

    /// Opt-in web lookup for items the manual left open (arch §7 step 5).
    /// v2: a scoped manual passes its owner's variant through, so an
    /// interval stated only for a sibling product counts as "no source".
    public static func lookupSystemPrompt(
        vesselName: String?, make: String?, model: String?, variant: String? = nil
    ) -> String {
        let boat = [make, model].compactMap { $0 }.joined(separator: " ")
        let scope = ManualLearningPipeline.trimmedNonEmpty(variant).map {
            "Only \"\($0)\" is on this boat; the manual covers others. "
        } ?? ""
        let scopeRule = ManualLearningPipeline.trimmedNonEmpty(variant).map {
            """
            - Only report an interval stated for \($0) (or for the boat generally); \
            an interval stated only for a different product is treated as no source.

            """
        } ?? ""
        return """
        You look up ONE maintenance interval for a boat item the owner's manual \
        left unspecified (\(lookupPromptVersion)). \(vesselName.map { "The boat is \"\($0)\". " } ?? "")\
        \(boat.isEmpty ? "" : "Make/model: \(boat). ")\(scope)
        \(WebLookupSecurity.untrustedContentGuidance)
        Rules:
        - Search the web and report the interval ONLY if a source states it plainly; \
        include the source's url, a plain sourceName, and a one-sentence note \
        saying what it says. No source, no interval: return null interval and \
        null url — that is a valid, expected answer.
        - Never invent an interval from general familiarity.
        \(scopeRule)Output ONLY the complete JSON document matching the schema — no prose, no fences.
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
    public static let unsafeWebSuggestion =
        "A web suggestion was not saved because it could not be checked safely."
}
