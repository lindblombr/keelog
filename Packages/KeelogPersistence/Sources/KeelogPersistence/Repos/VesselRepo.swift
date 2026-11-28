import Foundation
import KeelogDomain

/// `vessels` table (architecture §5).
public struct VesselRepo: Sendable {
    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    private static let columns =
        "id, name, make, model, year, hull_id, notes, archived, created_at"

    @discardableResult
    public func insert(_ vessel: Vessel) async throws -> Vessel {
        try await db.run(
            "INSERT INTO vessels(id, name, make, model, year, hull_id, notes, archived, created_at)"
                + " VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?);",
            params: [
                vessel.id.uuidString, vessel.name, vessel.make, vessel.model, vessel.year,
                vessel.hullId, vessel.notes, vessel.archived,
                KeelogDate.formatDateTime(vessel.createdAt),
            ]
        )
        return vessel
    }

    /// Full-row update keyed on `id`; returns false when the row is gone.
    @discardableResult
    public func update(_ vessel: Vessel) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE vessels SET name = ?, make = ?, model = ?, year = ?, hull_id = ?,"
                + " notes = ?, archived = ?, created_at = ? WHERE id = ?;",
            params: [
                vessel.name, vessel.make, vessel.model, vessel.year, vessel.hullId,
                vessel.notes, vessel.archived,
                KeelogDate.formatDateTime(vessel.createdAt),
                vessel.id.uuidString,
            ]
        ) > 0
   }

    public func fetch(id: UUID) async throws -> Vessel? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM vessels WHERE id = ?;",
            params: [id.uuidString]
        ).first
        return try row.map(Self.vessel)
    }

    /// Live vessels (archived excluded) by default; `includeArchived` widens
    /// to everything (`showArchivedOnly` narrows to the archive).
    public func list(includeArchived: Bool = false, showArchivedOnly: Bool = false) async throws -> [Vessel] {
        var sql = "SELECT " + Self.columns + " FROM vessels"
        if showArchivedOnly {
            sql += " WHERE archived = 1"
        } else if !includeArchived {
            sql += " WHERE archived = 0"
        }
        sql += " ORDER BY created_at ASC, id ASC;"
        let rows = try await db.rows(sql)
        return try rows.map(Self.vessel)
    }

    public func setArchived(id: UUID, archived: Bool) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE vessels SET archived = ? WHERE id = ?;",
            params: [archived, id.uuidString]
        ) > 0
   }

    /// Plain DELETE: foreign keys are ON, so a vessel that still owns rows
    /// throws an FK violation (SQLDB.Failure.isForeignKeyViolation).
    @discardableResult
    public func delete(id: UUID) async throws -> Bool {
        return try await db.runReturningChanges("DELETE FROM vessels WHERE id = ?;", params: [id.uuidString]) > 0
   }

    static func vessel(_ row: SQLDB.Row) throws -> Vessel {
        let rowID = row.rowID()
        return Vessel(
            id: try row.requireUUID("id", rowID: rowID),
            name: try row.requireText("name", rowID: rowID),
            make: try row.optionalText("make", rowID: rowID),
            model: try row.optionalText("model", rowID: rowID),
            year: try row.optionalInt("year", rowID: rowID),
            hullId: try row.optionalText("hull_id", rowID: rowID),
            notes: try row.optionalText("notes", rowID: rowID),
            archived: try row.requireBool("archived", rowID: rowID),
            createdAt: try row.requireDateTime("created_at", rowID: rowID)
        )
    }
}

/// `systems` table (architecture §5).
public struct SystemRepo: Sendable {
    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    private static let columns = "id, vessel_id, kind, name, sort"

    @discardableResult
    public func insert(_ system: SystemNode) async throws -> SystemNode {
        try await db.run(
            "INSERT INTO systems(id, vessel_id, kind, name, sort) VALUES(?, ?, ?, ?, ?);",
            params: [system.id.uuidString, system.vesselId.uuidString, system.kind.rawValue, system.name, system.sort]
        )
        return system
    }

    @discardableResult
    public func update(_ system: SystemNode) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE systems SET vessel_id = ?, kind = ?, name = ?, sort = ? WHERE id = ?;",
            params: [
                system.vesselId.uuidString, system.kind.rawValue, system.name, system.sort,
                system.id.uuidString,
            ]
        ) > 0
   }

    public func fetch(id: UUID) async throws -> SystemNode? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM systems WHERE id = ?;",
            params: [id.uuidString]
        ).first
        return try row.map(Self.system)
    }

    /// Ordered by `sort` (card), name as tiebreaker for a stable UI order.
    public func list(vesselID: UUID) async throws -> [SystemNode] {
        let rows = try await db.rows(
            "SELECT " + Self.columns + " FROM systems WHERE vessel_id = ?"
                + " ORDER BY sort ASC, name ASC, id ASC;",
            params: [vesselID.uuidString]
        )
        return try rows.map(Self.system)
    }

    @discardableResult
    public func delete(id: UUID) async throws -> Bool {
        return try await db.runReturningChanges("DELETE FROM systems WHERE id = ?;", params: [id.uuidString]) > 0
   }

    /// §18 (docs/02): a node may not vanish quietly — the boat editor must
    /// know whether history still points at it before offering a delete.
    /// SchemaV8: work-item references count the PRIMARY system **or** a
    /// `work_item_systems` tag, once per work row (no double counting).
    public func referencingCount(id: UUID) async throws -> Int {
        let idText = id.uuidString
        let rows = try await db.rows(
            """
            SELECT (SELECT COUNT(*) FROM work_items
                    WHERE system_id = ?
                       OR id IN (SELECT work_item_id FROM work_item_systems
                                 WHERE system_id = ?))
                 + (SELECT COUNT(*) FROM hour_entries      WHERE system_id = ?)
                 + (SELECT COUNT(*) FROM maintenance_items WHERE system_id = ?)
                 + (SELECT COUNT(*) FROM parts_index       WHERE system_id = ?) AS n;
            """,
            params: [idText, idText, idText, idText, idText]
        )
        return try rows.first.map { try $0.requireInt("n", rowID: "systems.refCount") } ?? 0
    }

    static func system(_ row: SQLDB.Row) throws -> SystemNode {
        let rowID = row.rowID()
        return SystemNode(
            id: try row.requireUUID("id", rowID: rowID),
            vesselId: try row.requireUUID("vessel_id", rowID: rowID),
            kind: try row.requireEnum("kind", rowID: rowID, as: SystemNode.SystemKind.self),
            name: try row.requireText("name", rowID: rowID),
            sort: try row.requireInt("sort", rowID: rowID)
        )
    }
}
