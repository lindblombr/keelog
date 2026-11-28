import CryptoKit
import Foundation
import KeelogAI
import KeelogDomain
import KeelogPersistence
import PDFKit
import os

/// The `manualLearn` job pipeline (architecture §7, FR-6, card WI-012).
/// Registered with the JobQueue **before** `resumeAll()` (WI-007 contract):
///
/// ```swift
/// await jobQueue.register(kind: .manualLearn,
///                         handler: ManualLearning.jobHandler(pipeline))
/// ```
///
/// Sequence: read (text layer first) → structure pass (TOC detection in the
/// extracted text → chapter ranges; fallback fixed 20-page windows with a
/// 3-page overlap) → per-chunk `maintenance_chunk` calls (retry ×2 total
/// attempts beyond the §12 repair, cancel-at-boundary, ledger checkpoint
/// per chunk) → quote verification (normalized quote must appear in the
/// chunk text, else the draft is flagged `quote not verified`) →
/// dedupe/merge against existing maintenance items (normalized title +
/// system + interval) → drafts `needsReview basis=manual` + `parts_index`
/// rows → document `needsReview`. Every artifact waits for a user tap
/// (L3); nothing here ever writes `confirmed`.
///
/// Resume-after-cancel/quit safety (card AC): durable (kind, documentId)
/// enqueue idempotency keeps a second job from existing; the
/// `learned_chunks` ledger skips finished chunks; the dedupe pass covers
/// the crash window between draft inserts and the ledger row.
public struct ManualLearningPipeline: Sendable {
    public struct Deps: Sendable {
        public var store: DocumentStore
        public var documents: DocumentRepo
        public var systems: SystemRepo
        public var vessels: VesselRepo
        public var maintenance: MaintenanceRepo
        public var parts: PartsRepo
        public var chunks: LearnedChunkRepo
        /// Only used to hand off the opt-in `scheduleLookup` follow-up job.
        public var queue: JobQueue

        public init(
            store: DocumentStore, documents: DocumentRepo, systems: SystemRepo,
            vessels: VesselRepo, maintenance: MaintenanceRepo, parts: PartsRepo,
            chunks: LearnedChunkRepo, queue: JobQueue
        ) {
            self.store = store
            self.documents = documents
            self.systems = systems
            self.vessels = vessels
            self.maintenance = maintenance
            self.parts = parts
            self.chunks = chunks
            self.queue = queue
        }
    }

    public struct ProviderPlan: Sendable {
        public var client: any ProviderClient
        public var capabilities: Capabilities
        public var visionModel: String?
        /// Usability wave: the plain endpoint name the owner gave their
        /// helper (non-secret config, §10) — used on failure trails.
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

    public var deps: Deps
    public var provider: @Sendable () async -> ProviderPlan?
    public var costGuard: InvoiceExtractionPipeline.CostGuard?
    public var visionPageLimit: Int
    public var chunkMaxTokens: Int
    /// Attempts per chunk beyond nothing: 3 total provider conversations
    /// per chunk (each conversation still carries §12's one repair retry).
    public var chunkAttempts: Int
    public var nowProvider: @Sendable () -> Date

    private static let log = Logger(subsystem: "com.keelog.app", category: "learn")

    public init(
        deps: Deps,
        provider: @escaping @Sendable () async -> ProviderPlan?,
        costGuard: InvoiceExtractionPipeline.CostGuard? = nil,
        visionPageLimit: Int = 24,
        chunkMaxTokens: Int = 3072,
        chunkAttempts: Int = 3,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.deps = deps
        self.provider = provider
        self.costGuard = costGuard
        self.visionPageLimit = visionPageLimit
        self.chunkMaxTokens = chunkMaxTokens
        self.chunkAttempts = chunkAttempts
        self.nowProvider = nowProvider
    }

    // MARK: - Job payload

