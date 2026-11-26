import Foundation
import Testing

@testable import KeelogEvalKit

/// Gate semantics: §5.4 thresholds as constants; replay violation ⇒ FAIL
/// (the CLI maps that to exit 1); live hard-failure count is report-only
/// without a recorded baseline.
private func perfectMetrics() -> SuiteMetrics {
    SuiteMetrics(docCount: 6, classAcc: 1.0, textLayerClassAcc: 1.0,
                 headerFieldExact: ["vendor": 1.0, "invoiceNo": 1.0, "date": 1.0],
                 totalWithinGateRate: 1.0, lineRecall: 1.0, linePrecision: 1.0,
                 systemTagAcc: 1.0, costCoverage: 1.0, bookkeepingPrecision: 1.0,
                 hoursF1: 1.0, provenanceValidity: 1.0, autoConfirmedRowsTotal: 0)
}

@Test("pristine suite metrics pass every gate")
func allPass() {
    let results = GateEvaluator.evaluate(perfectMetrics(), hardFailures: 0,
                                         gates: .defaults, live: false)
    #expect(results.allSatisfy { $0.pass })
    #expect(results.contains { $0.name == "no_auto_confirmed_rows" })
}

@Test("each §5.4 threshold fails exactly at just-below")
func thresholds() {
    var m = perfectMetrics()
    m.lineRecall = 0.849
    var results = GateEvaluator.evaluate(m, hardFailures: 0, gates: .defaults, live: false)
    #expect(results.first { $0.name == "line_recall" }?.pass == false)

    m = perfectMetrics()
    m.textLayerClassAcc = 0.97 // override 0.98 (not the 0.95 global)
    results = GateEvaluator.evaluate(m, hardFailures: 0, gates: .defaults, live: false)
    #expect(results.first { $0.name == "class_acc(text-layer)" }?.pass == false)
    #expect(results.first { $0.name == "class_acc" }?.pass == true)

    m = perfectMetrics()
    m.provenanceValidity = 0.999
    results = GateEvaluator.evaluate(m, hardFailures: 0, gates: .defaults, live: false)
    #expect(results.first { $0.name == "provenance_validity" }?.pass == false)

    m = perfectMetrics()
    m.headerFieldExact["invoiceNo"] = 0.89
    results = GateEvaluator.evaluate(m, hardFailures: 0, gates: .defaults, live: false)
    #expect(results.first { $0.name == "header.invoiceNo_exact" }?.pass == false)
}

@Test("replay: one failed doc violates hard_failure_docs; live: report-only")
func hardFailures() {
    let replay = GateEvaluator.evaluate(perfectMetrics(), hardFailures: 1,
                                        gates: .defaults, live: false)
    #expect(replay.first { $0.name == "hard_failure_docs" }?.pass == false)
    let live = GateEvaluator.evaluate(perfectMetrics(), hardFailures: 2,
                                      gates: .defaults, live: true)
    #expect(live.first { $0.name == "hard_failure_docs" }?.pass == true)
}

@Test("confirmed-without-review rows fail the invariant gate")
func invariant() {
    var m = perfectMetrics()
    m.autoConfirmedRowsTotal = 1
    let results = GateEvaluator.evaluate(m, hardFailures: 0, gates: .defaults, live: false)
    #expect(results.first { $0.name == "no_auto_confirmed_rows" }?.pass == false)
}

@Test("no comparable data does not fake a failure")
func nilMetricsPassWithNote() {
    let m = SuiteMetrics(docCount: 0, classAcc: nil, textLayerClassAcc: nil,
                         headerFieldExact: [:], totalWithinGateRate: nil,
                         lineRecall: nil, linePrecision: nil, systemTagAcc: nil,
                         costCoverage: nil, bookkeepingPrecision: nil, hoursF1: nil,
                         provenanceValidity: nil, autoConfirmedRowsTotal: 0)
    let results = GateEvaluator.evaluate(m, hardFailures: 0, gates: .defaults, live: false)
    #expect(results.first { $0.name == "line_recall" }?.pass == true)
    #expect(results.first { $0.name == "line_recall" }?.note.contains("no comparable data") == true)
}

@Test("gate constants match docs/04 §5.4")
func constants() {
    #expect(GateSet.defaults.classAcc == 0.95)
    #expect(GateSet.defaults.textLayerClassAcc == 0.98)
    #expect(GateSet.defaults.headerFieldExact == 0.90)
    #expect(GateSet.defaults.totalWithinGate == 0.95)
    #expect(GateSet.defaults.lineRecall == 0.85)
    #expect(GateSet.defaults.linePrecision == 0.90)
    #expect(GateSet.defaults.systemTagAcc == 0.95)
    #expect(GateSet.defaults.costCoverage == 0.98)
    #expect(GateSet.defaults.bookkeepingPrecision == 0.95)
    #expect(GateSet.defaults.provenanceValidity == 1.0)
    #expect(GateSet.descSimilarityMin == 0.82)
    #expect(GateSet.totalAbsErrMax == 0.02)
    #expect(GateSet.hoursValueTol == 0.1)
    #expect(GateSet.hoursPageTol == 2)
}
