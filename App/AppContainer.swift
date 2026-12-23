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
    /// SchemaV6 wave: the Parts pane's offers reader (provider-side
    /// search when the helper can do it, Keelog's own web browsing when
    /// it can't; call-log recorded). Built in `bootstrap`; the Parts
    /// view injects it into its view-model alongside `jobQueue`.
    let partResearch: PartResearch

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
    /// WI-014 (FR-8): Settings ▸ AI helper, the rolling call log behind
    /// "What Keelog sends", and the transport-backoff wait the Jobs
    /// panel surfaces as "Waiting to retry".
    let aiVM: AIHelperViewModel
    let callLog: CallLogRepo
    let waits: HelperWaitCenter
    /// WI-014: File ▸ Export/Import Vessel Data… (WI-010 deferral closed).
    let dataVM: DataTransferViewModel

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

        // Signing reality (2026-11-26): the ad-hoc + sandbox combination has
        // no application-identifier/keychain-access-groups entitlement, so
        // securityd rejects data-protection Keychain writes (-34018). Until
        // Developer ID signing lands (release checklist), target the login
        // Keychain — still securityd-mediated, still never on disk here.
        // KEELOG_KEYCHAIN_DP=1 forces the data-protection path back on.
        let secrets: any SecretStore =
            environment["KEELOG_INMEMORY_SECRETS"] == "1"
                ? InMemorySecretStore()
                : KeychainStore(usesDataProtectionKeychain: environment["KEELOG_KEYCHAIN_DP"] == "1")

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
#if DEBUG
        // Disposable entitlement verification (dev-only, env-gated):
        // KEELOG_KEYCHAIN_SELFTEST=1 runs a real SecItem round trip in the
        // actual sandboxed, ad-hoc-signed bundle, prints the verdict, and
        // exits before touching the database. Used to confirm the
        // keychain-access-groups entitlement (-34018 root cause).
        if environment["KEELOG_KEYCHAIN_SELFTEST"] == "1" {
            let acct = "selftest-\(UUID().uuidString)"
            do {
                try secrets.set("selftest-value", account: acct)
                let back = try secrets.get(account: acct)
                try secrets.delete(account: acct)
                print("KEYCHAIN SELFTEST: OK dp=\(environment["KEELOG_KEYCHAIN_DP"] == "1") roundtrip=\(back == "selftest-value")")
                exit(0)
            } catch {
                print("KEYCHAIN SELFTEST: FAIL \(String(describing: error))")
                exit(1)
            }
        }
