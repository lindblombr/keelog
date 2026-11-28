import Foundation
import KeelogAI
import KeelogDomain
import KeelogPersistence
import Testing

@testable import KeelogPipelines

/// SchemaV7 wave: exploded-view group/section headers stop being "parts"
/// and become a `parts_group` address on each part; every learned part
/// also carries a `fitment` — what it fits, composed ONLY from words the
/// owner already has (variant label, else the manual's own name, joined
/// with the boat make/model). Zero network; hash-keyed StubProvider
/// scripts, same discipline as the invoice and scope suites.
@Test("fitment is composed only from stored words, never invented")
func composedFitmentVectors() {
    // Owner-picked variant label wins, joined with make/model words.
    #expect(ManualLearningPipeline.composedFitment(
        make: "Mercruiser", model: nil, variantScope: " 4.3 MPI ", filename: "anything.pdf"
    ) == "Mercruiser 4.3 MPI")
    // A word the make already carries is not repeated.
    #expect(ManualLearningPipeline.composedFitment(
        make: "Mercruiser", model: "4.3 MPI", variantScope: "4.3 MPI", filename: nil
    ) == "Mercruiser 4.3 MPI")
    // No scope: the manual's own name stands in (extension dropped,
    // underscores read as spaces).
    #expect(ManualLearningPipeline.composedFitment(
        make: nil, model: nil, variantScope: nil, filename: "sea_ray_280_manual.pdf"
    ) == "sea ray 280 manual")
    // Blank scope behaves like none — the filename path, not "" glue.
    #expect(ManualLearningPipeline.composedFitment(
        make: nil, model: nil, variantScope: "   ", filename: "X_Manual.pdf"
    ) == "X Manual")
    // Nothing nameable stores nil; nothing is invented.
    #expect(ManualLearningPipeline.composedFitment(
        make: nil, model: nil, variantScope: nil, filename: nil
    ) == nil)
    #expect(ManualLearningPipeline.composedFitment(
        make: "  ", model: "", variantScope: nil, filename: " .pdf"
    ) == nil)
}

@Test("v3 chunk prompt tells the reader group headers are not parts")
func groupRuleInPrompt() {
    let prompt = ManualPrompts.chunkSystemPrompt(vesselName: "Sea Ray", systems: [])
    #expect(ManualPrompts.promptVersion == "manual-learn.v3")
    #expect(prompt.contains("manual-learn.v3"))
    #expect(prompt.contains("GROUP/SECTION header lines"))
    #expect(prompt.contains("never emit one as a part"))
    #expect(prompt.contains("Group 1 — Cylinder and Crank Case Group"))
    // Scope injection still rides the same prompt (unchanged surface).
    let scoped = prompt + ManualPrompts.scopeInstruction(variant: "5.7 EFI")
    #expect(scoped.contains("apply to 5.7 EFI"))
}

@Test("chunk parts decode with group; pre-v3 shape decodes with nil group")
func groupTolerantDecode() throws {
    let data = Data(
        """
        {"maintenance":[],"parts":[\
        {"part_number":"18-6094","name":"Thermostat","page":5,"category":"Engine","group":"Group 1 — Cylinder and Crank Case Group"},\
        {"part_number":"99-1","name":"Zinc anode","page":7}]}
        """.utf8
    )
    let envelope = try JSONDecoder().decode(ChunkEnvelope.self, from: data)
    #expect(envelope.parts.count == 2)
    #expect(envelope.parts[0].group == "Group 1 — Cylinder and Crank Case Group")
    #expect(envelope.parts[1].group == nil)
}

@Test("offer/enrich queries and prompts carry the fitment context (v3)")
func researchCarriesFitment() {
    // "<number> <name> <fitment>", skipping whatever is blank.
    #expect(PartResearch.lookupQuery(
        name: "Oil filter", number: "18-6094", systemName: nil, vesselName: nil,
        fitment: "Mercruiser 4.3 MPI"
    ) == "18-6094 Oil filter Mercruiser 4.3 MPI")
    #expect(PartResearch.lookupQuery(
        name: "Water pump impeller", number: nil, systemName: nil, vesselName: nil,
        fitment: "2007 Sea Ray 280 manual"
    ) == "Water pump impeller boat part 2007 Sea Ray 280 manual")
    // Blank fitment adds no glue; number-only stays number-led.
    #expect(PartResearch.lookupQuery(
        name: "  ", number: "18-6342", systemName: nil, vesselName: nil, fitment: " "
    ) == "18-6342")
    // Version lines moved together to v3 on both surfaces.
    #expect(PartPrompts.offersPromptVersion == "part-offers.v3")
    #expect(PartPrompts.enrichPromptVersion == "part-enrich.v3")
    #expect(PartPrompts.offersWebReadPromptVersion == "part-offers.v3")
    #expect(PartPrompts.enrichWebReadPromptVersion == "part-enrich.v3")
    let offers = PartPrompts.offersSystemPrompt(
        name: "Oil filter", number: "18-6094", category: "Engine",
        systemName: "Port engine", vesselName: "Second Wind", fitment: "Mercruiser 4.3 MPI"
    )
    #expect(offers.contains("part-offers.v3"))
    #expect(offers.contains("fits Mercruiser 4.3 MPI"))
    // No fitment: the part line simply lacks the piece.
    let bare = PartPrompts.offersWebReadSystemPrompt(
        name: "Oil filter", number: "18-6094", category: nil,
        systemName: nil, vesselName: nil, fitment: nil
    )
    #expect(bare.contains("Part: [name Oil filter; number 18-6094]"))
    #expect(!bare.contains("fits"))
    let enrich = PartPrompts.enrichSystemPrompt(
        name: "Thermostat", number: "18-6094", category: nil,
        systemName: nil, vesselName: nil, fitment: "sea ray 280 manual"
    )
    #expect(enrich.contains("part-enrich.v3"))
    #expect(enrich.contains("fits sea ray 280 manual"))
}

