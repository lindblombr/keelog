import Foundation
import KeelogAI
import KeelogDomain

/// Prompts + wire payload models for invoice extraction (architecture §6,
/// card: "Prompts in `Prompts/InvoicePrompts.swift` — versioned").
///
/// `promptVersion` is stored inside `documents.raw_extraction` with every
/// payload (§5.3 provider-matrix regression policy: "diff promptVersion"),
/// so a recorded fixture can always be replayed against the prompt it was
/// captured with.
public enum InvoicePrompts {
    /// Bump on ANY prompt/schema-text change (docs/04 §5.3).
    public static let promptVersion = "invoice-extract.v1"

    // MARK: - Header/classify call (schema `invoice_header_extract`)

    /// Per-field provenance (design L11): every header fact carries the
    /// verbatim quote and page it came from.
    public static let headerSchema = JSONSchema(
        name: "invoice_header_extract",
        description: "What the document is, plus header facts with quoted provenance",
        root: Schema.object([
            ("docClass", Schema.enumerated(
                ["finalInvoice", "estimate", "deposit", "manual", "unclear"],
                "What this document actually is, from header evidence")),
            ("classQuote", Schema.nullable(Schema.string("Verbatim text that decided the class"))),
            ("classPage", Schema.nullable(Schema.integer("1-based page of that text"))),
            ("header", Schema.object([
                ("vendor", field(text: "Vendor/business name")),
                ("invoiceNo", field(text: "Invoice/RO/estimate number as printed")),
                ("date", field(text: "Document date as YYYY-MM-DD")),
                ("subtotal", numberField("Declared subtotal")),
                ("tax", numberField("Declared tax")),
                ("total", numberField("Declared total")),
                ("currency", field(text: "ISO 4217 code, e.g. USD")),
                ("paymentStatus", Schema.object([
                    ("value", Schema.nullable(Schema.enumerated(["paid", "unpaid", "unknown"], "Payment status if stated"))),
                    ("quote", Schema.nullable(Schema.string("Verbatim payment evidence"))),
                    ("page", Schema.nullable(Schema.integer("1-based page"))),
                ], description: "Payment status with provenance")),
            ], description: "Header facts, each with quote+page provenance")),
        ])
    )

    private static func field(text: String) -> JSONValue {
        Schema.object([
            ("value", Schema.nullable(Schema.string(text))),
            ("quote", Schema.nullable(Schema.string("Verbatim printed text it came from"))),
            ("page", Schema.nullable(Schema.integer("1-based page"))),
        ], description: "Value with printed provenance")
    }

    private static func numberField(_ text: String) -> JSONValue {
        Schema.object([
            ("value", Schema.nullable(Schema.number(text))),
            ("quote", Schema.nullable(Schema.string("Verbatim printed text it came from"))),
            ("page", Schema.nullable(Schema.integer("1-based page"))),
        ], description: "Value with printed provenance")
    }

    /// Classifier rules live in the system prompt (design L2/L8; header
    /// evidence, never the filename).
    public static func headerSystemPrompt(vesselName: String?) -> String {
        """
        You extract facts from one vessel-maintenance document for Keelog, \
        a boat-owner logbook (\(promptVersion)). \
        Document classification rules (evidence from the document body only — \
        the filename is metadata and NEVER evidence):
        - "finalInvoice": bills completed work. QuickBooks footers with \
        "BALANCE DUE $0.00" or a PAID stamp mean paymentStatus "paid".
        - "estimate": a quote — look for an "Accepted By"/signature-to-authorize \
        block, "ESTIMATE" headers, or item rows that don't sum to the printed total. \
        Estimates are NOT performed work.
        - "deposit": a money receipt whose only item is a deposit against an \
        estimate (e.g. a single "Deposit against estimate #" row). \
        A deposit is never performed work.
        - "manual": a manual/chapter page-set, not a bill.
        - "unclear": none of the above fits confidently.
        Report the verbatim quote and 1-based page for the class decision and \
        for every header field. Never guess a value that is not printed. \
        Output ONLY the JSON document — no prose, no fences.\(vesselSuffix(vesselName))
        """
    }

    public static var headerUserInstruction: String {
        "Classify this document and extract its header facts with quoted provenance."
    }

