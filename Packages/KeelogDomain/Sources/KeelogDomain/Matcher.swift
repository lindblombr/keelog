import Foundation

// MARK: - Type-enforced confirm barrier (architecture §9, AC-2)
//
// `MatchSuggestion` has NO `confirmed` field and no way to become
// confirmed on its own. The only two public doors to `ConfirmedMatch` are
// `Matcher.userConfirm(_:)` (a tap — the UI action layer) and
// `Matcher.autoConfirm(...)` (deterministic 3-of-3 part+system+task).
// The model-assist writer (KeelogPipelines `Matching.swift`) receives
// decoded verdicts that funnel exclusively into `MatchSuggestion`; it
// CANNOT reach the `ConfirmedMatch` initializer — that init is
// `internal` to KeelogDomain, exercised only by the two doors above.

/// A match candidate awaiting the owner's tap. Persisted `confirmed = 0`.
public struct MatchSuggestion: Sendable, Codable, Hashable {
    public var id: UUID
    public var maintenanceItemId: UUID
    public var workItemId: UUID
    public var method: WorkMatch.Method
    public var score: Double
    /// Plain-language one-liner for the "Is this the same job?" card
    /// (model-assist `why`, or the deterministic rule that fired).
    public var why: String?

    public init(
        id: UUID = UUID(), maintenanceItemId: UUID, workItemId: UUID,
        method: WorkMatch.Method, score: Double, why: String? = nil
    ) {
        self.id = id
        self.maintenanceItemId = maintenanceItemId
        self.workItemId = workItemId
        self.method = method
        self.score = score
        self.why = why
    }

    /// The stored row for a suggestion (always `confirmed == false`).
    public func storedMatch() -> WorkMatch {
        WorkMatch(
            id: id, maintenanceItemId: maintenanceItemId, workItemId: workItemId,
            method: method, score: score, confirmed: false
        )
    }
}

/// A confirmed link — the ONLY match shape the Scheduler reads (via
/// `WorkMatch.confirmed`). Not constructible from model output (§9).
public struct ConfirmedMatch: Sendable, Codable, Hashable {
    public var id: UUID
    public var maintenanceItemId: UUID
    public var workItemId: UUID
    public var method: WorkMatch.Method
    public var score: Double

    /// INTERNAL on purpose: the public doors are `userConfirm` (tap) and
    /// `autoConfirm` (deterministic 3-of-3) — plus the record-done
    /// shortcut the status card offers (`recordedDone`), which IS a tap.
    init(id: UUID, maintenanceItemId: UUID, workItemId: UUID, method: WorkMatch.Method, score: Double) {
        self.id = id
        self.maintenanceItemId = maintenanceItemId
        self.workItemId = workItemId
        self.method = method
        self.score = score
    }

    public var confirmedWorkMatch: WorkMatch {
        WorkMatch(
            id: id, maintenanceItemId: maintenanceItemId, workItemId: workItemId,
            method: method, score: score, confirmed: true
        )
    }
}

// MARK: - Matcher

/// Deterministic work↔schedule matching (architecture §9). PURE: no I/O,
/// no AI. The optional model-assist pass lives in KeelogPipelines
/// (`Matching.swift`) and can only ever add `MatchSuggestion`s.
public enum Matcher: Sendable {
    /// "Is this the same job?" card threshold (exact §9).
    public static let suggestionThreshold = 0.75
    /// `same task_code + same system` base credit.
    static let taxonomyBase = 0.6
    /// Maximum description-Jaccard credit on top of the base.
    static let taxonomyJaccardWeight = 0.3

    /// Normalized part number: upper-case, alphanumeric only
    /// (`710-22-863786A1` ≡ `71022 863786a1`).
    public static func normalizePartNumber(_ raw: String) -> String {
        raw.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Lower-case alphanumeric token set of a description.
    public static func tokenSet(_ text: String) -> Set<String> {
        Set(text.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .map(String.init)
            .filter { !$0.isEmpty })
    }

    /// Token-set Jaccard similarity; both-empty ⇒ 0 (no free credit).
    public static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let inter = a.intersection(b).count
        let union = a.union(b).count
        guard union > 0 else { return 0 }
        return Double(inter) / Double(union)
    }

