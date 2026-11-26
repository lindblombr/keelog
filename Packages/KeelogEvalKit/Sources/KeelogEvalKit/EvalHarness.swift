import Foundation
import KeelogAI
import KeelogDomain
import KeelogPipelines
import KeelogPersistence

/// Where a run's provider bytes come from. Replay = a FRESH
/// ``StubProvider`` per job run against the on-disk WI-008 recordings
/// (zero network, zero key — docs/04 §2 CI policy). Live = a real
/// transport client (OpenAI-wire) with probed capability flags.
public enum EvalProviderSource: Sendable {
    case replay(recording: URL)
    case live(any ProviderClient, Capabilities, visionModel: String?)
}

/// Recorded-token peek at a replay recording (used for the live cost
/// estimate: the recordings carry realistic per-call usage).
public enum RecordingUsage {
    public static func tokens(recording: URL) -> (input: Int, output: Int)? {
        struct Exchange: Codable {
            struct Response: Codable {
                struct Usage: Codable {
                    let inputTokens: Int?
                    let outputTokens: Int?
                }
                let usage: Usage?
            }
            let response: Response
        }
        guard let data = try? Data(contentsOf: recording),
              let exchanges = try? JSONDecoder().decode([Exchange].self, from: data)
        else { return nil }
        var input = 0
        var output = 0
        for exchange in exchanges {
            input += exchange.response.usage?.inputTokens ?? 0
            output += exchange.response.usage?.outputTokens ?? 0
        }
        return (input, output)
    }
}

/// Character heuristic used only when no recording exists (live-only
/// fixture): ~4 chars/token is the usual estimator for English text.
public enum TokenEstimate {
    public static var charsPerToken: Double { 4.0 }

    public static func estimateInput(documentURL: URL, mime: String) -> Int {
        let reading = DocReading.read(fileURL: documentURL, mime: mime)
        // Two calls (header + lines), each carries the instruction + text.
        return Int((Double(reading.promptText.count) * 2 / charsPerToken).rounded()) + 600
    }

    public static let defaultOutput = 1400
}

/// Runs ONE fixture through the REAL pipeline, headless: SQLDB :memory: +
/// migrations + real repos + StubProvider replay + JobQueue +
/// ImportPipeline.ingest + the WI-008 `invoiceExtract` handler — the same
/// composition the app's AppContainer performs (WI-008 contract notes),
/// with none of the App target.
public enum EvalHarness {
    public struct RunError: Error, CustomStringConvertible {
        public var message: String
        public init(_ message: String) { self.message = message }
        public var description: String { message }
    }

    /// Fixed clock keeps `importedAt`/draft timestamps deterministic.
    public static let fixedNow = Date(timeIntervalSince1970: 1_755_856_800) // 2026-08-22T02:00:00Z

