import Foundation
import KeelogDomain

/// `parts_index` table (architecture §5).
public struct PartsRepo: Sendable {
    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    private static let columns =
        "id, vessel_id, document_id, part_number, name, system_id, provenance, category,"
            + " notes, notes_draft, offers_json, offers_at, fitment, parts_group"

    @discardableResult
    public func insert(_ part: PartRef) async throws -> PartRef {
        try await db.run(
            "INSERT INTO parts_index(id, vessel_id, document_id, part_number, name, system_id,"
                + " provenance, category, notes, notes_draft, offers_json, offers_at, fitment,"
                + " parts_group) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
            params: [
                part.id.uuidString, part.vesselId.uuidString, part.documentId?.uuidString,
                part.partNumber, part.name, part.systemId?.uuidString,
                try StoredJSON.encodeProvenance(part.provenance), part.category,
                part.notes, part.notesDraft, part.offersJSON,
                part.offersAt.map(KeelogDate.formatDateTime),
                part.fitment, part.partsGroup,
            ]
        )
        return part
    }

    /// Full-row update keyed on `id`; false when the row is gone
    /// (mirrors `DocumentRepo.update`). Every stored column is rewritten
    /// from the passed value, the storage-local ones (`category`, the
    /// SchemaV6 notes/offers columns, the SchemaV7 fitment/group
    /// columns) included — they are absent from the interchange JSON but
    /// must persist like the rest.
    @discardableResult
    public func update(_ part: PartRef) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE parts_index SET vessel_id = ?, document_id = ?, part_number = ?,"
                + " name = ?, system_id = ?, provenance = ?, category = ?, notes = ?,"
                + " notes_draft = ?, offers_json = ?, offers_at = ?, fitment = ?,"
                + " parts_group = ? WHERE id = ?;",
            params: [
                part.vesselId.uuidString, part.documentId?.uuidString, part.partNumber,
                part.name, part.systemId?.uuidString,
                try StoredJSON.encodeProvenance(part.provenance),
                part.category,
                part.notes, part.notesDraft, part.offersJSON,
                part.offersAt.map(KeelogDate.formatDateTime),
                part.fitment, part.partsGroup,
                part.id.uuidString,
            ]
        ) > 0
   }

    public func fetch(id: UUID) async throws -> PartRef? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM parts_index WHERE id = ?;",
            params: [id.uuidString]
        ).first
        return try row.map(Self.partRef)
    }

    public func list(
        vesselID: UUID,
        documentID: UUID? = nil,
        systemID: UUID? = nil
    ) async throws -> [PartRef] {
        var sql = "SELECT " + Self.columns + " FROM parts_index WHERE vessel_id = ?"
        var params: [any SQLParameter] = [vesselID.uuidString]
        if let documentID {
            sql += " AND document_id = ?"
            params.append(documentID.uuidString)
        }
        if let systemID {
            sql += " AND system_id = ?"
            params.append(systemID.uuidString)
        }
        sql += " ORDER BY part_number ASC, id ASC;"
        let rows = try await db.rows(sql, params: params)
        return try rows.map(Self.partRef)
    }

    /// Case-insensitive exact part-number lookup (Matcher's 1.0-score key,
    /// §9 — normalization beyond case is the Matcher's job).
    public func matching(partNumber: String, vesselID: UUID? = nil) async throws -> [PartRef] {
        var sql = "SELECT " + Self.columns + " FROM parts_index"
            + " WHERE part_number IS NOT NULL AND LOWER(part_number) = LOWER(?)"
        var params: [any SQLParameter] = [partNumber]
        if let vesselID {
            sql += " AND vessel_id = ?"
            params.append(vesselID.uuidString)
        }
        sql += " ORDER BY id ASC;"
        let rows = try await db.rows(sql, params: params)
        return try rows.map(Self.partRef)
    }

    /// Re-extraction cleanup: drop a document's part rows before re-insert.
    @discardableResult
    public func delete(documentID: UUID) async throws -> Int {
        return try await db.runReturningChanges(
            "DELETE FROM parts_index WHERE document_id = ?;",
            params: [documentID.uuidString]
        )
   }

    @discardableResult
    public func delete(id: UUID) async throws -> Bool {
        return try await db.runReturningChanges("DELETE FROM parts_index WHERE id = ?;", params: [id.uuidString]) > 0
   }

    static func partRef(_ row: SQLDB.Row) throws -> PartRef {
        let rowID = row.rowID()
        return PartRef(
            id: try row.requireUUID("id", rowID: rowID),
            vesselId: try row.requireUUID("vessel_id", rowID: rowID),
            documentId: try row.optionalUUID("document_id", rowID: rowID),
            partNumber: try row.optionalText("part_number", rowID: rowID),
            name: try row.optionalText("name", rowID: rowID),
            systemId: try row.optionalUUID("system_id", rowID: rowID),
            provenance: try row.optionalProvenance("provenance", rowID: rowID),
            category: try row.optionalText("category", rowID: rowID),
            notes: try row.optionalText("notes", rowID: rowID),
            notesDraft: try row.optionalText("notes_draft", rowID: rowID),
            offersJSON: try row.optionalText("offers_json", rowID: rowID),
            offersAt: try row.optionalDateTime("offers_at", rowID: rowID),
            fitment: try row.optionalText("fitment", rowID: rowID),
            partsGroup: try row.optionalText("parts_group", rowID: rowID)
        )
    }
}