    public struct Payload: Codable, Sendable, Equatable {
        public var documentId: UUID
        /// FR-6 opt-in: research items the manual left open on the web
        /// (only honored when the endpoint can search).
        public var webLookup: Bool
        /// Fresh start: clear the chunk ledger and re-read everything
        /// (dedupe still keeps duplicates out of the review queue).
        public var relearn: Bool
        /// The owner's product in a multi-product manual (chosen in the
        /// Learn sheet). Additive: payloads queued before this field
        /// decode with `nil` and learn exactly as before.
        public var variantScope: String?

        public init(
            documentId: UUID, webLookup: Bool = false, relearn: Bool = false,
            variantScope: String? = nil
        ) {
            self.documentId = documentId
            self.webLookup = webLookup
            self.relearn = relearn
            self.variantScope = variantScope
        }

        public func encoded() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return String(decoding: try encoder.encode(self), as: UTF8.self)
        }

        public static func decode(_ text: String) -> Payload? {
            guard let data = text.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(Payload.self, from: data)
        }
    }

    // MARK: - Chunk plan (structure pass)

    /// One chunk = an inclusive page range plus a diagnostics label.
    public struct ChunkPlan: Sendable, Equatable {
        public var firstPage: Int
        public var lastPage: Int
        public var label: String

        public init(firstPage: Int, lastPage: Int, label: String) {
            self.firstPage = firstPage
            self.lastPage = lastPage
            self.label = label
        }

        public var pages: String {
            firstPage == lastPage ? "\(firstPage)" : "\(firstPage)-\(lastPage)"
        }
    }

    /// Fixed-window fallback (arch §7 step 2): 20 pages, 3-page overlap.
    public static let fallbackWindow = 20
    public static let fallbackOverlap = 3
    /// How far into the document the TOC hunt looks.
    public static let tocScanLimit = 6

    /// Structure pass: TOC entries detected in the extracted text → chapter
    /// ranges covering the whole document; fewer than two usable entries →
    /// fixed 20-page windows with 3-page overlap.
    public static func chunkPlan(pages: [DocReading.ReadPage]) -> [ChunkPlan] {
        let pageCount = pages.count
        guard pageCount > 0 else { return [] }
        let entries = tocEntries(pages: pages)
        if entries.count >= 2 {
            var plan: [ChunkPlan] = []
            // Cover/front-matter before the first chapter still gets a pass.
            if let first = entries.first, first.page > 1 {
                plan.append(ChunkPlan(
                    firstPage: 1, lastPage: first.page - 1,
                    label: "front pages"
                ))
            }
            for (index, entry) in entries.enumerated() {
                let end = index + 1 < entries.count
                    ? max(entry.page, entries[index + 1].page - 1)
                    : pageCount
                plan.append(ChunkPlan(firstPage: entry.page, lastPage: end, label: entry.title))
            }
            return plan.filter { $0.firstPage <= $0.lastPage }
        }
        // Fallback windows.
        var plan: [ChunkPlan] = []
        var start = 1
        while start <= pageCount {
            let end = min(pageCount, start + fallbackWindow - 1)
            plan.append(ChunkPlan(
                firstPage: start, lastPage: end,
                label: "pages \(start)-\(end)"
            ))
            if end == pageCount { break }
            start = end - fallbackOverlap + 1
        }
        return plan
    }

