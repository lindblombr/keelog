import Foundation
import PDFKit
import Testing

@testable import Keelog
import KeelogDomain
import KeelogKeychain
import KeelogPersistence
import KeelogPipelines

/// Shared fixtures for the WI-012b suites (Manuals view-model, maintenance
/// review queue, jobs panel). Real repositories on a migrated `:memory:`
/// DB + a real `JobQueue` actor — the VMs are exercised against the same
/// storage and queue the app wires.

let manualFixedNow = fixedHistoryDate("2026-11-26T12:00:00Z")

struct ManualFixture {
    var db: SQLDB
    var vessel: Vessel
    var engine: SystemNode
    var genset: SystemNode
    var store: DocumentStore
    var documents: DocumentRepo
    var maintenance: MaintenanceRepo
    var taskCodes: TaskCodeRepo
    var settings: SettingsRepo
    var providerSettings: ProviderSettingsService
    var queue: JobQueue
    var jobs: JobRepo

    @MainActor
    func makeManualsVM() -> ManualsViewModel {
        ManualsViewModel(
            documents: documents, vessels: VesselRepo(db: db), settings: settings,
            providerSettings: providerSettings, documentStore: store, jobQueue: queue
        )
    }

    @MainActor
    func makeReviewVM() -> MaintenanceReviewModel {
        MaintenanceReviewModel(
            maintenance: maintenance, systems: SystemRepo(db: db),
            vessels: VesselRepo(db: db), documents: documents,
            taskCodes: taskCodes, settings: settings, documentStore: store
        )
    }
}

func makeManualFixture(vesselName: String = "Test Sea Ray") async throws -> ManualFixture {
    let db = try SQLDB.openMemory()
    try await db.migrate()
    _ = try await TaskCodeRepo(db: db).seedBuiltinTaxonomy()
    let vessel = try await VesselRepo(db: db).insert(Vessel(name: vesselName))
    let engine = try await SystemRepo(db: db).insert(
        SystemNode(vesselId: vessel.id, kind: .engine, name: "Engine", sort: 0)
    )
    let genset = try await SystemRepo(db: db).insert(
        SystemNode(vesselId: vessel.id, kind: .genset, name: "Generator", sort: 1)
    )
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("keelog-manual-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = DocumentStore(root: root)
    let queue = JobQueue(
        jobRepo: JobRepo(db: db), documents: DocumentRepo(db: db),
        progressDebounceNanoseconds: 20_000_000, nowProvider: { manualFixedNow }
    )
    return ManualFixture(
        db: db, vessel: vessel, engine: engine, genset: genset, store: store,
        documents: DocumentRepo(db: db), maintenance: MaintenanceRepo(db: db),
        taskCodes: TaskCodeRepo(db: db), settings: SettingsRepo(db: db),
        providerSettings: ProviderSettingsService(db: db, secrets: InMemorySecretStore()),
        queue: queue, jobs: JobRepo(db: db)
    )
}

/// A blank N-page PDF (deterministic page-count for the cost chip).
func blankPDFData(pages: Int) -> Data {
    let doc = PDFDocument()
    for index in 0..<pages { doc.insert(PDFPage(), at: index) }
    guard let data = doc.dataRepresentation() else {
        preconditionFailure("could not build blank PDF")
    }
    return data
}

/// Ingest a manual document through the real DocumentStore + repo.
@discardableResult
func seedManualDocument(
    _ fixture: ManualFixture,
    filename: String = "engine_manual.pdf",
    pages: Int = 212,
    status: VesselDocument.DocumentStatus = .pending,
    withVessel: Bool = true
) async throws -> VesselDocument {
    let stored = try await fixture.store.ingest(
        data: blankPDFData(pages: pages), filename: filename, mimeHint: "application/pdf"
    )
    return try await fixture.documents.insert(VesselDocument(
        vesselId: withVessel ? fixture.vessel.id : nil,
        kind: .manual,
        manualKind: .engine,
        filename: filename,
        mime: "application/pdf",
        sha256: stored.sha256,
        storedPath: stored.storedPath,
        importedAt: manualFixedNow,
        status: status
    ))
}

@discardableResult
func seedInvoiceDocument(_ fixture: ManualFixture) async throws -> VesselDocument {
    let stored = try await fixture.store.ingest(
        data: blankPDFData(pages: 2), filename: "invoice.pdf", mimeHint: "application/pdf"
    )
    return try await fixture.documents.insert(VesselDocument(
        vesselId: fixture.vessel.id,
        kind: .invoice,
        filename: "invoice.pdf",
        mime: "application/pdf",
        sha256: stored.sha256,
        storedPath: stored.storedPath,
        status: .needsReview
    ))
}

/// Seed a maintenance row through the real repo.
@discardableResult
func seedMaintenance(
    _ fixture: ManualFixture,
    title: String,
    basis: MaintenanceItem.Basis,
    state: MaintenanceItem.State = .needsReview,
    months: Int? = 12,
    hours: Double? = nil,
    dueMonth: Int? = nil,
    quoteVerified: Bool? = true,
    quote: String? = "Change the engine oil and filter every 100 operating hours.",
    page: Int? = 6,
    documentID: UUID? = nil,
    url: String? = nil,
    detail: String? = nil,
    taskCode: String? = nil
) async throws -> MaintenanceItem {
    try await fixture.maintenance.insert(MaintenanceItem(
        vesselId: fixture.vessel.id,
        systemId: fixture.engine.id,
        title: title,
        detail: detail ?? (quoteVerified == false ? ManualCopy.quoteNotVerified : nil),
        taskCode: taskCode,
        intervalMonths: months,
        intervalHours: hours,
        dueMonth: dueMonth,
        basis: basis,
        state: state,
        provenance: Provenance(
            documentId: documentID ?? fixture.vessel.id,
            page: page,
            quote: quote,
            url: url,
            sourceName: url == nil ? nil : "example.com",
            quoteVerified: quoteVerified
        ),
        enabled: true
    ))
}
