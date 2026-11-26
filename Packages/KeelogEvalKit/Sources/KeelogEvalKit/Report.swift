import Foundation

/// Aggregate metrics over the doc set, macro-averaged per docs/04 §5
/// ("per doc, then macro-avg"; provenance & system tags are micro because
/// zero-claim docs would distort a macro).
public struct SuiteMetrics: Sendable, Equatable, Codable {
    public var docCount: Int
    public var classAcc: Double?
    public var textLayerClassAcc: Double?
    public var headerFieldExact: [String: Double?]
    public var totalWithinGateRate: Double?
    public var lineRecall: Double?
    public var linePrecision: Double?
    public var systemTagAcc: Double?
    public var costCoverage: Double?
    public var bookkeepingPrecision: Double?
    public var hoursF1: Double?
    public var provenanceValidity: Double?
    public var autoConfirmedRowsTotal: Int

    public init(docCount: Int, classAcc: Double?, textLayerClassAcc: Double?,
                headerFieldExact: [String: Double?], totalWithinGateRate: Double?,
                lineRecall: Double?, linePrecision: Double?, systemTagAcc: Double?,
                costCoverage: Double?, bookkeepingPrecision: Double?, hoursF1: Double?,
                provenanceValidity: Double?, autoConfirmedRowsTotal: Int) {
        self.docCount = docCount; self.classAcc = classAcc
        self.textLayerClassAcc = textLayerClassAcc; self.headerFieldExact = headerFieldExact
        self.totalWithinGateRate = totalWithinGateRate; self.lineRecall = lineRecall
        self.linePrecision = linePrecision; self.systemTagAcc = systemTagAcc
        self.costCoverage = costCoverage; self.bookkeepingPrecision = bookkeepingPrecision
        self.hoursF1 = hoursF1; self.provenanceValidity = provenanceValidity
        self.autoConfirmedRowsTotal = autoConfirmedRowsTotal
    }
}

public enum SuiteAggregator {
    public static func aggregate(_ docs: [DocMetrics]) -> SuiteMetrics {
        func macro(_ picks: [Double?]) -> Double? {
            let vals = picks.compactMap { $0 }
            return vals.isEmpty ? nil : vals.reduce(0, +) / Double(vals.count)
        }
        let classDocs = docs.isEmpty ? nil : Double(docs.filter(\.classCorrect).count) / Double(docs.count)
        let textDocs = docs.filter(\.textLayerDoc)
        let textClass = textDocs.isEmpty
            ? nil
            : Double(textDocs.filter(\.classCorrect).count) / Double(textDocs.count)

        var headerRates: [String: Double?] = [:]
        for field in ["vendor", "invoiceNo", "date", "subtotal", "tax", "total", "paymentStatus"] {
            let vals = docs.compactMap { $0.headerExact[field] }
            headerRates[field] = vals.isEmpty
                ? nil
                : Double(vals.filter { $0 }.count) / Double(vals.count)
        }
        let totalRate: Double? = {
            let vals = docs.compactMap(\.totalWithinGate)
            return vals.isEmpty ? nil : Double(vals.filter { $0 }.count) / Double(vals.count)
        }()
        let sysTag: Double? = {
            let t = docs.reduce(0) { $0 + $1.systemTaggedMatches }
            let c = docs.reduce(0) { $0 + $1.systemTagCorrect }
            return t == 0 ? nil : Double(c) / Double(t)
        }()
        let prov: Double? = {
            let c = docs.reduce(0) { $0 + $1.provenanceChecked }
            let f = docs.reduce(0) { $0 + $1.provenanceFound }
            return c == 0 ? nil : Double(f) / Double(c)
        }()
        return SuiteMetrics(
            docCount: docs.count,
            classAcc: classDocs,
            textLayerClassAcc: textClass,
            headerFieldExact: headerRates,
            totalWithinGateRate: totalRate,
            lineRecall: macro(docs.map(\.lineRecall)),
            linePrecision: macro(docs.map(\.linePrecision)),
            systemTagAcc: sysTag,
            costCoverage: macro(docs.map(\.costCoverage)),
            bookkeepingPrecision: macro(docs.map(\.bookkeepingPrecision)),
            hoursF1: macro(docs.map(\.hoursF1)),
            provenanceValidity: prov,
            autoConfirmedRowsTotal: docs.reduce(0) { $0 + $1.autoConfirmedRows }
        )
    }

