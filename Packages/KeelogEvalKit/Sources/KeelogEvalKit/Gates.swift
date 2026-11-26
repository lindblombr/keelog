import Foundation

/// Ship gates — constants from docs/04 §5.4 (the §6 context: these bound
/// review burden, not eliminate error) with per-class overrides. Every
/// threshold below cites its spec line; replay mode exits non-zero on any
/// violation (docs/04 §9: PR runs `make eval`, no network).
public struct GateSet: Sendable, Equatable {
    public struct Threshold: Sendable, Equatable {
        public var name: String
        public var minimum: Double
        public var specNote: String
        public init(name: String, minimum: Double, specNote: String) {
            self.name = name; self.minimum = minimum; self.specNote = specNote
        }
    }

    public var classAcc: Double
    /// Per-class override: text-layer documents use the stricter §5.4 value.
    public var textLayerClassAcc: Double
    public var headerFieldExact: Double
    public var totalWithinGate: Double
    public var lineRecall: Double
    public var linePrecision: Double
    public var systemTagAcc: Double
    public var costCoverage: Double
    public var bookkeepingPrecision: Double
    public var provenanceValidity: Double
    /// Replay baseline hard failures = 0; "count ≠ defect unless > 2×
    /// recorded baseline" (§5.1) ⇒ replay tolerance 2×0 = 0 documents.
    public var hardFailureMaxDocsReplay: Int
    /// Live-mode: baseline is per-provider-run recorded; -1 = report-only.
    public var hardFailureMaxDocsLive: Int

    public init(classAcc: Double, textLayerClassAcc: Double, headerFieldExact: Double,
                totalWithinGate: Double, lineRecall: Double, linePrecision: Double,
                systemTagAcc: Double, costCoverage: Double, bookkeepingPrecision: Double,
                provenanceValidity: Double, hardFailureMaxDocsReplay: Int,
                hardFailureMaxDocsLive: Int) {
        self.classAcc = classAcc; self.textLayerClassAcc = textLayerClassAcc
        self.headerFieldExact = headerFieldExact; self.totalWithinGate = totalWithinGate
        self.lineRecall = lineRecall; self.linePrecision = linePrecision
        self.systemTagAcc = systemTagAcc; self.costCoverage = costCoverage
        self.bookkeepingPrecision = bookkeepingPrecision
        self.provenanceValidity = provenanceValidity
        self.hardFailureMaxDocsReplay = hardFailureMaxDocsReplay
        self.hardFailureMaxDocsLive = hardFailureMaxDocsLive
    }

    /// docs/04 §5.1 scorer constants (not gates — matching rules).
    public static let descSimilarityMin = 0.82
    public static let totalAbsErrMax = 0.02
    public static let costCoverageAbsTol = 0.01
    public static let hoursValueTol = 0.1
    public static let hoursPageTol = 2
    public static let dateDayAllowance = 1

    /// docs/04 §5.4 "Ship gates (v1)".
    public static let defaults = GateSet(
        classAcc: 0.95,              // "class_acc ≥ 0.95 (text-layer docs ≥ 0.98)"
        textLayerClassAcc: 0.98,     // per-class override, §5.4 line 1
        headerFieldExact: 0.90,      // invoice_no/date/vendor exact ≥ 0.90
        totalWithinGate: 0.95,       // total_abs_err ≤ $0.02 ≥ 0.95
        lineRecall: 0.85,            // line_recall ≥ 0.85
        linePrecision: 0.90,         // line_precision ≥ 0.90
        systemTagAcc: 0.95,          // per-system tagging accuracy ≥ 0.95
        costCoverage: 0.98,          // cost_coverage ≥ 0.98
        bookkeepingPrecision: 0.95,  // bookkeeping_exclusion precision ≥ 0.95
        provenanceValidity: 1.0,     // provenance_validity = 1.0
        hardFailureMaxDocsReplay: 0,
        hardFailureMaxDocsLive: -1   // report-only unless a baseline is given
    )
}

public struct GateResult: Sendable, Equatable, Codable {
    public var name: String
    public var threshold: Double
    public var value: Double
    public var pass: Bool
    public var note: String
    public init(name: String, threshold: Double, value: Double, pass: Bool, note: String) {
        self.name = name; self.threshold = threshold; self.value = value
        self.pass = pass; self.note = note
    }
}

public enum GateEvaluator {
    /// Evaluate aggregate metrics against the gate set. `hardFailures` is
    /// the number of documents whose job ended `failed`.
    public static func evaluate(
        _ agg: SuiteMetrics,
        hardFailures: Int,
        gates: GateSet,
        live: Bool
    ) -> [GateResult] {
        var results: [GateResult] = []
        func check(_ name: String, _ threshold: Double, _ value: Double?, _ note: String = "") {
            guard let value else {
                results.append(GateResult(name: name, threshold: threshold, value: -1,
                                          pass: true, note: "no comparable data (\(note))"))
                return
            }
            results.append(GateResult(name: name, threshold: threshold, value: value,
                                      pass: value >= threshold - 1e-9, note: note))
        }
        check("class_acc", gates.classAcc, agg.classAcc)
        check("class_acc(text-layer)", gates.textLayerClassAcc, agg.textLayerClassAcc,
              "per-class override §5.4")
        for field in ["invoiceNo", "date", "vendor"] {
            check("header.\(field)_exact", gates.headerFieldExact,
                  agg.headerFieldExact[field] ?? nil,
                  "exact per field; date ±\(GateSet.dateDayAllowance)d allowance")
        }
        check("total_within_0.02", gates.totalWithinGate, agg.totalWithinGateRate)
        check("line_recall", gates.lineRecall, agg.lineRecall, "macro-avg per doc")
        check("line_precision", gates.linePrecision, agg.linePrecision, "macro-avg per doc")
        check("system_tag_acc", gates.systemTagAcc, agg.systemTagAcc, "micro over tagged matches")
        check("cost_coverage", gates.costCoverage, agg.costCoverage, "macro-avg per doc ±$\(GateSet.costCoverageAbsTol)")
        check("bookkeeping_exclusion", gates.bookkeepingPrecision, agg.bookkeepingPrecision,
              "macro-avg over docs that flagged")
        check("provenance_validity", gates.provenanceValidity, agg.provenanceValidity,
              "deterministic quote-on-page")
        let maxDocs = live ? gates.hardFailureMaxDocsLive : gates.hardFailureMaxDocsReplay
        if maxDocs < 0 {
            results.append(GateResult(name: "hard_failure_docs", threshold: -1,
                                      value: Double(hardFailures), pass: true,
                                      note: "live report-only (no recorded baseline supplied)"))
        } else {
            results.append(GateResult(name: "hard_failure_docs",
                                      threshold: Double(maxDocs), value: Double(hardFailures),
                                      pass: hardFailures <= maxDocs,
                                      note: live ? "vs provided baseline" : "replay baseline 0 (§5.1)"))
        }
        // §5.4 hard requirement (product invariant, checked here as belt &
        // braces on top of §4.4-level tests).
        results.append(GateResult(name: "no_auto_confirmed_rows", threshold: 0,
                                  value: Double(agg.autoConfirmedRowsTotal),
                                  pass: agg.autoConfirmedRowsTotal == 0,
                                  note: "zero rows confirmed without review passage"))
        return results
    }
}
