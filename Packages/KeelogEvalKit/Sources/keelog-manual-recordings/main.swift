import Foundation
import KeelogAI
import KeelogDomain
import KeelogEvalKit
import KeelogPipelines
import KeelogPersistence

/// Generates the WI-012 manual-learning StubProvider recording for the
/// manuals fixture (`Eval/Fixtures/manuals/`), exactly mirroring what the
/// real pipeline sends: same seed (`ManualEvalSeed`), same `DocReading`
/// text, same `ManualLearningPipeline.chunkRequest`, keyed by
/// `StubProvider.requestHash` so ANY prompt/schema/page-text drift is a
/// loud "no fixture for this request" error (contract note, WI-008 — the
/// recordings never carry model output the pipeline didn't ask for).
///
///   swift run --package-path Packages/KeelogEvalKit keelog-manual-recordings
///
/// The gold statements decide the answers (docs/04 §5.2: gold is ground
/// truth); the fixture's TOC decides the chunking through the pipeline's
/// own `chunkPlan`. Zero network, zero key. Dev tooling, never shipped.

let root = EvalLayout.repoRoot()
let manuals = EvalLayout.manualsDir(root: root)
let fixtures = try ManualFixtureLoader.loadManualFixtures(
    from: manuals, requireRecording: false
)

struct WireInterval: Encodable { let months: Int?; let hours: Double?; let calendarMonth: Int? }
struct WireStatement: Encodable {
    let title: String
    let system: String
    let interval: WireInterval?
    let quote: String
    let page: Int?
}
struct WireEnvelope: Encodable { let maintenance: [WireStatement]; let parts: [String] }

func wireInterval(_ gold: ManualGold.Interval?) -> WireInterval? {
    guard let gold else { return nil }
    switch gold.kind {
    case "hours":
        return WireInterval(months: gold.monthsFallback.map(Int.init),
                            hours: gold.value, calendarMonth: nil)
    default: // "months"
        return WireInterval(months: Int(gold.value), hours: nil, calendarMonth: nil)
    }
}

var written: [String] = []
for fixture in fixtures {
    let db = try SQLDB.openMemory()
    try await db.migrate()
    let documents = DocumentRepo(db: db)
    let vessels = VesselRepo(db: db)
    let systemsRepo = SystemRepo(db: db)
    let (vessel, systems) = try await ManualEvalSeed.seed(vessels: vessels, systems: systemsRepo)

    // A pipeline instance just to reuse its request builder; nothing runs.
    let storeRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("keelog-manual-recordings-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: storeRoot) }
    let store = DocumentStore(root: storeRoot)
    let queue = JobQueue(jobRepo: JobRepo(db: db), documents: documents)
    let learner = ManualLearningPipeline(
        deps: .init(store: store, documents: documents, systems: systemsRepo,
                    vessels: vessels, maintenance: MaintenanceRepo(db: db),
                    parts: PartsRepo(db: db), chunks: LearnedChunkRepo(db: db), queue: queue),
        provider: { nil }
    )

    let document = try await documents.insert(VesselDocument(
        vesselId: vessel.id, kind: .manual, manualKind: .owner,
        filename: fixture.gold.document, mime: "application/pdf",
        sha256: String(repeating: "b", count: 64),
        storedPath: "bb/\(fixture.gold.document)",
        importedAt: EvalHarness.fixedNow, status: .queued
    ))
    let plan = ManualLearningPipeline.ProviderPlan(client: StubProvider(fixtures: []),
                                                   capabilities: Capabilities())
    let reading = DocReading.read(fileURL: fixture.documentURL, mime: "application/pdf")
    let chunks = ManualLearningPipeline.chunkPlan(pages: reading.pages)

    var exchanges: [StubProvider.FixtureExchange] = []
    for chunk in chunks {
        let text = ManualLearningPipeline.chunkText(reading.pages, plan: chunk)
        let request = learner.chunkRequest(
            chunk: chunk, text: text, mode: .textLayer, plan: plan,
            fileURL: fixture.documentURL, document: document,
            vesselName: vessel.name, systems: systems
        )
        let statements = fixture.gold.statements
            .filter { $0.page >= chunk.firstPage && $0.page <= chunk.lastPage }
            .map { st in
                WireStatement(title: st.title, system: st.system,
                              interval: wireInterval(st.interval),
                              quote: st.quote, page: st.page)
            }
        let envelope = WireEnvelope(maintenance: statements, parts: [])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let responseText = String(decoding: try encoder.encode(envelope), as: UTF8.self)
        exchanges.append(StubProvider.FixtureExchange(
            requestHash: StubProvider.requestHash(request),
            requestMatch: nil,
            response: .init(
                text: responseText, json: nil, finishReason: .stop,
                usage: TokenUsage(inputTokens: 900 + 40 * text.count / 100,
                                  outputTokens: 200 + 90 * statements.count)
            )
        ))
    }

    let outDir = EvalLayout.recordingsDir(invoices: manuals)
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let outURL = outDir.appendingPathComponent(
        (fixture.gold.document as NSString).deletingPathExtension + ".stub.json"
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(exchanges)
    try data.write(to: outURL)
    written.append("\(outURL.path) (\(exchanges.count) chunks, \(fixture.gold.statements.count) statements)")
}
for line in written { print("  wrote \(line)") }
print("done.")