#if os(macOS)
    /// Real-stack run over the manual fixture PDF with hash-keyed
    /// recordings built through the pipeline's own `chunkRequest`: the
    /// scripted chunk 0 answer is deliberately WRONG the way v2 models
    /// were — it re-emits a group/section header as a "part" twice — and
    /// the run must still leave only real parts, each stamped with the
    /// enclosing group and the scoped fitment.
    @Suite("manualLearn: group headers suppressed, parts carry group + fitment")
    struct PartGroupFitmentE2Etests {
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

        /// Records every system prompt the pipeline actually sends.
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
            let parts: PartsRepo
            let jobs: JobRepo
            let queue: JobQueue
            let captured: CapturingProvider
            let vessel: Vessel
            let documentId: UUID
        }

        /// Scoped run: the recordings are generated through the
        /// pipeline's OWN request builder with the same scope, so an
        /// unscoped re-ask would be a loud "no fixture" failure.
        private func makeHarness(
            variantScope: String?,
            responses: (_ chunkIndex: Int) -> String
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
                .appendingPathComponent("keelog-group-fitment-e2e-\(UUID().uuidString)",
                                       isDirectory: true)
            let store = DocumentStore(root: storeRoot)
            let fixtureURL = Self.manualsDir.appendingPathComponent("sea_ray_280_manual.pdf")
            let fixedNow = Date(timeIntervalSince1970: 1_764_158_400)
            let queue = JobQueue(
                jobRepo: jobs, documents: documents,
                progressDebounceNanoseconds: 20_000_000,
                nowProvider: { fixedNow }
            )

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
            let captured = CapturingProvider(inner: StubProvider(fixtures: exchanges))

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
                storeRoot: storeRoot, parts: parts, jobs: jobs, queue: queue,
                captured: captured, vessel: vessel, documentId: documentId
            )
        }

        private let emptyEnvelope = "{\"maintenance\":[],\"parts\":[]}"

        /// Chunk 0 answers the way a v2-era reader did: the exploded-view
        /// header re-emitted as a "part" twice (once carrying its own
        /// group, once without), plus two real parts — one under the
        /// group header, one loose.
        @Test("group headers re-emitted as parts are dropped; parts keep group + fitment")
        func headersSuppressedAndPartsStamped() async throws {
            let scripted = """
            {"maintenance":[],"parts":[\
            {"part_number":"807945","name":"Group 1 — Cylinder and Crank Case Group","page":4,"category":"Engine","group":"Group 1 — Cylinder and Crank Case Group"},\
            {"part_number":"1","name":"Group 1 — Cylinder and Crank Case Group","page":4,"category":"Engine"},\
            {"part_number":"18-6094","name":"Thermostat","page":5,"category":"Engine","group":" Group 1 — Cylinder and Crank Case Group "},\
            {"part_number":"99-1","name":"Zinc anode","page":7}]}
            """
            let f = try await makeHarness(variantScope: "4.3 MPI") { chunk in
                chunk == 0 ? scripted : self.emptyEnvelope
            }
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
            let rows = try await f.parts.list(vesselID: f.vessel.id)
            // Only the two real parts survive — the header lines never
            // become rows, with or without a part number of their own.
            #expect(Set(rows.compactMap(\.partNumber)) == ["18-6094", "99-1"])
            let thermostat = try #require(rows.first { $0.partNumber == "18-6094" })
            #expect(thermostat.partsGroup == "Group 1 — Cylinder and Crank Case Group",
                    "the enclosing group rides on the part, trimmed")
            let anode = try #require(rows.first { $0.partNumber == "99-1" })
            #expect(anode.partsGroup == nil, "a part under no header keeps a nil group")
            // Fitment = the owner-picked scope (this vessel stores no
            // make/model words, so nothing else is glued on).
            #expect(thermostat.fitment == "4.3 MPI")
            #expect(anode.fitment == "4.3 MPI")
            // The requests really carried the v3 group instruction.
            let asked = await f.captured.systems
            #expect(!asked.isEmpty)
            for system in asked {
                #expect(system.contains("manual-learn.v3"))
                #expect(system.contains("never emit one as a part"))
                #expect(system.contains("apply to 4.3 MPI"))
            }
        }
    }
#endif
