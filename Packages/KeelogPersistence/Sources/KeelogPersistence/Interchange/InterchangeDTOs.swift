import Foundation
import KeelogDomain

/// Interchange DTOs (docs/05 §3/§4 spec shape).
///
/// Two jobs, one type per entity:
/// - **Import**: lenient `Decodable` — every field decodes as its raw JSON
///   type (enums as `String`, dates as `String`, ids as `String`) so a bad
///   value produces a per-item, plain-language *report entry* instead of an
///   opaque `DecodingError`; the Importer's validation pass turns each DTO
///   into a KeelogDomain value (injecting the DDL-only `vesselId`,
///   `storedPath`, `dedupeKey` the spec objects omit).
/// - **Export**: `from(domain:)` + `canonicalNode()` — the canonicalNode
///   emission order IS the spec §4 field order, and the canonical writer
///   emits it verbatim (docs/05 §1 "Object keys in the order they appear in
///   this spec"). DDL-only fields (`vesselId`, `storedPath`, `dedupeKey`,
///   `classBasis`) are deliberately absent from the wire shape.
///
/// Spec §1 null-vs-omit rules are applied here: optional **strings** emit
/// explicit `null`; optional **numbers** are omitted; `null`/omitted decode
/// to the same nil.
enum InterchangeFormat {
    public static let formatID = "keelog-export"
    /// Current schemaVersion (docs/05 §8): additive fields bump nothing.
    public static let schemaVersion = 1
    public static let minAppVersion = "1.0"
}

/// Lowercase UUID text — spec §2: all ids are lowercase UUIDv4 strings.
func interchangeID(_ id: UUID) -> String { id.uuidString.lowercased() }
/// Optional ids emit JSON `null` when absent (§1 null-vs-omit rule).
func interchangeIDOpt(_ id: UUID?) -> String? {
    guard let id else { return nil }
    return id.uuidString.lowercased()
}

// MARK: - Envelope (§1)

struct InterchangeEnvelopeDTO: Codable, Sendable {
    var format: String?
    var schemaVersion: Int?
    var minAppVersion: String?
    var exportedAt: String?
    var includes: [String]?
    var vessels: [VesselDTO]?
}

// MARK: - Vessel + system (§3)

struct SystemDTO: Codable, Sendable {
    var id: String?
    var kind: String?
    var name: String?
    var sort: Int?

    static func from(_ s: SystemNode) -> SystemDTO {
        SystemDTO(id: interchangeID(s.id), kind: s.kind.rawValue, name: s.name, sort: s.sort)
    }

    func canonicalNode() -> CanonicalNode {
        var b = CanonicalObjectBuilder()
        b.putString("id", id)
        b.putString("kind", kind)
        b.putString("name", name)
        b.putInt("sort", sort ?? 0)
        return b.node
    }
}

struct VesselDTO: Codable, Sendable {
    var id: String?
    var name: String?
    var make: String?
    var model: String?
    var year: Int?
    var hullId: String?
    var notes: String?
    var archived: Bool?
    var createdAt: String?
    var systems: [SystemDTO]?
    var documents: [DocumentDTO]?
    var workItems: [WorkItemDTO]?
    var hourEntries: [HourEntryDTO]?
    var maintenanceItems: [MaintenanceItemDTO]?
    var partsIndex: [PartRefDTO]?
    var matches: [MatchDTO]?

    static func from(
        _ v: Vessel,
        systems: [SystemNode],
        documents: [DocumentDTO],
        workItems: [WorkItem],
        hourEntries: [HourEntry],
        maintenanceItems: [MaintenanceItem],
        parts: [PartRef],
        matches: [WorkMatch]
    ) -> VesselDTO {
        VesselDTO(
            id: interchangeID(v.id),
            name: v.name,
            make: v.make,
            model: v.model,
            year: v.year,
            hullId: v.hullId,
            notes: v.notes,
            archived: v.archived,
            createdAt: KeelogDate.formatDateTime(v.createdAt),
            systems: systems.map(SystemDTO.from),
            documents: documents,
            workItems: workItems.map(WorkItemDTO.from),
            hourEntries: hourEntries.map(HourEntryDTO.from),
            maintenanceItems: maintenanceItems.map(MaintenanceItemDTO.from),
            partsIndex: parts.map(PartRefDTO.from),
            matches: matches.map(MatchDTO.from)
        )
    }

