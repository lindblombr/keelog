import Foundation
import Testing

@testable import KeelogDomain

/// WI-013: Matcher scoring thresholds + the type-enforced confirm
/// barrier (architecture §9). The card's hard rule: any 2-of-3 pair
/// (or any partial relationship) produces at most a *suggestion*; only
/// exact part-number + same system + same task auto-confirms, or a tap.
private let vessel = UUID()
private let system = UUID()
private let other = UUID()

@Suite("Matcher thresholds + confirm barrier (WI-013)")
struct MatcherTests {
    private func workItem(
        part: String? = "710-22-863786A1",
        description: String = "replaced raw water pump impeller",
        taskCode: String? = "IMP-RAW",
        systemID: UUID? = system,
        vesselID: UUID? = nil
    ) -> WorkItem {
        WorkItem(
            vesselId: vesselID ?? vessel, systemId: systemID,
            performedOn: Date(timeIntervalSince1970: 1_800_000_000),
            description: description, partNumber: part, taskCode: taskCode,
            state: .confirmed, source: .manual
        )
    }

    private func maint(
        title: String = "Impeller service",
        parts: [String]? = ["71022 863786a1"],
        detail: String = "raw water pump impeller",
        taskCode: String? = "IMP-RAW",
        systemID: UUID? = system
    ) -> MaintenanceItem {
        MaintenanceItem(
            vesselId: vessel, systemId: systemID, title: title,
            detail: detail, taskCode: taskCode, partNumbers: parts,
            intervalMonths: 12, basis: .manual, state: .confirmed
        )
    }

    // MARK: part-number normalisation + Jaccard math

