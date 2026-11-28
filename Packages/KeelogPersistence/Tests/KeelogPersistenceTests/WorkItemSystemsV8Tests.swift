import Foundation
import KeelogDomain
import Testing

@testable import KeelogPersistence

/// SchemaV8 `work_item_systems`: the join table, its backfill, the repo
/// round-trip, CASCADE behaviour, the §18 reference guard and the
/// cost-honesty rail (one row once — never per system).
@Suite("SchemaV8 work_item_systems")
struct WorkItemSystemsV8Tests {
    /// Fresh migrated DB with one vessel and three systems.
    private struct Board {
        let db: SQLDB
        let vessel: Vessel
        let port: SystemNode
        let starboard: SystemNode
        let genset: SystemNode
    }

    private func board() async throws -> Board {
        let db = try await migratedMemoryDB()
        let vessels = VesselRepo(db: db)
        let systems = SystemRepo(db: db)
        let vessel = try await vessels.insert(Vessel(id: UUID(), name: "Twin Screw"))
        let port = try await systems.insert(
            SystemNode(id: UUID(), vesselId: vessel.id, kind: .engine, name: "Port")
        )
        let starboard = try await systems.insert(
            SystemNode(id: UUID(), vesselId: vessel.id, kind: .engine, name: "Starboard")
        )
        let genset = try await systems.insert(
            SystemNode(id: UUID(), vesselId: vessel.id, kind: .genset, name: "Genset")
        )
        return Board(db: db, vessel: vessel, port: port, starboard: starboard, genset: genset)
    }

    private func work(
        _ b: Board, description: String, system: UUID?,
        additional: [UUID] = [], cost: Double? = 100, state: WorkItem.State = .confirmed
    ) -> WorkItem {
        WorkItem(
            vesselId: b.vessel.id, systemId: system, additionalSystemIds: additional,
            performedOn: Date(timeIntervalSince1970: 1_765_000_000),
            description: description, lineCost: cost, state: state, source: .manual
        )
    }