    func canonicalNode() -> CanonicalNode {
        var b = CanonicalObjectBuilder()
        b.putString("id", id)
        b.putString("name", name)
        b.putString("make", make)
        b.putString("model", model)
        b.putInt("year", year)
        b.putString("hullId", hullId)
        b.putString("notes", notes)
        b.putBool("archived", archived ?? false)
        b.putString("createdAt", createdAt)
        b.putArray("systems", (systems ?? []).map { $0.canonicalNode() })
        b.putArray("documents", (documents ?? []).map { $0.canonicalNode() })
        b.putArray("workItems", (workItems ?? []).map { $0.canonicalNode() })
        b.putArray("hourEntries", (hourEntries ?? []).map { $0.canonicalNode() })
        b.putArray("maintenanceItems", (maintenanceItems ?? []).map { $0.canonicalNode() })
        b.putArray("partsIndex", (partsIndex ?? []).map { $0.canonicalNode() })
        b.putArray("matches", (matches ?? []).map { $0.canonicalNode() })
        return b.node
    }
}

// MARK: - documents + invoice (§4.a)

struct InvoiceDTO: Codable, Sendable {
    var vendor: String?
    var invoiceNo: String?
    var invoiceDate: String?
    var subtotal: Double?
    var tax: Double?
    var total: Double?
    var currency: String?
    var paymentStatus: String?

    static func from(_ h: InvoiceHeader) -> InvoiceDTO {
        InvoiceDTO(
            vendor: h.vendor,
            invoiceNo: h.invoiceNo,
            invoiceDate: h.invoiceDate.map(KeelogDate.formatDay),
            subtotal: h.subtotal,
            tax: h.tax,
            total: h.total,
            currency: h.currency,
            paymentStatus: h.paymentStatus.rawValue
        )
    }

    /// Costs round to 2 decimals (docs/05 §1).
    func canonicalNode() -> CanonicalNode {
        var b = CanonicalObjectBuilder()
        b.putString("vendor", vendor)
        b.putString("invoiceNo", invoiceNo)
        b.putString("invoiceDate", invoiceDate)
        b.putNumber("subtotal", subtotal, decimals: 2)
        b.putNumber("tax", tax, decimals: 2)
        b.putNumber("total", total, decimals: 2)
        b.putString("currency", currency ?? "USD")
        b.putString("paymentStatus", paymentStatus ?? "unknown")
        return b.node
    }
}

struct DocumentDTO: Codable, Sendable {
    var id: String?
    var kind: String?
    var manualKind: String?
    var filename: String?
    var mime: String?
    var sha256: String?
    var importedAt: String?
    var status: String?
    var docClass: String?
    var invoice: InvoiceDTO?
    var extraction: JSONValue?
    var data: String?
    var dataOmitted: Bool?

    /// `data` holds the base64 bytes (embed on) or is nil; `dataOmitted` is
    /// only emitted (`true`) by the exporter when the run used
    /// `embedDocuments: false` (docs/05 §4.a).
    static func from(
        _ d: VesselDocument,
        invoice: InvoiceHeader?,
        extraction: JSONValue?,
        data: Data?,
        dataOmittedFlag: Bool
    ) -> DocumentDTO {
        DocumentDTO(
            id: interchangeID(d.id),
            kind: d.kind.rawValue,
            manualKind: d.manualKind?.rawValue,
            filename: d.filename,
            mime: d.mime,
            sha256: d.sha256,
            importedAt: KeelogDate.formatDateTime(d.importedAt),
            status: d.status.rawValue,
            docClass: d.docClass?.rawValue,
            invoice: invoice.map(InvoiceDTO.from),
            extraction: extraction,
            data: data?.base64EncodedString(),
            dataOmitted: dataOmittedFlag ? true : nil
        )
    }

    func canonicalNode() -> CanonicalNode {
        var b = CanonicalObjectBuilder()
        b.putString("id", id)
        b.putString("kind", kind)
        b.putString("manualKind", manualKind)
        b.putString("filename", filename)
        b.putString("mime", mime)
        b.putString("sha256", sha256)
        b.putString("importedAt", importedAt)
        b.putString("status", status)
        b.putString("docClass", docClass)
        switch invoice {
        case let invoice?: b.put("invoice", invoice.canonicalNode())
        case nil: b.put("invoice", .null)
        }
        switch extraction {
        case let extraction?: b.put("extraction", extraction.canonicalNode())
        case nil: b.put("extraction", .null)
        }
        b.putString("data", data)
        if dataOmitted == true { b.putBool("dataOmitted", true) }
        return b.node
    }
}

// MARK: - workItems (§4.b)

struct ProvenanceDTO: Codable, Sendable {
    var documentId: String?
    var page: Int?
    var quote: String?
    var url: String?
    var sourceName: String?

    static func from(_ p: Provenance) -> ProvenanceDTO {
        ProvenanceDTO(
            documentId: interchangeIDOpt(p.documentId),
            page: p.page,
            quote: p.quote,
            url: p.url,
            sourceName: p.sourceName
        )
    }