    // MARK: - Lines + hour-meter call (shared `invoice_extraction` schema)

    /// Per-line tagging (L4), bookkeeping flagging (L6), hour-meter
    /// harvesting (L7) and taxonomy mapping (L10) are instructed here; the
    /// wire schema is the shared `InvoiceExtractionSchema` (names fixed by
    /// the WI-006 contract note).
    public static func linesSystemPrompt(systems: [SystemNode], taskCodes: [TaskCode]) -> String {
        let systemList = systems.map { "\($0.kind.rawValue): \($0.name)" }.joined(separator: ", ")
        let codeList = taskCodes.map { $0.code }.joined(separator: ", ")
        return """
        You extract line items from one vessel-maintenance invoice for Keelog (\(promptVersion)).
        This boat's systems: [\(systemList.isEmpty ? "none configured" : systemList)].
        Known task codes: [\(codeList)].
        Rules:
        - Return EVERY billable line, none omitted, none merged. One invoice \
        mixes port, starboard, genset and hull work — collapsing lines is a defect.
        - Tag each line with the vessel system it belongs to (schema enum) \
        and keep which side/unit the printed text says (PORT/STBD/GENSET) in the desc.
        - Bookkeeping rows (shop supplies, service calls, marina fees, \
        deposits, convenience fees) are isMaintenance=false AND also listed \
        in bookkeeping[] — retained, never dropped.
        - Perform dates: performedOn as YYYY-MM-DD when the document states one.
        - Harvest hour-meter readings printed in unit records (\
        "Odom/Hrs In", "Odom/Hrs Out", "GENSET HRS", "Hrs In") into hours[] \
        with the system and 1-based page; use the "In" reading when both In/Out exist.
        - taskCode: an existing code from the list when it fits; otherwise a \
        NEW snake_case code (it enters the taxonomy only after the owner accepts it).
        - page: the 1-based page each line was read from.
        Output ONLY the complete JSON document matching the schema — no prose, no fences.
        """
    }

    public static var linesUserInstruction: String {
        "Extract every billable line, hour-meter readings, and bookkeeping rows from this invoice."
    }

    private static func vesselSuffix(_ vesselName: String?) -> String {
        guard let vesselName, !vesselName.isEmpty else { return "" }
        return " The owner's boat is \"\(vesselName)\"."
    }
}

// MARK: - Wire payload models (tolerant Decodables)

/// One `{value, quote, page}` provenance wrapper (design L11).
public struct ProvenancedText: Codable, Sendable, Equatable {
    public var value: String?
    public var quote: String?
    public var page: Int?

    public init(value: String? = nil, quote: String? = nil, page: Int? = nil) {
        self.value = value
        self.quote = quote
        self.page = page
    }
}

public struct ProvenancedNumber: Codable, Sendable, Equatable {
    public var value: Double?
    public var quote: String?
    public var page: Int?

    public init(value: Double? = nil, quote: String? = nil, page: Int? = nil) {
        self.value = value
        self.quote = quote
        self.page = page
    }
}

/// Decoded header/classify call (tolerant: every field optional so a
/// schema-complete reply always decodes; missing facts become yellow
/// needs-check fields downstream, never a parse failure).
public struct HeaderEnvelope: Codable, Sendable, Equatable {
    public struct Fields: Codable, Sendable, Equatable {
        public var vendor: ProvenancedText?
        public var invoiceNo: ProvenancedText?
        public var date: ProvenancedText?
        public var subtotal: ProvenancedNumber?
        public var tax: ProvenancedNumber?
        public var total: ProvenancedNumber?
        public var currency: ProvenancedText?
        public var paymentStatus: ProvenancedText?

        public init() {}
    }

    public var docClass: String?
    public var classQuote: String?
    public var classPage: Int?
    public var header: Fields?

    public init() {}
}

/// Decoded lines call against the shared `invoice_extraction` schema.
/// Every top-level field is optional/defaulted so StructuredOutput's
/// L9 normalization can wrap a bare array into `{lines: […]}` and still
/// decode (the bare-array acceptance test exercises exactly this).
public struct LinesEnvelope: Codable, Sendable, Equatable {
    public struct FlatHeader: Codable, Sendable, Equatable {
        public var vendor: String?
        public var invoiceNo: String?
        public var date: String?
        public var subtotal: Double?
        public var tax: Double?
        public var total: Double?
        public var currency: String?
        public var paymentStatus: String?

