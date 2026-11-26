import Foundation

import KeelogAI
import KeelogDomain
import KeelogPersistence

/// WI-013 work↔schedule matching pipeline (architecture §9).
///
/// Deterministic half: runs whenever a work item or a schedule item
/// becomes official (accepted/confirmed). Exact part-number + same
/// system + same task auto-confirms (§9's only automatic door); every
/// other relationship lands as an UNCONFIRMED `matches` row the review
/// UI can surface as an "Is this the same job?" card. An unconfirmed
/// row never reaches the Scheduler's anchor selection (proven by
/// SchedulerGoldenTests 12 + the unconfirmedMatchesNeverAnchor test).
///
/// Model-assist half: OFF by default (`SettingsKey.matchingModelAssist`),
/// at most `batchPairLimit` pairs in ONE structured call, and its
/// verdicts can only ever build `MatchSuggestion`s — there is no field
/// in the schema, and no door in the type system, by which model output
/// lands a confirmed row (`ConfirmedMatch.init` is internal to
/// KeelogDomain; only tap-doors and the 3-of-3 rule are outside it).
public enum Matching {
    public struct Outcome: Sendable, Equatable {
        public var confirmedPairs = 0
        public var suggestions = 0
        /// Pairs left untouched: an existing confirmed row wins over any
        /// re-pass, and a stored suggestion with a ≥ score is not
        /// rewritten (idempotent re-runs report 0/0/N).
        public var skipped = 0

        public init(confirmedPairs: Int = 0, suggestions: Int = 0, skipped: Int = 0) {
            self.confirmedPairs = confirmedPairs
            self.suggestions = suggestions
            self.skipped = skipped
        }
    }

    // MARK: - Deterministic pass

    /// Score the cross product of just-officialized `workItems` ×
    /// `scheduleItems` (same vessel only) and persist the verdicts.
    @discardableResult
    public static func deterministicPass(
        workItems: [WorkItem],
        scheduleItems: [MaintenanceItem],
        matches: MatchRepo
    ) async throws -> Outcome {
        var outcome = Outcome()
        // Deterministic iteration order regardless of caller ordering.
        let workRows = workItems.sorted {
            ($0.performedOn, $0.id.uuidString) > ($1.performedOn, $1.id.uuidString)
        }
        for work in workRows {
            for item in scheduleItems where item.vesselId == work.vesselId {
                let existing = try await matches.fetch(
                    maintenanceItemID: item.id, workItemID: work.id
                )
                // A confirmed pair is official history: no re-pass may
                // downgrade or re-label it.
                if existing?.confirmed == true {
                    outcome.skipped += 1
                    continue
                }
                if Matcher.autoConfirmable(work: work, item: item),
                   let confirmed = Matcher.autoConfirm(work: work, item: item) {
                    _ = try await matches.upsert(confirmed.confirmedWorkMatch)
                    outcome.confirmedPairs += 1
                    continue
                }
                if let suggestion = Matcher.suggest(work: work, item: item) {
                    // Keep the stronger unconfirmed row if we have one.
                    if let existing, existing.score >= suggestion.score {
                        outcome.skipped += 1
                        continue
                    }
                    _ = try await matches.upsert(suggestion.storedMatch())
                    outcome.suggestions += 1
                }
            }
        }
        return outcome
    }

    /// Hook: a work item just entered the official history (invoice
    /// accept, manual add, estimate confirm). Matches against every
    /// live schedule of the vessel.
    @discardableResult
    public static func onWorkItemAccepted(
        _ work: WorkItem, schedules: MaintenanceRepo, matches: MatchRepo
    ) async throws -> Outcome {
        guard work.state == .confirmed, work.isMaintenance else { return Outcome() }
        let items = try await schedules.list(vesselID: work.vesselId)
        return try await deterministicPass(
            workItems: [work], scheduleItems: items, matches: matches
        )
    }

    /// Hook: a schedule item just became official (review accept, manual
    /// add of an item). Matches against the vessel's confirmed history.
    @discardableResult
    public static func onScheduleAccepted(
        _ item: MaintenanceItem, work: WorkItemRepo, matches: MatchRepo
    ) async throws -> Outcome {
        guard item.state == .confirmed else { return Outcome() }
        let rows = try await work.list(
            WorkItemQuery(vesselId: item.vesselId, state: .confirmed)
        )
        return try await deterministicPass(
            workItems: rows, scheduleItems: [item], matches: matches
        )
    }

    // MARK: - Model-assist pass (settings toggle, default off)

    /// Hard cost ceiling per invocation (§9 "≤50 pairs/call").
    public static let batchPairLimit = 50
    /// Bump on ANY change to the assist prompt/schema text — stub
    /// recordings are keyed to the exact strings (ManualPrompts rule).
    public static let assistPromptVersion = "match-suggest.v1"