    public static func runInvoiceFixture(
        _ fixture: InvoiceFixture,
        source: EvalProviderSource,
        usageCounter: UsageRecorder?,
        idleTimeout: TimeInterval = 180
    ) async throws -> ExtractedDoc {
        let db = try SQLDB.openMemory()
        try await db.migrate()
        let documents = DocumentRepo(db: db)
        let vessels = VesselRepo(db: db)
        let systemsRepo = SystemRepo(db: db)
        let settings = SettingsRepo(db: db)
        let jobs = JobRepo(db: db)
        let invoices = InvoiceRepo(db: db)
        let workItems = WorkItemRepo(db: db)
        let hours = HourRepo(db: db)
        let taskCodes = TaskCodeRepo(db: db)
        try await taskCodes.seedBuiltinTaxonomy()

        let vessel = try await vessels.insert(Vessel(name: "2007 Sea Ray 280"))
        // Full system set so every gold system kind resolves uniquely
        // (incl. `drivetrain` for the scanned cutlass-bearing line).
        let seeds: [(SystemNode.SystemKind, String)] = [
            (.engine, "Port engine"), (.engine, "Starboard engine"),
            (.genset, "Generator"), (.drivetrain, "Drivetrain"),
            (.hull, "Hull"), (.electrical, "Ship's electrical"),
            (.fuel, "Fuel"), (.steering, "Steering"),
            (.safety, "Safety"), (.other, "Other"),
        ]
        var sort = 0
        for (kind, name) in seeds {
            _ = try await systemsRepo.insert(
                SystemNode(vesselId: vessel.id, kind: kind, name: name, sort: sort)
            )
            sort += 10
        }

        let storeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("keelog-eval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let store = DocumentStore(root: storeRoot)

        let queue = JobQueue(
            jobRepo: jobs, documents: documents,
            progressDebounceNanoseconds: 20_000_000,
            nowProvider: { fixedNow }
        )
        let intake = ImportPipeline(
            store: store, documents: documents, vessels: vessels, systems: systemsRepo,
            settings: settings, queue: queue, nowProvider: { fixedNow }
        )

        let provider: @Sendable () async -> InvoiceExtractionPipeline.ProviderPlan?
        switch source {
        case .replay(let recording):
            let url = recording
            let counter = usageCounter
            provider = {
                guard let stub = try? StubProvider(fixtureFile: url) else { return nil }
                return .init(client: UsageCounting(stub, counter: counter),
                             capabilities: Capabilities())
            }
        case .live(let client, let capabilities, let visionModel):
            let counted = UsageCounting(client, counter: usageCounter)
            provider = { .init(client: counted, capabilities: capabilities, visionModel: visionModel) }
        }

        let extractor = InvoiceExtractionPipeline(
            deps: .init(store: store, documents: documents, invoices: invoices,
                        workItems: workItems, hours: hours, taskCodes: taskCodes,
                        systems: systemsRepo, vessels: vessels),
            provider: provider,
            nowProvider: { fixedNow }
        )
        // WI-007 contract: register BEFORE resumeAll.
        await queue.register(kind: .invoiceExtract, handler: InvoiceExtraction.jobHandler(extractor))
        _ = try await queue.resumeAll()

        let outcomes = await intake.ingest(
            urls: [fixture.documentURL], via: .drop,
            policy: .invoice(vessel: .existing(vessel.id))
        )
        guard case let .imported(documentId, jobId, _) = outcomes[0] else {
            throw RunError("intake refused \(fixture.name): \(outcomes[0])")
        }

        var failureMessage: String?
        do {
            try await queue.waitForIdle(timeout: idleTimeout)
        } catch {
            failureMessage = "queue did not idle within \(idleTimeout)s"
        }

        // Page texts (text layer; image-only pages get on-device Vision OCR
        // — deterministic quote-on-page input, zero network either way).
        let mime = fixture.documentURL.pathExtension.lowercased() == "pdf"
            ? "application/pdf"
            : "image/\(fixture.documentURL.pathExtension.lowercased())"
        var pageTexts: [Int: String] = [:]
        for page in DocReading.read(fileURL: fixture.documentURL, mime: mime).pages {
            pageTexts[page.pageNumber] = page.text
        }

        guard let document = try await documents.fetch(id: documentId) else {
            throw RunError("document row vanished for \(fixture.name)")
        }
        var job: JobRecord?
        if let jobId { job = try await jobs.fetch(id: jobId) }
        if failureMessage == nil { failureMessage = job?.error }

        let header = try await invoices.fetch(documentId: documentId)
        let items = try await workItems.list(documentID: documentId)
        let allSystems = try await systemsRepo.list(vesselID: vessel.id)
        let systemByID = Dictionary(uniqueKeysWithValues: allSystems.map { ($0.id, $0) })

        var hourReadings: [ExtractedDoc.HourReading] = []
        for system in allSystems {
            for entry in try await hours.timeline(vesselID: vessel.id, systemID: system.id) {
                hourReadings.append(.init(
                    systemKind: system.kind.rawValue,
                    systemName: system.name,
                    value: entry.hours,
                    page: Self.pageFromHourNote(entry.note)
                ))
            }
        }

        // Provenance claims: line rows (persisted verbatim-quote rule L11)
        // + header/class claims lifted from the recorded raw envelope.
        var claims: [ExtractedDoc.QuoteClaim] = items.compactMap { item in
            guard let quote = item.provenance?.quote else { return nil }
            return .init(quote: quote, page: item.provenance?.page,
                         field: "line:\(Self.short(item.description))")
        }
        var mode: String?
        if let raw = document.rawExtraction, let envelope = RawExtractionEnvelope.decode(raw) {
            mode = envelope.mode
            if let headerText = envelope.headerRaw,
               let headerEnvelope = try? JSONDecoder().decode(HeaderEnvelope.self,
                                                              from: Data(headerText.utf8)) {
                if let quote = headerEnvelope.classQuote {
                    claims.append(.init(quote: quote, page: headerEnvelope.classPage,
                                        field: "class", pageStrict: false))
                }
                if let fields = headerEnvelope.header {
                    claims += Self.fieldClaims(fields)
                }
            }
        }

        let predictedClass = document.docClass?.rawValue
        let extractedHeader: ExtractedDoc.Header? = header.map { h in
            .init(vendor: h.vendor, invoiceNo: h.invoiceNo,
                  date: h.invoiceDate.map { KeelogDate.formatDay($0) },
                  subtotal: h.subtotal, tax: h.tax, total: h.total,
                  paymentStatus: h.paymentStatus.rawValue)
        }

        return ExtractedDoc(
            fixture: fixture.name,
            documentStatus: document.status.rawValue,
            predictedClass: predictedClass,
            header: extractedHeader,
            items: items.map { item in
                let sys = item.systemId.flatMap { systemByID[$0] }
                return .init(desc: item.description, cost: item.lineCost,
                             systemKind: sys?.kind.rawValue, systemName: sys?.name,
                             taskCode: item.taskCode, state: item.state.rawValue,
                             isMaintenance: item.isMaintenance,
                             page: item.provenance?.page, quote: item.provenance?.quote)
            },
            hours: hourReadings,
            claims: claims,
            mode: mode,
            pageTexts: pageTexts,
            autoConfirmedRows: items.filter { $0.state == .confirmed }.count,
            failureMessage: failureMessage
        )
    }

    static func short(_ text: String) -> String {
        String(text.prefix(24))
    }

    /// "From page 2 of coastal_wave_9282.pdf" → 2 (InvoiceExtraction L7 note).
    static func pageFromHourNote(_ note: String?) -> Int? {
        guard let note else { return nil }
        let pattern = #"From page (\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(note.startIndex..., in: note)
        guard let match = regex.firstMatch(in: note, range: range),
              let group = Range(match.range(at: 1), in: note)
        else { return nil }
        return Int(note[group])
    }

    static func fieldClaims(_ fields: HeaderEnvelope.Fields) -> [ExtractedDoc.QuoteClaim] {
        var out: [ExtractedDoc.QuoteClaim] = []
        func add(_ quote: String?, _ page: Int?, _ name: String) {
            guard let quote else { return }
            out.append(.init(quote: quote, page: page, field: "header.\(name)", pageStrict: false))
        }
        add(fields.vendor?.quote, fields.vendor?.page, "vendor")
        add(fields.invoiceNo?.quote, fields.invoiceNo?.page, "invoiceNo")
        add(fields.date?.quote, fields.date?.page, "date")
        add(fields.subtotal?.quote, fields.subtotal?.page, "subtotal")
        add(fields.tax?.quote, fields.tax?.page, "tax")
        add(fields.total?.quote, fields.total?.page, "total")
        add(fields.currency?.quote, fields.currency?.page, "currency")
        add(fields.paymentStatus?.quote, fields.paymentStatus?.page, "paymentStatus")
        return out
    }
}

/// Shared token tally (live runs read ChatResponse.usage back out of the
/// recorder; replay recordings are tallied from disk instead).
public actor UsageRecorder {
    private(set) var inputTokens = 0
    private(set) var outputTokens = 0

    public init() {}

    func add(_ usage: TokenUsage?) {
        inputTokens += usage?.inputTokens ?? 0
        outputTokens += usage?.outputTokens ?? 0
    }

    public func totals() -> (input: Int, output: Int) { (inputTokens, outputTokens) }
}

/// Thin counting wrapper — usage accounting without touching transports.
private struct UsageCounting: ProviderClient {
    var inner: any ProviderClient
    var counter: UsageRecorder?

    init(_ inner: any ProviderClient, counter: UsageRecorder?) {
        self.inner = inner
        self.counter = counter
    }

    func chat(_ req: ChatRequest) async throws -> ChatResponse {
        let response = try await inner.chat(req)
        await counter?.add(response.usage)
        return response
    }

    func listModels() async throws -> [ModelInfo] { try await inner.listModels() }
    func probe() async throws -> Capabilities { try await inner.probe() }
}
