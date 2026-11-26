import Foundation
import KeelogAI
import KeelogDomain
import KeelogKeychain
import KeelogPersistence
import KeelogPipelines
import Observation

/// Composition root (architecture §13): builds the database, runs
/// migrations + the taxonomy seed, wires repos, the document store, the
/// provider settings service (Keychain-backed secrets), the persistent
/// JobQueue (with §11 resume-on-launch), and the intake pipeline — then
/// injects everything via `.environment`.
///
/// Environment overrides (tests/Eval, documented in
/// docs/03-work-items/contract_notes/WI-007-intake-jobqueue.md):
/// - `KEELOG_DATA_ROOT` — data directory instead of the sandbox container.
/// - `KEELOG_INMEMORY_SECRETS=1` — InMemorySecretStore instead of the real
///   Keychain (tests never touch the user's Keychain).
@MainActor
@Observable
final class AppContainer {
    let paths: KeelogPaths
    let db: SQLDB
    let secrets: any SecretStore

    let vessels: VesselRepo
    let systems: SystemRepo
    let documents: DocumentRepo
    let jobRepo: JobRepo
    let settings: SettingsRepo
    let taskCodes: TaskCodeRepo
    let invoices: InvoiceRepo
    let workItems: WorkItemRepo
    let hours: HourRepo
    let maintenance: MaintenanceRepo
    let parts: PartsRepo
    /// WI-013: work↔schedule pairs (suggestions + confirmed links).
    let matches: MatchRepo
    let chunks: LearnedChunkRepo

    let documentStore: DocumentStore
    let providerSettings: ProviderSettingsService
    let jobQueue: JobQueue
    let intake: ImportPipeline

    /// Feature view-models (MainActor @Observable per §13).
    let intakeVM: IntakeViewModel
    let jobsVM: JobsViewModel
    let settingsVM: SettingsViewModel
    let historyVM: HistoryViewModel
    let hoursVM: HoursViewModel
    /// WI-013: the Maintenance Status board (scheduler-backed).
    let statusVM: StatusViewModel
    let manualsVM: ManualsViewModel
    let maintenanceReviewVM: MaintenanceReviewModel
    let costGuard: CostGuardPromptCenter
    /// WI-014 first-run tour + boat-menu plumbing.
    let onboardingVM: OnboardingViewModel
    let shell: AppShell

