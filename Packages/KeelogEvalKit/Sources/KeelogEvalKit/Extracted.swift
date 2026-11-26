import Foundation

/// What one headless pipeline run produced for one document — the scorer's
/// input. Built from persisted state (documents / invoices / work_items /
/// hour_entries rows + the `raw_extraction` envelope), i.e. exactly what
/// the Review sheet would show; unit tests fabricate it directly to score
/// perturbed "extracts" without running a pipeline.
public struct ExtractedDoc: Sendable, Equatable {
    public struct Header: Sendable, Equatable {
        public var vendor: String?
        public var invoiceNo: String?
        /// `YYYY-MM-DD` UTC day of the persisted `invoice_date`.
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

    public struct Item: Sendable, Equatable {
        public var desc: String
        public var cost: Double?
        /// Normalized system kind (`engine|genset|…`) the matcher resolved,
        /// nil = untagged (yellow row).
        public var systemKind: String?
        public var systemName: String?
        public var taskCode: String?
        /// `WorkItem.State` raw value.
        public var state: String
        public var isMaintenance: Bool
        public var page: Int?
        public var quote: String?

        public init(desc: String, cost: Double?, systemKind: String?, systemName: String?,
                    taskCode: String?, state: String, isMaintenance: Bool,
                    page: Int?, quote: String?) {
            self.desc = desc; self.cost = cost; self.systemKind = systemKind
            self.systemName = systemName; self.taskCode = taskCode; self.state = state
            self.isMaintenance = isMaintenance; self.page = page; self.quote = quote
        }
    }

    public struct HourReading: Sendable, Equatable {
        public var systemKind: String?
        public var systemName: String?
        public var value: Double
        /// Parsed from the persisted "From page N …" note (the only page
        /// provenance `hour_entries` carries).
        public var page: Int?

        public init(systemKind: String?, systemName: String?, value: Double, page: Int?) {
            self.systemKind = systemKind; self.systemName = systemName
            self.value = value; self.page = page
        }
    }

    /// One quoted provenance claim: header/class quote (from the raw
    /// envelope) or a line quote (from the work-item row).
    public struct QuoteClaim: Sendable, Equatable {
        public var quote: String
        public var page: Int?
        /// What the claim is for, e.g. `header.vendor`, `class`, `line[0]`.
        public var field: String
        /// Line claims demand the quote contiguous on the cited page;
        /// header/class claims use the layout-spanning tier (see ProvenanceCheck).
        public var pageStrict: Bool

        public init(quote: String, page: Int?, field: String, pageStrict: Bool = true) {
            self.quote = quote; self.page = page; self.field = field
            self.pageStrict = pageStrict
        }
    }

    public var fixture: String
    /// `pending|queued|running|needsReview|done|failed|refusedDuplicate`
    public var documentStatus: String
    public var predictedClass: String?
    public var header: Header?
    public var items: [Item]
    public var hours: [HourReading]
    public var claims: [QuoteClaim]
    /// Pipeline extraction mode from the raw envelope
    /// (`textLayer|providerPDF|providerVision|ocrText`).
    public var mode: String?
    /// 1-based page → readable text (text layer, or Vision OCR for
    /// image-only pages). Drives the deterministic quote-on-page check.
    public var pageTexts: [Int: String]
    /// Rows that reached `confirmed` without review-queue passage — the
    /// §5.4 hard product invariant. Anything > 0 is a gate violation.
    public var autoConfirmedRows: Int
    /// Visible job failure text (hard_failure_rate numerator).
    public var failureMessage: String?

    public init(fixture: String, documentStatus: String, predictedClass: String?,
                header: Header?, items: [Item], hours: [HourReading], claims: [QuoteClaim],
                mode: String?, pageTexts: [Int: String], autoConfirmedRows: Int,
                failureMessage: String?) {
        self.fixture = fixture; self.documentStatus = documentStatus
        self.predictedClass = predictedClass; self.header = header; self.items = items
        self.hours = hours; self.claims = claims; self.mode = mode
        self.pageTexts = pageTexts; self.autoConfirmedRows = autoConfirmedRows
        self.failureMessage = failureMessage
    }
}
