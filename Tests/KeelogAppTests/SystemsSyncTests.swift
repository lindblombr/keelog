import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogPersistence

/// docs/02 §18 hosted: the boat editor's systems sync — owners can carry
/// any number of engines/gensets and any other systems, rename them, and
/// only remove what nothing references.
@Suite("Boat editor systems sync (§18)")
struct SystemsSyncTests {
    @MainActor
    private static func makeRig() async throws -> (SQLDB, Vessel, SystemRepo) {
        let db = try SQLDB.openMemory()
        try await db.migrate()
        let vessel = try await VesselRepo(db: db).insert(Vessel(id: UUID(), name: "Six-Cylinder Story"))
        return (db, vessel, SystemRepo(db: db))
    }

    @Test("rename, recategorize, add two gensets, drop an unused node")
    func fullSync() async throws {
        let (db, vessel, repo) = try await Self.makeRig()
        let port = try await repo.insert(SystemNode(id: UUID(), vesselId: vessel.id, kind: .engine, name: "Port", sort: 0))
        let stbd = try await repo.insert(SystemNode(id: UUID(), vesselId: vessel.id, kind: .engine, name: "Starboard", sort: 1))
        let spare = try await repo.insert(SystemNode(id: UUID(), vesselId: vessel.id, kind: .other, name: "Old Radar", sort: 2))

        let left = try await VesselEditorSheet.syncSystems([
            .init(id: port.id, kind: .engine, name: "Port — 5.7 GI"),   // renamed
            .init(id: stbd.id, kind: .drivetrain, name: "Starboard"),    // recategorized
            .init(id: nil, kind: .genset, name: "Genset 1"),             // added
            .init(id: nil, kind: .genset, name: "Genset 2"),             // added
        ], into: vessel.id, repo: repo)

        #expect(left.isEmpty) // "Old Radar" was unreferenced → removed
        let after = try await repo.list(vesselID: vessel.id)
        #expect(after.map(\.name) == ["Port — 5.7 GI", "Starboard", "Genset 1", "Genset 2"])
        #expect(after.first { $0.name == "Starboard" }?.kind == .drivetrain)
        #expect(after.first { $0.name == "Genset 2" }?.id != port.id)
        #expect(try await repo.fetch(id: spare.id) == nil)
    }

    @Test("a node with history is never dropped silently — its name comes back")
    func referencedNodeSurvives() async throws {
        let (db, vessel, repo) = try await Self.makeRig()
        let busy = try await repo.insert(SystemNode(id: UUID(), vesselId: vessel.id, kind: .genset, name: "Genset", sort: 0))
        _ = try await WorkItemRepo(db: db).insert(WorkItem(
            vesselId: vessel.id, systemId: busy.id,
            performedOn: Date(timeIntervalSince1970: 1_755_000_000),
            description: "Zincs", state: .confirmed, source: .manual
        ))

        let left = try await VesselEditorSheet.syncSystems([], into: vessel.id, repo: repo)

        #expect(left == ["Genset"])
        #expect(try await repo.fetch(id: busy.id) != nil)
    }
}
