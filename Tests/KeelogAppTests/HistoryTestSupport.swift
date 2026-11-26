import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogPersistence

/// Shared fixtures for the WI-011 view-model suite. Everything is built
/// through the real repositories onto a migrated `:memory:` DB (WI-003
/// seam), so the VM is exercised against the same storage the app uses.

let historyFixedNow = fixedHistoryDate("2026-11-26T12:00:00Z")

func fixedHistoryDate(_ iso: String) -> Date {
    guard let date = KeelogDate.parseDateTime(iso) else {
        preconditionFailure("bad test date literal: \(iso)")
    }
    return date
}

func day(_ ymd: String) -> Date {
    guard let date = KeelogDate.parseDay(ymd) else {
        preconditionFailure("bad test day literal: \(ymd)")
    }
    return date
}

/// A migrated `:memory:` DB with the builtin taxonomy seeded (the VM
/// resolves task labels/groups through `task_codes`).
func historyMigratedDB() async throws -> SQLDB {
    let db = try SQLDB.openMemory()
    try await db.migrate()
    _ = try await TaskCodeRepo(db: db).seedBuiltinTaxonomy()
    return db
}

struct HistoryFixture {
    var db: SQLDB
    var vessel: Vessel
    var port: SystemNode
    var starboard: SystemNode
    var genset: SystemNode
    var store: DocumentStore

    /// Fresh VM wired to the fixture, pointed at the fixture vessel.
    @MainActor
    func makeVM(now: @escaping @Sendable () -> Date = { historyFixedNow }) -> HistoryViewModel {
        HistoryViewModel(
            workItems: WorkItemRepo(db: db),
            hours: HourRepo(db: db),
            systems: SystemRepo(db: db),
            vessels: VesselRepo(db: db),
            documents: DocumentRepo(db: db),
            invoices: InvoiceRepo(db: db),
            taskCodes: TaskCodeRepo(db: db),
            settings: SettingsRepo(db: db),
            documentStore: store,
            now: now
        )
    }
}

func makeHistoryFixture(vesselName: String = "Test Sea Ray") async throws -> HistoryFixture {
    let db = try await historyMigratedDB()
    let vessels = VesselRepo(db: db)
    let systems = SystemRepo(db: db)
    let vessel = try await vessels.insert(Vessel(name: vesselName))
    let port = try await systems.insert(
        SystemNode(vesselId: vessel.id, kind: .engine, name: "Port engine", sort: 0)
    )
    let starboard = try await systems.insert(
        SystemNode(vesselId: vessel.id, kind: .engine, name: "Starboard engine", sort: 1)
    )
    let genset = try await systems.insert(
        SystemNode(vesselId: vessel.id, kind: .genset, name: "Generator", sort: 2)
    )
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("keelog-history-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return HistoryFixture(
        db: db, vessel: vessel, port: port, starboard: starboard, genset: genset,
        store: DocumentStore(root: root)
    )
}

/// A fresh VM whose selection already points at the fixture vessel.
@MainActor
func loadedVM(
    _ fixture: HistoryFixture,
    now: @escaping @Sendable () -> Date = { historyFixedNow }
) async throws -> HistoryViewModel {
    let vm = fixture.makeVM(now: now)
    vm.selectVessel(fixture.vessel.id)
    await vm.reload()
    return vm
}

@discardableResult
func seedWork(
    _ fixture: HistoryFixture,
    db: SQLDB? = nil,
    systemID: UUID? = nil,
    performedOn: String,
    description: String,
    partNumber: String? = nil,
    qty: Double? = nil,
    unitCost: Double? = nil,
    lineCost: Double? = nil,
    taskCode: String? = nil,
    state: WorkItem.State = .confirmed,
    isMaintenance: Bool = true,
    source: WorkItem.Source = .extraction,
    documentID: UUID? = nil,
    provenance: Provenance? = nil,
    createdAt: Date? = nil
) async throws -> WorkItem {
    let database = db ?? fixture.db
    let created = createdAt ?? Date()
    return try await WorkItemRepo(db: database).insert(
        WorkItem(
            vesselId: fixture.vessel.id,
            systemId: systemID ?? fixture.port.id,
            documentId: documentID,
            performedOn: day(performedOn),
            description: description,
            partNumber: partNumber,
            qty: qty,
            unitCost: unitCost,
            lineCost: lineCost,
            taskCode: taskCode,
            state: state,
            isMaintenance: isMaintenance,
            source: source,
            provenance: provenance ?? Provenance(
                documentId: documentID, page: 2, quote: "quote for \(description)"
            ),
            createdAt: created,
            updatedAt: created
        )
    )
}

@discardableResult
func seedHours(
    _ fixture: HistoryFixture,
    systemID: UUID,
    hours: Double,
    recordedOn: String,
    confirmed: Bool = true
) async throws -> HourEntry {
    try await HourRepo(db: fixture.db).insert(
        HourEntry(
            vesselId: fixture.vessel.id, systemId: systemID, hours: hours,
            recordedOn: day(recordedOn), source: .manual, confirmed: confirmed
        )
    )
}

func ids(_ rows: [HistoryRow]) -> [String] { rows.map(\.id.uuidString) }

/// The date a macOS DatePicker yields for a picked calendar day: local
/// noon (the VM contract: local day in ⇒ UTC day stored).
func localNoon(_ ymd: String) -> Date {
    let utc = day(ymd)
    var local = Calendar(identifier: .gregorian)
    local.timeZone = .autoupdatingCurrent
    let parts = {
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(identifier: "UTC")!
        return utcCal.dateComponents([.year, .month, .day], from: utc)
    }()
    let midnight = local.date(from: DateComponents(
        year: parts.year, month: parts.month, day: parts.day
    ))!
    return local.date(byAdding: .hour, value: 12, to: midnight)!
}

@MainActor
func containsDescriptions(_ vm: HistoryViewModel, _ descriptions: [String]) -> Bool {
    Set(vm.filteredHistoryRows.map(\.item.description)) == Set(descriptions)
}
