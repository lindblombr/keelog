import Foundation
import KeelogDomain

/// `documents` table (architecture §5). Insert computes nothing — the
/// caller (Intake/DocumentStore) passes sha256/mime/stored_path (WI-004
/// card). The unique `doc_sha` index surfaces as `KeelogError.duplicate`.
public struct DocumentRepo: Sendable {
    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    private static let columns =
        "id, vessel_id, kind, manual_kind, filename, mime, sha256, stored_path,"
            + " imported_at, status, doc_class, class_basis, raw_extraction, variant_scope"

    @discardableResult
    public func insert(_ document: VesselDocument) async throws -> VesselDocument {
        do {
            try await db.run(
                "INSERT INTO documents(id, vessel_id, kind, manual_kind, filename, mime,"
                    + " sha256, stored_path, imported_at, status, doc_class, class_basis, raw_extraction,"
                    + " variant_scope)"
                    + " VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
                params: [
                    document.id.uuidString, document.vesselId?.uuidString,
                    document.kind.rawValue, document.manualKind?.rawValue,
                    document.filename, document.mime, document.sha256, document.storedPath,
                    KeelogDate.formatDateTime(document.importedAt), document.status.rawValue,
                    document.docClass?.rawValue,
                    try StoredJSON.encodeProvenance(document.classBasis),
                    document.rawExtraction, document.variantScope,
                ]
            )
        } catch let failure as SQLDB.Failure where failure.isUniqueViolation {
            throw KeelogError.duplicate(what: "document sha256 " + document.sha256)
        }
        return document
    }

