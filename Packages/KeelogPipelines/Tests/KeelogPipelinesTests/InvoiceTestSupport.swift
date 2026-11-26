import Foundation
import KeelogAI
import KeelogDomain
import KeelogPersistence
import Testing

@testable import KeelogPipelines

/// Harness for the WI-008 extraction tests: the WI-007 intake harness plus
/// the invoice-side repos, a StubProvider replaying the on-disk recordings
/// under `Eval/Fixtures/invoices/stub_recordings/`, and the registered
/// `invoiceExtract` handler. Zero network: every provider byte comes from
/// the recordings (docs/04 §2 CI policy).

enum InvoiceFixtures {
    /// Repo-root `Eval/Fixtures/invoices` resolved from this file's path,
    /// so `swift test` (cwd = package) and `xcodebuild` (cwd = derived data)
    /// both find it.
    static var dir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KeelogPipelinesTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // KeelogPipelines
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Eval/Fixtures/invoices", isDirectory: true)
    }

    static func file(_ name: String) -> URL { dir.appendingPathComponent(name) }

    static func stub(_ base: String) throws -> StubProvider {
        try StubProvider(fixtureFile: dir
            .appendingPathComponent("stub_recordings", isDirectory: true)
            .appendingPathComponent("\(base).stub.json"))
    }
}

/// Controllable cost-guard approval + ask log (FR-11 test seam).
final class GuardBox: @unchecked Sendable {
    private let lock = NSLock()
    private var approves: Bool
    private(set) var asks: [(pages: Int, mode: InvoiceExtractionPipeline.ExtractionMode)] = []

    init(approves: Bool) { self.approves = approves }

    func decide(pages: Int, mode: InvoiceExtractionPipeline.ExtractionMode) -> Bool {
        lock.lock(); defer { lock.unlock() }
        asks.append((pages, mode))
        return approves
    }
}

/// StubProvider wrapper that hands out a FRESH replay instance per job run
/// (so multi-run tests see the full recording each time) while counting
/// every call and request across runs.
actor ReplayingProvider: ProviderClient {
    private let make: @Sendable () throws -> StubProvider
    private var current: StubProvider?
    private(set) var requests: [ChatRequest] = []
    private(set) var totalCalls = 0

    init(_ make: @escaping @Sendable () throws -> StubProvider) { self.make = make }

    /// Called by the pipeline's `provider()` closure once per job run.
    func beginRun() throws { current = try make() }

    func chat(_ req: ChatRequest) async throws -> ChatResponse {
        if current == nil { current = try make() }
        totalCalls += 1
        requests.append(req)
        return try await current!.chat(req)
    }

    func listModels() async throws -> [ModelInfo] { try await current!.listModels() }
    func probe() async throws -> Capabilities { try await current!.probe() }

    func callCount() -> Int { totalCalls }
    func chatCalls() -> [ChatRequest] { requests }
}

struct ExtractHarness {
    let intake: IntakeHarness
    let invoices: InvoiceRepo
    let workItems: WorkItemRepo
    let hours: HourRepo
    let taskCodes: TaskCodeRepo
    let vessel: Vessel
    /// Port engine / Starboard engine / Generator / Hull / Ship's electrical
    var systems: [String: SystemNode]
    let stub: ReplayingProvider
    let guardBox: GuardBox?
}

struct ExtractResult {
    var document: VesselDocument?
    var job: JobRecord?
    var outcome: ImportOutcome
}

/// Build the full-stack harness. `base` names both the fixture PDF/PNG
/// (`<base>.pdf`) and its replay recording, unless explicit overrides given.
func makeExtractHarness(
    base: String,
    capabilities: Capabilities = Capabilities(),
    fixtures inlineFixtures: [StubProvider.FixtureExchange]? = nil,
    costGuardThreshold: Int? = nil,
    guardApproves: Bool = true,
    now: Date = isoDate("2026-09-01T10:00:00Z")
) async throws -> ExtractHarness {
    let h = try await makeIntakeHarness(now: now)
    let invoices = InvoiceRepo(db: h.db)
    let workItems = WorkItemRepo(db: h.db)
    let hours = HourRepo(db: h.db)
    let taskCodes = TaskCodeRepo(db: h.db)
    try await taskCodes.seedBuiltinTaxonomy()
    let vessel = try await seedVessel(h, name: "2007 Sea Ray 280")

    func add(_ key: String, _ kind: SystemNode.SystemKind, _ name: String, _ sort: Int) async throws -> SystemNode {
        try await h.systems.insert(SystemNode(vesselId: vessel.id, kind: kind, name: name, sort: sort))
    }
    var systems: [String: SystemNode] = [:]
    systems["port"] = try await add("port", .engine, "Port engine", 10)
    systems["stbd"] = try await add("stbd", .engine, "Starboard engine", 20)
    systems["genset"] = try await add("genset", .genset, "Generator", 30)
    systems["hull"] = try await add("hull", .hull, "Hull", 40)
    systems["electrical"] = try await add("electrical", .electrical, "Ship's electrical", 50)

    let stub = ReplayingProvider {
        if let inlineFixtures { StubProvider(fixtures: inlineFixtures) }
        else { try InvoiceFixtures.stub(base) }
    }
    let box = costGuardThreshold.map { _ in GuardBox(approves: guardApproves) }
    let extractor = InvoiceExtractionPipeline(
        deps: .init(
            store: h.store, documents: h.documents, invoices: invoices, workItems: workItems,
            hours: hours, taskCodes: taskCodes, systems: h.systems, vessels: h.vessels
        ),
        provider: {
            try? await stub.beginRun()
            return .init(client: stub, capabilities: capabilities, visionModel: "helper-vision-mini")
        },
        costGuard: costGuardThreshold.map { threshold in
            InvoiceExtractionPipeline.CostGuard(pageThreshold: threshold) { pages, mode in
                box?.decide(pages: pages, mode: mode) ?? true
            }
        },
        nowProvider: { h.clock.now }
    )
    // Contract order (WI-007 note): register BEFORE resumeAll.
    await h.queue.register(kind: .invoiceExtract, handler: InvoiceExtraction.jobHandler(extractor))
    _ = try await h.queue.resumeAll()
    return ExtractHarness(
        intake: h, invoices: invoices, workItems: workItems, hours: hours, taskCodes: taskCodes,
        vessel: vessel, systems: systems, stub: stub, guardBox: box
    )
}

