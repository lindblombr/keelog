import Foundation
import KeelogAI
import KeelogDomain
import KeelogPipelines
import KeelogPersistence

// WI-012 manual-learning eval (docs/04 §5.2 + card): the manual fixture,
// its gold, and a StubProvider recording live under
// `Eval/Fixtures/manuals/` (layout mirrors invoices — discovery is data,
// zero code changes when a second manual lands). `ManualScorer` consumes
// the draft list the REAL `manualLearn` job leaves on the board after a
// headless replay.

/// One manual fixture = gold annotation + document + replay recording.
public struct ManualFixture: Sendable, Equatable {
    public var gold: ManualGold
    public var documentURL: URL
    public var recordingURL: URL

    public init(gold: ManualGold, documentURL: URL, recordingURL: URL) {
        self.gold = gold; self.documentURL = documentURL; self.recordingURL = recordingURL
    }

    public var name: String { gold.fixture }
}

public enum ManualFixtureLoader {
    /// Discover `gold/*.gold.json` under the manuals directory, pairing
    /// each with its document and recording. Missing pieces are hard
    /// configuration errors (a silently skipped fixture would fake a
    /// green manual gate).
    public static func loadManualFixtures(
        from manuals: URL,
        requireRecording: Bool,
        filter: String? = nil
    ) throws -> [ManualFixture] {
        let gold = EvalLayout.goldDir(invoices: manuals)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: gold.path) else {
            throw EvalFixtureError.noGoldFiles(dir: gold.path)
        }
        let names = entries.filter { $0.hasSuffix(".gold.json") }.sorted()
        guard !names.isEmpty else { throw EvalFixtureError.noGoldFiles(dir: gold.path) }
        var result: [ManualFixture] = []
        for entry in names {
            let url = gold.appendingPathComponent(entry)
            let annotation: ManualGold
            do {
                annotation = try ManualGold.load(from: url)
            } catch {
                throw EvalFixtureError.unreadable(path: url.path, reason: "\(error)")
            }
            if let filter, !annotation.fixture.contains(filter) { continue }
            let doc = manuals.appendingPathComponent(annotation.document)
            guard fm.fileExists(atPath: doc.path) else {
                throw EvalFixtureError.missingDocument(fixture: annotation.fixture, path: doc.path)
            }
            let rec = EvalLayout.recording(for: annotation.document, in: manuals)
            if requireRecording, !fm.fileExists(atPath: rec.path) {
                throw EvalFixtureError.missingRecording(fixture: annotation.fixture, path: rec.path)
            }
            result.append(ManualFixture(gold: annotation, documentURL: doc, recordingURL: rec))
        }
        return result
    }
}

/// The seed the manual recordings were generated against AND the seed the
/// replay harness runs — one source so the two can never drift silently
/// (drift ⇒ StubProvider's "no fixture for this request" error, never a
/// half-matched answer).
public enum ManualEvalSeed {
    public static let vesselName = "2007 Sea Ray 280"
    /// One system per kind the gold references (plus the two the fixture
    /// chapters mention) — `SystemMatcher` resolves the gold's plain
    /// kind words ("engine", "drivetrain") through these names.
    public static let systems: [(SystemNode.SystemKind, String)] = [
        (.engine, "Engine"), (.genset, "Generator"), (.drivetrain, "Drivetrain"),
        (.electrical, "Ship's electrical"), (.hull, "Hull"), (.safety, "Safety"),
    ]

    @discardableResult
    public static func seed(
        vessels: VesselRepo, systems systemsRepo: SystemRepo
    ) async throws -> (Vessel, [SystemNode]) {
        let vessel = try await vessels.insert(Vessel(name: vesselName))
        var nodes: [SystemNode] = []
        var sort = 0
        for (kind, name) in systems {
            nodes.append(try await systemsRepo.insert(
                SystemNode(vesselId: vessel.id, kind: kind, name: name, sort: sort)
            ))
            sort += 10
        }
        return (vessel, nodes)
    }
}

