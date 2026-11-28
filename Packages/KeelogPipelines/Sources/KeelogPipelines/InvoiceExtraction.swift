import Foundation
import KeelogAI
import KeelogDomain
import KeelogPersistence
import os

/// The `invoiceExtract` job pipeline (architecture §6 sequence, FR-3,
/// lessons L1–L10). One instance is built by `AppContainer.bootstrap()` and
/// registered with the JobQueue **before** `resumeAll()` (WI-007 contract):
///
/// ```swift
/// await jobQueue.register(kind: .invoiceExtract,
///                         handler: InvoiceExtraction.jobHandler(pipeline))
/// ```
///
/// Sequence: DocReading (text-layer first) → capability-routed classify +
/// header call (with quoted provenance, L11) → post-classification dedupe
/// check (L3) → lines + hour-meter call (shared `invoice_extraction`
/// schema, L9 normalization via `itemsKey: "lines"`) → taxonomy map (L10)
/// → draft inserts (invoice, work items `needsReview`/
/// `excludedBookkeeping`/`pendingEstimate`, hour entries `confirmed = 0`)
/// → raw payload + `promptVersion` persisted to `documents.raw_extraction`.
/// Truncation/parse failure ends the job `failed` with the raw payload
/// saved — never a partial log (L9/FR-11).
public struct InvoiceExtractionPipeline: Sendable {
    /// Which of the §6/§10 attachment routes a call takes.
    public enum ExtractionMode: String, Codable, Sendable {
        /// Text layer rich — plain-text calls (L1 cheap path).
        case textLayer
        /// Image-only document, endpoint has the `pdf` flag — PDF attachment.
        case providerPDF
        /// Image-only document, endpoint has the `vision` flag — raster pages
        /// as images, routed to `visionModel`.
        case providerVision
        /// Image-only document on a text-only endpoint — Vision OCR text is
        /// pre-filled and the helper works on text (classify/headers at
        /// least; line quality is honestly "please double-check").
        case ocrText
    }

    /// Everything a run needs from the provider config, resolved at job
    /// time (endpoint/capabilities may change between queueing and running).
    public struct ProviderPlan: Sendable {
        public var client: any ProviderClient
        public var capabilities: Capabilities
        public var visionModel: String?
        /// Usability wave: the plain endpoint name the owner gave their
        /// helper (non-secret config, §10). Failure trails use it so a
        /// failed job names WHICH helper call went wrong.
        public var helperName: String?

        public init(
            client: any ProviderClient, capabilities: Capabilities,
            visionModel: String? = nil, helperName: String? = nil
        ) {
            self.client = client
            self.capabilities = capabilities
            self.visionModel = visionModel
            self.helperName = helperName
        }
    }

    /// FR-11 cost guard: before any vision-mode call over `pageThreshold`
    /// pages, ask once (design §6 "This is a 48-page scan…"). The App wires
    /// a real prompt; tests inject a recorder.
    public struct CostGuard: Sendable {
        public var pageThreshold: Int
        public var approve: @Sendable (_ pageCount: Int, _ mode: ExtractionMode) async -> Bool

        public init(pageThreshold: Int = 8, approve: @escaping @Sendable (Int, ExtractionMode) async -> Bool) {
            self.pageThreshold = pageThreshold
            self.approve = approve
        }
    }

    public struct Deps: Sendable {
        public var store: DocumentStore
        public var documents: DocumentRepo
        public var invoices: InvoiceRepo
        public var workItems: WorkItemRepo
        public var hours: HourRepo
        public var taskCodes: TaskCodeRepo
        public var systems: SystemRepo
        public var vessels: VesselRepo

        public init(
            store: DocumentStore,
            documents: DocumentRepo,
            invoices: InvoiceRepo,
            workItems: WorkItemRepo,
            hours: HourRepo,
            taskCodes: TaskCodeRepo,
            systems: SystemRepo,
            vessels: VesselRepo
        ) {
            self.store = store
            self.documents = documents
            self.invoices = invoices
            self.workItems = workItems
            self.hours = hours
            self.taskCodes = taskCodes
            self.systems = systems
            self.vessels = vessels
        }
    }

    public var deps: Deps
    /// nil ⇒ no helper configured (a visible, retryable refusal — the
    /// document stays `queued`, nothing is lost).
    public var provider: @Sendable () async -> ProviderPlan?
    public var costGuard: CostGuard?
    /// Vision payloads cap attached pages (energy/budget guard, §10
    /// "request sizes capped").
    public var visionPageLimit: Int
    public var headerMaxTokens: Int
    public var linesMaxTokens: Int
    public var nowProvider: @Sendable () -> Date

