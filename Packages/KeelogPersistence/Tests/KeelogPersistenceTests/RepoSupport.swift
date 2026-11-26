import Foundation
import KeelogKeychain
import Testing

@testable import KeelogPersistence
import KeelogDomain

/// Shared fixtures for the WI-004 repository tests: everything is built
/// through the repos themselves onto a migrated `:memory:` DB (WI-003
/// seam), so a broken repo cannot quietly "fix" another repo's fixture.

func fixedDate(_ iso: String) -> Date {
    guard let date = KeelogDate.parseDateTime(iso) else {
        preconditionFailure("bad test date literal: \(iso)")
    }
    return date
}

func seedVessel(_ db: SQLDB, name: String = "Test Boat") async throws -> Vessel {
    try await VesselRepo(db: db).insert(Vessel(name: name))
}

func seedSystem(_ db: SQLDB, vessel: Vessel, kind: SystemNode.SystemKind = .engine, name: String = "Port engine", sort: Int = 0) async throws -> SystemNode {
    try await SystemRepo(db: db).insert(SystemNode(vesselId: vessel.id, kind: kind, name: name, sort: sort))
}

func seedDocument(
    _ db: SQLDB,
    vessel: Vessel? = nil,
    kind: VesselDocument.DocumentKind = .invoice,
    sha: String? = nil
) async throws -> VesselDocument {
    try await DocumentRepo(db: db).insert(
        VesselDocument(
            vesselId: vessel?.id,
            kind: kind,
            filename: "invoice-\(UUID().uuidString.prefix(6)).pdf",
            mime: "application/pdf",
            sha256: sha ?? UUID().uuidString.lowercased() + UUID().uuidString.lowercased(),
            storedPath: "documents/\(UUID().uuidString).pdf"
        )
    )
}

func makeWorkItem(
    vessel: Vessel,
    systemID: UUID? = nil,
    documentID: UUID? = nil,
    performedOn: String = "2026-02-15",
    description: String = "Replaced raw-water pump impeller",
    taskCode: String? = "impeller",
    state: WorkItem.State = .needsReview,
    isMaintenance: Bool = true,
    source: WorkItem.Source = .extraction,
    provenance: Provenance? = nil,
    lineCost: Double? = 189.50
) -> WorkItem {
    WorkItem(
        vesselId: vessel.id,
        systemId: systemID,
        documentId: documentID,
        performedOn: fixedDate(performedOn),
        description: description,
        taskCode: taskCode,
        state: state,
        isMaintenance: isMaintenance,
        source: source,
        provenance: provenance ?? Provenance(documentId: documentID, page: 2, quote: "impeller replaced"),
        createdAt: fixedDate("2026-02-16T09:00:00Z"),
        updatedAt: fixedDate("2026-02-16T09:00:00Z")
    )
}

/// Minimal SecretStore whose `delete` always fails — exercises §10's
/// "couldn't remove key" warning path.
struct FailingSecretStore: SecretStore {
    struct Boom: Error {}

    func get(account: String) throws -> String? { nil }
    func set(_ secret: String, account: String) throws {}
    func delete(account: String) throws { throw Boom() }
}
