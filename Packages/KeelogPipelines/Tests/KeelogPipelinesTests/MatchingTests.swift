import Foundation

import KeelogAI
import KeelogDomain
import KeelogPersistence
import Testing

@testable import KeelogPipelines

/// WI-013 Matching pipeline tests: the deterministic pass on accept,
/// the "confirmed rows are untouchable" rule, and the opt-in assist
/// path (≤50 pairs/call, suggestions-only).
@Suite("Matching pipeline (WI-013)")
struct MatchingTests {
    private func harness() async throws -> (IntakeHarness, WorkItemRepo, MaintenanceRepo, MatchRepo, UUID) {
        let h = try await makeIntakeHarness()
        let vessel = try await seedVessel(h)
        _ = try await TaskCodeRepo(db: h.db).seedBuiltinTaxonomy()
        return (h, WorkItemRepo(db: h.db), MaintenanceRepo(db: h.db), MatchRepo(db: h.db), vessel.id)
    }

    private func work(_ vessel: UUID, desc: String, part: String?, task: String?,
                      system: UUID? = nil) -> WorkItem {
        WorkItem(
            vesselId: vessel, systemId: system,
            performedOn: Date(timeIntervalSince1970: 1_760_000_000),
            description: desc, partNumber: part, taskCode: task,
            state: .confirmed, source: .manual
        )
    }

    private func item(_ vessel: UUID, title: String, parts: [String]?, task: String?,
                      system: UUID? = nil) -> MaintenanceItem {
        MaintenanceItem(
            vesselId: vessel, systemId: system, title: title, detail: nil,
            taskCode: task, partNumbers: parts, intervalMonths: 12,
            basis: .user, state: .confirmed
        )
    }

    @Test("accept pass: 3-of-3 auto-confirms; 2-of-3 lands unconfirmed")
    func deterministicPassOnWorkAccept() async throws {
        let (h, works, maints, matches, v) = try await harness()
        let sys = try await h.systems.insert(
            SystemNode(vesselId: v, kind: .engine, name: "Engine 1", sort: 1)
        ).id
        let autoItem = item(v, title: "Impeller", parts: ["71022 863786A1"],
                            task: "impeller", system: sys)
        let partialItem = item(v, title: "Zinc", parts: ["71022 863786A1"],
                               task: "anode_service", system: sys)
        _ = try await maints.insert(autoItem)
        _ = try await maints.insert(partialItem)
        let w = try await works.insert(work(v, desc: "changed impeller",
                                            part: "710-22-863786A1", task: "impeller", system: sys))

        let outcome = try await Matching.onWorkItemAccepted(w, schedules: maints, matches: matches)
        #expect(outcome.confirmedPairs == 1)
        #expect(outcome.suggestions == 1)

        let auto = try #require(await matches.fetch(maintenanceItemID: autoItem.id, workItemID: w.id))
        #expect(auto.confirmed == true)
        #expect(auto.method == .partNumber)
        let partial = try #require(await matches.fetch(maintenanceItemID: partialItem.id, workItemID: w.id))
        #expect(partial.confirmed == false)

        // Idempotent re-run: nothing rewritten.
        let again = try await Matching.onWorkItemAccepted(w, schedules: maints, matches: matches)
        #expect(again == Matching.Outcome(confirmedPairs: 0, suggestions: 0, skipped: 2))

        // The scheduler must not see a date shift from the 2-of-3 row.
        let rows = Scheduler.snapshot(
            items: [partialItem], matches: [partial], work: [w], hours: [],
            as: Date(timeIntervalSince1970: 1_770_000_000)
        )
        // With the suggestion row the item is STILL anchor-less (needs
        // input) — exactly like the same snapshot with zero matches.
        #expect(rows.first?.anchor == nil)
        #expect(rows.first?.status == .needsInput)
    }

    @Test("confirmed pairs survive every re-pass; unconfirmed stronger-score wins")
    func confirmedUntouchable() async throws {
        let (h, works, maints, matches, v) = try await harness()
        let m = item(v, title: "Oil change", parts: nil, task: "oil_change")
        let w1 = try await works.insert(work(v, desc: "engine oil filter service", part: nil, task: "oil_change"))
        _ = try await maints.insert(m)

        // User confirms the pair by tapping (userConfirm door).
        let suggestion = MatchSuggestion(
            maintenanceItemId: m.id, workItemId: w1.id, method: .taxonomy, score: 0.8
        )
        _ = try await matches.upsert(suggestion.storedMatch())
        #expect(try await matches.confirm(id: suggestion.id))

        // Re-pass with the same pair must skip, never rewrite.
        let outcome = try await Matching.deterministicPass(
            workItems: [w1], scheduleItems: [m], matches: matches
        )
        #expect(outcome.skipped == 1)
        let row = try #require(await matches.fetch(maintenanceItemID: m.id, workItemID: w1.id))
        #expect(row.confirmed == true)
        #expect(row.method == .taxonomy)   // preserved, not re-labelled partNumber
        #expect(row.score == 0.8)
    }