    private static let log = Logger(subsystem: "com.keelog.app", category: "extract")

    public init(
        deps: Deps,
        provider: @escaping @Sendable () async -> ProviderPlan?,
        costGuard: CostGuard? = nil,
        visionPageLimit: Int = 24,
        headerMaxTokens: Int = 2048,
        linesMaxTokens: Int = 4096,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.deps = deps
        self.provider = provider
        self.costGuard = costGuard
        self.visionPageLimit = visionPageLimit
        self.headerMaxTokens = headerMaxTokens
        self.linesMaxTokens = linesMaxTokens
        self.nowProvider = nowProvider
    }

    // MARK: - Entry

    /// §6 hop `JQ->>Pipe`. Failures carry the §14 copy table in
    /// ``ExtractionCopy``; raw payloads ride `JobFailure` so the queue
    /// persists them to `documents.raw_extraction` (§12).
    public func run(job: JobRecord, context: JobContext) async throws {
        let stops = 5
        do {
            try await runInner(job: job, context: context, stops: stops)
        } catch is CancellationError {
            // Job cancelled: the document goes back to queued (durable,
            // re-dispatchable), never a fake failure.
            if let docID = Self.documentID(in: job) {
                _ = try? await deps.documents.setStatus(id: docID, status: .queued)
            }
            throw CancellationError()
        }
    }