    /// Full launch sequence (async: migration + taxonomy seed + resumeAll
    /// are actor hops). Construction order per the WI-007 contract:
    /// DB → migrate → seed → repos → DocumentStore → ProviderSettingsService
    /// (SecretStore injected) → JobQueue → resumeAll() → ImportPipeline.
    static func bootstrap() async throws -> AppContainer {
        let environment = ProcessInfo.processInfo.environment
        let root: URL
        if let override = environment["KEELOG_DATA_ROOT"], !override.isEmpty {
            let url = URL(fileURLWithPath: override, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            root = url
        } else {
            root = try KeelogPaths.defaultRoot()
        }
        let paths = KeelogPaths(root: root)

        let db = try SQLDB(fileURL: paths.databaseURL)
        try await db.migrate(registry: Migrations.all)

        let secrets: any SecretStore =
            environment["KEELOG_INMEMORY_SECRETS"] == "1" ? InMemorySecretStore() : KeychainStore()

        let vessels = VesselRepo(db: db)
        let systems = SystemRepo(db: db)
        let documents = DocumentRepo(db: db)
        let jobRepo = JobRepo(db: db)
        let settings = SettingsRepo(db: db)
        let taskCodes = TaskCodeRepo(db: db)
        _ = try await taskCodes.seedBuiltinTaxonomy()   // idempotent (WI-004 note)
        let invoices = InvoiceRepo(db: db)
        let workItems = WorkItemRepo(db: db)
        let hours = HourRepo(db: db)
        let maintenance = MaintenanceRepo(db: db)
        let parts = PartsRepo(db: db)
        let matches = MatchRepo(db: db)
        let chunks = LearnedChunkRepo(db: db)

        let documentStore = DocumentStore(root: paths.documentsRoot)
        let providerSettings = ProviderSettingsService(db: db, secrets: secrets)
        let jobQueue = JobQueue(jobRepo: jobRepo, documents: documents)
        // WI-008: the real `invoiceExtract` handler, registered BEFORE
        // resumeAll (WI-007 contract) so §11 resume-on-launch sees it too.
        let costGuard = CostGuardPromptCenter()
        // Debug/Eval hook (documented in the WI-007 contract note, used by
        // the gated XCUITest): a recorded provider replay instead of live
        // endpoints. Never set in normal use. One fixture stands in for
        // every pipeline kind (WI-012b: the manual UI test points it at the
        // manual recording).
        let stubFile = environment["KEELOG_UI_STUB_FIXTURE"].flatMap {
            $0.isEmpty ? nil : URL(fileURLWithPath: $0)
        }
        let extractor = InvoiceExtractionPipeline(
            deps: .init(
                store: documentStore, documents: documents, invoices: invoices,
                workItems: workItems, hours: hours, taskCodes: taskCodes,
                systems: systems, vessels: vessels
            ),
            provider: {
                if let stubFile, let stub = try? StubProvider(fixtureFile: stubFile) {
                    return .init(client: stub, capabilities: Capabilities(), visionModel: nil)
                }
                return await AppContainer.extractionPlan(
                    settings: providerSettings, secrets: secrets
                )
            },
            costGuard: CostGuardPromptCenter.guardPolicy(center: costGuard)
        )
        await jobQueue.register(kind: .invoiceExtract, handler: InvoiceExtraction.jobHandler(extractor))
        // WI-012b: the `manualLearn` + `scheduleLookup` handlers, registered
        // BEFORE resumeAll (WI-007 contract) so §11 resume-on-launch re-runs
        // them too. The pipeline owns cancel-at-boundary; the App only
        // enqueues (ManualsViewModel) and renders progress (JobsView).
        let manualProvider: @Sendable () async -> ManualLearningPipeline.ProviderPlan? = {
            if let stubFile, let stub = try? StubProvider(fixtureFile: stubFile) {
                return .init(client: stub, capabilities: Capabilities(), visionModel: nil)
            }
            guard let plan = await AppContainer.extractionPlan(
                settings: providerSettings, secrets: secrets
            ) else { return nil }
            return .init(client: plan.client, capabilities: plan.capabilities, visionModel: plan.visionModel)
        }
        let learner = ManualLearningPipeline(
            deps: .init(
                store: documentStore, documents: documents, systems: systems,
                vessels: vessels, maintenance: maintenance, parts: parts,
                chunks: chunks, queue: jobQueue
            ),
            provider: manualProvider,
            costGuard: CostGuardPromptCenter.guardPolicy(center: costGuard)
        )
        await jobQueue.register(kind: .manualLearn, handler: ManualLearning.jobHandler(learner))
        let lookup = ScheduleLookupPipeline(
            deps: .init(
                documents: documents, vessels: vessels, systems: systems,
                maintenance: maintenance
            ),
            provider: {
                let plan = await manualProvider()
                guard let plan else { return nil }
                return .init(client: plan.client, capabilities: plan.capabilities)
            }
        )
        await jobQueue.register(kind: .scheduleLookup, handler: ScheduleLookup.jobHandler(lookup))
        _ = try await jobQueue.resumeAll()

        let intake = ImportPipeline(
            store: documentStore,
            documents: documents,
            vessels: vessels,
            systems: systems,
            settings: settings,
            queue: jobQueue
        )
        let container = AppContainer(
            paths: paths, db: db, secrets: secrets,
            vessels: vessels, systems: systems, documents: documents,
            jobRepo: jobRepo, settings: settings, taskCodes: taskCodes,
            invoices: invoices, workItems: workItems, hours: hours,
            maintenance: maintenance, parts: parts, matches: matches, chunks: chunks,
            documentStore: documentStore, providerSettings: providerSettings,
            jobQueue: jobQueue, intake: intake, costGuard: costGuard
        )
        // WI-009 (FR-5 "recalc on hour edits"): hour-log mutations push
        // a History reload through this seam — the "≈N h at service"
        // column re-resolves from HoursResolver, nothing is stored.
        container.hoursVM.onHoursChanged = { [weak container] in
            await container?.historyVM.reload()
        }
        // WI-012b (FR-6 Flow C): a manual that just landed (or just got a
        // boat) gets the "Learn vessel features?" offer — a question the
        // owner answers, never an auto-start.
        container.intakeVM.onManualCandidates = { ids in
            Task { [weak container] in
                await container?.manualsVM.offerLearnAfterImport(documentIDs: ids)
            }
        }
        // WI-013: every path that makes work/schedule official runs the
        // matcher through these seams (invoice accepts call MatchHooks
        // directly — InvoiceReviewModel already owns the container).
        container.historyVM.onWorkLogged = { [weak container] item in
            guard let container else { return }
            await MatchHooks.afterWorkAccepted(item, container)
        }
        container.maintenanceReviewVM.onScheduleConfirmed = { [weak container] item in
            guard let container else { return }
            await MatchHooks.afterScheduleAccepted(item, container)
        }
        return container
    }

    /// Job-time helper resolution: the first enabled endpoint whose access
    /// code is actually present, wired per its protocol. nil ⇒ the job
    /// fails visibly ("no helper configured") and the document survives.
    nonisolated static func extractionPlan(
        settings: ProviderSettingsService,
        secrets: any SecretStore
    ) async -> InvoiceExtractionPipeline.ProviderPlan? {
        guard let endpoint = try? await settings.firstEnabled(), endpoint.enabled,
              let apiKey = try? secrets.get(account: endpoint.id.uuidString),
              !apiKey.isEmpty,
              let baseURL = URL(string: endpoint.baseUrl)
        else { return nil }
        let caps = Capabilities(
            vision: endpoint.capabilities?.vision ?? false,
            pdf: endpoint.capabilities?.pdf ?? false,
            webSearch: endpoint.capabilities?.webSearch ?? false,
            listModels: endpoint.capabilities?.listModels ?? false
        )
        let config = ProviderConfig(
            baseURL: baseURL,
            apiKey: apiKey,
            defaultModel: endpoint.defaultModel ?? "",
            visionModel: endpoint.visionModel,
            capabilities: caps
        )
        let client = endpoint.wire == .anthropic
            ? ProviderWire.anthropic(config)
            : ProviderWire.openAI(config)
        return .init(client: client, capabilities: caps, visionModel: endpoint.visionModel)
    }

    private init(
        paths: KeelogPaths,
        db: SQLDB,
        secrets: any SecretStore,
        vessels: VesselRepo,
        systems: SystemRepo,
        documents: DocumentRepo,
        jobRepo: JobRepo,
        settings: SettingsRepo,
        taskCodes: TaskCodeRepo,
        invoices: InvoiceRepo,
        workItems: WorkItemRepo,
        hours: HourRepo,
        maintenance: MaintenanceRepo,
        parts: PartsRepo,
        matches: MatchRepo,
        chunks: LearnedChunkRepo,
        documentStore: DocumentStore,
        providerSettings: ProviderSettingsService,
        jobQueue: JobQueue,
        intake: ImportPipeline,
        costGuard: CostGuardPromptCenter
    ) {
        self.paths = paths
        self.db = db
        self.secrets = secrets
        self.vessels = vessels
        self.systems = systems
        self.documents = documents
        self.jobRepo = jobRepo
        self.settings = settings
        self.taskCodes = taskCodes
        self.invoices = invoices
        self.workItems = workItems
        self.hours = hours
        self.maintenance = maintenance
        self.parts = parts
        self.matches = matches
        self.chunks = chunks
        self.documentStore = documentStore
        self.providerSettings = providerSettings
        self.jobQueue = jobQueue
        self.intake = intake
        self.costGuard = costGuard
        self.intakeVM = IntakeViewModel(intake: intake)
        self.jobsVM = JobsViewModel(jobQueue: jobQueue)
        self.settingsVM = SettingsViewModel(settings: settings, vessels: vessels)
        self.historyVM = HistoryViewModel(
            workItems: workItems, hours: hours, systems: systems, vessels: vessels,
            documents: documents, invoices: invoices, taskCodes: taskCodes,
            settings: settings, documentStore: documentStore
        )
        self.hoursVM = HoursViewModel(
            hours: hours, systems: systems, vessels: vessels, settings: settings,
            documents: documents
        )
        self.statusVM = StatusViewModel(
            maintenance: maintenance, workItems: workItems, hours: hours,
            matches: matches, systems: systems, vessels: vessels,
            documents: documents, documentStore: documentStore, settings: settings
        )
        self.manualsVM = ManualsViewModel(
            documents: documents, vessels: vessels, settings: settings,
            providerSettings: providerSettings, documentStore: documentStore,
            jobQueue: jobQueue
        )
        self.maintenanceReviewVM = MaintenanceReviewModel(
            maintenance: maintenance, systems: systems, vessels: vessels,
            documents: documents, taskCodes: taskCodes, settings: settings,
            documentStore: documentStore
        )
        self.onboardingVM = OnboardingViewModel(
            vessels: vessels, systems: systems, settings: settings
        )
        self.shell = AppShell()
    }

    /// Refresh the Boat menu snapshot (menu bar ▸ Boat). Called after
    /// every vessel mutation and on pane load.
    func refreshBoatMenu() async {
        shell.menuVessels = (try? await vessels.list()) ?? []
        shell.currentVesselID = try? await settings.currentVesselId()
    }

    /// Menu-bar "Archive Current Boat" handoff: the working boat just put
    /// away hands the keys to the next live one (same rule as the pane).
    func archiveHandoff(archivedID: UUID) async {
        let rest = ((try? await vessels.list()) ?? []).filter { $0.id != archivedID }
        if shell.currentVesselID == archivedID {
            try? await settings.setCurrentVesselId(rest.first?.id)
        }
        if let name = ((try? await vessels.list(includeArchived: true)) ?? [])
            .first(where: { $0.id == archivedID })?.name {
            shell.notice = UserCopy.boatsArchivedNotice(name)
        }
        await refreshBoatMenu()
    }
}

/// FR-11: before a large picture-mode read burns the helper's allowance,
/// the job asks once through here; the window shows the question as an
/// alert and the job waits (cooperatively) for the tap.
@MainActor
@Observable
final class CostGuardPromptCenter {
    struct Ask: Identifiable {
        let id = UUID()
        let pageCount: Int
        let resume: @Sendable (Bool) -> Void
    }

    private(set) var pending: Ask?

    nonisolated static func guardPolicy(
        center: CostGuardPromptCenter,
        pageThreshold: Int = 8
    ) -> InvoiceExtractionPipeline.CostGuard {
        InvoiceExtractionPipeline.CostGuard(pageThreshold: pageThreshold) { pages, _ in
            await center.ask(pages: pages)
        }
    }

    /// Suspends the job until the user answers (a never-opened prompt
    /// eventually dies with the cancelled job — nothing is sent silently).
    func ask(pages: Int) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            pending = Ask(pageCount: pages) { approved in
                continuation.resume(returning: approved)
            }
        }
    }

    func respond(_ approved: Bool) {
        let ask = pending
        pending = nil
        ask?.resume(approved)
    }
}