/// What one manual replay produced (scoring input).
public struct ManualExtracted: Sendable, Equatable {
    public var fixture: String
    public var documentStatus: String
    public var proposed: [ProposedSchedule]
    public var pageTexts: [Int: String]
    /// Rows the pipeline left in a confirmed state — must be 0 (L3).
    public var confirmedRows: Int
    public var drafted: Int
    public var partsIndexed: Int
    public var failureMessage: String?

    public init(
        fixture: String, documentStatus: String, proposed: [ProposedSchedule],
        pageTexts: [Int: String], confirmedRows: Int, drafted: Int,
        partsIndexed: Int, failureMessage: String?
    ) {
        self.fixture = fixture; self.documentStatus = documentStatus
        self.proposed = proposed; self.pageTexts = pageTexts
        self.confirmedRows = confirmedRows; self.drafted = drafted
        self.partsIndexed = partsIndexed; self.failureMessage = failureMessage
    }
}

public enum ManualEvalHarness {
    /// Runs one manual fixture headless: real SQLDB :memory:, real repos,
    /// real `ImportPipeline.ingest` + `JobQueue` + the `manualLearn`
    /// handler against the WI-012 StubProvider recording — the same
    /// composition the app wires (WI-007 order: register BEFORE resumeAll).
    public static func runManualFixture(
        _ fixture: ManualFixture,
        source: EvalProviderSource,
        usageCounter: UsageRecorder?,
        webLookup: Bool = false,
        idleTimeout: TimeInterval = 300
    ) async throws -> ManualExtracted {
        let db = try SQLDB.openMemory()
        try await db.migrate()
        let documents = DocumentRepo(db: db)
        let vessels = VesselRepo(db: db)
        let systemsRepo = SystemRepo(db: db)
        let settings = SettingsRepo(db: db)
        let jobs = JobRepo(db: db)
        let maintenance = MaintenanceRepo(db: db)
        let parts = PartsRepo(db: db)
        let chunks = LearnedChunkRepo(db: db)
        let (vessel, _) = try await ManualEvalSeed.seed(vessels: vessels, systems: systemsRepo)

        let storeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("keelog-eval-manual-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let store = DocumentStore(root: storeRoot)

        let queue = JobQueue(
            jobRepo: jobs, documents: documents,
            progressDebounceNanoseconds: 20_000_000,
            nowProvider: { EvalHarness.fixedNow }
        )
        let intake = ImportPipeline(
            store: store, documents: documents, vessels: vessels, systems: systemsRepo,
            settings: settings, queue: queue, nowProvider: { EvalHarness.fixedNow }
        )

        let provider: @Sendable () async -> ManualLearningPipeline.ProviderPlan?
        switch source {
        case .replay(let recording):
            let url = recording
            let counter = usageCounter
            provider = {
                guard let stub = try? StubProvider(fixtureFile: url) else { return nil }
                return .init(client: ManualEvalHarness.counting(stub, counter: counter),
                             capabilities: Capabilities())
            }
        case .live(let client, let capabilities, let visionModel):
            provider = {
                .init(client: ManualEvalHarness.counting(client, counter: usageCounter),
                      capabilities: capabilities, visionModel: visionModel)
            }
        }

        let learner = ManualLearningPipeline(
            deps: .init(store: store, documents: documents, systems: systemsRepo,
                        vessels: vessels, maintenance: maintenance, parts: parts,
                        chunks: chunks, queue: queue),
            provider: provider,
            nowProvider: { EvalHarness.fixedNow }
        )
        // WI-007 contract: register BEFORE resumeAll.
        await queue.register(kind: .manualLearn, handler: ManualLearning.jobHandler(learner))
        _ = try await queue.resumeAll()

        let outcomes = await intake.ingest(
            urls: [fixture.documentURL], via: .drop,
            policy: .manual(vessel: .existing(vessel.id))
        )
        guard case let .imported(documentId, _, _) = outcomes[0] else {
            throw EvalHarness.RunError("intake refused \(fixture.name): \(outcomes[0])")
        }
        let payload = ManualLearningPipeline.Payload(documentId: documentId, webLookup: webLookup)
        let learnJob = try await queue.enqueue(
            kind: .manualLearn, payload: try payload.encoded(),
            vesselId: vessel.id, documentId: documentId
        )

        var failureMessage: String?
        do {
            try await queue.waitForIdle(timeout: idleTimeout)
        } catch {
            failureMessage = "queue did not idle within \(idleTimeout)s"
        }

        guard let document = try await documents.fetch(id: documentId) else {
            throw EvalHarness.RunError("document row vanished for \(fixture.name)")
        }
        if failureMessage == nil, let job = try await jobs.fetch(id: learnJob.id) {
            failureMessage = job.error
        }

        var pageTexts: [Int: String] = [:]
        for page in DocReading.read(fileURL: fixture.documentURL, mime: "application/pdf").pages {
            pageTexts[page.pageNumber] = page.text
        }

        let allSystems = try await systemsRepo.list(vesselID: vessel.id)
        let systemByID = Dictionary(uniqueKeysWithValues: allSystems.map { ($0.id, $0) })
        let items = try await maintenance.list(vesselID: vessel.id, state: nil, enabledOnly: false)
            .filter { $0.basis == .manual && $0.provenance?.documentId == documentId }
        let proposed = items.map { item -> ProposedSchedule in
            // Hours wins when the manual gave both ("100 h or annually" —
            // the primary bound; matches IntervalNormalization's rule).
            let interval: ProposedSchedule.Interval?
            if let hours = item.intervalHours {
                interval = .init(kind: "hours", value: hours)
            } else if let months = item.intervalMonths {
                interval = .init(kind: "months", value: Double(months))
            } else {
                interval = nil
            }
            return ProposedSchedule(
                title: item.title,
                system: item.systemId.flatMap { systemByID[$0] }?.kind.rawValue,
                interval: interval,
                page: item.provenance?.page,
                quote: item.provenance?.quote
            )
        }
        return ManualExtracted(
            fixture: fixture.name,
            documentStatus: document.status.rawValue,
            proposed: proposed.sorted { $0.title < $1.title },
            pageTexts: pageTexts,
            confirmedRows: items.filter { $0.state == .confirmed }.count,
            drafted: items.count,
            partsIndexed: try await parts.list(vesselID: vessel.id).count,
            failureMessage: failureMessage
        )
    }

    /// Token tally wrapper (same accounting the invoice harness uses; the
    /// private `UsageCounting` there is not shared across types).
    static func counting(_ inner: any ProviderClient, counter: UsageRecorder?) -> any ProviderClient {
        ManualCounting(inner: inner, counter: counter)
    }
}

private struct ManualCounting: ProviderClient {
    var inner: any ProviderClient
    var counter: UsageRecorder?