    private func runInner(job: JobRecord, context: JobContext, stops: Int) async throws {
        guard let documentID = Self.documentID(in: job),
              let document = try await deps.documents.fetch(id: documentID)
        else {
            throw JobQueue.JobFailure(message: ExtractionCopy.couldNotOpenFile, rawPayload: nil)
        }
        guard let vesselID = document.vesselId else {
            throw JobQueue.JobFailure(message: ExtractionCopy.needsBoat, rawPayload: nil)
        }
        guard let plan = await provider() else {
            throw JobQueue.JobFailure(message: ExtractionCopy.noHelper, rawPayload: nil)
        }
        let recorder = RecordingProvider(inner: plan.client)
        let client: any ProviderClient = recorder

        await context.progress(done: 0, of: stops, detail: ExtractionCopy.readingPages)
        _ = try await deps.documents.setStatus(id: documentID, status: .running)

        guard let fileURL = await deps.store.fileURL(forSHA256: document.sha256),
              FileManager.default.fileExists(atPath: fileURL.path)
        else {
            try await fail(documentID, ExtractionCopy.couldNotOpenFile, raw: nil)
        }
        let reading = DocReading.read(fileURL: fileURL, mime: document.mime)
        let mode = Self.route(
            reading: reading,
            isPDF: document.mime.lowercased() == "application/pdf",
            capabilities: plan.capabilities
        )
        await context.progress(done: 1, of: stops, detail: ExtractionCopy.readingPages)
        try await context.checkCancelled()

        // FR-11 cost guard before any vision-mode call.
        if mode == .providerPDF || mode == .providerVision,
           let guardPolicy = costGuard, reading.pageCount > guardPolicy.pageThreshold {
            let approved = await guardPolicy.approve(reading.pageCount, mode)
            if !approved {
                try await fail(documentID, ExtractionCopy.costGuardDeclined, raw: nil)
            }
        }

        // 1. Classify + header call (§6 "one call", per-field provenance).
        await context.progress(done: 2, of: stops, detail: ExtractionCopy.readingHeader)
        let vesselName = try await deps.vessels.fetch(id: vesselID)?.name
        let headerRequest = await self.headerRequest(
            reading: reading, mode: mode, plan: plan, fileURL: fileURL,
            document: document, vesselName: vesselName
        )
        let headerEnvelope: HeaderEnvelope
        do {
            headerEnvelope = try await StructuredOutput.run(
                headerRequest, via: client, as: HeaderEnvelope.self)
        } catch {
            try await fail(
                documentID, Self.userCopy(for: error), raw: Self.rawText(of: error),
                during: Self.helperCall("invoice header check", helper: plan.helperName)
            )
        }
        try await context.checkCancelled()

        let docClass = VesselDocument.DocumentClass(rawValue: headerEnvelope.docClass ?? "") ?? .unclear
        let classBasis = Provenance(
            documentId: documentID,
            page: headerEnvelope.classPage,
            quote: headerEnvelope.classQuote
        )
        _ = try await deps.documents.setClassification(id: documentID, docClass: docClass, classBasis: classBasis)

        // 2. Header → invoice row + dedupe check (L3, post-classification).
        let fields = headerEnvelope.header ?? HeaderEnvelope.Fields()
        let invoiceDate = KeelogDate.parseDay(fields.date?.value ?? "") ?? document.importedAt
        let header = InvoiceHeader(
            documentId: documentID,
            vendor: fields.vendor?.value,
            invoiceNo: fields.invoiceNo?.value,
            invoiceDate: invoiceDate,
            subtotal: fields.subtotal?.value,
            tax: fields.tax?.value,
            total: fields.total?.value,
            currency: fields.currency?.value ?? "USD",
            paymentStatus: InvoiceHeader.PaymentStatus(rawValue: fields.paymentStatus?.value ?? "") ?? .unknown,
            dedupeKey: Dedupe.normalizedInvoiceKey(
                vendor: fields.vendor?.value ?? "unknown",
                invoiceNo: fields.invoiceNo?.value ?? "doc-\(documentID.uuidString.prefix(8))",
                date: invoiceDate,
                total: fields.total?.value ?? 0
            )
        )
        if let clash = try await deps.invoices.matchesDedupe(header.dedupeKey),
           clash.documentId != documentID {
            _ = try await deps.documents.setStatus(id: documentID, status: .refusedDuplicate)
            throw JobQueue.JobFailure(
                message: ExtractionCopy.alreadyImported(
                    vendor: clash.vendor ?? fields.vendor?.value,
                    invoiceNo: clash.invoiceNo ?? fields.invoiceNo?.value
                ),
                rawPayload: nil
            )
        }
        await context.progress(done: 3, of: stops, detail: ExtractionCopy.readingLines)
        try await context.checkCancelled()

        // 3. Lines + hour-meter call (shared schema; L9 normalization).
        let systems = try await deps.systems.list(vesselID: vesselID)
        let knownCodes = try await deps.taskCodes.list()
        let linesRequest = await self.linesRequest(
            reading: reading, mode: mode, plan: plan, fileURL: fileURL,
            document: document, systems: systems, knownCodes: knownCodes
        )
        let linesEnvelope: LinesEnvelope
        do {
            linesEnvelope = try await StructuredOutput.run(
                linesRequest, via: client, as: LinesEnvelope.self, itemsKey: "lines")
        } catch {
            try await fail(
                documentID, Self.userCopy(for: error), raw: Self.rawText(of: error),
                during: Self.helperCall("invoice line items and meter readings", helper: plan.helperName)
            )
        }
        try await context.checkCancelled()
        await context.progress(done: 4, of: stops, detail: ExtractionCopy.loggingDrafts)

        // 4. Taxonomy map (L10): existing code, proposed new code (never
        //    inserted unaccepted), or none.
        let knownSet = Set(knownCodes.map(\.code))
        var proposals: [RawExtractionEnvelope.ProposedCode] = []
        var lineTaskCode: [String?] = [] // aligned with linesEnvelope.lines
        for line in linesEnvelope.lines {
            let candidate = TaskTaxonomy.normalizedCode(line.taskCode ?? "")
            if knownSet.contains(candidate) {
                lineTaskCode.append(candidate)
            } else if let proposal = TaskTaxonomy.proposeNewCode(
                candidate, label: Self.titleCase(line.desc)
            ) {
                lineTaskCode.append(nil)
                if !proposals.contains(where: { $0.taskCode == proposal.code }) {
                    proposals.append(RawExtractionEnvelope.ProposedCode(
                        taskCode: proposal.code,
                        label: proposal.label,
                        lineDescription: line.desc,
                        page: line.page
                    ))
                }
            } else {
                lineTaskCode.append(nil)
            }
        }

        // 5. Draft rows (state per L2/L6), Σ-invariant checked in code (L5).
        let performedFallback = invoiceDate
        var drafts: [WorkItem] = []
        var costedLines: [InvoiceReconciliation.CostedLine] = []
        for (index, line) in linesEnvelope.lines.enumerated() {
            let isMaintenance = line.isMaintenance ?? true // missing flag stays visible below
            let state: WorkItem.State
            switch (docClass, isMaintenance) {
            case (.estimate, _), (.deposit, _): state = .pendingEstimate
            case (_, false): state = .excludedBookkeeping
            default: state = .needsReview
            }
            drafts.append(WorkItem(
                vesselId: vesselID,
                systemId: SystemMatcher.resolve(
                    kindHint: line.system,
                    hintText: line.desc,
                    systems: systems
                )?.id,
                documentId: documentID,
                performedOn: KeelogDate.parseDay(line.performedOn ?? "") ?? performedFallback,
                description: line.desc,
                partNumber: line.part,
                qty: line.qty,
                unitCost: line.unitCost,
                lineCost: line.cost,
                taskCode: lineTaskCode[index],
                state: state,
                isMaintenance: isMaintenance,
                source: .extraction,
                provenance: Provenance(documentId: documentID, page: line.page, quote: line.desc),
                createdAt: nowProvider(),
                updatedAt: nowProvider()
            ))
            costedLines.append(.init(
                description: line.desc,
                cost: line.cost,
                isMaintenance: isMaintenance,
                maintenanceFlagStated: line.isMaintenance != nil,
                hasSystem: SystemMatcher.resolve(kindHint: line.system, hintText: line.desc, systems: systems) != nil,
                taskCodeKnown: lineTaskCode[index] != nil,
                proposedNewCode: proposals.contains { $0.lineDescription == line.desc },
                costStated: line.cost != nil
            ))
        }
        // Bookkeeping-only echo rows not already present in lines[] (L6:
        // retained, never dropped; deduped against the lines array).
        let seenBookkeeping = Set(costedLines.filter { !$0.isMaintenance }.map(\.description).map(Self.normalizeDesc))
        for entry in linesEnvelope.bookkeeping {
            guard !seenBookkeeping.contains(Self.normalizeDesc(entry.desc)) else { continue }
            drafts.append(WorkItem(
                vesselId: vesselID,
                systemId: nil,
                documentId: documentID,
                performedOn: performedFallback,
                description: entry.desc,
                lineCost: entry.cost,
                state: .excludedBookkeeping,
                isMaintenance: false,
                source: .extraction,
                provenance: Provenance(documentId: documentID, page: entry.page, quote: entry.desc),
                createdAt: nowProvider(),
                updatedAt: nowProvider()
            ))
            costedLines.append(.init(
                description: entry.desc, cost: entry.cost, isMaintenance: false
            ))
        }
        let reconciliation = InvoiceReconciliation.reconcile(
            subtotal: header.subtotal, lines: costedLines
        )

        // Hour-meter harvest (L7): proposals stay unconfirmed until accepted.
        var hourNotes: [String] = []
        var hourRows: [HourEntry] = []
        for readingValue in linesEnvelope.hours {
            guard let system = SystemMatcher.resolveHourSystem(label: readingValue.system, systems: systems)
            else {
                hourNotes.append("Reading “\(readingValue.system) \(readingValue.value)” needs a matching boat system — pick one in Review.")
                continue
            }
            hourRows.append(HourEntry(
                vesselId: vesselID,
                systemId: system.id,
                // SchemaV2 link: the Hours view batches proposals by this
                // id (never by filename parsing), and deleting the document
                // drops these unconfirmed proposals (WI-009 addendum).
                documentId: document.id,
                hours: readingValue.value,
                recordedOn: performedFallback,
                source: .extracted,
                note: "From page \(readingValue.page) of \(document.filename)",
                confirmed: false
            ))
        }

        // 6. Persist drafts. The invoice upsert can still lose the unique
        //    dedupe race with a concurrent job — refuse the same way.
        do {
            try await deps.invoices.upsert(header)
        } catch let failure as KeelogPersistence.KeelogError {
            if case .duplicate = failure {
                _ = try await deps.documents.setStatus(id: documentID, status: .refusedDuplicate)
                throw JobQueue.JobFailure(
                    message: ExtractionCopy.alreadyImported(vendor: header.vendor, invoiceNo: header.invoiceNo),
                    rawPayload: nil
                )
            }
            throw failure
        }
        if !drafts.isEmpty {
            _ = try await deps.workItems.insertBatch(drafts)
        }
        for row in hourRows {
            try await deps.hours.insert(row)
        }

        // 7. Raw payloads + promptVersion (§12, docs/04 §5.3 diff-able).
        let envelope = RawExtractionEnvelope(
            promptVersion: InvoicePrompts.promptVersion,
            mode: mode.rawValue,
            headerRaw: await recorder.raw(forSchemaNamed: InvoicePrompts.headerSchema.name),
            linesRaw: await recorder.raw(forSchemaNamed: InvoiceExtractionSchema.schema.name),
            proposedCodes: proposals,
            skippedHourNotes: hourNotes,
            reconciliation: reconciliation
        )
        _ = try await deps.documents.setRawExtraction(
            id: documentID, raw: try envelope.encodedJSON())
        _ = try await deps.documents.setStatus(id: documentID, status: .needsReview)
        await context.progress(done: stops, of: stops, detail: nil)
        Self.log.info(
            "invoice job drafted \(drafts.count, privacy: .public) lines for document \(documentID.uuidString, privacy: .public)"
        )
    }