    @Test("v8 backfill: every pre-v8 non-null system_id gets exactly one join row (idempotent OR IGNORE)")
    func v8BackfillsJoinRows() async throws {
        let db = try SQLDB.openMemory()
        // Land exactly v7, then plant rows the way a pre-v8 build wrote
        // them (the work_items column list is unchanged by v8, so the
        // repo path is faithful here).
        #expect(try await db.migrate(upTo: 7) == [1, 2, 3, 4, 5, 6, 7])
        let vessel = try await VesselRepo(db: db).insert(Vessel(id: UUID(), name: "Legacy Twin"))
        let port = try await SystemRepo(db: db).insert(
            SystemNode(id: UUID(), vesselId: vessel.id, kind: .engine, name: "Port")
        )
        let repo = WorkItemRepo(db: db)
        // The pre-v8 writer cannot be WorkItemRepo (it writes join rows
        // now), so plant the rows with the exact pre-v8 statement —
        // precisely what an old build would have written.
        try await db.run(
            "INSERT INTO work_items(id, vessel_id, system_id, document_id, performed_on,"
                + " description, part_number, qty, unit_cost, line_cost, task_code, state,"
                + " is_maintenance, source, provenance, created_at, updated_at)"
                + " VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
            params: [
                UUID().uuidString, vessel.id.uuidString, port.id.uuidString, nil as String?,
                "2025-12-06", "Impeller", nil as String?, nil as Double?, nil as Double?,
                nil as Double?, nil as String?, "confirmed", true, "manual", nil as String?,
                "2025-12-06T00:00:00Z", "2025-12-06T00:00:00Z",
            ]
        )
        try await db.run(
            "INSERT INTO work_items(id, vessel_id, system_id, document_id, performed_on,"
                + " description, part_number, qty, unit_cost, line_cost, task_code, state,"
                + " is_maintenance, source, provenance, created_at, updated_at)"
                + " VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
            params: [
                UUID().uuidString, vessel.id.uuidString, nil as String?, nil as String?,
                "2025-12-06", "Insurance", nil as String?, nil as Double?, nil as Double?,
                nil as Double?, nil as String?, "excludedBookkeeping", false, "manual",
                nil as String?, "2025-12-06T00:00:00Z", "2025-12-06T00:00:00Z",
            ]
        )
        // v8 lands: the tagged row gains exactly one join row; the
        // untagged row none.
        #expect(try await db.migrate() == [8])
        #expect(try await db.scalar(
            "SELECT COUNT(*) FROM work_item_systems;"
        ) == .int(1))
        #expect(try await db.scalar(
            "SELECT COUNT(*) FROM work_item_systems WHERE system_id = ?;", port.id.uuidString
        ) == .int(1))
        // The migration is a one-shot step; re-running the registry is a
        // no-op (no second INSERT pass can collide — that is what the
        // OR IGNORE guards).
        #expect(try await db.migrate().isEmpty)
        // And the backfilled row reads back through the repo with the
        // primary in place and no extras (the join mirrors the primary).
        let fetched = try await repo.list(WorkItemQuery(vesselId: vessel.id)).first
        let tagged = try #require(fetched)
        #expect(tagged.description == "Impeller")
        #expect(tagged.systemId == port.id)
        #expect(tagged.additionalSystemIds.isEmpty)
        try await db.close()
    }

    @Test("v8 DDL: composite PK rejects a duplicate tag pair")
    func compositePkRejectsDuplicates() async throws {
        let b = try await board()
        let item = try await WorkItemRepo(db: b.db).insert(
            work(b, description: "Impeller", system: b.port.id)
        )
        // The repo path already tagged (work, Port) — a raw duplicate
        // hits the composite PK.
        await #expect(throws: SQLDB.Failure.self) {
            try await b.db.run(
                "INSERT INTO work_item_systems(work_item_id, system_id) VALUES(?, ?);",
                params: [item.id.uuidString, b.port.id.uuidString]
            )
        }
        try await b.db.close()
    }

    @Test("join round-trip via update: extras persist, primary swap rewrites the set")
    func joinRoundTripThroughUpdate() async throws {
        let b = try await board()
        let repo = WorkItemRepo(db: b.db)
        let item = try await repo.insert(work(b, description: "Oil change", system: b.port.id))
        // Add Starboard.
        var both = item
        both.systemId = b.port.id
        both.additionalSystemIds = [b.starboard.id]
        #expect(try await repo.update(both))
        var fetched = try #require(await repo.fetch(id: item.id))
        #expect(fetched.systemId == b.port.id)
        #expect(Set(fetched.additionalSystemIds) == [b.starboard.id])
        // Primary swap: Starboard becomes primary, Port the extra.
        fetched.systemId = b.starboard.id
        fetched.additionalSystemIds = [b.port.id]
        #expect(try await repo.update(fetched))
        let swapped = try #require(await repo.fetch(id: item.id))
        #expect(swapped.systemId == b.starboard.id)
        #expect(Set(swapped.additionalSystemIds) == [b.port.id])
        // Drop to single-system: the extras vanish — join table holds
        // only the primary tag again.
        var single = swapped
        single.additionalSystemIds = []
        #expect(try await repo.update(single))
        let back = try #require(await repo.fetch(id: item.id))
        #expect(back.additionalSystemIds.isEmpty)
        #expect(try await b.db.scalar(
            "SELECT COUNT(*) FROM work_item_systems WHERE work_item_id = ?;",
            item.id.uuidString
        ) == .int(1))
        try await b.db.close()
    }

    @Test("insert writes primary + extras in one go; delete cascades the join rows")
    func insertAndCascade() async throws {
        let b = try await board()
        let repo = WorkItemRepo(db: b.db)
        let item = try await repo.insert(work(
            b, description: "Winter service both engines",
            system: b.port.id, additional: [b.starboard.id]
        ))
        #expect(try await b.db.scalar(
            "SELECT COUNT(*) FROM work_item_systems WHERE work_item_id = ?;",
            item.id.uuidString
        ) == .int(2))
        #expect(try await repo.delete(id: item.id))
        #expect(try await b.db.scalar(
            "SELECT COUNT(*) FROM work_item_systems WHERE work_item_id = ?;",
            item.id.uuidString
        ) == .int(0))
        try await b.db.close()
    }

    @Test("systemId filter finds a clubbed row by EITHER engine (primary OR join)")
    func systemFilterMatchesAnyAssociation() async throws {
        let b = try await board()
        let repo = WorkItemRepo(db: b.db)
        _ = try await repo.insert(work(
            b, description: "Oil change (both)", system: b.port.id, additional: [b.starboard.id]
        ))
        _ = try await repo.insert(work(b, description: "Zinc anode", system: b.genset.id))
        let byPort = try await repo.list(
            WorkItemQuery(vesselId: b.vessel.id, systemId: b.port.id)
        )
        let byStarboard = try await repo.list(
            WorkItemQuery(vesselId: b.vessel.id, systemId: b.starboard.id)
        )
        #expect(byPort.map(\.description) == ["Oil change (both)"])
        #expect(byStarboard.map(\.description) == ["Oil change (both)"])
        // Unrelated systems still find nothing through the join.
        #expect(try await repo.list(
            WorkItemQuery(vesselId: b.vessel.id, systemId: b.genset.id)
        ).map(\.description) == ["Zinc anode"])
        try await b.db.close()
    }

    @Test("§18 guard: a system referenced ONLY by a join tag still refuses to vanish")
    func referencingGuardCountsJoinTags() async throws {
        let b = try await board()
        let repo = WorkItemRepo(db: b.db)
        _ = try await repo.insert(work(
            b, description: "Oil change (both)", system: b.port.id, additional: [b.starboard.id]
        ))
        let guard_ = SystemRepo(db: b.db)
        // Port: primary + join row — counted ONCE for the work row.
        #expect(try await guard_.referencingCount(id: b.port.id) == 1)
        // Starboard: tag-only reference still counts.
        #expect(try await guard_.referencingCount(id: b.starboard.id) == 1)
        // Genset: untouched.
        #expect(try await guard_.referencingCount(id: b.genset.id) == 0)
        try await b.db.close()
    }

    @Test("cost honesty: a Port+Starboard row counts ONCE in the vessel total")
    func multiSystemRowCountsOnceInTotals() async throws {
        let b = try await board()
        let repo = WorkItemRepo(db: b.db)
        _ = try await repo.insert(work(
            b, description: "Oil change (both)", system: b.port.id,
            additional: [b.starboard.id], cost: 120
        ))
        _ = try await repo.insert(work(b, description: "Genset oil", system: b.genset.id, cost: 40))
        // One row, two join tags — the total is 160, never 120+120+40.
        #expect(try await repo.totalCost(vesselID: b.vessel.id) == 160)
        try await b.db.close()
    }

    @Test("additionalSystemIds is storage-local: absent from the JSON v1 bytes")
    func storageLocalStaysOutOfJSON() throws {
        let item = WorkItem(
            vesselId: UUID(), systemId: UUID(),
            additionalSystemIds: [UUID(), UUID()],
            performedOn: Date(timeIntervalSince1970: 1_765_000_000),
            description: "Oil change (both)", state: .confirmed, source: .manual
        )
        let data = try JSONEncoder().encode(item)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("additionalSystemIds"))
        // Round trip keeps the v1 field set; the extras do not survive
        // the interchange, exactly like PartRef.category before v2.
        let decoded = try JSONDecoder().decode(WorkItem.self, from: data)
        #expect(decoded == item) // == ignores additionalSystemIds
        #expect(decoded.additionalSystemIds.isEmpty)
    }
}