    /// §4.b/§4.e spelling `{documentId,page,quote}`: the core trio is always
    /// emitted (strings null-when-absent, page omitted-when-absent per §1);
    /// `url`/`sourceName` are additive and only present when set.
    func coreNode() -> CanonicalNode {
        var b = CanonicalObjectBuilder()
        b.putString("documentId", documentId)
        b.putInt("page", page)
        b.putString("quote", quote)
        if let url { b.putString("url", url) }
        if let sourceName { b.putString("sourceName", sourceName) }
        return b.node
    }

    /// §4.d spelling `{documentId?,page?,quote?,url?,sourceName?}`: every
    /// field is optional-marked, so absent keys are omitted entirely; an all
    /// empty provenance degrades to `null` rather than `{}`.
    func triggerNode() -> CanonicalNode {
        var pairs: [(key: String, value: CanonicalNode)] = []
        if let documentId { pairs.append(("documentId", .string(documentId))) }
        if let page { pairs.append(("page", .number(String(page)))) }
        if let quote { pairs.append(("quote", .string(quote))) }
        if let url { pairs.append(("url", .string(url))) }
        if let sourceName { pairs.append(("sourceName", .string(sourceName))) }
        return pairs.isEmpty ? .null : .object(pairs)
    }
}

struct WorkItemDTO: Codable, Sendable {
    var id: String?
    var systemId: String?
    var documentId: String?
    var performedOn: String?
    var description: String?
    var partNumber: String?
    var qty: Double?
    var unitCost: Double?
    var lineCost: Double?
    var taskCode: String?
    var state: String?
    var isMaintenance: Bool?
    var source: String?
    var provenance: ProvenanceDTO?
    var createdAt: String?
    var updatedAt: String?

    static func from(_ w: WorkItem) -> WorkItemDTO {
        WorkItemDTO(
            id: interchangeID(w.id),
            systemId: interchangeIDOpt(w.systemId),
            documentId: interchangeIDOpt(w.documentId),
            performedOn: KeelogDate.formatDay(w.performedOn),
            description: w.description,
            partNumber: w.partNumber,
            qty: w.qty,
            unitCost: w.unitCost,
            lineCost: w.lineCost,
            taskCode: w.taskCode,
            state: w.state.rawValue,
            isMaintenance: w.isMaintenance,
            source: w.source.rawValue,
            provenance: w.provenance.map(ProvenanceDTO.from),
            createdAt: KeelogDate.formatDateTime(w.createdAt),
            updatedAt: KeelogDate.formatDateTime(w.updatedAt)
        )
    }

    func canonicalNode() -> CanonicalNode {
        var b = CanonicalObjectBuilder()
        b.putString("id", id)
        b.putString("systemId", systemId)
        b.putString("documentId", documentId)
        b.putString("performedOn", performedOn)
        b.putString("description", description)
        b.putString("partNumber", partNumber)
        b.putNumber("qty", qty)
        b.putNumber("unitCost", unitCost, decimals: 2)
        b.putNumber("lineCost", lineCost, decimals: 2)
        b.putString("taskCode", taskCode)
        b.putString("state", state)
        b.putBool("isMaintenance", isMaintenance ?? true)
        b.putString("source", source)
        switch provenance {
        case let provenance?: b.put("provenance", provenance.coreNode())
        case nil: b.put("provenance", .null)
        }
        b.putString("createdAt", createdAt)
        b.putString("updatedAt", updatedAt)
        return b.node
    }
}

// MARK: - hourEntries (§4.c)

struct HourEntryDTO: Codable, Sendable {
    var id: String?
    var systemId: String?
    var hours: Double?
    var recordedOn: String?
    var source: String?
    var note: String?
    var confirmed: Bool?
    /// docs/05 §4.c addendum (WI-012 wave): additive optional uuid of the
    /// document an *extracted* reading was proposed from. **Emitted only
    /// when non-null** — absent (not `null`) so every pre-addendum export
    /// stays byte-identical; import resolves it by uuid and degrades to
    /// null + a soft report note when the reference cannot be honored.
    var sourceDocumentId: String?

    static func from(_ h: HourEntry) -> HourEntryDTO {
        HourEntryDTO(
            id: interchangeID(h.id),
            systemId: interchangeIDOpt(h.systemId),
            hours: h.hours,
            recordedOn: KeelogDate.formatDay(h.recordedOn),
            source: h.source.rawValue,
            note: h.note,
            confirmed: h.confirmed,
            sourceDocumentId: interchangeIDOpt(h.documentId)
        )
    }