    func chat(_ req: ChatRequest) async throws -> ChatResponse {
        let response = try await inner.chat(req)
        await counter?.add(response.usage)
        return response
    }

    func listModels() async throws -> [ModelInfo] { try await inner.listModels() }
    func probe() async throws -> Capabilities { try await inner.probe() }
}

// MARK: - Report + gates (ticket 3: §5.2 gates as constants, wired runner)

/// One manual document's scored replay row (report JSON).
public struct ManualDocMetrics: Sendable, Codable, Equatable {
    public var fixture: String
    public var recall: Double
    public var precision: Double
    public var intervalFieldAccuracy: Double
    public var intervalValueAccuracy: Double
    public var provenanceValidity: Double
    public var provenanceViolations: [String]
    public var missing: [String]
    public var spurious: [String]
    public var fabricatedIntervalOnNoIntervalItem: [String]
    public var drafted: Int
    public var confirmedRows: Int
    public var failure: String?
    public var passed: Bool

    public init(fixture: String, score: ManualScore, drafted: Int, confirmedRows: Int,
                failure: String?) {
        self.fixture = fixture
        self.recall = score.recall; self.precision = score.precision
        self.intervalFieldAccuracy = score.intervalFieldAccuracy
        self.intervalValueAccuracy = score.intervalValueAccuracy
        self.provenanceValidity = score.provenanceValidity
        self.provenanceViolations = score.provenanceViolations
        self.missing = score.missing; self.spurious = score.spurious
        self.fabricatedIntervalOnNoIntervalItem = score.fabricatedIntervalOnNoIntervalItem
        self.drafted = drafted; self.confirmedRows = confirmedRows
        self.failure = failure
        self.passed = score.passed && failure == nil && confirmedRows == 0
    }

