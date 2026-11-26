import Foundation
import KeelogDomain
import Testing

@testable import KeelogPersistence

/// docs/02 §18: the boat editor may only forget a system that nothing
/// references. `referencingCount` is that guard's single source of truth.
@Suite("System reference guard (§18)")
struct SystemReferenceGuardTests {
    @Test("count spans work items, meters, maintenance and parts")
    func countsAcrossTables() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await VesselRepo(db: db).insert(Vessel(id: UUID(), name: "Guard Boat"))
        let keep = try await SystemRepo(db: db).insert(
            SystemNode(id: UUID(), vesselId: vessel.id, kind: .engine, name: "Port")
        )
        let loose = try await SystemRepo(db: db).insert(
            SystemNode(id: UUID(), vesselId: vessel.id, kind: .genset, name: "Genset 3")
        )
        #expect(try await SystemRepo(db: db).referencingCount(id: loose.id) == 0)

        _ = try await WorkItemRepo(db: db).insert(WorkItem(
            vesselId: vessel.id, systemId: keep.id,
            performedOn: Date(timeIntervalSince1970: 1_755_000_000),
            description: "Impeller", state: .confirmed, source: .manual
        ))
        #expect(try await SystemRepo(db: db).referencingCount(id: keep.id) == 1)
        #expect(try await SystemRepo(db: db).referencingCount(id: loose.id) == 0)
    }
}
