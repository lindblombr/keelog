import Foundation

/// Gold annotation for one invoice fixture — docs/04 §5.1:
/// `{docClass, header{vendor,invoiceNo,date,subtotal,tax,total,paymentStatus},
///   lines:[{desc, part?, system, taskCode, cost±tol, isMaintenance}],
///   hours:[{system, value, page}], bookkeeping:[…]}`.
/// Gold files are generated from the Scripts/ fixture generators' ground
/// truth + the StubProvider recordings (see scripts/gen_invoice_gold.py).
public struct InvoiceGold: Codable, Sendable, Equatable {
    public struct Header: Codable, Sendable, Equatable {
        public var vendor: String?
        public var invoiceNo: String?
        /// `YYYY-MM-DD` (docs/05 date convention).
        public var date: String?
        public var subtotal: Double?
        public var tax: Double?
        public var total: Double?
        public var paymentStatus: String?

        public init(vendor: String?, invoiceNo: String?, date: String?, subtotal: Double?,
                    tax: Double?, total: Double?, paymentStatus: String?) {
            self.vendor = vendor; self.invoiceNo = invoiceNo; self.date = date
            self.subtotal = subtotal; self.tax = tax; self.total = total
            self.paymentStatus = paymentStatus
        }
    }

    public struct Line: Codable, Sendable, Equatable {
        public var desc: String
        public var part: String?
        /// Wire system enum (`engine|genset|drivetrain|hull|electrical|…`),
        /// nil = the document gives no system for this line.
        public var system: String?
        public var taskCode: String?
        public var cost: Double
        public var isMaintenance: Bool
        public var page: Int

        public init(desc: String, part: String?, system: String?, taskCode: String?,
                    cost: Double, isMaintenance: Bool, page: Int) {
            self.desc = desc; self.part = part; self.system = system
            self.taskCode = taskCode; self.cost = cost
            self.isMaintenance = isMaintenance; self.page = page
        }
    }

    public struct Hour: Codable, Sendable, Equatable {
        /// Printed label, e.g. "PORT ENGINE", "GENSET".
        public var system: String
        /// Normalized wire kind for scoring (`engine|genset|…`).
        public var systemKind: String
        public var value: Double
        public var page: Int

        public init(system: String, systemKind: String, value: Double, page: Int) {
            self.system = system; self.systemKind = systemKind
            self.value = value; self.page = page
        }
    }

    public var fixture: String
    public var document: String
    /// `finalInvoice | estimate | deposit | manual | unclear`
    public var docClass: String
    /// False = image-only document (scanned class) — §5.4 text-layer gates
    /// exclude these, and the strict `class_acc ≥ 0.98` override applies
    /// only when true.
    public var textLayer: Bool
    public var header: Header
    public var lines: [Line]
    public var hours: [Hour]
    public var bookkeeping: [String]
    /// Documented Σ relation for the report ("Σ lines 1,275.41 vs subtotal
    /// …"); informational, not a scorer input.
    public var totalRelationNote: String?

    public init(fixture: String, document: String, docClass: String, textLayer: Bool,
                header: Header, lines: [Line], hours: [Hour], bookkeeping: [String],
                totalRelationNote: String?) {
        self.fixture = fixture; self.document = document; self.docClass = docClass
        self.textLayer = textLayer; self.header = header; self.lines = lines
        self.hours = hours; self.bookkeeping = bookkeeping
        self.totalRelationNote = totalRelationNote
    }

    /// Σ gold maintenance-line costs — the `cost_coverage` denominator.
    public var goldMaintenanceSubtotal: Double {
        lines.filter(\.isMaintenance).reduce(0) { $0 + $1.cost }
    }

    public static func load(from url: URL) throws -> InvoiceGold {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(InvoiceGold.self, from: data)
    }
}

// MARK: - Manual / schedule gold (docs/04 §5.2)

/// Gold checklist for a synthetic manual: known TOC + every schedule
/// statement (title, system, interval, page, quote span). The no-interval
/// item carries `interval == nil` and `expectScheduled == false` —
/// extraction must NOT attach a fabricated interval to it.
public struct ManualGold: Codable, Sendable, Equatable {
    public struct Interval: Codable, Sendable, Equatable {
        /// `hours | months` — the trigger kind checked by
        /// `interval_field_accuracy` ("right trigger type").
        public var kind: String
        public var value: Double
        /// Secondary "whichever occurs first" bound, when stated.
        public var monthsFallback: Double?

        public init(kind: String, value: Double, monthsFallback: Double?) {
            self.kind = kind; self.value = value; self.monthsFallback = monthsFallback
        }
    }

    public struct TOCEntry: Codable, Sendable, Equatable {
        public var title: String
        public var page: Int
        public init(title: String, page: Int) { self.title = title; self.page = page }
    }

    public struct Statement: Codable, Sendable, Equatable {
        public var id: String
        public var title: String
        public var system: String
        public var interval: Interval?
        public var page: Int
        /// Verbatim span that must be findable on `page` (deterministic
        /// provenance_validity check, docs/04 §5.2 — hard gate 100%).
        public var quote: String
        public var expectScheduled: Bool

        public init(id: String, title: String, system: String, interval: Interval?,
                    page: Int, quote: String, expectScheduled: Bool) {
            self.id = id; self.title = title; self.system = system; self.interval = interval
            self.page = page; self.quote = quote; self.expectScheduled = expectScheduled
        }
    }

    public var fixture: String
    public var document: String
    public var pageCount: Int
    public var toc: [TOCEntry]
    public var statements: [Statement]

    public init(fixture: String, document: String, pageCount: Int,
                toc: [TOCEntry], statements: [Statement]) {
        self.fixture = fixture; self.document = document; self.pageCount = pageCount
        self.toc = toc; self.statements = statements
    }

    public static func load(from url: URL) throws -> ManualGold {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(ManualGold.self, from: data)
    }
}
