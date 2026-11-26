import Foundation
import Testing

@testable import KeelogEvalKit

@Test("provenance: comma thousands separator is transparent")
func commas() {
    #expect(ProvenanceCheck.quote("SUBTOTAL 1352.41",
                                 foundOnPage: "SUBTOTAL                                                     1,352.41"))
    #expect(!ProvenanceCheck.quote("SUBTOTAL 1352.42", foundOnPage: "SUBTOTAL 1,352.41"))
}

@Test("provenance: ISO date quote passes on the printed numeric date, wrong date fails")
func isoDates() {
    #expect(ProvenanceCheck.quote("2026-04-08", foundOnPage: "Invoice date       04/08/2026"))
    #expect(ProvenanceCheck.quote("2026-04-08", foundOnPage: "date 2026-04-08 stamped"))
    #expect(!ProvenanceCheck.quote("2026-04-08", foundOnPage: "Invoice date 04/09/2026"))
    #expect(!ProvenanceCheck.quote("2026-13-01", foundOnPage: "13/01/2026")) // invalid month
}

@Test("provenance: contiguous-token rule rejects partial borrow across runs")
func contiguity() {
    // "OIL PORT" appears nowhere as a contiguous run.
    #expect(!ProvenanceCheck.quote("OIL PORT", foundOnPage: "ENGINE OIL CHANGE - STARBOARD PORT"))
    #expect(ProvenanceCheck.quote("OIL CHANGE PORT", foundOnPage: "ENGINE OIL CHANGE PORT EDGE"))
}

@Test("provenance: quote with a null page is skipped, never counted invalid")
func skippedClaims() {
    let res = ProvenanceCheck.verify(
        claims: [.init(quote: "SUBTOTAL None", page: nil, field: "header.subtotal")],
        pageTexts: [1: "anything"])
    #expect(res.checked == 0)
    #expect(res.skipped == 1)
    #expect(res.validity == 1.0)
}

@Test("provenance: violation names the field and page")
func violationText() {
    let res = ProvenanceCheck.verify(
        claims: [.init(quote: "MADE UP QUOTE", page: 2, field: "line:x")],
        pageTexts: [2: "ZINC ANODE HULL"])
    #expect(res.checked == 1)
    #expect(res.found == 0)
    #expect(res.violations.first?.contains("line:x") == true)
    #expect(res.validity == 0.0)
}

@Test("provenance: underscore signature block normalizes to the printed words")
func underscores() {
    #expect(ProvenanceCheck.quote("Accepted By: ______________________    Date: __________",
                                  foundOnPage: "Accepted By: ______________________    Date: __________"))
}

@Test("aggregation: macro-avg skips nil docs, provenance is micro")
func aggregation() {
    let docs = [
        DocMetrics(fixture: "a", goldClass: "finalInvoice", predictedClass: "finalInvoice",
                   classCorrect: true, textLayerDoc: true, headerExact: ["vendor": true],
                   dateStrictExact: true, totalAbsErr: 0, totalWithinGate: true,
                   goldLineCount: 2, extractedLineCount: 2, matchedLineCount: 1,
                   lineRecall: 0.5, linePrecision: 0.5, systemTaggedMatches: 1,
                   systemTagCorrect: 1, costCoverage: 0.5, matchedMaintenanceSum: 50,
                   goldMaintenanceSubtotal: 100, bookkeepingPrecision: nil,
                   bookkeepingFlagged: 0, bookkeepingCorrectFlags: 0, hoursTP: 0,
                   hoursFP: 0, hoursFN: 0, hoursF1: 1.0, hardFailure: false,
                   provenanceChecked: 8, provenanceFound: 8, provenanceSkipped: 0,
                   provenanceViolations: [], autoConfirmedRows: 0, docStatus: "needsReview",
                   mode: "textLayer", unmatchedGoldLines: ["x"], spuriousExtractedLines: ["y"]),
        DocMetrics(fixture: "b", goldClass: "finalInvoice", predictedClass: "finalInvoice",
                   classCorrect: false, textLayerDoc: false, headerExact: [:],
                   dateStrictExact: nil, totalAbsErr: nil, totalWithinGate: nil,
                   goldLineCount: 2, extractedLineCount: 2, matchedLineCount: 2,
                   lineRecall: 1.0, linePrecision: 1.0, systemTaggedMatches: 1,
                   systemTagCorrect: 0, costCoverage: nil, matchedMaintenanceSum: 0,
                   goldMaintenanceSubtotal: 0, bookkeepingPrecision: nil,
                   bookkeepingFlagged: 0, bookkeepingCorrectFlags: 0, hoursTP: 0,
                   hoursFP: 0, hoursFN: 0, hoursF1: 1.0, hardFailure: true,
                   provenanceChecked: 2, provenanceFound: 1, provenanceSkipped: 0,
                   provenanceViolations: ["v"], autoConfirmedRows: 0, docStatus: "failed",
                   mode: "ocrText", unmatchedGoldLines: [], spuriousExtractedLines: []),
    ]
    let agg = SuiteAggregator.aggregate(docs)
    #expect(agg.classAcc == 0.5)
    #expect(agg.textLayerClassAcc == 1.0) // only doc a is text-layer
    #expect(agg.lineRecall == 0.75)
    #expect(agg.systemTagAcc == 0.5) // micro: 1 of 2 tagged matches
    #expect(agg.provenanceValidity == 9.0 / 10.0) // micro over claims
    #expect(agg.bookkeepingPrecision == nil)
}

@Test("median across repeats picks the middle run per scalar")
func medianRuns() {
    func doc(_ recall: Double) -> DocMetrics {
        DocMetrics(fixture: "a", goldClass: "finalInvoice", predictedClass: "finalInvoice",
                   classCorrect: true, textLayerDoc: true, headerExact: [:],
                   dateStrictExact: nil, totalAbsErr: nil, totalWithinGate: nil,
                   goldLineCount: 4, extractedLineCount: 4,
                   matchedLineCount: Int(recall * 4),
                   lineRecall: recall, linePrecision: 1.0, systemTaggedMatches: 0,
                   systemTagCorrect: 0, costCoverage: nil, matchedMaintenanceSum: 0,
                   goldMaintenanceSubtotal: 0, bookkeepingPrecision: nil,
                   bookkeepingFlagged: 0, bookkeepingCorrectFlags: 0, hoursTP: 0,
                   hoursFP: 0, hoursFN: 0, hoursF1: 1.0, hardFailure: false,
                   provenanceChecked: 0, provenanceFound: 0, provenanceSkipped: 0,
                   provenanceViolations: [], autoConfirmedRows: 0, docStatus: "needsReview",
                   mode: nil, unmatchedGoldLines: [], spuriousExtractedLines: [])
    }
    let medians = SuiteAggregator.median([[doc(0.5)], [doc(1.0)], [doc(0.75)]])
    #expect(medians.count == 1)
    #expect(medians[0].lineRecall == 0.75)
    let spread = SuiteAggregator.lineErrorSpread([[doc(0.5)], [doc(1.0)]])
    #expect(spread["a"] == 2) // recall 0.5 on 4 gold lines = 2 misses vs 0
}