    /// Full-row update keyed on `id`; false when the row is gone.
    @discardableResult
    public func update(_ document: VesselDocument) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE documents SET vessel_id = ?, kind = ?, manual_kind = ?, filename = ?,"
                + " mime = ?, sha256 = ?, stored_path = ?, imported_at = ?, status = ?,"
                + " doc_class = ?, class_basis = ?, raw_extraction = ?, variant_scope = ? WHERE id = ?;",
            params: [
                document.vesselId?.uuidString, document.kind.rawValue,
                document.manualKind?.rawValue, document.filename, document.mime,
                document.sha256, document.storedPath,
                KeelogDate.formatDateTime(document.importedAt), document.status.rawValue,
                document.docClass?.rawValue,
                try StoredJSON.encodeProvenance(document.classBasis),
                document.rawExtraction,
                document.variantScope,
                document.id.uuidString,
            ]
        ) > 0
   }

    public func fetch(id: UUID) async throws -> VesselDocument? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM documents WHERE id = ?;",
            params: [id.uuidString]
        ).first
        return try row.map(Self.document)
    }

    /// Intake's duplicate check (architecture §6: "sha256 → duplicate? refuse").
    public func findBySha(_ sha256: String) async throws -> VesselDocument? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM documents WHERE sha256 = ?;",
            params: [sha256]
        ).first
        return try row.map(Self.document)
    }

    /// True when any documents row still references this sha — the durable
    /// half of DocumentStore's "delete if unreferenced" rule (WI-004 card).
    public func isReferenced(sha256: String) async throws -> Bool {
        try await findBySha(sha256) != nil
    }

    /// Documents for a vessel, newest import first; optional `kind` filter.
    public func list(vesselID: UUID, kind: VesselDocument.DocumentKind? = nil) async throws -> [VesselDocument] {
        var sql = "SELECT " + Self.columns + " FROM documents WHERE vessel_id = ?"
        var params: [any SQLParameter] = [vesselID.uuidString]
        if let kind {
            sql += " AND kind = ?"
            params.append(kind.rawValue)
        }
        sql += " ORDER BY imported_at DESC, id ASC;"
        let rows = try await db.rows(sql, params: params)
        return try rows.map(Self.document)
    }

    /// Documents with no vessel assigned yet (intake before the vessel
    /// prompt). The interchange format (§3) nests documents under a vessel,
    /// so these rows are the export's known blind spot; the Exporter counts
    /// them so callers can tell the user something was left behind.
    public func listUnassigned() async throws -> [VesselDocument] {
        let rows = try await db.rows(
            "SELECT " + Self.columns + " FROM documents WHERE vessel_id IS NULL"
                + " ORDER BY imported_at DESC, id ASC;"
        )
        return try rows.map(Self.document)
    }

    /// Pipeline status machine driver (pending → queued → running → …).
    /// Legal *ordering* of transitions is pipeline policy (§6/§11); this is
    /// the storage write. False when the row is gone.
    @discardableResult
    public func setStatus(id: UUID, status: VesselDocument.DocumentStatus) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE documents SET status = ? WHERE id = ?;",
            params: [status.rawValue, id.uuidString]
        ) > 0
   }

    /// Sets `vessel_id` after the intake vessel prompt (DDL comment:
    /// "set after vessel prompt").
    @discardableResult
    public func setVessel(id: UUID, vesselID: UUID?) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE documents SET vessel_id = ? WHERE id = ?;",
            params: [vesselID?.uuidString, id.uuidString]
        ) > 0
   }

    /// Classifier verdict + its provenance (design L2, §6 one-call classify).
    @discardableResult
    public func setClassification(
        id: UUID,
        docClass: VesselDocument.DocumentClass?,
        classBasis: Provenance?
    ) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE documents SET doc_class = ?, class_basis = ? WHERE id = ?;",
            params: [
                docClass?.rawValue,
                try StoredJSON.encodeProvenance(classBasis),
                id.uuidString,
            ]
        ) > 0
   }

    /// Last raw model payload for post-mortem/re-run (§12).
    @discardableResult
    public func setRawExtraction(id: UUID, raw: String?) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE documents SET raw_extraction = ? WHERE id = ?;",
            params: [raw, id.uuidString]
        ) > 0
   }

    /// Document delete (WI-012 bundled ticket policy): removing a document
    /// also removes the *unconfirmed* hour proposals it produced (they are
    /// invoice debris, and dismissal = delete per the v1 ruling) while
    /// confirmed readings stay — they are facts about the meter. The
    /// manual-learning chunk ledger for the document dies with it too.
    /// Single transaction; false when the document row is gone.
    @discardableResult
    public func delete(id: UUID) async throws -> Bool {
        try await db.transaction { db in
            // Child rows first — `foreign_keys=ON` with immediate FKs.
            _ = try await db.runReturningChanges(
                "DELETE FROM hour_entries WHERE document_id = ? AND confirmed = 0;",
                params: [id.uuidString]
            )
            // Confirmed readings *stay* (meter facts), but the dead link
            // is detached: their provenance note remains the human trail.
            _ = try await db.runReturningChanges(
                "UPDATE hour_entries SET document_id = NULL WHERE document_id = ?;",
                params: [id.uuidString]
            )
            _ = try await db.runReturningChanges(
                "DELETE FROM learned_chunks WHERE document_id = ?;",
                params: [id.uuidString]
            )
            return try await db.runReturningChanges(
                "DELETE FROM documents WHERE id = ?;", params: [id.uuidString]
            ) > 0
        }
   }

    static func document(_ row: SQLDB.Row) throws -> VesselDocument {
        let rowID = row.rowID()
        return VesselDocument(
            id: try row.requireUUID("id", rowID: rowID),
            vesselId: try row.optionalUUID("vessel_id", rowID: rowID),
            kind: try row.requireEnum("kind", rowID: rowID, as: VesselDocument.DocumentKind.self),
            manualKind: try row.optionalEnum("manual_kind", rowID: rowID, as: VesselDocument.ManualKind.self),
            filename: try row.requireText("filename", rowID: rowID),
            mime: try row.requireText("mime", rowID: rowID),
            sha256: try row.requireText("sha256", rowID: rowID),
            storedPath: try row.requireText("stored_path", rowID: rowID),
            importedAt: try row.requireDateTime("imported_at", rowID: rowID),
            status: try row.requireEnum("status", rowID: rowID, as: VesselDocument.DocumentStatus.self),
            docClass: try row.optionalEnum("doc_class", rowID: rowID, as: VesselDocument.DocumentClass.self),
            classBasis: try row.optionalProvenance("class_basis", rowID: rowID),
            rawExtraction: try row.optionalText("raw_extraction", rowID: rowID),
            variantScope: try row.optionalText("variant_scope", rowID: rowID)
        )
    }
}