    public struct AssistPlan: Sendable {
        public var client: any ProviderClient
        public var model: String?

        public init(client: any ProviderClient, model: String? = nil) {
            self.client = client
            self.model = model
        }
    }

    struct Verdict: Decodable, Sendable {
        var workItemId: String
        var maintenanceItemId: String
        var match: Double
        var why: String?
    }

    struct Verdicts: Decodable, Sendable { var matches: [Verdict] }

    /// One batched structured call over at most `batchPairLimit`
    /// candidate pairs (already-scored-stable or confirmed pairs are
    /// excluded upstream by the caller's own filter). Verdict ≥ the
    /// Matcher threshold ⇒ UNCONFIRMED suggestion row (method `model`);
    /// nothing else is written, ever. Provider/parse failure propagates
    /// to the caller, which must treat assist as best-effort: matching
    /// is never blocked by it.
    @discardableResult
    public static func assistedPass(
        workItems: [WorkItem],
        scheduleItems: [MaintenanceItem],
        matches: MatchRepo,
        plan: AssistPlan,
        vesselName: String?
    ) async throws -> Outcome {
        // Stable candidate selection: newest work first, titles for the
        // schedule side; deterministic so replays/stubs see one order.
        let workRows = workItems.sorted {
            ($0.performedOn, $0.id.uuidString) > ($1.performedOn, $1.id.uuidString)
        }
        let scheduleRows = scheduleItems.sorted {
            ($0.title, $0.id.uuidString) < ($1.title, $1.id.uuidString)
        }
        var pairs: [(WorkItem, MaintenanceItem)] = []
        for work in workRows {
            for item in scheduleRows where item.vesselId == work.vesselId {
                guard try await matches.fetch(
                    maintenanceItemID: item.id, workItemID: work.id
                ) == nil else { continue }   // any existing row wins
                pairs.append((work, item))
                if pairs.count >= batchPairLimit { break }
            }
            if pairs.count >= batchPairLimit { break }
        }
        var outcome = Outcome()
        guard !pairs.isEmpty else { return outcome }

        let request = ChatRequest(
            system: assistSystemPrompt(vesselName: vesselName),
            messages: [ChatMessage(role: .user, text: assistUserPrompt(pairs: pairs))],
            schema: MatchSuggestSchema.schema,
            maxTokens: 2_000,
            model: plan.model
        )
        let verdicts: Verdicts = try await StructuredOutput.run(
            request, via: plan.client, as: Verdicts.self
        )
        let workByID = Dictionary(
            pairs.map { ($0.0.id.uuidString, $0.0) }, uniquingKeysWith: { first, _ in first })
        let itemByID = Dictionary(
            pairs.map { ($0.1.id.uuidString, $0.1) }, uniquingKeysWith: { first, _ in first })
        for verdict in verdicts.matches {
            guard verdict.match >= Matcher.suggestionThreshold,
                  let work = workByID[verdict.workItemId],
                  let item = itemByID[verdict.maintenanceItemId]
            else { continue }
            guard try await matches.fetch(
                maintenanceItemID: item.id, workItemID: work.id
            ) == nil else { continue }   // never overwrite any stored row
            let suggestion = MatchSuggestion(
                maintenanceItemId: item.id, workItemId: work.id,
                method: .model, score: verdict.match, why: verdict.why
            )
            _ = try await matches.upsert(suggestion.storedMatch())
            outcome.suggestions += 1
        }
        return outcome
    }

    // MARK: - Prompt text (single source; bump assistPromptVersion on edit)

    static func assistSystemPrompt(vesselName: String?) -> String {
        """
        You compare boat-maintenance log lines against a vessel's maintenance \
        schedule and decide which log line IS a past occurrence of which \
        schedule item. Vessel: \(vesselName ?? "unnamed"). Answer ONLY with the \
        structured JSON: for each judged pair give workItemId, \
        maintenanceItemId, match (probability 0.0-1.0 that they are the SAME \
        job) and a one-sentence plain-language `why`. Judge only the pairs you \
        were given. If unsure, use a low match value. You never confirm \
        anything yourself — a human reviews every suggestion.
        """
    }

    static func assistUserPrompt(pairs: [(WorkItem, MaintenanceItem)]) -> String {
        var lines = ["Pairs to judge (log line vs schedule item):"]
        for (work, item) in pairs {
            lines.append("""
            - workItemId \(work.id.uuidString): "\(work.description)" \
            [part: \(work.partNumber ?? "none"), system: \(work.systemId?.uuidString ?? "none"), \
            task: \(work.taskCode ?? "none")]
              maintenanceItemId \(item.id.uuidString): "\(item.title)" \
            [parts: \(item.partNumbers?.joined(separator: ", ") ?? "none"), \
            system: \(item.systemId?.uuidString ?? "none"), task: \(item.taskCode ?? "none")]
            """)
        }
        return lines.joined(separator: "\n")
    }
}