/// Stage a copy of the fixture (optionally mutated so its SHA differs from
/// an earlier import — the dedupe-after-confirm scenario), ingest through
/// ImportPipeline, and wait for the queue to drain.
@discardableResult
func runExtract(
    _ ex: ExtractHarness,
    fixture fileName: String,
    mutateContents: ((Data) -> Data)? = nil
) async throws -> ExtractResult {
    let stagedDir = try makeTempDir(tag: "extract")
    let staged = stagedDir.appendingPathComponent(fileName)
    let data = try Data(contentsOf: InvoiceFixtures.file(fileName))
    try (mutateContents?(data) ?? data).write(to: staged)
    let outcomes = await ex.intake.pipeline.ingest(
        urls: [staged], via: .drop, policy: .invoice(vessel: .existing(ex.vessel.id))
    )
    let outcome = outcomes[0]
    guard case let .imported(documentId, jobId, _) = outcome else {
        return ExtractResult(document: nil, job: nil, outcome: outcome)
    }
    try await ex.intake.queue.waitForIdle(timeout: 120)
    let document = try await ex.intake.documents.fetch(id: documentId)
    var job: JobRecord?
    if let jobId { job = try await ex.intake.jobs.fetch(id: jobId) }
    return ExtractResult(document: document, job: job, outcome: outcome)
}

/// What the Review sheet does on "Accept all": every `needsReview` row goes
/// through the Lifecycle guard, then the repo write. Draft rows for
/// estimates/deposits are deliberately NOT acceptable here (L2).
func acceptAllNeedsReview(_ ex: ExtractHarness, documentID: UUID) async throws -> Int {
    let items = try await ex.workItems.list(documentID: documentID)
    var accepted = 0
    for item in items where item.state == .needsReview {
        guard Lifecycle.canTransition(item.state, to: .confirmed) else { continue }
        var updated = item
        updated.state = .confirmed
        updated.updatedAt = ex.intake.clock.now
        if try await ex.workItems.update(updated) { accepted += 1 }
    }
    return accepted
}

/// The raw_extraction envelope of a finished run.
func envelope(of document: VesselDocument) throws -> RawExtractionEnvelope {
    guard let raw = document.rawExtraction, let parsed = RawExtractionEnvelope.decode(raw) else {
        Issue.record("raw_extraction missing or not a RawExtractionEnvelope")
        throw StubError.fail("no envelope")
    }
    return parsed
}

/// One-shot pretty JSON of a draft work item — the card's verification
/// artifact lands in the test stdout.
func dumpWorkItemJSON(_ item: WorkItem) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let text = String(decoding: try encoder.encode(item), as: UTF8.self)
    // stderr survives Swift Testing's stdout capture so the artifact is
    // greppable from a green run (card verification requirement).
    FileHandle.standardError.write("WI-008 draft-row JSON:\n\(text)\n".data(using: .utf8)!)
    // Also drop a copy on disk: Swift Testing swallows stream output on
    // green runs, and the card demands the artifact be inspectable.
    try? text.write(toFile: NSTemporaryDirectory() + "wi008_draft_row.json",
                    atomically: true, encoding: .utf8)
}

enum StubError: Error { case fail(String) }

/// Every hour row for the harness vessel (HourRepo exposes per-system
/// timelines, so the test fans out).
func allHourRows(_ ex: ExtractHarness) async throws -> [HourEntry] {
    var rows: [HourEntry] = []
    for system in ex.systems.values {
        rows += try await ex.hours.timeline(vesselID: ex.vessel.id, systemID: system.id)
    }
    return rows
}

/// Handy exchange builder for inline (non-file) stub scripts.
func exchange(match schemaName: String, _ text: String, finish: FinishReason = .stop)
    -> StubProvider.FixtureExchange {
    StubProvider.FixtureExchange(
        requestHash: nil,
        requestMatch: [schemaName],
        response: StubProvider.StubResponse(
            text: text, json: nil, finishReason: finish,
            usage: KeelogAI.TokenUsage(inputTokens: 100, outputTokens: 80)
        )
    )
}

func coastalHeaderExchange() throws -> StubProvider.FixtureExchange {
    let url = InvoiceFixtures.dir
        .appendingPathComponent("stub_recordings/coastal_wave_9282.stub.json")
    let exchanges = try JSONDecoder().decode(
        [StubProvider.FixtureExchange].self, from: Data(contentsOf: url))
    return exchanges[0]
}