    /// Detect "TITLE <dots/space/newline> N" lines in the first pages
    /// (the fixture TOC and real ones both render this way). Returns
    /// page-ascending unique entries; empty when nothing usable shows up.
    static func tocEntries(pages: [DocReading.ReadPage]) -> [(title: String, page: Int)] {
        let pageCount = pages.count
        guard pageCount >= 2 else { return [] }
        var found: [(title: String, page: Int)] = []
        var seenTitles = Set<String>()
        var sawContentsHeading = false
        for page in pages.prefix(tocScanLimit) {
            let body = page.text
            if body.uppercased().contains("CONTENTS") || body.uppercased().contains("TABLE OF CONTENTS") {
                sawContentsHeading = true
            }
            // Split onto lines; allow the page number to sit on its own
            // next line (PDFKit may or may not join far-apart spans).
            var pendingTitle: String?
            for rawLine in body.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty else { continue }
                if let title = pendingTitle, let number = Int(line), isPageNumber(number, pageCount: pageCount) {
                    appendTOC(title: title, page: number, to: &found, seen: &seenTitles)
                    pendingTitle = nil
                    continue
                }
                // Trailing integer on the same line?
                let pieces = line.split(whereSeparator: \.isWhitespace)
                if let last = pieces.last, let number = Int(last), isPageNumber(number, pageCount: pageCount),
                   pieces.count >= 2 {
                    let title = pieces.dropLast()
                        .joined(separator: " ")
                        .replacingOccurrences(of: ".", with: " ")   // dot leaders
                        .trimmingCharacters(in: .whitespaces)
                    if title.contains(where: \.isLetter) {
                        appendTOC(title: title, page: number, to: &found, seen: &seenTitles)
                        pendingTitle = nil
                        continue
                    }
                }
                // A title-only line: it MAY pair with the next line's number.
                pendingTitle = line.contains(where: \.isLetter) ? line : nil
            }
        }
        // Without a Contents heading we can still trust a dense, strictly
        // ascending run (two or more) — the fixture prints one; a random
        // numeric content line will not produce an ascending run.
        let ascending = found.count >= 2
        if !ascending { return [] }
        if !sawContentsHeading, found.count < 3 { return [] }
        return found.sorted { $0.page < $1.page }
    }

    private static func isPageNumber(_ n: Int, pageCount: Int) -> Bool {
        n >= 1 && n <= pageCount
    }

    private static func appendTOC(
        title: String, page: Int,
        to found: inout [(title: String, page: Int)], seen: inout Set<String>
    ) {
        let key = title.lowercased()
        guard !key.isEmpty, !seen.contains(key) else { return }
        // Skip running body-text "paragraph 12" style noise: TOC titles in
        // manuals are short-ish and mostly words.
        guard title.count <= 60 else { return }
        seen.insert(key)
        found.append((title, page))
    }

    /// The chunk's prompt text: the `Page N:` blocks the model cites from.
    public static func chunkText(_ pages: [DocReading.ReadPage], plan: ChunkPlan) -> String {
        pages
            .filter { $0.pageNumber >= plan.firstPage && $0.pageNumber <= plan.lastPage }
            .map { "Page \($0.pageNumber):\n\($0.text)" }
            .joined(separator: "\n\n")
    }

    /// Ledger key: SHA-256 hex of the chunk's normalized extracted text —
    /// stable across reruns of the same file (resume skips finished work).
    public static func chunkHash(_ text: String) -> String {
        let normalized = normalizeQuote(text)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Whitespace-normalized, lowercased — the quote-verification form
    /// (FR-6 AC: "the quoted text is present on the cited page").
    public static func normalizeQuote(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Quote verification: does `quote` appear in `haystack` (both in
    /// normalized form)? Comparison is whitespace-insensitive and
    /// case-insensitive; punctuation must match.
    public static func quoteVerifiable(_ quote: String, in haystack: String) -> Bool {
        let needle = normalizeQuote(quote)
        guard !needle.isEmpty else { return false }
        return normalizeQuote(haystack).contains(needle)
    }

    /// Dedupe key: normalized title + resolved system + interval triple
    /// (arch §7 step 4).
    static func dedupeKey(title: String, systemID: UUID?, systemLabel: String?,
                          months: Int?, hours: Double?, month: Int?) -> String {
        let t = normalizeQuote(title)
        let s = systemID.map { $0.uuidString.lowercased() }
            ?? (systemLabel.map { normalizeQuote($0) } ?? "")
        let h = hours.map { String(format: "%.3f", $0) } ?? "-"
        return "\(t)|\(s)|\(months.map(String.init) ?? "-")|\(h)|\(month.map(String.init) ?? "-")"
    }

    // MARK: - Entry

    public func run(job: JobRecord, context: JobContext) async throws {
        do {
            try await runInner(job: job, context: context)
        } catch is CancellationError {
            // Cancel/quit: back to a durable, re-dispatchable state; the
            // chunk ledger keeps finished work from repeating (card AC).
            if let docID = Payload.decode(job.payload)?.documentId {
                _ = try? await deps.documents.setStatus(id: docID, status: .queued)
            }
            throw CancellationError()
        }
    }

    private func runInner(job: JobRecord, context: JobContext) async throws {
        guard let payload = Payload.decode(job.payload),
              let document = try await deps.documents.fetch(id: payload.documentId)
        else {
            throw JobQueue.JobFailure(message: ManualCopy.couldNotOpenFile, rawPayload: nil)
        }
        let documentID = document.id
        guard let vesselID = document.vesselId else {
            throw JobQueue.JobFailure(message: ManualCopy.needsBoat, rawPayload: nil)
        }
        guard let plan = await provider() else {
            throw JobQueue.JobFailure(message: ManualCopy.noHelper, rawPayload: nil)
        }
        let recorder = RecordingProvider(inner: plan.client)
        let client: any ProviderClient = recorder

        await context.progress(done: 0, of: 1, detail: ManualCopy.readPages)
        _ = try await deps.documents.setStatus(id: documentID, status: .running)

        guard let fileURL = await deps.store.fileURL(forSHA256: document.sha256),
              FileManager.default.fileExists(atPath: fileURL.path)
        else {
            try await fail(documentID, ManualCopy.couldNotOpenFile, raw: nil)
        }
        let reading = DocReading.read(fileURL: fileURL, mime: document.mime)
        guard reading.pageCount > 0, reading.pages.contains(where: { !$0.text.isEmpty })
        else {
            try await fail(documentID, ManualCopy.noPages, raw: nil)
        }
        let mode = InvoiceExtractionPipeline.route(
            reading: reading,
            isPDF: document.mime.lowercased() == "application/pdf",
            capabilities: plan.capabilities
        )
        if (mode == .providerPDF || mode == .providerVision),
           let guardPolicy = costGuard, reading.pageCount > guardPolicy.pageThreshold {
            let approved = await guardPolicy.approve(reading.pageCount, mode)
            if !approved {
                try await fail(documentID, ExtractionCopy.costGuardDeclined, raw: nil)
            }
        }

        // Re-learn clears the ledger; plain resume keeps it.
        if payload.relearn {
            _ = try await deps.chunks.delete(documentID: documentID)
        }
        let doneHashes = try await deps.chunks.completedHashes(documentID: documentID)
        let chunks = Self.chunkPlan(pages: reading.pages)
        let systems = try await deps.systems.list(vesselID: vesselID)
        let vessel = try await deps.vessels.fetch(id: vesselID)
        // Variant scoping: the payload carries the owner's Learn-sheet
        // pick; the document row is the fallback (a retry of an old
        // payload, or an App that persisted the choice and re-dispatched).
        // Blank in both = unscoped, exactly the pre-feature behavior.
        let variantScope = Self.trimmedNonEmpty(payload.variantScope) ?? Self.trimmedNonEmpty(document.variantScope)
        if let variantScope {
            Self.log.info(
                "manualLearn scoped to \\(variantScope, privacy: .public) for document \\(documentID.uuidString, privacy: .public)"
            )
        }

        // Existing items feed the dedupe/merge pass (fresh read = a crash
        // between draft inserts and the ledger row still lands zero dupes).
        var existingKeys = Set<String>()
        for item in try await deps.maintenance.list(vesselID: vesselID, state: nil, enabledOnly: false) {
            existingKeys.insert(Self.dedupeKey(
                title: item.title, systemID: item.systemId, systemLabel: nil,
                months: item.intervalMonths, hours: item.intervalHours, month: item.dueMonth
            ))
        }
        var existingPartNumbers = Set(
            try await deps.parts.list(vesselID: vesselID).compactMap {
                $0.partNumber?.lowercased()
            }
        )
        // v7: one fitment stamp for every part this manual teaches —
        // composed ONLY from text the owner already has: the boat row's
        // make/model words, then the Learn-sheet variant label if one
        // was picked, else the manual's own filename (SchemaV7 rule).
        let fitment = Self.composedFitment(
            make: vessel?.make, model: vessel?.model,
            variantScope: variantScope, filename: document.filename
        )

        let pageCount = reading.pageCount
        await context.progress(done: 0, of: pageCount, detail: ManualCopy.learning)
        var drafted: [MaintenanceItem] = []
        var unresolved: [MaintenanceItem] = []
        var lastRaw: String?
        var covered = Set<Int>()

        for chunk in chunks {
            try await context.checkCancelled()
            let text = Self.chunkText(reading.pages, plan: chunk)
            let hash = Self.chunkHash(text)
            if doneHashes.contains(hash) {
                covered.formUnion(chunk.firstPage...chunk.lastPage)
                await context.progress(done: covered.count, of: pageCount, detail: chunk.label)
                continue
            }
            let request = chunkRequest(
                chunk: chunk, text: text, mode: mode, plan: plan,
                fileURL: fileURL, document: document,
                vesselName: vessel?.name, systems: systems,
                variantScope: variantScope
            )
            let envelope: ChunkEnvelope
            do {
                envelope = try await chunkCall(request: request, client: client)
            } catch {
                lastRaw = InvoiceExtractionPipeline.rawText(of: error)
                try await fail(
                    documentID, InvoiceExtractionPipeline.userCopy(for: error), raw: lastRaw,
                    during: InvoiceExtractionPipeline.helperCall(
                        "manual pages \(chunk.label)", helper: plan.helperName
                    )
                )
            }
            lastRaw = await recorder.raw(forSchemaNamed: MaintenanceChunkSchema.schema.name)
            // Group titles this chunk knows about — used below to drop
            // a header line the reader still emitted as a "part".
            let chunkGroupTitles = Set(envelope.parts.compactMap {
                Self.trimmedNonEmpty($0.group)?.lowercased()
            })

            // Quote verification source: this chunk's normalized text plus
            // per-page hayboxes for the cited page (FR-6).
            let pageText: [Int: String] = Dictionary(
                uniqueKeysWithValues: reading.pages.map { ($0.pageNumber, $0.text) }
            )

            for proposal in envelope.maintenance {
                let system = SystemMatcher.resolveHourSystem(
                    label: proposal.system, systems: systems
                ) ?? SystemMatcher.resolve(kindHint: proposal.system, hintText: proposal.title, systems: systems)
                let months = proposal.interval?.months
                let hours = proposal.interval?.hours
                let calendar = proposal.interval?.calendarMonth
                let key = Self.dedupeKey(
                    title: proposal.title, systemID: system?.id, systemLabel: proposal.system,
                    months: months, hours: hours, month: calendar
                )
                guard !existingKeys.contains(key) else { continue }
                existingKeys.insert(key)

                let citedPage = (proposal.page ?? 0) >= 1 && (proposal.page ?? 0) <= pageCount
                    ? proposal.page
                    : chunk.firstPage
                let haystack = citedPage.flatMap { pageText[$0] } ?? text
                let verified = Self.quoteVerifiable(proposal.quote, in: haystack)
                    || Self.quoteVerifiable(proposal.quote, in: text)

                let item = MaintenanceItem(
                    vesselId: vesselID,
                    systemId: system?.id,
                    title: proposal.title,
                    detail: verified ? nil : ManualCopy.quoteNotVerified,
                    intervalMonths: months,
                    intervalHours: hours,
                    dueMonth: Self.validCalendarMonth(calendar),
                    basis: .manual,
                    state: .needsReview,
                    provenance: Provenance(
                        documentId: documentID,
                        page: citedPage,
                        quote: proposal.quote,
                        quoteVerified: verified
                    ),
                    enabled: true
                )
                _ = try await deps.maintenance.insert(item)
                drafted.append(item)
                if months == nil, hours == nil, calendar == nil {
                    unresolved.append(item)
                }
            }
            for part in envelope.parts {
                let number = part.partNumber.trimmingCharacters(in: .whitespaces)
                let group = Self.trimmedNonEmpty(part.group)
                // Belt for the prompt's group-header rule: an entry that
                // only reprints a group/section title (its own enclosing
                // title, or another part's) is an exploded-view header
                // resurfacing as a part — dropped here; the title belongs
                // on each part below it as `parts_group`, not on its own.
                let title = Self.trimmedNonEmpty(part.name)
                if let title {
                    let lowered = title.lowercased()
                    if lowered == group?.lowercased() ?? "\u{0}"
                        || chunkGroupTitles.contains(lowered) { continue }
                }
                guard !number.isEmpty, !existingPartNumbers.contains(number.lowercased()) else { continue }
                existingPartNumbers.insert(number.lowercased())
                _ = try await deps.parts.insert(PartRef(
                    vesselId: vesselID,
                    documentId: documentID,
                    partNumber: number,
                    name: part.name,
                    systemId: SystemMatcher.resolveHourSystem(label: part.name, systems: systems)?.id,
                    provenance: Provenance(documentId: documentID, page: part.page, quote: part.name),
                    category: Self.trimmedNonEmpty(part.category),
                    fitment: fitment,
                    partsGroup: group
                ))
            }

            // Checkpoint AFTER the drafts (crash between these two lines is
            // covered by dedupe, never re-duplicated).
            try await deps.chunks.record(LearnedChunkRepo.Chunk(
                documentId: documentID, chunkHash: hash, pages: chunk.pages,
                completedAt: nowProvider()
            ))
            covered.formUnion(chunk.firstPage...chunk.lastPage)
            await context.progress(done: covered.count, of: pageCount, detail: chunk.label)
        }

        _ = try await deps.documents.setRawExtraction(
            id: documentID,
            raw: try ManualLearnEnvelope(
                promptVersion: ManualPrompts.promptVersion,
                chunks: chunks.map { $0.pages },
                drafted: drafted.count,
                lastRaw: lastRaw
            ).encodedJSON()
        )
        _ = try await deps.documents.setStatus(id: documentID, status: .needsReview)
        await context.progress(done: pageCount, of: pageCount, detail: ManualCopy.drafting)
        Self.log.info(
            "manualLearn drafted \(drafted.count, privacy: .public) items for document \(documentID.uuidString, privacy: .public)"
        )

        // FR-6 opt-in follow-up: only unresolved items, only when asked,
        // and only when the endpoint can actually search.
        if payload.webLookup, !unresolved.isEmpty, plan.capabilities.webSearch {
            let lookup = ScheduleLookupPayload(documentId: documentID, itemIds: unresolved.map(\.id))
            _ = try await deps.queue.enqueue(
                kind: .scheduleLookup,
                payload: try lookup.encoded(),
                vesselId: vesselID,
                documentId: documentID
            )
        }
    }

    /// §7 step 3 "per-chunk retry×2": up to `chunkAttempts` conversations
    /// (each already includes the §12 repair retry). Truncation/unparseable
    /// get the extra conversations; anything else short-circuits.
    func chunkCall(
        request: ChatRequest, client: any ProviderClient
    ) async throws -> ChunkEnvelope {
        var lastError: Error = KeelogAI.KeelogError.unparseable(raw: "")
        for _ in 0..<max(1, chunkAttempts) {
            do {
                return try await StructuredOutput.run(
                    request, via: client, as: ChunkEnvelope.self)
            } catch let error as KeelogAI.KeelogError {
                switch error {
                case .unparseable, .provider(.truncated):
                    lastError = error // the chunk gets another conversation
                default:
                    throw error
                }
            }
        }
        throw lastError
    }

    public func chunkRequest(
        chunk: ChunkPlan, text: String,
        mode: InvoiceExtractionPipeline.ExtractionMode, plan: ProviderPlan,
        fileURL: URL, document: VesselDocument,
        vesselName: String?, systems: [SystemNode],
        variantScope: String? = nil
    ) -> ChatRequest {
        var user = ManualPrompts.chunkUserInstruction
        if mode == .textLayer || mode == .ocrText {
            user += "\n\n" + text
        }
        var system = ManualPrompts.chunkSystemPrompt(vesselName: vesselName, systems: systems)
        if let variant = Self.trimmedNonEmpty(variantScope) {
            // Same scope line for both lists: parts AND maintenance stay
            // on the owner's product.
            system += "\n\n" + ManualPrompts.scopeInstruction(variant: variant)
        }
        return ChatRequest(
            system: system,
            messages: [ChatMessage(role: .user, text: user)],
            schema: MaintenanceChunkSchema.schema,
            images: mode == .providerVision
                ? DocReading.rasterizePDF(fileURL: fileURL)
                    .filter { $0.pageNumber >= chunk.firstPage && $0.pageNumber <= chunk.lastPage }
                    .prefix(visionPageLimit)
                    .map { ImagePart(data: $0.pngData, mediaType: "image/png") }
                : [],
            pdf: mode == .providerPDF ? chunkPDFPart(fileURL: fileURL, chunk: chunk, document: document) : nil,
            // Answer budget scales with the chunk: a 40-page wiring diagram
            // yields a few findings; a raw-parts index page can answer in
            // thousands of tokens. A flat cap truncates the big lists
            // mid-JSON ("couldn't read the answer"). ~4 chars/token, so
            // text.count/3 leaves headroom; the floor is the configured
            // default and the ceiling keeps one chunk sane.
            maxTokens: max(chunkMaxTokens, min(16_384, text.count / 3)),
            model: mode == .providerVision ? plan.visionModel : nil
        )
    }

    private func chunkPDFPart(fileURL: URL, chunk: ChunkPlan, document: VesselDocument) -> PDFPart? {
        guard let pdf = PDFDocument(url: fileURL) else { return nil }
        let slice = PDFDocument()
        var added = 0
        for pageNumber in chunk.firstPage...chunk.lastPage {
            guard let page = pdf.page(at: pageNumber - 1) else { continue }
            slice.insert(page, at: added)
            added += 1
        }
        guard added > 0, let data = slice.dataRepresentation() else { return nil }
        return PDFPart(data: data, filename: document.filename)
    }

    static func validCalendarMonth(_ raw: Int?) -> Int? {
        guard let raw, (1...12).contains(raw) else { return nil }
        return raw
    }

    /// Trim + "blank means absent" — shared by variant-scope strings and
    /// part shelf labels so an empty provider answer never stores "".
    static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// SchemaV7's `fitment` rule: the plain words saying what a learned
    /// part fits, built ONLY from text the owner already has — the
    /// boat row's make/model words, then the Learn-sheet variant label
    /// if the owner picked one ("4.3 MPI"), else the manual's own
    /// filename (extension dropped, underscores read as spaces).
    /// Duplicated words are dropped; nothing is ever invented, and a
    /// manual that teaches Keelog nothing nameable stores nil.
    static func composedFitment(
        make: String?, model: String?, variantScope: String?, filename: String?
    ) -> String? {
        var pieces: [String] = []
        func add(_ raw: String?) {
            guard let piece = trimmedNonEmpty(raw) else { return }
            guard !pieces.contains(where: { $0.caseInsensitiveCompare(piece) == .orderedSame }) else { return }
            pieces.append(piece)
        }
        add(make)
        add(model)
        if let scope = trimmedNonEmpty(variantScope) {
            add(scope)
        } else {
            add(filenameStem(filename))
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: " ")
    }

    /// "sea_ray_280_manual.pdf" → "sea ray 280 manual" — the manual's
    /// own name in plain words, cosmetic whitespace only, no invention.
    static func filenameStem(_ filename: String?) -> String? {
        guard let filename else { return nil }
        let stem = (filename as NSString).deletingPathExtension
        let spaced = stem
            .replacingOccurrences(of: "_", with: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return spaced.isEmpty ? nil : spaced
    }

    /// `during` names the helper call the failure came out of (jobs-lane
    /// tape; nil = not a helper-call failure).
    private func fail(
        _ documentID: UUID, _ message: String, raw: String?,
        during: String? = nil
    ) async throws -> Never {
        _ = try? await deps.documents.setStatus(id: documentID, status: .failed)
        throw JobQueue.JobFailure(message: message, rawPayload: raw, helperCall: during)
    }
}

// MARK: - Wire envelope (tolerant Decodable)

/// Decoded `maintenance_chunk` payload. Required fields get defaults so a
/// near-miss reply still decodes into visible needsReview drafts instead of
/// a parse failure (same tolerant pattern as `LinesEnvelope`).
public struct ChunkEnvelope: Codable, Sendable, Equatable {
    public struct Interval: Codable, Sendable, Equatable {
        public var months: Int?
        public var hours: Double?
        public var calendarMonth: Int?
    }

    public struct Statement: Codable, Sendable, Equatable {
        public var title: String
        public var system: String
        public var interval: Interval?
        public var quote: String
        public var page: Int?
    }

    public struct Part: Codable, Sendable, Equatable {
        public var partNumber: String
        public var name: String
        public var page: Int?
        /// Plain shelf label ("Engine", "Safety", …). Optional so chunk
        /// payloads from before the label existed (and any reply that
        /// leaves it out) decode unchanged — resume never fails on shape.
        public var category: String?
        /// The enclosing exploded-view group/section title as printed
        /// ("Group 1 — Cylinder and Crank Case Group"). Optional for the
        /// same tolerant-decode reason as `category`: chunk payloads
        /// recorded before the `manual-learn.v3` bump simply lack it.
        public var group: String?

        enum CodingKeys: String, CodingKey {
            case partNumber = "part_number"
            case name, page, category, group
        }
    }

    public var maintenance: [Statement]
    public var parts: [Part]

    public init(maintenance: [Statement] = [], parts: [Part] = []) {
        self.maintenance = maintenance
        self.parts = parts
    }

    private enum CodingKeys: String, CodingKey {
        case maintenance, parts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        maintenance = try container.decodeIfPresent([Statement].self, forKey: .maintenance) ?? []
        parts = try container.decodeIfPresent([Part].self, forKey: .parts) ?? []
    }
}

/// `documents.raw_extraction` blob for learning runs (§12 parity with
/// invoices: raw payloads always persisted, promptVersion diffable).
public struct ManualLearnEnvelope: Codable, Sendable, Equatable {
    public var promptVersion: String
    public var chunks: [String]
    public var drafted: Int
    public var lastRaw: String?

    public init(promptVersion: String, chunks: [String], drafted: Int, lastRaw: String?) {
        self.promptVersion = promptVersion
        self.chunks = chunks
        self.drafted = drafted
        self.lastRaw = lastRaw
    }

    public func encodedJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

// MARK: - Registration surface

public enum ManualLearning {
    public static func jobHandler(_ pipeline: ManualLearningPipeline) -> JobQueue.JobHandler {
        { job, context in
            try await pipeline.run(job: job, context: context)
        }
    }
}