    /// Median across repeats (docs/04 §5.3: "Repeats n=3 live, median
    /// reported"). Medians are taken per scalar field; per-fixture
    /// variance = max−min of `lineErrorCount` across repeats.
    public static func median(_ runs: [[DocMetrics]]) -> [DocMetrics] {
        guard var first = runs.first else { return [] }
        for i in first.indices {
            let group = runs.indices.compactMap { runs[$0].first { $0.fixture == first[i].fixture } }
            guard group.count > 1 else { continue }
            first[i].lineRecall = medianOf(group.map(\.lineRecall))
            first[i].linePrecision = medianOf(group.map(\.linePrecision))
            first[i].hoursF1 = medianOf(group.map(\.hoursF1))
            first[i].costCoverage = optionalMedianOf(group.map(\.costCoverage))
            first[i].bookkeepingPrecision = optionalMedianOf(group.map(\.bookkeepingPrecision))
        }
        return first
    }

    public static func lineErrorSpread(_ runs: [[DocMetrics]]) -> [String: Int] {
        var out: [String: Int] = [:]
        guard let any = runs.first else { return out }
        for doc in any {
            let errs = runs.compactMap { run in
                run.first { $0.fixture == doc.fixture }?.lineErrorCount
            }
            if let lo = errs.min(), let hi = errs.max() { out[doc.fixture] = hi - lo }
        }
        return out
    }

    static func medianOf(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        let mid = s.count / 2
        return s.count.isMultiple(of: 2) ? (s[mid - 1] + s[mid]) / 2 : s[mid]
    }

    static func optionalMedianOf(_ values: [Double?]) -> Double? {
        let vals = values.compactMap { $0 }
        return vals.isEmpty ? nil : medianOf(vals)
    }
}

/// Full machine-readable report (WI-015: "Report: JSON + human table").
public struct EvalReport: Sendable, Codable, Equatable {
    public struct ProviderInfo: Sendable, Codable, Equatable {
        public var kind: String // "stub-replay" | "openai-wire" | …
        public var model: String?
        public var baseUrl: String?
        public var probedVision: Bool?
        public var probedPdf: Bool?
        public init(kind: String, model: String?, baseUrl: String?,
                    probedVision: Bool?, probedPdf: Bool?) {
            self.kind = kind; self.model = model; self.baseUrl = baseUrl
            self.probedVision = probedVision; self.probedPdf = probedPdf
        }
    }

    public var mode: String // "replay" | "live"
    public var provider: ProviderInfo
    public var promptVersion: String
    public var startedAt: String
    public var elapsedMs: Int
    public var repeats: Int
    public var fixtures: Int
    public var metrics: SuiteMetrics
    public var docs: [DocMetrics]
    public var gates: [GateResult]
    public var lineErrorSpread: [String: Int]
    public var estimatedInputTokens: Int
    public var estimatedOutputTokens: Int
    public var actualInputTokens: Int
    public var actualOutputTokens: Int
    public var estimatedCostUSD: Double?
    public var passed: Bool
    /// Manual-axis rows (WI-012 ticket 3). Empty = only invoices ran
    /// (filter), never a silent skip in full runs.
    public var manuals: [ManualDocMetrics]