    func canonicalNode() -> CanonicalNode {
        var b = CanonicalObjectBuilder()
        b.putString("id", id)
        b.putString("systemId", systemId)
        b.putNumber("hours", hours, decimals: 1)
        b.putString("recordedOn", recordedOn)
        b.putString("source", source)
        b.putString("note", note)
        b.putBool("confirmed", confirmed ?? false)
        // Addendum rule: only-when-non-null, appended last (§1 key order).
        if let sourceDocumentId { b.putString("sourceDocumentId", sourceDocumentId) }
        return b.node
    }
}

// MARK: - maintenanceItems (§4.d)

struct MaintenanceItemDTO: Codable, Sendable {
    var id: String?
    var systemId: String?
    var title: String?
    var detail: String?
    var taskCode: String?
    var partNumbers: [String]?
    var intervalMonths: Int?
    var intervalHours: Double?
    var dueMonth: Int?
    var warnDays: Int?
    var baselineDate: String?
    var baselineHours: Double?
    var basis: String?
    var state: String?
    var enabled: Bool?
    var provenance: ProvenanceDTO?

    static func from(_ m: MaintenanceItem) -> MaintenanceItemDTO {
        MaintenanceItemDTO(
            id: interchangeID(m.id),
            systemId: interchangeIDOpt(m.systemId),
            title: m.title,
            detail: m.detail,
            taskCode: m.taskCode,
            partNumbers: m.partNumbers,
            intervalMonths: m.intervalMonths,
            intervalHours: m.intervalHours,
            dueMonth: m.dueMonth,
            warnDays: m.warnDays,
            baselineDate: m.baselineDate.map(KeelogDate.formatDay),
            baselineHours: m.baselineHours,
            basis: m.basis.rawValue,
            state: m.state.rawValue,
            enabled: m.enabled,
            provenance: m.provenance.map(ProvenanceDTO.from)
        )
    }

    func canonicalNode() -> CanonicalNode {
        var b = CanonicalObjectBuilder()
        b.putString("id", id)
        b.putString("systemId", systemId)
        b.putString("title", title)
        b.putString("detail", detail)
        b.putString("taskCode", taskCode)
        if let partNumbers {
            b.put("partNumbers", .array(partNumbers.map { CanonicalNode.string($0) }))
        } else {
            b.put("partNumbers", .null)
        }
        b.putInt("intervalMonths", intervalMonths)
        b.putNumber("intervalHours", intervalHours, decimals: 1)
        b.putInt("dueMonth", dueMonth)
        b.putInt("warnDays", warnDays ?? 30)
        b.putString("baselineDate", baselineDate)
        b.putNumber("baselineHours", baselineHours, decimals: 1)
        b.putString("basis", basis)
        b.putString("state", state)
        b.putBool("enabled", enabled ?? true)
        switch provenance {
        case let provenance?: b.put("provenance", provenance.triggerNode())
        case nil: b.put("provenance", .null)
        }
        return b.node
    }
}

// MARK: - partsIndex (§4.e) and matches (§4.f)

struct PartRefDTO: Codable, Sendable {
    var id: String?
    var documentId: String?
    var partNumber: String?
    var name: String?
    var systemId: String?
    var provenance: ProvenanceDTO?

    static func from(_ p: PartRef) -> PartRefDTO {
        PartRefDTO(
            id: interchangeID(p.id),
            documentId: interchangeIDOpt(p.documentId),
            partNumber: p.partNumber,
            name: p.name,
            systemId: interchangeIDOpt(p.systemId),
            provenance: p.provenance.map(ProvenanceDTO.from)
        )
    }

    func canonicalNode() -> CanonicalNode {
        var b = CanonicalObjectBuilder()
        b.putString("id", id)
        b.putString("documentId", documentId)
        b.putString("partNumber", partNumber)
        b.putString("name", name)
        b.putString("systemId", systemId)
        switch provenance {
        case let provenance?: b.put("provenance", provenance.coreNode())
        case nil: b.put("provenance", .null)
        }
        return b.node
    }
}

struct MatchDTO: Codable, Sendable {
    var id: String?
    var maintenanceItemId: String?
    var workItemId: String?
    var method: String?
    var score: Double?
    var confirmed: Bool?

    static func from(_ m: WorkMatch) -> MatchDTO {
        MatchDTO(
            id: interchangeID(m.id),
            maintenanceItemId: interchangeID(m.maintenanceItemId),
            workItemId: interchangeID(m.workItemId),
            method: m.method.rawValue,
            score: m.score,
            confirmed: m.confirmed
        )
    }

    func canonicalNode() -> CanonicalNode {
        var b = CanonicalObjectBuilder()
        b.putString("id", id)
        b.putString("maintenanceItemId", maintenanceItemId)
        b.putString("workItemId", workItemId)
        b.putString("method", method)
        b.putNumber("score", score)
        b.putBool("confirmed", confirmed ?? false)
        return b.node
    }
}