/// `matches` table (architecture §5/§9). Unique pair index
/// `match_pair(maintenance_item_id, work_item_id)`.
public struct MatchRepo: Sendable {
    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    private static let columns =
        "id, maintenance_item_id, work_item_id, method, score, confirmed"

    /// Insert-or-replace for the pair: a re-run of the Matcher (or a user
    /// override) updates method/score/confirmed on the existing pair
    /// (WI-004 card: "upsert pair with score/method").
    @discardableResult
    public func upsert(_ match: WorkMatch) async throws -> WorkMatch {
        try await db.run(
            "INSERT INTO matches(id, maintenance_item_id, work_item_id, method, score, confirmed)"
                + " VALUES(?, ?, ?, ?, ?, ?)"
                + " ON CONFLICT(maintenance_item_id, work_item_id) DO UPDATE SET"
                + " method = excluded.method, score = excluded.score,"
                + " confirmed = excluded.confirmed;",
            params: [
                match.id.uuidString, match.maintenanceItemId.uuidString,
                match.workItemId.uuidString, match.method.rawValue, match.score,
                match.confirmed,
            ]
        )
        return match
    }

    public func fetch(id: UUID) async throws -> WorkMatch? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM matches WHERE id = ?;",
            params: [id.uuidString]
        ).first
        return try row.map(Self.workMatch)
    }

    public func fetch(maintenanceItemID: UUID, workItemID: UUID) async throws -> WorkMatch? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM matches"
                + " WHERE maintenance_item_id = ? AND work_item_id = ?;",
            params: [maintenanceItemID.uuidString, workItemID.uuidString]
        ).first
        return try row.map(Self.workMatch)
    }

    public func list(maintenanceItemID: UUID) async throws -> [WorkMatch] {
        let rows = try await db.rows(
            "SELECT " + Self.columns + " FROM matches WHERE maintenance_item_id = ?"
                + " ORDER BY score DESC, id ASC;",
            params: [maintenanceItemID.uuidString]
        )
        return try rows.map(Self.workMatch)
    }

    public func list(workItemID: UUID) async throws -> [WorkMatch] {
        let rows = try await db.rows(
            "SELECT " + Self.columns + " FROM matches WHERE work_item_id = ?"
                + " ORDER BY score DESC, id ASC;",
            params: [workItemID.uuidString]
        )
        return try rows.map(Self.workMatch)
    }

    /// The type-enforced user-side confirmation (§9: model-assist writers
    /// must not call this path).
    @discardableResult
    public func confirm(id: UUID) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE matches SET confirmed = 1 WHERE id = ?;",
            params: [id.uuidString]
        ) > 0
   }

    @discardableResult
    public func delete(maintenanceItemID: UUID) async throws -> Int {
        return try await db.runReturningChanges(
            "DELETE FROM matches WHERE maintenance_item_id = ?;",
            params: [maintenanceItemID.uuidString]
        )
   }

    @discardableResult
    public func delete(id: UUID) async throws -> Bool {
        return try await db.runReturningChanges("DELETE FROM matches WHERE id = ?;", params: [id.uuidString]) > 0
   }

    static func workMatch(_ row: SQLDB.Row) throws -> WorkMatch {
        let rowID = row.rowID()
        return WorkMatch(
            id: try row.requireUUID("id", rowID: rowID),
            maintenanceItemId: try row.requireUUID("maintenance_item_id", rowID: rowID),
            workItemId: try row.requireUUID("work_item_id", rowID: rowID),
            method: try row.requireEnum("method", rowID: rowID, as: WorkMatch.Method.self),
            score: try row.requireDouble("score", rowID: rowID),
            confirmed: try row.requireBool("confirmed", rowID: rowID)
        )
    }
}