    public init(mode: String, provider: ProviderInfo, promptVersion: String, startedAt: String,
                elapsedMs: Int, repeats: Int, fixtures: Int, metrics: SuiteMetrics,
                docs: [DocMetrics], gates: [GateResult], lineErrorSpread: [String: Int],
                estimatedInputTokens: Int, estimatedOutputTokens: Int,
                actualInputTokens: Int, actualOutputTokens: Int,
                estimatedCostUSD: Double?, passed: Bool, manuals: [ManualDocMetrics] = []) {
        self.mode = mode; self.provider = provider; self.promptVersion = promptVersion
        self.startedAt = startedAt; self.elapsedMs = elapsedMs; self.repeats = repeats
        self.fixtures = fixtures; self.metrics = metrics; self.docs = docs
        self.gates = gates; self.lineErrorSpread = lineErrorSpread
        self.estimatedInputTokens = estimatedInputTokens
        self.estimatedOutputTokens = estimatedOutputTokens
        self.actualInputTokens = actualInputTokens
        self.actualOutputTokens = actualOutputTokens
        self.estimatedCostUSD = estimatedCostUSD; self.passed = passed
        self.manuals = manuals
    }

    public func encodedJSON() throws -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try e.encode(self), as: UTF8.self)
    }
}

/// Human table renderer. Width-stable, greppable, no external deps.
public enum ReportTable {
    public static func render(_ report: EvalReport) -> String {
        var out: [String] = []
        out.append("Keelog eval — \(report.mode) mode · \(report.provider.kind)"
                   + (report.provider.model.map { " · model \($0)" } ?? "")
                   + " · prompt \(report.promptVersion) · \(report.repeats) repeat(s)")
        out.append(String(repeating: "─", count: 88))
        out.append(String(format: "%-28@ %6@ %6@ %6@ %6@ %6@ %6@ %8@",
                          "fixture" as NSString, "class" as NSString, "g/rec" as NSString,
                          "prec" as NSString, "cost" as NSString, "h/f1" as NSString,
                          "prov" as NSString, "status" as NSString))
        for d in report.docs {
            out.append(String(
                format: "%-28@ %@ %6@ %6@ %6@ %6@ %6@ %8@",
                d.fixture as NSString,
                (d.classCorrect ? "  ok" : " BAD") as NSString,
                String(format: "%.2f", d.lineRecall) as NSString,
                String(format: "%.2f", d.linePrecision) as NSString,
                d.costCoverage.map { String(format: "%.2f", $0) } as NSString? ?? "  — " as NSString,
                String(format: "%.2f", d.hoursF1) as NSString,
                "\(d.provenanceFound)/\(d.provenanceChecked)" as NSString,
                d.docStatus as NSString))
        }
        out.append(String(repeating: "─", count: 88))
        if !report.manuals.isEmpty {
            out.append("MANUALS (schedule axis §5.2)")
            out.append(String(format: "%-28@ %6@ %6@ %6@ %6@ %8@",
                              "fixture" as NSString, "rec" as NSString, "prec" as NSString,
                              "ival" as NSString, "prov" as NSString, "drafts" as NSString))
            for m in report.manuals {
                out.append(String(
                    format: "%-28@ %6@ %6@ %6@ %6@ %8@",
                    m.fixture as NSString,
                    String(format: "%.2f", m.recall) as NSString,
                    String(format: "%.2f", m.precision) as NSString,
                    String(format: "%.2f", m.intervalValueAccuracy) as NSString,
                    String(format: "%.2f", m.provenanceValidity) as NSString,
                    String(m.drafted) as NSString))
                if let f = m.failure { out.append("  ✘ failure: \(f)") }
                if !m.missing.isEmpty { out.append("  missing: \(m.missing)") }
                if !m.provenanceViolations.isEmpty {
                    out.append("  provenance: \(m.provenanceViolations)")
                }
            }
            out.append(String(repeating: "─", count: 88))
        }
        out.append("GATES")
        for g in report.gates {
            let v = g.threshold < 0 ? "report-only" : String(format: "%.2f", g.threshold)
            let val = g.value < 0 ? "n/a" : String(format: "%.4f", g.value)
            out.append("  [\(g.pass ? "PASS" : "FAIL")] \(g.name): \(val) (min \(v)) \(g.note)")
        }
        out.append(String(repeating: "─", count: 88))
        out.append(report.passed
            ? "RESULT: PASS — all gates met (\(report.elapsedMs) ms)"
            : "RESULT: FAIL — gate violation(s) above (\(report.elapsedMs) ms)")
        return out.joined(separator: "\n")
    }
}