    // MARK: - Request construction

    func headerRequest(
        reading: DocReading.DocumentReading,
        mode: ExtractionMode,
        plan: ProviderPlan,
        fileURL: URL,
        document: VesselDocument,
        vesselName: String?
    ) async -> ChatRequest {
        var text = InvoicePrompts.headerUserInstruction
        if mode == .textLayer || mode == .ocrText {
            text += "\n\n" + reading.promptText
        }
        return ChatRequest(
            system: InvoicePrompts.headerSystemPrompt(vesselName: vesselName),
            messages: [ChatMessage(role: .user, text: text)],
            schema: InvoicePrompts.headerSchema,
            images: mode == .providerVision ? await attachments(fileURL: fileURL, document: document, plan: plan) : [],
            pdf: mode == .providerPDF ? pdfPart(fileURL: fileURL, document: document) : nil,
            maxTokens: headerMaxTokens,
            model: mode == .providerVision ? plan.visionModel : nil
        )
    }

    func linesRequest(
        reading: DocReading.DocumentReading,
        mode: ExtractionMode,
        plan: ProviderPlan,
        fileURL: URL,
        document: VesselDocument,
        systems: [SystemNode],
        knownCodes: [TaskCode]
    ) async -> ChatRequest {
        var text = InvoicePrompts.linesUserInstruction
        if mode == .textLayer || mode == .ocrText {
            text += "\n\n" + reading.promptText
        }
        return ChatRequest(
            system: InvoicePrompts.linesSystemPrompt(systems: systems, taskCodes: knownCodes),
            messages: [ChatMessage(role: .user, text: text)],
            schema: InvoiceExtractionSchema.schema,
            images: mode == .providerVision ? await attachments(fileURL: fileURL, document: document, plan: plan) : [],
            pdf: mode == .providerPDF ? pdfPart(fileURL: fileURL, document: document) : nil,
            maxTokens: linesMaxTokens,
            model: mode == .providerVision ? plan.visionModel : nil
        )
    }