#endif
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
        // WI-014: rolling call log (trust screen) + the backoff-wait
        // surface the Jobs panel reads. Every provider chat the App makes
        // — live or stub-replayed — goes through `CallRecordingClient`.
        let callLog = CallLogRepo(db: db)
        let waits = HelperWaitCenter()
        /// Plan builder shared by all three pipelines: resolve the helper,
        /// surface transport backoff through `waits`, and wrap the client
        /// for the call log under the given `purpose` — so each call kind
        /// gets its own honest label on the trust screen.
        let planProvider: @Sendable (CallRecordingClient.Purpose) async
            -> (
                client: any ProviderClient, capabilities: Capabilities,
                visionModel: String?, helperName: String?
            )? = { purpose in
            if let stubFile, let stub = try? StubProvider(fixtureFile: stubFile) {
                return (
                    CallRecordingClient(
                        inner: stub, purpose: purpose, helperLabel: "Demo replay",
                        defaultModelName: nil, log: callLog
                    ),
                    Capabilities(), nil, "Demo replay"
                )
            }
            guard let resolved = await AppContainer.resolveHelper(
                settings: providerSettings, secrets: secrets, waits: waits
            ) else { return nil }
            return (
                CallRecordingClient(
                    inner: resolved.client, purpose: purpose,
                    helperLabel: resolved.endpoint.label,
                    defaultModelName: resolved.endpoint.defaultModel, log: callLog
                ),
                resolved.capabilities, resolved.endpoint.visionModel,
                resolved.endpoint.label
            )
        }
        let extractor = InvoiceExtractionPipeline(
            deps: .init(
                store: documentStore, documents: documents, invoices: invoices,
                workItems: workItems, hours: hours, taskCodes: taskCodes,
                systems: systems, vessels: vessels
            ),
            provider: {
                guard let plan = await planProvider(.invoice) else { return nil }
                return .init(
                    client: plan.client, capabilities: plan.capabilities,
                    visionModel: plan.visionModel, helperName: plan.helperName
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
            guard let plan = await planProvider(.manual) else { return nil }
            return .init(
                client: plan.client, capabilities: plan.capabilities,
                visionModel: plan.visionModel, helperName: plan.helperName
            )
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
                guard let plan = await planProvider(.lookup) else { return nil }
                return .init(client: plan.client, capabilities: plan.capabilities, helperName: plan.helperName)
            }
        )
        await jobQueue.register(kind: .scheduleLookup, handler: ScheduleLookup.jobHandler(lookup))
        // SchemaV6 wave: part web research. The interactive offers reader
        // is built from the SAME plan builder the jobs use (same helper
        // resolution, same call-log wrapper, same backoff surface); the
        // low-priority `partEnrich` handler drafts part descriptions into
        // `notes_draft` only. Registered BEFORE resumeAll (WI-007). Both
        // carry Keelog's own web browser: with a helper that cannot
        // search, Keelog fetches DuckDuckGo results + top pages itself
        // and the helper only reads what Keelog fetched.
        let partResearch = PartResearch(
            parts: parts,
            provider: {
                guard let plan = await planProvider(.partOffers) else { return nil }
                return .init(client: plan.client, capabilities: plan.capabilities, helperName: plan.helperName)
            },
            webLookup: NativeWebLookup()
        )
        let enricher = PartEnrichPipeline(
            deps: .init(parts: parts, vessels: vessels),
            provider: {
                guard let plan = await planProvider(.partEnrich) else { return nil }
                return .init(client: plan.client, capabilities: plan.capabilities, helperName: plan.helperName)
            },
            webLookup: NativeWebLookup()
        )
        await jobQueue.register(kind: .partEnrich, handler: PartEnrich.jobHandler(enricher))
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
            jobQueue: jobQueue, intake: intake, partResearch: partResearch, costGuard: costGuard,
            callLog: callLog, waits: waits,
            manualProvider: manualProvider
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
        // WI-014: the Test button builds its client the same way real
        // jobs do — the seam exists so hosted tests can swap in stubs.
        container.aiVM.clientFactory = { endpoint, code in
            AppContainer.rawClient(endpoint: endpoint, apiKey: code, waits: waits)
        }
        return container
    }

    /// Job-time helper resolution: the first enabled endpoint whose access
    /// code is actually present, wired per its protocol. nil ⇒ the job
    /// fails visibly ("no helper configured") and the document survives.
    /// `waits` (WI-014) makes the transport's backoff sleeps visible to
    /// the Jobs panel; the returned endpoint lets callers label their
    /// call-log rows honestly.
    nonisolated static func resolveHelper(
        settings: ProviderSettingsService,
        secrets: any SecretStore,
        waits: HelperWaitCenter? = nil
    ) async -> (endpoint: ProviderEndpoint, client: any ProviderClient, capabilities: Capabilities)? {
        // Selection order (user bug 2026-11-26): the endpoint the owner
        // actually configured wins — the default endpoint first, then any
        // enabled endpoint whose access code is present. The old form only
        // ever probed `firstEnabled()`, so a second enabled preset row
        // without a code (e.g. an untouched OpenAI preset) shadowed the
        // working bigmac endpoint and jobs died with "no helper".
        let all = (try? await settings.list()) ?? []
        let defaultId = try? await settings.defaultEndpointId()
        let usable = all.filter { ep in
            guard ep.enabled, URL(string: ep.baseUrl) != nil,
                  let key = try? secrets.get(account: ep.id.uuidString)
            else { return false }
            return !key.isEmpty
        }
        guard let endpoint = usable.first(where: { $0.id == defaultId }) ?? usable.first,
              let apiKey = try? secrets.get(account: endpoint.id.uuidString),
              !apiKey.isEmpty
        else { return nil }
        let caps = Capabilities(
            vision: endpoint.capabilities?.vision ?? false,
            pdf: endpoint.capabilities?.pdf ?? false,
            webSearch: endpoint.capabilities?.webSearch ?? false,
            listModels: endpoint.capabilities?.listModels ?? false
        )
        let effective = await settings.effectiveEndpoint(endpoint)
        let client = rawClient(endpoint: effective, apiKey: apiKey, waits: waits)
        return (effective, client, caps)
    }

    /// Bare wire client for a stored endpoint (no call-log wrapper):
    /// shared by the job-time plan and the Settings Test button, which
    /// wraps it itself. `waits` routes the retry backoff through the
    /// `ProviderTransport.sleeper` seam so a waiting job reads honestly.
    nonisolated static func rawClient(
        endpoint: ProviderEndpoint, apiKey: String, waits: HelperWaitCenter?
    ) -> any ProviderClient {
        guard let baseURL = URL(string: endpoint.baseUrl) else {
            return UnreachableClient()
        }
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
            // WI bug-fix (user repro 2026-11-26): the saved per-endpoint
            // insecure flag was dropped here, so the transport refused the
            // user's http:// endpoint before any request left and the UI
            // blamed the network. The row is the source of truth.
            allowInsecure: endpoint.allowInsecure,
            capabilities: caps
        )
        var sleeper: ProviderTransport.Sleeper?
        if let waits {
            sleeper = { seconds in
                await waits.noteWait(seconds: seconds)
                if seconds > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                }
            }
        }
        return endpoint.wire == .anthropic
            ? ProviderWire.anthropic(config, sleeper: sleeper)
            : ProviderWire.openAI(config, sleeper: sleeper)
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
        partResearch: PartResearch,
        costGuard: CostGuardPromptCenter,
        callLog: CallLogRepo,
        waits: HelperWaitCenter,
        manualProvider: @escaping @Sendable () async -> ManualLearningPipeline.ProviderPlan?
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
        self.partResearch = partResearch
        self.costGuard = costGuard
        self.intakeVM = IntakeViewModel(intake: intake)
        self.jobsVM = JobsViewModel(jobQueue: jobQueue, waits: waits)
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
            jobQueue: jobQueue,
            // Variant scoping: the coverage check reuses the exact seam
            // the manualLearn handler resolves its helper through (same
            // plan builder, same call log + backoff surface).
            scopeHelper: manualProvider,
            maintenance: maintenance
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
        self.callLog = callLog
        self.waits = waits
        self.aiVM = AIHelperViewModel(
            providerSettings: providerSettings, secrets: secrets, callLog: callLog
        )
        self.dataVM = DataTransferViewModel(
            db: db, store: documentStore, vessels: vessels
        )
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

/// Fallback client for an endpoint whose stored address can no longer be
/// parsed (shouldn't happen — validated on write): every call fails with
/// plain, secret-free copy instead of force-unwrapping.
private struct UnreachableClient: ProviderClient {
    func chat(_ req: ChatRequest) async throws -> ChatResponse {
        throw KeelogAI.KeelogError.provider(.transport(
            "The saved server address can’t be used. Open Settings ▸ AI helper and check it."
        ))
    }
    func listModels() async throws -> [ModelInfo] {
        throw KeelogAI.KeelogError.provider(.transport("The saved server address can’t be used."))
    }
    func probe() async throws -> Capabilities { Capabilities() }
}
