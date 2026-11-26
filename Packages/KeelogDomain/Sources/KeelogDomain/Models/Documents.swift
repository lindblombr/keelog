import Foundation

/// `documents` table (architecture §5) / documents[] object (JSON spec §4.a).
/// The JSON interchange adds `data` (base64 bytes) / `dataOmitted`; those are
/// interchange-DTO concerns (WI-010) — this type mirrors the DDL.
public struct VesselDocument: Codable, Sendable, Identifiable, Hashable {
    /// `documents.kind`
    public enum DocumentKind: String, Codable, Sendable, CaseIterable {
        case invoice
        case manual
        case other
    }

    /// `documents.manual_kind`
    public enum ManualKind: String, Codable, Sendable, CaseIterable {
        case owner
        case engine
        case generator
        case parts
        case wiring
        case other
    }

    /// `documents.status`
    public enum DocumentStatus: String, Codable, Sendable, CaseIterable {
        case pending
        case queued
        case running
        case needsReview
        case done
        case failed
        case refusedDuplicate
    }

    /// `documents.doc_class` — classifier verdict (design L2/FR-3).
    public enum DocumentClass: String, Codable, Sendable, CaseIterable {
        case finalInvoice
        case estimate
        case deposit
        case manual
        case unclear
    }

    public var id: UUID
    /// Set after the vessel prompt (may be nil briefly).
    public var vesselId: UUID?
    public var kind: DocumentKind
    public var manualKind: ManualKind?
    /// Original name — metadata only, never used for classification (L8).
    public var filename: String
    public var mime: String
    public var sha256: String
    /// Relative to the app's content-addressed document store (ADR-006).
    public var storedPath: String
    public var importedAt: Date
    public var status: DocumentStatus
    public var docClass: DocumentClass?
    /// Provenance JSON for the classifier verdict (`class_basis`).
    public var classBasis: Provenance?
    /// Last raw model payload for debug/re-run (§12); JSON blob text.
    public var rawExtraction: String?

    public init(
        id: UUID = UUID(),
        vesselId: UUID? = nil,
        kind: DocumentKind,
        manualKind: ManualKind? = nil,
        filename: String,
        mime: String,
        sha256: String,
        storedPath: String,
        importedAt: Date = Date(),
        status: DocumentStatus = .pending,
        docClass: DocumentClass? = nil,
        classBasis: Provenance? = nil,
        rawExtraction: String? = nil
    ) {
        self.id = id
        self.vesselId = vesselId
        self.kind = kind
        self.manualKind = manualKind
        self.filename = filename
        self.mime = mime
        self.sha256 = sha256
        self.storedPath = storedPath
        self.importedAt = importedAt
        self.status = status
        self.docClass = docClass
        self.classBasis = classBasis
        self.rawExtraction = rawExtraction
    }

    enum CodingKeys: String, CodingKey {
        case id
        case vesselId
        case kind
        case manualKind
        case filename
        case mime
        case sha256
        case storedPath
        case importedAt
        case status
        case docClass
        case classBasis
        case rawExtraction
    }
}

/// `invoices` table (architecture §5). The JSON interchange nests this object
/// under a document as `invoice` with fields `{vendor, invoiceNo, invoiceDate,
/// subtotal, tax, total, currency, paymentStatus}` (JSON spec §4.a);
/// `documentId`/`dedupeKey` exist for the DDL mirror and are ignored on import.
public struct InvoiceHeader: Codable, Sendable, Identifiable, Hashable {
    /// `invoices.payment_status`
    public enum PaymentStatus: String, Codable, Sendable, CaseIterable {
        case paid
        case unpaid
        case unknown
    }

    /// PK is also the FK to `documents.id` — one invoice per document.
    public var documentId: UUID
    public var vendor: String?
    public var invoiceNo: String?
    public var invoiceDate: Date?
    public var subtotal: Double?
    public var tax: Double?
    public var total: Double?
    /// DDL default 'USD'.
    public var currency: String
    /// DDL default 'unknown'.
    public var paymentStatus: PaymentStatus
    /// Normalized vendor|invoice_no|date|total key (`Dedupe.normalizedInvoiceKey`).
    public var dedupeKey: String

    public var id: UUID { documentId }

    public init(
        documentId: UUID,
        vendor: String? = nil,
        invoiceNo: String? = nil,
        invoiceDate: Date? = nil,
        subtotal: Double? = nil,
        tax: Double? = nil,
        total: Double? = nil,
        currency: String = "USD",
        paymentStatus: PaymentStatus = .unknown,
        dedupeKey: String
    ) {
        self.documentId = documentId
        self.vendor = vendor
        self.invoiceNo = invoiceNo
        self.invoiceDate = invoiceDate
        self.subtotal = subtotal
        self.tax = tax
        self.total = total
        self.currency = currency
        self.paymentStatus = paymentStatus
        self.dedupeKey = dedupeKey
    }

    enum CodingKeys: String, CodingKey {
        case documentId
        case vendor
        case invoiceNo
        case invoiceDate
        case subtotal
        case tax
        case total
        case currency
        case paymentStatus
        case dedupeKey
    }

    /// Hand-written decode so absent `currency`/`payment_status` fall back to
    /// the DDL defaults instead of throwing (JSON `invoice` object may omit them).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        documentId = try c.decode(UUID.self, forKey: .documentId)
        vendor = try c.decodeIfPresent(String.self, forKey: .vendor)
        invoiceNo = try c.decodeIfPresent(String.self, forKey: .invoiceNo)
        invoiceDate = try c.decodeIfPresent(Date.self, forKey: .invoiceDate)
        subtotal = try c.decodeIfPresent(Double.self, forKey: .subtotal)
        tax = try c.decodeIfPresent(Double.self, forKey: .tax)
        total = try c.decodeIfPresent(Double.self, forKey: .total)
        currency = try c.decodeIfPresent(String.self, forKey: .currency) ?? "USD"
        paymentStatus = try c.decodeIfPresent(PaymentStatus.self, forKey: .paymentStatus) ?? .unknown
        dedupeKey = try c.decode(String.self, forKey: .dedupeKey)
    }
}