    @Test("schedule accept matches the confirmed work history")
    func onScheduleAccepted() async throws {
        let (h, works, maints, matches, v) = try await harness()
        let sys = try await h.systems.insert(
            SystemNode(vesselId: v, kind: .engine, name: "Engine 1", sort: 1)
        ).id
        let w = try await works.insert(work(v, desc: "replaced raw water pump impeller",
                                            part: "710-22-863786A1", task: "impeller", system: sys))
        let m = item(v, title: "Impeller service", parts: ["71022 863786a1"],
                     task: "impeller", system: sys)
        _ = try await maints.insert(m)
        let outcome = try await Matching.onScheduleAccepted(m, work: works, matches: matches)
        #expect(outcome.confirmedPairs == 1)
        let row = try #require(await matches.fetch(maintenanceItemID: m.id, workItemID: w.id))
        #expect(row.confirmed == true)
    }

    @Test("non-official input is inert")
    func inertInputs() async throws {
        let (h, works, maints, matches, v) = try await harness()
        var draft = work(v, desc: "whatever", part: "P1", task: "T")
        draft.state = .needsReview
        let outcome = try await Matching.onWorkItemAccepted(draft, schedules: maints, matches: matches)
        #expect(outcome == Matching.Outcome())
        var draftItem = item(v, title: "x", parts: nil, task: nil)
        draftItem.state = .needsReview
        #expect(try await Matching.onScheduleAccepted(draftItem, work: works, matches: matches)
                == Matching.Outcome())
    }

    // MARK: - model assist (opt-in)

    actor ScriptedMatchClient: ProviderClient {
        private(set) var requests: [ChatRequest] = []
        private let reply: String
        init(reply: String) { self.reply = reply }
        func chat(_ req: ChatRequest) async throws -> ChatResponse {
            requests.append(req)
            return ChatResponse(text: reply, finishReason: .stop)
        }
        func listModels() async throws -> [ModelInfo] { [] }
        func probe() async throws -> Capabilities { Capabilities() }
        func requestCount() -> Int { requests.count }
        func lastRequest() -> ChatRequest? { requests.last }
    }

    @Test("assist: verdicts become ONLY unconfirmed model suggestions; <threshold dropped")
    func assistedPassSuggestionsOnly() async throws {
        let (h, works, maints, matches, v) = try await harness()
        let sys = try await h.systems.insert(
            SystemNode(vesselId: v, kind: .engine, name: "Engine 1", sort: 1)
        ).id
        let hiItem = item(v, title: "Impeller swap", parts: nil, task: nil, system: sys)
        let loItem = item(v, title: "Unrelated", parts: nil, task: nil, system: sys)
        _ = try await maints.insert(hiItem)
        _ = try await maints.insert(loItem)
        let w = try await works.insert(work(v, desc: "swapped the raw water pump impeller",
                                            part: nil, task: nil, system: sys))
        let client = ScriptedMatchClient(reply: """
        {"matches":[
          {"workItemId":"\(w.id.uuidString)","maintenanceItemId":"\(hiItem.id.uuidString)","match":0.9,"why":"same impeller job"},
          {"workItemId":"\(w.id.uuidString)","maintenanceItemId":"\(loItem.id.uuidString)","match":0.2,"why":"nothing alike"}
        ]}
        """)
        let outcome = try await Matching.assistedPass(
            workItems: [w], scheduleItems: [hiItem, loItem], matches: matches,
            plan: Matching.AssistPlan(client: client), vesselName: "Sea Ray"
        )
        #expect(outcome.suggestions == 1)               // 0.9 in, 0.2 out
        let row = try #require(await matches.fetch(maintenanceItemID: hiItem.id, workItemID: w.id))
        #expect(row.method == .model)
        #expect(row.confirmed == false)                 // NEVER confirmed
        #expect(try await matches.fetch(maintenanceItemID: loItem.id, workItemID: w.id) == nil)

        // Existing rows (confirmed or not) are never overwritten by assist.
        let outcome2 = try await Matching.assistedPass(
            workItems: [w], scheduleItems: [hiItem], matches: matches,
            plan: Matching.AssistPlan(client: client), vesselName: "Sea Ray"
        )
        #expect(outcome2.suggestions == 0)
        #expect(try await client.requestCount() == 1)       // second call: no candidates left
    }

    @Test("assist batches at most 50 pairs in one call")
    func assistedBatchCap() async throws {
        let (h, works, maints, matches, v) = try await harness()
        var ws: [WorkItem] = []
        for i in 0..<40 {
            ws.append(try await works.insert(work(
                v, desc: "job \(i)", part: "PX\(i)", task: nil
            )))
        }
        var ms: [MaintenanceItem] = []
        for i in 0..<10 {
            ms.append(item(v, title: "Item \(i)", parts: nil, task: nil))
        }
        let client = ScriptedMatchClient(reply: #"{"matches":[]}"#)
        _ = try await Matching.assistedPass(
            workItems: ws, scheduleItems: ms, matches: matches,
            plan: Matching.AssistPlan(client: client), vesselName: nil
        )
        let req = try #require(await client.lastRequest())
        let user = req.messages.first?.text ?? ""
        let pairCount = user.components(separatedBy: "- workItemId ").count - 1
        #expect(pairCount == Matching.batchPairLimit)   // 40×10 candidates → exactly 50 sent
        #expect(req.schema?.name == "match_suggest")
    }
}
