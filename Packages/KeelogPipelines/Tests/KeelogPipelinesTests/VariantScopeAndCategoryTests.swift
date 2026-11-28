import Foundation
import Testing

import KeelogAI
import KeelogDomain
import KeelogPersistence

@testable import KeelogPipelines

/// Part shelf categories + variant scoping (the "manual covers several
/// engines" feature): the coverage-check answer decodes tolerantly and
/// garbage means "unscoped, keep going"; the scope line reaches the chunk
/// request ONLY when the payload (or document) carries a variant; the job
/// payload stays JSON-additive; and a real end-to-end run writes
/// `parts_index.category` rows — including for payload shapes from before
/// the label existed (category nil, learn completes, resume unaffected).
struct VariantScopeAndCategoryTests {
    // MARK: - Coverage-check answer

    @Test("variant-scope answer parses: multiVariant + variants, blanks/dupes dropped")
    func answerDecodes() throws {
        let data = Data(
            """
            {"multiVariant": true, "variants": ["4.3 MPI", " 5.7 EFI ", "", "4.3 mpi", "5.7 EFI"]}
            """.utf8
        )
        let answer = try JSONDecoder().decode(VariantScopeProbe.Answer.self, from: data)
        #expect(answer.multiVariant)
        #expect(answer.variants == ["4.3 MPI", "5.7 EFI"])
        #expect(answer.needsOwnerChoice)
    }