    /// Deterministic score of one pair. `nil` = no relationship worth
    /// recording. Rule order per §9:
    /// - normalized part-number equality → 1.0 (method `partNumber`)
    /// - same task_code + same system → `0.6 + 0.3 × Jaccard(description)`
    ///   (method `taxonomy`)
    ///
    /// SchemaV8 "same system" means the schedule item's system is ANY of
    /// the work row's associated systems (primary or join-table extra) —
    /// one clubbed Port+Starboard oil change relates to both engines'
    /// schedules, so both get credit, not just the primary's.
    public static func score(work: WorkItem, maintenance item: MaintenanceItem) -> WorkMatch? {
        guard work.vesselId == item.vesselId else { return nil }
        let partExact = exactPartMatch(work: work, item: item)
        let sameSystem = sharesSystem(work: work, item: item)
        let sameTask = work.taskCode != nil && work.taskCode == item.taskCode

        if partExact {
            return WorkMatch(
                maintenanceItemId: item.id, workItemId: work.id,
                method: .partNumber, score: 1.0, confirmed: false
            )
        }
        if sameSystem, sameTask {
            let j = jaccard(tokenSet(work.description), tokenSet(item.title + " " + (item.detail ?? "")))
            let score = taxonomyBase + taxonomyJaccardWeight * j
            return WorkMatch(
                maintenanceItemId: item.id, workItemId: work.id,
                method: .taxonomy, score: score, confirmed: false
            )
        }
        return nil
    }

    /// Normalized part-number equality against any of the item's parts.
    public static func exactPartMatch(work: WorkItem, item: MaintenanceItem) -> Bool {
        guard let workPart = work.partNumber.map(normalizePartNumber), !workPart.isEmpty,
              let itemParts = item.partNumbers else { return false }
        return itemParts.contains { normalizePartNumber($0) == workPart }
    }

    /// SchemaV8 system test: the schedule item's system is one of the
    /// work row's associated systems (primary or extra). With a
    /// single-system row this is exactly the old `work.systemId ==
    /// item.systemId` — behaviour only widens for multi-system rows.
    public static func sharesSystem(work: WorkItem, item: MaintenanceItem) -> Bool {
        guard let itemSystem = item.systemId else { return false }
        return work.associatedSystemIds.contains(itemSystem)
    }

    /// All three §9 auto-confirm conditions: exact part-number **and**
    /// same system **and** same task_code. 2-of-3 stays a suggestion —
    /// there is no path from `score()` alone to a confirmed row.
    public static func autoConfirmable(work: WorkItem, item: MaintenanceItem) -> Bool {
        work.vesselId == item.vesselId
            && exactPartMatch(work: work, item: item)
            && sharesSystem(work: work, item: item)
            && work.taskCode != nil && work.taskCode == item.taskCode
    }

    /// The deterministic auto-confirm door (exact part + same system +
    /// same task, §9). Nothing else may produce a confirmed pair.
    public static func autoConfirm(work: WorkItem, item: MaintenanceItem) -> ConfirmedMatch? {
        guard autoConfirmable(work: work, item: item) else { return nil }
        return ConfirmedMatch(
            id: UUID(), maintenanceItemId: item.id, workItemId: work.id,
            method: .partNumber, score: 1.0
        )
    }

    /// The tap door: turns a suggestion into a confirmed pair (method
    /// preserved — the user overrides the machine, not the provenance).
    public static func userConfirm(_ suggestion: MatchSuggestion) -> ConfirmedMatch {
        ConfirmedMatch(
            id: suggestion.id, maintenanceItemId: suggestion.maintenanceItemId,
            workItemId: suggestion.workItemId, method: suggestion.method,
            score: suggestion.score
        )
    }

    /// The record-done door (FR-7): the owner just performed this item —
    /// a tap, on the pair they tapped it from.
    public static func recordedDone(maintenanceItemID: UUID, workItemID: UUID) -> ConfirmedMatch {
        ConfirmedMatch(
            id: UUID(), maintenanceItemId: maintenanceItemID, workItemId: workItemID,
            method: .user, score: 1.0
        )
    }

    /// Suggestion decision (score ≥ threshold ⇒ card). Returns a
    /// suggestion WITHOUT the model in the loop; the model-assist path
    /// builds `MatchSuggestion(method: .model)` directly in the pipeline.
    public static func suggest(work: WorkItem, item: MaintenanceItem) -> MatchSuggestion? {
        guard let match = score(work: work, maintenance: item), match.score >= suggestionThreshold
        else { return nil }
        let why: String
        if match.method == .partNumber {
            why = autoConfirmable(work: work, item: item)
                ? "Same part number, system and task"
                : "Same part number — please confirm it's the same job"
        } else {
            why = "Same task and system"
        }
        return MatchSuggestion(
            id: match.id, maintenanceItemId: match.maintenanceItemId,
            workItemId: match.workItemId, method: match.method,
            score: match.score, why: why
        )
    }
}
