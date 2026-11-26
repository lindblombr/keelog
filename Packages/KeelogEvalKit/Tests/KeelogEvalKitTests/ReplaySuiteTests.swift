import Foundation
import Testing

@testable import KeelogEvalKit

/// The CI gate itself, as a test: the full six-fixture set through the real
/// headless pipeline (drop → ImportPipeline → JobQueue → invoiceExtract →
/// StubProvider replay). Zero network, deterministic; `make eval` runs the
/// same path in-process. If this passes, `keelog-eval --replay` exits 0.
@Test("full replay suite passes every §5.4 gate with zero network",
      .timeLimit(.minutes(2)))
func replaySuiteGreen() async throws {
    let started = ContinuousClock.now
    let jsonOut = FileManager.default.temporaryDirectory
        .appendingPathComponent("keelog-eval-test-report-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: jsonOut) }
    let outcome = await EvalRunner.run(config: EvalConfig(jsonOut: jsonOut))
    let elapsed = started.duration(to: ContinuousClock.now)
    let docs: [DocMetrics]
    switch outcome {
    case let .pass(report): docs = report.docs
    case let .gateFailure(report):
        Issue.record("gate failure:\n\(ReportTable.render(report))")
        docs = report.docs
    case let .configError(message):
        Issue.record("config error: \(message)")
        return
    }
    #expect(docs.count == 6)
    #expect(elapsed < .seconds(110)) // suite itself must stay <2 min (§9)
    for doc in docs {
        #expect(doc.classCorrect, "\(doc.fixture)")
        #expect(doc.lineRecall == 1.0, "\(doc.fixture): unmatched \(doc.unmatchedGoldLines)")
        #expect(doc.linePrecision == 1.0, "\(doc.fixture): spurious \(doc.spuriousExtractedLines)")
        #expect(doc.provenanceViolations.isEmpty, "\(doc.fixture): \(doc.provenanceViolations)")
        #expect(doc.provenanceChecked > 0, "\(doc.fixture)")
        #expect(!doc.hardFailure, "\(doc.fixture)")
        #expect(doc.autoConfirmedRows == 0, "\(doc.fixture)")
        #expect(doc.hoursFP == 0 && doc.hoursFN == 0, "\(doc.fixture)")
        #expect(doc.systemTagCorrect == doc.systemTaggedMatches, "\(doc.fixture)")
    }
    // jsonOut actually written (report file is part of the contract).
    let text = try String(contentsOf: jsonOut, encoding: .utf8)
    #expect(text.contains("\"passed\" : true"))
    #expect(text.contains("\"mode\" : \"replay\""))
}

@Test("replay routing: scanned fixture lands on the on-device OCR path",
      .timeLimit(.minutes(1)))
func scannedUsesOCRText() async throws {
    let invoices = EvalLayout.invoicesDir()
    let fixture = try #require(
        try FixtureLoader.loadInvoiceFixtures(from: invoices, requireRecording: true)
            .first { $0.name == "scanned_harbor_point_2091" })
    let extracted = try await EvalHarness.runInvoiceFixture(
        fixture, source: .replay(recording: fixture.recordingURL), usageCounter: nil)
    #expect(extracted.mode == "ocrText")
    #expect(extracted.documentStatus == "needsReview")
    #expect(extracted.predictedClass == "finalInvoice")
    #expect(extracted.items.count == 3)
    // Cutlass-bearing line resolves to the unique drivetrain node (kind, L4).
    let cutlass = try #require(extracted.items.first { $0.desc.contains("CUTLASS") })
    #expect(cutlass.systemKind == "drivetrain")
}