/// `invoices` table (architecture §5). One header per document (PK = FK).
public struct InvoiceRepo: Sendable {
    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    private static let columns =
        "document_id, vendor, invoice_no, invoice_date, subtotal, tax, total,"
            + " currency, payment_status, dedupe_key"

    /// Insert-or-replace header for `header.documentId` (re-extraction of
    /// the same document overwrites the previous header, WI-004 card).
    @discardableResult
    public func upsert(_ header: InvoiceHeader) async throws -> InvoiceHeader {
        do {
            try await db.run(
                "INSERT INTO invoices(document_id, vendor, invoice_no, invoice_date, subtotal,"
                    + " tax, total, currency, payment_status, dedupe_key)"
                    + " VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
                    + " ON CONFLICT(document_id) DO UPDATE SET"
                    + " vendor = excluded.vendor, invoice_no = excluded.invoice_no,"
                    + " invoice_date = excluded.invoice_date, subtotal = excluded.subtotal,"
                    + " tax = excluded.tax, total = excluded.total, currency = excluded.currency,"
                    + " payment_status = excluded.payment_status, dedupe_key = excluded.dedupe_key;",
                params: [
                    header.documentId.uuidString, header.vendor, header.invoiceNo,
                    header.invoiceDate.map(KeelogDate.formatDay),
                    header.subtotal, header.tax, header.total,
                    header.currency, header.paymentStatus.rawValue, header.dedupeKey,
                ]
            )
        } catch let failure as SQLDB.Failure where failure.isUniqueViolation {
            // inv_dedupe unique index: two different documents, same vendor/
            // number/date/total (design L3).
            throw KeelogError.duplicate(what: "invoice dedupe key " + header.dedupeKey)
        }
        return header
    }

    public func fetch(documentId: UUID) async throws -> InvoiceHeader? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM invoices WHERE document_id = ?;",
            params: [documentId.uuidString]
        ).first
        return try row.map(Self.invoice)
    }

    /// Pre-insert duplicate check against `inv_dedupe` (design L3).
    public func matchesDedupe(_ key: String) async throws -> InvoiceHeader? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM invoices WHERE dedupe_key = ?;",
            params: [key]
        ).first
        return try row.map(Self.invoice)
    }

    @discardableResult
    public func delete(documentId: UUID) async throws -> Bool {
        return try await db.runReturningChanges("DELETE FROM invoices WHERE document_id = ?;", params: [documentId.uuidString]) > 0
   }

    static func invoice(_ row: SQLDB.Row) throws -> InvoiceHeader {
        let rowID = row.rowID(column: "document_id")
        return InvoiceHeader(
            documentId: try row.requireUUID("document_id", rowID: rowID),
            vendor: try row.optionalText("vendor", rowID: rowID),
            invoiceNo: try row.optionalText("invoice_no", rowID: rowID),
            invoiceDate: try row.optionalDay("invoice_date", rowID: rowID),
            subtotal: try row.optionalDouble("subtotal", rowID: rowID),
            tax: try row.optionalDouble("tax", rowID: rowID),
            total: try row.optionalDouble("total", rowID: rowID),
            currency: try row.optionalText("currency", rowID: rowID) ?? "USD",
            paymentStatus: try row.optionalEnum("payment_status", rowID: rowID, as: InvoiceHeader.PaymentStatus.self) ?? .unknown,
            dedupeKey: try row.requireText("dedupe_key", rowID: rowID)
        )
    }
}
