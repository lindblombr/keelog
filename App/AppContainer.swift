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

    let documentStore: DocumentStore
    let providerSettings: ProviderSettingsService
    let jobQueue: JobQueue
    let intake: ImportPipeline

    /// Feature view-models (MainActor @Observable per §13).
    let intakeVM: IntakeViewModel
    let jobsVM: JobsViewModel
    let settingsVM: SettingsViewModel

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

        let documentStore = DocumentStore(root: paths.documentsRoot)
        let providerSettings = ProviderSettingsService(db: db, secrets: secrets)
        let jobQueue = JobQueue(jobRepo: jobRepo, documents: documents)
        // WI-008 registers the real `invoiceExtract` handler here (before
        // resumeAll). Until then, invoice jobs wait `queued` — never lost,
        // never faked. §11 resume-on-launch for every kind that IS wired.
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
            documentStore: documentStore, providerSettings: providerSettings,
            jobQueue: jobQueue, intake: intake
        )
        return container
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
        documentStore: DocumentStore,
        providerSettings: ProviderSettingsService,
        jobQueue: JobQueue,
        intake: ImportPipeline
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
        self.documentStore = documentStore
        self.providerSettings = providerSettings
        self.jobQueue = jobQueue
        self.intake = intake
        self.intakeVM = IntakeViewModel(intake: intake)
        self.jobsVM = JobsViewModel(jobQueue: jobQueue)
        self.settingsVM = SettingsViewModel(settings: settings, vessels: vessels)
    }
}
