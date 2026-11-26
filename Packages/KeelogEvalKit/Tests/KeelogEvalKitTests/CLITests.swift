import Foundation
import Testing

@testable import KeelogEvalKit

@Test("CLI defaults to replay mode with sane flags")
func parseDefaults() {
    let p = EvalCLI.parse(["keelog-eval"])
    #expect(p.error == nil)
    #expect(!p.config.live)
    #expect(p.config.repeats == 1)
    #expect(p.config.keyEnv == "MODEL_API_KEY")
}

@Test("CLI parses the live matrix flags without ever seeing the key value")
func parseLive() {
    let p = EvalCLI.parse(["keelog-eval", "--live", "--base-url", "http://host:8000/v1",
                           "--model", "some-model", "--key-env", "MY_KEY",
                           "--repeats", "3", "--price-in-per-mtok", "0.5",
                           "--price-out-per-mtok", "2"])
    #expect(p.error == nil)
    #expect(p.config.live)
    #expect(p.config.baseUrl == "http://host:8000/v1")
    #expect(p.config.keyEnv == "MY_KEY") // NAME only — the value never parses through
    #expect(p.config.repeats == 3)
    #expect(p.config.priceInPerMTok == 0.5)
}

@Test("unknown arguments and bad repeats are config errors")
func parseErrors() {
    #expect(EvalCLI.parse(["keelog-eval", "--nope"]).error != nil)
    #expect(EvalCLI.parse(["keelog-eval", "--repeats", "zero"]).error != nil)
}

@Test("--live without base-url/model returns a config error, zero network")
func liveWithoutFlags() async {
    let outcome = await EvalRunner.run(config: EvalConfig(live: true))
    switch outcome {
    case let .configError(message):
        #expect(message.contains("--base-url"))
    default: Issue.record("expected configError, got \(outcome)")
    }
}

@Test("--live with an unset key env var refuses before any call")
func liveWithoutKey() async {
    let outcome = await EvalRunner.run(config: EvalConfig(
        live: true, baseUrl: "http://127.0.0.1:1/v1", model: "m",
        keyEnv: "KEELOG_EVAL_DEFINITELY_UNSET_KEY_9182"
    ))
    switch outcome {
    case let .configError(message):
        #expect(message.contains("KEELOG_EVAL_DEFINITELY_UNSET_KEY_9182"))
    default: Issue.record("expected configError")
    }
}

@Test("cost estimate reads recorded usage from the WI-008 recordings")
func costEstimateFromRecordings() throws {
    let invoices = EvalLayout.invoicesDir()
    let fixtures = try FixtureLoader.loadInvoiceFixtures(from: invoices, requireRecording: true)
    let est = EvalRunner.costEstimate(for: fixtures, priceIn: 1, priceOut: 2)
    // coastal_wave header+lines recording: 900+1200 in, 500+900 out.
    let coastal = est.rows.first { $0.fixture == "coastal_wave_9282" }
    #expect(coastal?.input == 2100)
    #expect(coastal?.output == 1400)
    #expect(est.costUSD != nil)
    let text = est.render(repeats: 3)
    #expect(text.contains("before ANY provider call"))
    #expect(text.contains("×3"))
}

@Test("report JSON round-trips and the human table flags pass/fail")
func reportRendering() throws {
    let docs = [DocMetrics(fixture: "x", goldClass: "finalInvoice",
                           predictedClass: "finalInvoice", classCorrect: true,
                           textLayerDoc: true, headerExact: ["vendor": true],
                           dateStrictExact: true, totalAbsErr: 0, totalWithinGate: true,
                           goldLineCount: 1, extractedLineCount: 1, matchedLineCount: 1,
                           lineRecall: 1, linePrecision: 1, systemTaggedMatches: 1,
                           systemTagCorrect: 1, costCoverage: 1, matchedMaintenanceSum: 1,
                           goldMaintenanceSubtotal: 1, bookkeepingPrecision: nil,
                           bookkeepingFlagged: 0, bookkeepingCorrectFlags: 0,
                           hoursTP: 0, hoursFP: 0, hoursFN: 0, hoursF1: 1,
                           hardFailure: false, provenanceChecked: 1, provenanceFound: 1,
                           provenanceSkipped: 0, provenanceViolations: [],
                           autoConfirmedRows: 0, docStatus: "needsReview", mode: "textLayer",
                           unmatchedGoldLines: [], spuriousExtractedLines: [])]
    let agg = SuiteAggregator.aggregate(docs)
    let gates = GateEvaluator.evaluate(agg, hardFailures: 0, gates: .defaults, live: false)
    let report = EvalReport(mode: "replay",
                            provider: .init(kind: "stub-replay", model: nil, baseUrl: nil,
                                            probedVision: nil, probedPdf: nil),
                            promptVersion: "invoice-extract.v1", startedAt: "2026-11-26T00:00:00Z",
                            elapsedMs: 5, repeats: 1, fixtures: 1, metrics: agg, docs: docs,
                            gates: gates, lineErrorSpread: [:], estimatedInputTokens: 0,
                            estimatedOutputTokens: 0, actualInputTokens: 0,
                            actualOutputTokens: 0, estimatedCostUSD: nil, passed: true)
    let json = try report.encodedJSON()
    let roundTrip = try JSONDecoder().decode(EvalReport.self, from: Data(json.utf8))
    #expect(roundTrip == report)
    let table = ReportTable.render(report)
    #expect(table.contains("[PASS]"))
    #expect(table.contains("RESULT: PASS"))
    let failing = EvalReport(mode: report.mode, provider: report.provider,
                             promptVersion: report.promptVersion, startedAt: report.startedAt,
                             elapsedMs: report.elapsedMs, repeats: 1, fixtures: 1,
                             metrics: report.metrics, docs: docs,
                             gates: gates.map { var g = $0; g.pass = false; return g },
                             lineErrorSpread: [:], estimatedInputTokens: 0,
                             estimatedOutputTokens: 0, actualInputTokens: 0,
                             actualOutputTokens: 0, estimatedCostUSD: nil, passed: false)
    #expect(ReportTable.render(failing).contains("RESULT: FAIL"))
}