    @Test("part numbers compare case/punctuation-insensitively")
    func partNormalisation() {
        #expect(Matcher.normalizePartNumber("710-22-863786A1")
                == Matcher.normalizePartNumber(" 710_22 863786a1 "))
    }

    @Test("description similarity is token Jaccard")
    func jaccard() {
        let a = Matcher.tokenSet("engine oil and filter change")
        #expect(Matcher.jaccard(a, a) == 1.0)
        #expect(Matcher.jaccard(a, Matcher.tokenSet("zinc anode genset")) == 0.0)
        #expect(Matcher.jaccard(a, []) == 0.0)  // no free credit
        let b = Matcher.tokenSet("engine oil and filter lube")
        #expect(abs(Matcher.jaccard(a, b) - 4.0 / 6.0) < 1e-12)
    }

    // MARK: thresholds

    @Test("part-number equality scores 1.0 (method partNumber)")
    func partNumberScore() {
        let match = Matcher.score(work: workItem(), maintenance: maint())
        #expect(match?.score == 1.0)
        #expect(match?.method == .partNumber)
        #expect(match?.confirmed == false)  // scoring never confirms
    }

    @Test("taxonomy score = 0.6 + 0.3×Jaccard; ≥0.75 cards, below does not")
    func taxonomyThreshold() throws {
        // score = 0.6 + 0.3 × J. J = 7/15 ⇒ exactly 0.74 ⇒ NO card;
        // J = 3/6 ⇒ exactly 0.75 ⇒ card (threshold inclusive).
        let shared = (1...7).map { "tok\($0)" }.joined(separator: " ")
        let lowWork = workItem(part: nil, description: "\(shared) a1 a2 a3 a4")
        let lowItem = maint(title: "", parts: nil, detail: "\(shared) b1 b2 b3 b4")
        let low = try #require(Matcher.score(work: lowWork, maintenance: lowItem))
        #expect(low.method == .taxonomy)
        #expect(abs(low.score - 0.74) < 1e-9)
        #expect(Matcher.suggest(work: lowWork, item: lowItem) == nil)

        let hiWork = workItem(part: nil, description: "aa bb cc")
        let hiItem = maint(title: "", parts: nil, detail: "aa bb cc dd ee ff")
        let hi = try #require(Matcher.score(work: hiWork, maintenance: hiItem))
        #expect(abs(hi.score - 0.75) < 1e-12)
        let card = try #require(Matcher.suggest(work: hiWork, item: hiItem))
        #expect(card.method == .taxonomy)
        #expect(card.storedMatch().confirmed == false)
    }

    @Test("different task or system without part ⇒ no relationship")
    func taxonomyNeedsBothTaskAndSystem() {
        let shared = (1...7).map { "tok\($0)" }.joined(separator: " ")
        // Different task_code.
        #expect(Matcher.score(
            work: workItem(part: nil, description: shared),
            maintenance: maint(title: "", parts: nil, detail: shared, taskCode: "OTHER")
        ) == nil)
        // Different system.
        #expect(Matcher.score(
            work: workItem(part: nil, description: shared, systemID: other),
            maintenance: maint(title: "", parts: nil, detail: shared)
        ) == nil)
    }

    // MARK: auto-confirm: exact 3-of-3 ONLY

    @Test("exact part + system + task auto-confirms")
    func autoConfirmThreeOfThree() throws {
        #expect(Matcher.autoConfirmable(work: workItem(), item: maint()))
        let confirmed = try #require(Matcher.autoConfirm(work: workItem(), item: maint()))
        let row = confirmed.confirmedWorkMatch
        #expect(row.confirmed == true)
        #expect(row.method == .partNumber)
        #expect(row.score == 1.0)
        // And the suggestion copy says why.
        #expect(Matcher.suggest(work: workItem(), item: maint())?.why
                == "Same part number, system and task")
    }

    @Test("2-of-3 part+system (task differs) ⇒ suggestion, never confirmed")
    func twoOfThreeTaskMissing() throws {
        let w = workItem()
        let m = maint(title: "", taskCode: "GEN-SVC")
        #expect(!Matcher.autoConfirmable(work: w, item: m))
        #expect(Matcher.autoConfirm(work: w, item: m) == nil)
        let s = try #require(Matcher.suggest(work: w, item: m))
        #expect(s.storedMatch().confirmed == false)
        #expect(s.why == "Same part number — please confirm it's the same job")
    }

    @Test("2-of-3 part+task (system differs) ⇒ suggestion, never confirmed")
    func twoOfThreeSystemMissing() {
        let w = workItem(systemID: other)
        let m = maint()
        #expect(!Matcher.autoConfirmable(work: w, item: m))
        #expect(Matcher.autoConfirm(work: w, item: m) == nil)
        // No same-system either ⇒ part still scores, system credit absent.
        #expect(Matcher.suggest(work: w, item: m)?.storedMatch().confirmed == false)
    }

    @Test("2-of-3 system+task (no part) ⇒ suggestion only")
    func twoOfThreePartMissing() {
        let w = workItem(part: nil)
        let m = maint()
        #expect(!Matcher.autoConfirmable(work: w, item: m))
        #expect(Matcher.autoConfirm(work: w, item: m) == nil)
        let s = Matcher.suggest(work: w, item: m)   // J: {replaced,raw,water,pump,impeller} vs {raw,water,pump,impeller} = 4/5
        #expect(s?.method == .taxonomy)
        #expect(s?.storedMatch().confirmed == false)
    }

    @Test("different vessel never pairs")
    func vesselGate() {
        let w = workItem(vesselID: UUID())
        #expect(Matcher.score(work: w, maintenance: maint()) == nil)
        #expect(Matcher.suggest(work: w, item: maint()) == nil)
        #expect(Matcher.autoConfirm(work: w, item: maint()) == nil)
    }

    // MARK: the doors: userConfirm / recordedDone are the only confirmed rows besides autoConfirm

    @Test("userConfirm and recordedDone are tap-doors that confirm")
    func tapDoors() throws {
        let suggestion = try #require(Matcher.suggest(work: workItem(), item: maint()))
        let tapped = Matcher.userConfirm(suggestion).confirmedWorkMatch
        #expect(tapped.confirmed == true)
        #expect(tapped.method == suggestion.method)
        let done = Matcher.recordedDone(maintenanceItemID: suggestion.maintenanceItemId,
                                        workItemID: suggestion.workItemId).confirmedWorkMatch
        #expect(done.confirmed == true)
        #expect(done.method == .user)
        // Stored-as-is suggestion stays unconfirmed — Scheduler ignores it
        // (SchedulerGoldenTests 12 proves the behavioural half).
        #expect(suggestion.storedMatch().confirmed == false)
    }

    @Test("model-assist verdict schema cannot express confirmation")
    func modelVerdictDecodesToSuggestion() throws {
        // The model-assist schema is [{workItemId, maintenanceItemId,
        // match, why}] — there is NO `confirmed` field anywhere, and the
        // pipeline type it can build is MatchSuggestion (whose storedMatch()
        // hard-codes confirmed:false; the ConfirmedMatch init is internal).
        struct Verdict: Decodable { var workItemId: UUID; var maintenanceItemId: UUID; var match: Double; var why: String? }
        let json = Data("""
        [{"workItemId":"\(UUID().uuidString)","maintenanceItemId":"\(UUID().uuidString)","match":1.0,"why":"same impeller job"}]
        """.utf8)
        let v = try JSONDecoder().decode([Verdict].self, from: json).first!
        let s = MatchSuggestion(
            maintenanceItemId: v.maintenanceItemId, workItemId: v.workItemId,
            method: .model, score: v.match, why: v.why
        )
        #expect(s.storedMatch().confirmed == false)  // even a 1.0 model verdict
        #expect(s.method == .model)
    }

    // MARK: SchemaV8 — multi-system work rows

    @Test("multi-system row: BOTH engines' schedules auto-confirm (clubbed oil change credits both)")
    func multiSystemCreditsBothEngines() throws {
        // One invoice line covering both engines: primary Port, extra
        // Starboard. Two confirmed-off-the-same-row parts + same task.
        let portItem = maint(title: "Oil change — Port", systemID: system)
        let stbdItem = maint(title: "Oil change — Starboard", systemID: other)
        let both = WorkItem(
            vesselId: vessel, systemId: system, additionalSystemIds: [other],
            performedOn: Date(timeIntervalSince1970: 1_800_000_000),
            description: "changed oil and filter on both engines",
            partNumber: "710-22-863786A1", taskCode: "IMP-RAW",
            state: .confirmed, source: .extraction
        )
        // The three-of-three door fires for EACH associated system…
        #expect(Matcher.autoConfirmable(work: both, item: portItem))
        #expect(Matcher.autoConfirmable(work: both, item: stbdItem))
        let portConfirmed = try #require(Matcher.autoConfirm(work: both, item: portItem))
        let stbdConfirmed = try #require(Matcher.autoConfirm(work: both, item: stbdItem))
        #expect(portConfirmed.confirmedWorkMatch.confirmed)
        #expect(stbdConfirmed.confirmedWorkMatch.confirmed)
        // …and the taxonomy suggestion path widens the same way.
        let taxonomyWork = workItem(part: nil, systemID: system)
        let tagged = WorkItem(
            id: taxonomyWork.id, vesselId: vessel, systemId: system,
            additionalSystemIds: [other], performedOn: taxonomyWork.performedOn,
            description: taxonomyWork.description, partNumber: nil,
            taskCode: taxonomyWork.taskCode, state: .confirmed, source: .manual
        )
        #expect(Matcher.suggest(work: tagged, item: maint(systemID: system)) != nil)
        #expect(Matcher.suggest(work: tagged, item: maint(systemID: other)) != nil)
        // A system the row is NOT tagged to still gets nothing.
        let third = UUID()
        #expect(Matcher.autoConfirmable(work: both, item: maint(systemID: third)) == false)
        #expect(Matcher.suggest(work: tagged, item: maint(systemID: third)) == nil)
    }

    @Test("single-system rows keep the exact pre-v8 answers (widening is the ONLY change)")
    func singleSystemBehaviourUnchanged() {
        // Primary-only match: yes. A row with NO system never shares
        // one (even when the item has none — pre-v8 rule preserved).
        #expect(Matcher.sharesSystem(work: workItem(), item: maint()))
        #expect(Matcher.sharesSystem(work: workItem(systemID: nil), item: maint()) == false)
        #expect(Matcher.sharesSystem(work: workItem(systemID: nil), item: maint(systemID: nil)) == false)
        #expect(Matcher.sharesSystem(work: workItem(), item: maint(systemID: other)) == false)
        #expect(Matcher.sharesSystem(work: workItem(), item: maint(systemID: nil)) == false)
    }
}