        public init() {}
    }

    /// One billable line (wire names pinned by the WI-006 contract note).
    public struct Line: Codable, Sendable, Equatable {
        public var desc: String
        public var part: String?
        public var system: String?
        public var taskCode: String?
        public var qty: Double?
        public var unitCost: Double?
        public var cost: Double?
        public var performedOn: String?
        public var isMaintenance: Bool?
        public var page: Int?
    }

    /// One harvested hour-meter reading (L7).
    public struct Hour: Codable, Sendable, Equatable {
        public var system: String
        public var value: Double
        public var page: Int
    }

    /// A non-maintenance line echoed for the L6 exclusion check.
    public struct Bookkeeping: Codable, Sendable, Equatable {
        public var desc: String
        public var cost: Double?
        public var page: Int?
    }

    public var docClass: String?
    public var header: FlatHeader?
    public var lines: [Line]
    public var hours: [Hour]
    public var bookkeeping: [Bookkeeping]

    public init(
        docClass: String? = nil,
        header: FlatHeader? = nil,
        lines: [Line] = [],
        hours: [Hour] = [],
        bookkeeping: [Bookkeeping] = []
    ) {
        self.docClass = docClass
        self.header = header
        self.lines = lines
        self.hours = hours
        self.bookkeeping = bookkeeping
    }

    private enum CodingKeys: String, CodingKey {
        case docClass, header, lines, hours, bookkeeping
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        docClass = try container.decodeIfPresent(String.self, forKey: .docClass)
        header = try container.decodeIfPresent(FlatHeader.self, forKey: .header)
        lines = try container.decodeIfPresent([Line].self, forKey: .lines) ?? []
        hours = try container.decodeIfPresent([Hour].self, forKey: .hours) ?? []
        bookkeeping = try container.decodeIfPresent([Bookkeeping].self, forKey: .bookkeeping) ?? []
    }
}

// MARK: - Plain-language copy for job errors / prompts (design §3 glossary)

/// Every string here is user-visible (Jobs panel, cost prompt). The
/// glossary scan test (Tests/KeelogTests) reads this file by path and
/// forbids the banned vocabulary.
public enum ExtractionCopy {
    public static let noHelper =
        "Keelog can’t read documents on its own yet. Paste an access code in Settings ▸ AI Helper to turn that on."
    public static let needsBoat =
        "This document still needs a boat picked for it before Keelog can read it."
    public static let couldNotRead =
        "Keelog couldn’t read the answer for this document. It is saved — you can retry it from the Jobs list."
    public static func alreadyImported(vendor: String?, invoiceNo: String?) -> String {
        let who = vendor ?? "that vendor"
        let number = invoiceNo.map { " invoice \($0)" } ?? ""
        return "Already imported — this is the same bill as \(who)\(number) Keelog logged before."
    }
    public static func costGuardQuestion(pageCount: Int) -> String {
        "This \(pageCount)-page document has no readable text, so Keelog would read it as pictures. "
            + "That takes longer and uses more of your helper’s allowance. Read it anyway?"
    }
    public static let costGuardDeclined =
        "Keelog didn’t read this document because it’s large and you said not to. You can retry it from the Jobs list."
    public static let couldNotOpenFile =
        "Keelog couldn’t open the saved document file. The document is still in your list — try again."
    public static let providerRejected =
        "The access code wasn’t accepted. Double-check it in Settings ▸ AI Helper."
    public static let helperBusy =
        "Your AI helper is busy right now — retry this job shortly."
    public static let helperTrouble =
        "Your AI helper had trouble answering. Retry this job from the Jobs list."
    public static let helperUnreachable =
        "Keelog couldn’t reach your AI helper. Retry this job when the connection is back."

    // Jobs-panel progress details.
    public static let readingPages = "Reading the pages"
    public static let readingHeader = "Reading the header"
    public static let readingLines = "Reading the line items"
    public static let loggingDrafts = "Saving drafts for your review"
}