    /// A harness-level refusal (no score at all) is still a visible row.
    public init(fixture: String, failure: String) {
        self.fixture = fixture
        self.recall = 0; self.precision = 0
        self.intervalFieldAccuracy = 0; self.intervalValueAccuracy = 0
        self.provenanceValidity = 0
        self.provenanceViolations = []; self.missing = []; self.spurious = []
        self.fabricatedIntervalOnNoIntervalItem = []
        self.drafted = 0; self.confirmedRows = 0
        self.failure = failure; self.passed = false
    }
}

/// Macro aggregation + §5.2 gate rows for the manual axis. Thresholds are
/// the constants on ``ManualScorer`` (docs/04 §5.2) — one source of truth,
/// never a copy of the numbers.
public enum ManualSuite {
    public static func macroRecall(_ docs: [ManualDocMetrics]) -> Double {
        docs.isEmpty ? 0 : docs.reduce(0) { $0 + $1.recall } / Double(docs.count)
    }

    public static func gates(_ docs: [ManualDocMetrics]) -> [GateResult] {
        guard !docs.isEmpty else {
            return [GateResult(name: "manual_replay", threshold: -1, value: -1, pass: true,
                               note: "no manual fixtures loaded (filter?)")]
        }
        var results: [GateResult] = []
        func check(_ name: String, _ threshold: Double, _ value: Double, _ note: String) {
            results.append(GateResult(name: name, threshold: threshold, value: value,
                                      pass: value >= threshold - 1e-9, note: note))
        }
        check("manual_recall", ManualScorer.recallMin, macroRecall(docs), "macro-avg per manual §5.2")
        check("manual_precision", ManualScorer.precisionMin,
              docs.reduce(0) { $0 + $1.precision } / Double(docs.count), "macro-avg per manual §5.2")
        check("manual_interval_value_acc", ManualScorer.intervalAccuracyMin,
              docs.reduce(0) { $0 + $1.intervalValueAccuracy } / Double(docs.count),
              "trigger kind+value among matches §5.2")
        check("manual_provenance_validity", 1.0,
              docs.reduce(0) { $0 + $1.provenanceValidity } / Double(docs.count),
              "quote-on-page hard 100% §5.2")
        let fabricated = docs.reduce(0) { $0 + $1.fabricatedIntervalOnNoIntervalItem.count }
        results.append(GateResult(name: "manual_fabricated_intervals", threshold: 0,
                                  value: Double(fabricated), pass: fabricated == 0,
                                  note: "interval invented on an interval-less statement"))
        let confirmed = docs.reduce(0) { $0 + $1.confirmedRows }
        results.append(GateResult(name: "manual_auto_confirmed", threshold: 0,
                                  value: Double(confirmed), pass: confirmed == 0,
                                  note: "L3 — nothing confirms without a tap"))
        let failures = docs.reduce(0) { $0 + ($1.failure == nil ? 0 : 1) }
        results.append(GateResult(name: "manual_hard_failures", threshold: 0,
                                  value: Double(failures), pass: failures == 0,
                                  note: "replay is recorded-mode only — baseline 0"))
        return results
    }
}