    @Test("single-product answer is not an owner choice; missing fields decode to defaults")
    func singleProductAnswer() throws {
        let one = try JSONDecoder().decode(
            VariantScopeProbe.Answer.self,
            from: Data(#"{"multiVariant": false, "variants": ["4.3 MPI"]}"#.utf8)
        )
        #expect(!one.needsOwnerChoice)
        // Missing everything (a stub of a stub) still decodes — as unscoped.
        let none = try JSONDecoder().decode(
            VariantScopeProbe.Answer.self, from: Data("{}".utf8)
        )
        #expect(!none.multiVariant, "missing fields must default to unscoped")
        #expect(none.variants.isEmpty)
        #expect(!none.needsOwnerChoice)
    }

    @Test("wrong-typed answer decodes as 'no usable answer', never throws")
    func wrongTypedAnswerIsHarmless() throws {
        let answer = try JSONDecoder().decode(
            VariantScopeProbe.Answer.self,
            from: Data(#"{"multiVariant": "yes!", "variants": 3}"#.utf8)
        )
        #expect(!answer.needsOwnerChoice)
        #expect(!answer.multiVariant)
        #expect(answer.variants.isEmpty)
    }

    @Test("garbage reply → check() answers nil = unscoped, learning proceeds")
    func garbageFromProviderIsNotAFailure() async throws {
        // One positional fixture that answers prose, never JSON: the §12
        // repair retry gets no second fixture and dies — check() must
        // swallow ALL of it as "no answer".
        let stub = StubProvider(fixtures: [
            .init(requestHash: nil, requestMatch: nil,
                  response: .init(text: "This looks like a multi-engine manual to me.")),
        ])
        let answer = await VariantScopeProbe.check(
            client: stub,
            request: VariantScopeProbe.request(
                vessel: Vessel(name: "Sea Ray", make: "Sea Ray", model: "280"),
                filename: "owner.pdf", preview: "Page 1: 4.3 MPI / 5.7 EFI"
            ),
            timeout: 10
        )
        #expect(answer == nil, "a garbage answer must settle as unscoped, not fail")
    }

    @Test("web-lookup prompt scopes the same way (document row drives it)")
    func lookupPromptScopesToo() {
        let scoped = ManualPrompts.lookupSystemPrompt(
            vesselName: "Sea Ray", make: "Sea Ray", model: "280", variant: " 4.3 MPI "
        )
        #expect(scoped.contains("Only \"4.3 MPI\" is on this boat"))
        #expect(scoped.contains("an interval stated only for a different product is treated as no source"))
        let unscoped = ManualPrompts.lookupSystemPrompt(
            vesselName: "Sea Ray", make: "Sea Ray", model: "280", variant: "  "
        )
        #expect(!unscoped.contains("is on this boat"))
        #expect(!unscoped.contains("treated as no source"))
    }

    @Test("preview keeps the first pages only, bounded by words")
    func previewBounds() {
        let filler = (0..<2000).map { _ in "word" }.joined(separator: " ")
        let pages = (1...12).map { DocReading.ReadPage(pageNumber: $0, text: filler, fromOCR: false) }
        let preview = VariantScopeProbe.preview(pages: pages)
        #expect(preview.contains("Page 1:"))
        #expect(!preview.contains("Page \(VariantScopeProbe.previewPageLimit + 1):"))
        let words = preview.split(whereSeparator: \.isWhitespace).count
        #expect(words <= VariantScopeProbe.previewWordLimit + 2 * VariantScopeProbe.previewPageLimit,
                "word budget must include the Page N: markers")
    }

    // MARK: - Payload stays JSON-additive

    @Test("payload queued before variantScope decodes unchanged; scoped payload round-trips")
    func payloadIsAdditive() throws {
        let id = UUID()
        let oldShape = "{\"documentId\":\"\(id.uuidString)\",\"relearn\":false,\"webLookup\":false}"
        let payload = try #require(ManualLearningPipeline.Payload.decode(oldShape))
        #expect(payload.documentId == id)
        #expect(payload.variantScope == nil)
        // Re-encoding an old payload reproduces the old bytes exactly
        // (nil is omitted, sorted keys) — a requeue never rewrites history.
        #expect(try ManualLearningPipeline.Payload(
            documentId: id, webLookup: false, relearn: false
        ).encoded() == oldShape)
        let scoped = try ManualLearningPipeline.Payload(
            documentId: id, webLookup: true, relearn: false, variantScope: "4.3 MPI"
        ).encoded()
        let back = try #require(ManualLearningPipeline.Payload.decode(scoped))
        #expect(back.variantScope == "4.3 MPI")
        #expect(back.webLookup)
    }

    @Test("chunk payload from before the category field still decodes — category nil")
    func oldChunkShapeDecodes() throws {
        // Exactly the JSON shape the pre-v2 recordings answer with.
        let legacy = ChunkEnvelope(
            maintenance: [],
            parts: [.init(partNumber: "18-2123", name: "Oil filter", page: 6)]
        )
        let data = Data(#"""
        {"maintenance":[],"parts":[{"part_number":"18-2123","name":"Oil filter","page":6}]}
        """#
            .utf8)
        let decoded = try JSONDecoder().decode(ChunkEnvelope.self, from: data)
        #expect(decoded == legacy)
        #expect(decoded.parts.first?.category == nil)
        let labeled = try JSONDecoder().decode(
            ChunkEnvelope.self,
            from: Data(#"""
            {"parts":[{"part_number":"18-2123","name":"Oil filter","page":6,"category":"Engine"}]}
            """#.utf8)
        )
        #expect(labeled.parts.first?.category == "Engine")
    }

    // MARK: - Scope line reaches the extraction request

    /// A pipeline with no live plumbing — `chunkRequest` is a pure builder
    /// (the recordings generator uses it the same way).
    private func makeRequestBuilder() async throws -> ManualLearningPipeline {
        let db = try SQLDB.openMemory()
        try await db.migrate()
        let documents = DocumentRepo(db: db)
        let queue = JobQueue(jobRepo: JobRepo(db: db), documents: documents)
        return ManualLearningPipeline(
            deps: .init(store: DocumentStore(root: try makeTempDir(tag: "scope")),
                        documents: documents, systems: SystemRepo(db: db),
                        vessels: VesselRepo(db: db), maintenance: MaintenanceRepo(db: db),
                        parts: PartsRepo(db: db), chunks: LearnedChunkRepo(db: db),
                        queue: queue),
            provider: { nil }
        )
    }

    @Test("scoped chunk request carries the variant line; unscoped (and blank) do NOT")
    func scopeLineOnlyWhenScoped() async throws {
        let learner = try await makeRequestBuilder()
        let plan = ManualLearningPipeline.ProviderPlan(
            client: StubProvider(fixtures: []), capabilities: Capabilities()
        )
        let stubDocument = VesselDocument(
            kind: .manual, filename: "manual.pdf", mime: "application/pdf",
            sha256: String(repeating: "a", count: 64), storedPath: "aa/manual.pdf",
            importedAt: Date(timeIntervalSince1970: 0)
        )
        func system(_ scope: String?) -> String {
            learner.chunkRequest(
                chunk: .init(firstPage: 1, lastPage: 2, label: "front"),
                text: "Page 1: …", mode: .textLayer, plan: plan,
                fileURL: URL(fileURLWithPath: "/dev/null"), document: stubDocument,
                vesselName: "Sea Ray", systems: [], variantScope: scope
            ).system ?? ""
        }
        let scoped = system("4.3 MPI")
        #expect(scoped.contains("Only report parts and maintenance items that apply to 4.3 MPI."))
        #expect(scoped.contains("This manual covers several products."))
        let unscoped = system(nil)
        #expect(!unscoped.contains("Only report parts and maintenance items"))
        // A whitespace-only scope is NOT a scope.
        #expect(!system("   ").contains("Only report parts and maintenance items"))
        // And the shelf-label instruction is in for BOTH forms.
        #expect(unscoped.contains("category"))
        #expect(unscoped.contains("Engine, Genset, Hull, Electrical"))
    }
}

#if os(macOS)
    /// Real-stack runs over the manual fixture PDF: synthesized hash-keyed
    /// recordings (built through the pipeline's OWN `chunkRequest`, the
    /// same trick `keelog-manual-recordings` uses) so a scoped run only
    /// completes if the pipeline really asks with the scope line, and the
    /// parts rows it leaves behind carry (or omit) the shelf label.
    @Suite("manualLearn: part categories + variantScope in the payload")
    struct VariantScopeE2Etests {
        private static let manualsDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // KeelogPipelinesTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // KeelogPipelines
            .deletingLastPathComponent()   // Packages
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("Eval/Fixtures/manuals", isDirectory: true)

        private struct SetupFailure: Error, CustomStringConvertible {
            let what: String
            var description: String { what }
        }

        /// Holds chat #`parkOnChat` open until cancelled (the proven
        /// ManualCancelResumeE2Etests pattern) so a cancel provably lands
        /// mid-chunks. Counts its OWN chats across runs: the parked call
        /// replays normally on the re-dispatched run.
        private actor ParkingProvider: ProviderClient {
            private let inner: StubProvider
            private let parkOnChat: Int
            private var chats = 0
            private var parked = false

            init(inner: StubProvider, parkOnChat: Int) {
                self.inner = inner
                self.parkOnChat = parkOnChat
            }

            func chat(_ req: ChatRequest) async throws -> ChatResponse {
                chats += 1
                if chats == parkOnChat {
                    parked = true
                    if !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 30_000_000_000)
                    }
                    throw CancellationError()
                }
                return try await inner.chat(req)
            }

            func isParked() -> Bool { parked }
            func listModels() async throws -> [ModelInfo] { try await inner.listModels() }
            func probe() async throws -> Capabilities { try await inner.probe() }
        }

        /// Records every request the pipeline actually sends (the scoped
        /// prompt assertion) while answers replay from the stub.
        private actor CapturingProvider: ProviderClient {
            private let inner: any ProviderClient
            private(set) var systems: [String] = []

            init(inner: any ProviderClient) { self.inner = inner }

            func chat(_ req: ChatRequest) async throws -> ChatResponse {
                systems.append(req.system ?? "")
                return try await inner.chat(req)
            }

            func listModels() async throws -> [ModelInfo] { try await inner.listModels() }
            func probe() async throws -> Capabilities { try await inner.probe() }
        }

        private struct Harness {
            let storeRoot: URL
            let documents: DocumentRepo
            let maintenance: MaintenanceRepo
            let parts: PartsRepo
            let chunks: LearnedChunkRepo
            let jobs: JobRepo
            let queue: JobQueue
            let captured: CapturingProvider
            let vessel: Vessel
            let documentId: UUID
            let chunkCount: Int
            let fixtureURL: URL
        }

        /// `parkOnChat == nil` = plain stub; responses = per-chunk JSON.
        private func makeHarness(
            variantScope: String?,
            responses: (_ chunkIndex: Int) -> String,
            parkOnChat: Int? = nil
        ) async throws -> Harness {
            let db = try SQLDB.openMemory()
            try await db.migrate()
            try await TaskCodeRepo(db: db).seedBuiltinTaxonomy()

            let documents = DocumentRepo(db: db)
            let vessels = VesselRepo(db: db)
            let systemsRepo = SystemRepo(db: db)
            let settings = SettingsRepo(db: db)
            let jobs = JobRepo(db: db)
            let maintenance = MaintenanceRepo(db: db)
            let parts = PartsRepo(db: db)
            let chunks = LearnedChunkRepo(db: db)

            let vessel = try await vessels.insert(Vessel(name: "2007 Sea Ray 280"))
            let seed: [(SystemNode.SystemKind, String)] = [
                (.engine, "Engine"), (.genset, "Generator"), (.drivetrain, "Drivetrain"),
                (.electrical, "Ship's electrical"), (.hull, "Hull"), (.safety, "Safety"),
            ]
            var sort = 0
            for (kind, name) in seed {
                _ = try await systemsRepo.insert(
                    SystemNode(vesselId: vessel.id, kind: kind, name: name, sort: sort))
                sort += 10
            }

            let storeRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("keelog-scope-e2e-\(UUID().uuidString)", isDirectory: true)
            let store = DocumentStore(root: storeRoot)
            let fixtureURL = Self.manualsDir.appendingPathComponent("sea_ray_280_manual.pdf")
            let fixedNow = Date(timeIntervalSince1970: 1_764_158_400)
            let queue = JobQueue(
                jobRepo: jobs, documents: documents,
                progressDebounceNanoseconds: 20_000_000,
                nowProvider: { fixedNow }
            )

            // Import the real fixture through the real intake.
            let intake = ImportPipeline(
                store: store, documents: documents, vessels: vessels, systems: systemsRepo,
                settings: settings, queue: queue, nowProvider: { fixedNow }
            )
            let outcomes = await intake.ingest(
                urls: [fixtureURL], via: .drop, policy: .manual(vessel: .existing(vessel.id))
            )
            guard let firstOutcome = outcomes.first,
                  case let .imported(documentId, _, _) = firstOutcome else {
                throw SetupFailure(what: "intake refused the manual: \(outcomes)")
            }

            // Generate hash-keyed fixtures EXACTLY as the pipeline will
            // ask (same route, vessel name, systems, scope): a pipeline
            // that forgot the scope line would get "no fixture", never a
            // silent wrong answer.
            let generator = ManualLearningPipeline(
                deps: .init(store: store, documents: documents, systems: systemsRepo,
                            vessels: vessels, maintenance: maintenance, parts: parts,
                            chunks: chunks, queue: queue),
                provider: { nil }
            )
            let document = try #require(await documents.fetch(id: documentId))
            let reading = DocReading.read(fileURL: fixtureURL, mime: document.mime)
            let mode = InvoiceExtractionPipeline.route(
                reading: reading, isPDF: true, capabilities: Capabilities()
            )
            let plan = ManualLearningPipeline.ProviderPlan(
                client: StubProvider(fixtures: []), capabilities: Capabilities()
            )
            let chunkList = ManualLearningPipeline.chunkPlan(pages: reading.pages)
            let systems = try await systemsRepo.list(vesselID: vessel.id)
            var exchanges: [StubProvider.FixtureExchange] = []
            for (index, chunk) in chunkList.enumerated() {
                let request = generator.chunkRequest(
                    chunk: chunk, text: ManualLearningPipeline.chunkText(reading.pages, plan: chunk),
                    mode: mode, plan: plan, fileURL: fixtureURL, document: document,
                    vesselName: vessel.name, systems: systems, variantScope: variantScope
                )
                exchanges.append(.init(
                    requestHash: StubProvider.requestHash(request),
                    requestMatch: nil,
                    response: .init(text: responses(index))
                ))
            }
            var inner: any ProviderClient = StubProvider(fixtures: exchanges)
            if let parkOnChat {
                inner = ParkingProvider(inner: StubProvider(fixtures: exchanges),
                                        parkOnChat: parkOnChat)
            }
            let captured = CapturingProvider(inner: inner)

            let learner = ManualLearningPipeline(
                deps: .init(store: store, documents: documents, systems: systemsRepo,
                            vessels: vessels, maintenance: maintenance, parts: parts,
                            chunks: chunks, queue: queue),
                provider: { .init(client: captured, capabilities: Capabilities()) },
                nowProvider: { fixedNow }
            )
            await queue.register(kind: .manualLearn, handler: ManualLearning.jobHandler(learner))
            _ = try await queue.resumeAll()
            return Harness(
                storeRoot: storeRoot, documents: documents, maintenance: maintenance,
                parts: parts, chunks: chunks, jobs: jobs, queue: queue, captured: captured,
                vessel: vessel, documentId: documentId, chunkCount: chunkList.count,
                fixtureURL: fixtureURL
            )
        }

        private let emptyEnvelope = "{\"maintenance\":[],\"parts\":[]}"

        @Test("parts with categories land as category rows; old-shape parts land with nil category")
        func categoryPassesThroughToPartRefRows() async throws {
            let labeled = """
            {"maintenance":[],"parts":[\
            {"part_number":"18-2123","name":"Oil filter","page":6,"category":" Engine "},\
            {"part_number":"99-1","name":"Zinc anode","page":7}]}
            """
            let f = try await makeHarness(variantScope: nil) { chunk in
                chunk == 0 ? labeled : self.emptyEnvelope
            }
            defer { try? FileManager.default.removeItem(at: f.storeRoot) }
            // Chunk 0's payload is the OLD shape for the second part (no
            // category key at all) — the whole run must still complete.
            let payload = ManualLearningPipeline.Payload(documentId: f.documentId)
            let job = try await f.queue.enqueue(
                kind: .manualLearn, payload: try payload.encoded(),
                vesselId: f.vessel.id, documentId: f.documentId
            )
            try await f.queue.waitForIdle(timeout: 240)
            let done = try #require(await f.jobs.fetch(id: job.id))
            guard done.state == .done else {
                throw SetupFailure(what: "run did not finish: \(done.state) \(done.error ?? "")")
            }
            let rows = try await f.parts.list(vesselID: f.vessel.id)
            let oil = try #require(rows.first { $0.partNumber == "18-2123" })
            #expect(oil.category == "Engine", "category must be trimmed on the way in")
            let zinc = try #require(rows.first { $0.partNumber == "99-1" })
            #expect(zinc.category == nil, "old-shape part must land with nil category")
            // Unscoped run never mentions any variant.
            let asked = await f.captured.systems
            #expect(!asked.isEmpty)
            for system in asked {
                #expect(!system.contains("This manual covers several products."))
            }
        }

        @Test("variantScope in the payload scopes EVERY chunk request")
        func scopedPayloadScopesEveryChunk() async throws {
            let f = try await makeHarness(variantScope: "4.3 MPI") { _ in self.emptyEnvelope }
            defer { try? FileManager.default.removeItem(at: f.storeRoot) }
            let payload = ManualLearningPipeline.Payload(
                documentId: f.documentId, variantScope: "4.3 MPI"
            )
            let job = try await f.queue.enqueue(
                kind: .manualLearn, payload: try payload.encoded(),
                vesselId: f.vessel.id, documentId: f.documentId
            )
            try await f.queue.waitForIdle(timeout: 240)
            let done = try #require(await f.jobs.fetch(id: job.id))
            guard done.state == .done else {
                throw SetupFailure(what: "run did not finish: \(done.state) \(done.error ?? "")")
            }
            let asked = await f.captured.systems
            #expect(asked.count == f.chunkCount)
            for system in asked {
                #expect(system.contains(
                    "Only report parts and maintenance items that apply to 4.3 MPI."
                ))
            }
        }

        @Test("job with variantScope still cancels mid-chunks and resumes clean")
        func scopedJobCancelsAndResumes() async throws {
            let f = try await makeHarness(
                variantScope: "5.7 EFI",
                responses: { _ in self.emptyEnvelope },
                parkOnChat: 4
            )
            defer { try? FileManager.default.removeItem(at: f.storeRoot) }
            let payload = ManualLearningPipeline.Payload(
                documentId: f.documentId, variantScope: "5.7 EFI"
            )
            let encoded = try payload.encoded()
            let job = try await f.queue.enqueue(
                kind: .manualLearn, payload: encoded,
                vesselId: f.vessel.id, documentId: f.documentId
            )
            // Chunks 1–3 answered; the 4th is held.
            var waiting = false
            for _ in 0..<600 {
                // The capture forwards before parking, so park == 4 captured.
                if await f.captured.systems.count == 4 { waiting = true; break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            guard waiting else { throw SetupFailure(what: "4th chunk never entered the provider") }
            try await f.queue.cancel(jobID: job.id)
            var row: JobRecord?
            for _ in 0..<600 {
                row = try await f.jobs.fetch(id: job.id)
                if row?.isTerminal == true { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(row?.state == .cancelled)
            // Resume (retry keeps the ORIGINAL payload — variantScope and all).
            #expect(row?.payload == encoded)
            try await f.queue.retry(jobID: job.id)
            try await f.queue.waitForIdle(timeout: 240)
            let done = try #require(await f.jobs.fetch(id: job.id))
            guard done.state == .done else {
                throw SetupFailure(what: "re-run did not finish: \(done.state) \(done.error ?? "")")
            }
            // Every chunk exactly once through the ledger; scoped prompts
            // on the resumed run too (the replayed fixtures are hash-keyed
            // to the scoped requests — an unscoped re-ask finds no fixture).
            let ledger = try await f.chunks.completedHashes(documentID: f.documentId)
            #expect(ledger.count == f.chunkCount)
            let asked = await f.captured.systems
            #expect(asked.count > 4)
            for system in asked {
                #expect(system.contains("apply to 5.7 EFI"))
            }
        }
    }
#endif