    private func attachments(fileURL: URL, document: VesselDocument, plan: ProviderPlan) async -> [ImagePart] {
        // Image files ride their own bytes; PDFs get rasterized pages
        // (raster fallback always exists — proxies often lack PDF support).
        if document.mime.lowercased() != "application/pdf",
           let data = try? Data(contentsOf: fileURL) {
            return [ImagePart(data: data, mediaType: document.mime)]
        }
        return DocReading.rasterizePDF(fileURL: fileURL)
            .prefix(visionPageLimit)
            .map { ImagePart(data: $0.pngData, mediaType: "image/png") }
    }

    private func pdfPart(fileURL: URL, document: VesselDocument) -> PDFPart? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return PDFPart(data: data, filename: document.filename)
    }

    // MARK: - Helpers

    /// Capability routing (design FR-3 + WI-006 contract): text layer first;
    /// image-only documents prefer the endpoint's `pdf` flag, then `vision`,
    /// then the Vision-OCR-text path.
    public static func route(
        reading: DocReading.DocumentReading,
        isPDF: Bool,
        capabilities: Capabilities
    ) -> ExtractionMode {
        if reading.usesTextLayer { return .textLayer }
        if isPDF, capabilities.pdf { return .providerPDF }
        if capabilities.vision { return .providerVision }
        return .ocrText
    }

    static func documentID(in job: JobRecord) -> UUID? {
        JobQueue.documentId(inPayload: job.payload)
    }

    /// Sets the visible document failure, then throws so the JobQueue
    /// records the error row (§12 raw persistence included). `during`
    /// names the helper call the failure came out of (jobs-lane tape;
    /// nil = not a helper-call failure).
    private func fail(
        _ documentID: UUID, _ message: String, raw: String?,
        during: String? = nil
    ) async throws -> Never {
        _ = try? await deps.documents.setStatus(id: documentID, status: .failed)
        throw JobQueue.JobFailure(message: message, rawPayload: raw, helperCall: during)
    }

    /// Plain-language "which call" label for the failure trail
    /// (usability wave): "invoice line items … via Big Mac".
    static func helperCall(_ what: String, helper: String?) -> String {
        helper.map { "\(what) via \($0)" } ?? what
    }

    static func userCopy(for error: Error) -> String {
        if let failure = error as? JobQueue.JobFailure { return failure.message }
        guard let keelog = error as? KeelogAI.KeelogError else { return ExtractionCopy.couldNotRead }
        switch keelog {
        case .provider(.unauthorized): return ExtractionCopy.providerRejected
        case .provider(.rateLimited): return ExtractionCopy.helperBusy
        case .provider(.server): return ExtractionCopy.helperTrouble
        case .provider(.transport): return ExtractionCopy.helperUnreachable
        case .provider(.truncated), .unparseable: return ExtractionCopy.couldNotRead
        case .noProviderConfigured: return ExtractionCopy.noHelper
        default: return ExtractionCopy.couldNotRead
        }
    }

    /// The raw model text attached to parse failures (§12 post-mortem).
    static func rawText(of error: Error) -> String? {
        switch error as? KeelogAI.KeelogError {
        case .provider(.truncated(let raw)): return raw
        case .unparseable(let raw): return raw
        default: return nil
        }
    }

    static func normalizeDesc(_ desc: String) -> String {
        desc.lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func titleCase(_ text: String) -> String {
        let words = text.lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        return words.map { word in
            guard let first = word.first else { return word }
            return String(first).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }
}

/// Forwarding `ProviderClient` that records each response's raw text by
/// schema name, so successful runs can persist raw payloads to
/// `documents.raw_extraction` too (§12: "raw payloads ALWAYS persisted",
/// not only on failure) while the retry policy stays inside
/// `StructuredOutput.run`.
actor RecordingProvider: ProviderClient {
    private let inner: any ProviderClient
    private var rawBySchema: [String: String] = [:]
    private(set) var requests: [ChatRequest] = []

    init(inner: any ProviderClient) { self.inner = inner }

    func chat(_ req: ChatRequest) async throws -> ChatResponse {
        requests.append(req)
        let response = try await inner.chat(req)
        if let name = req.schema?.name {
            // Keep the LAST reply for that schema (repair retries included).
            rawBySchema[name] = response.text
        }
        return response
    }

    func listModels() async throws -> [ModelInfo] { try await inner.listModels() }
    func probe() async throws -> Capabilities { try await inner.probe() }

    func raw(forSchemaNamed name: String) -> String? { rawBySchema[name] }
}

/// The `documents.raw_extraction` JSON blob (§5): raw model payloads +
/// `promptVersion` + the review-time extras (proposed codes, skipped hour
/// notes, the persisted Σ summary).
public struct RawExtractionEnvelope: Codable, Sendable, Equatable {
    public struct ProposedCode: Codable, Sendable, Equatable {
        public var taskCode: String
        public var label: String
        public var lineDescription: String
        public var page: Int?

        public init(taskCode: String, label: String, lineDescription: String, page: Int?) {
            self.taskCode = taskCode
            self.label = label
            self.lineDescription = lineDescription
            self.page = page
        }
    }

    public var promptVersion: String
    public var mode: String
    public var headerRaw: String?
    public var linesRaw: String?
    public var proposedCodes: [ProposedCode]
    public var skippedHourNotes: [String]
    public var reconciliation: InvoiceReconciliation.Summary?

    public init(
        promptVersion: String,
        mode: String,
        headerRaw: String?,
        linesRaw: String?,
        proposedCodes: [ProposedCode],
        skippedHourNotes: [String],
        reconciliation: InvoiceReconciliation.Summary?
    ) {
        self.promptVersion = promptVersion
        self.mode = mode
        self.headerRaw = headerRaw
        self.linesRaw = linesRaw
        self.proposedCodes = proposedCodes
        self.skippedHourNotes = skippedHourNotes
        self.reconciliation = reconciliation
    }

    public func encodedJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    public static func decode(_ text: String) -> RawExtractionEnvelope? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RawExtractionEnvelope.self, from: data)
    }
}

/// The JobQueue registration surface (WI-007 contract shape).
public enum InvoiceExtraction {
    public static func jobHandler(_ pipeline: InvoiceExtractionPipeline) -> JobQueue.JobHandler {
        { job, context in
            try await pipeline.run(job: job, context: context)
        }
    }
}
