import Foundation
import Testing

@testable import KeelogEvalKit

/// Shared builders: a miniature "final invoice" gold + a pristine extract
/// scoring 1.0 on every metric. Perturbation tests mutate the extract and
/// assert exactly the metric they should move (docs/04 §5.1 scorers).
enum Fixture {
    static let gold = InvoiceGold(
        fixture: "mini_invoice",
        document: "mini_invoice.pdf",
        docClass: "finalInvoice",
        textLayer: true,
        header: .init(vendor: "Test Marine LLC", invoiceNo: "T-77", date: "2026-04-08",
                      subtotal: 300.00, tax: 15.00, total: 315.00, paymentStatus: "paid"),
        lines: [
            .init(desc: "ENGINE OIL CHANGE PORT", part: nil, system: "engine",
                  taskCode: "oil_change", cost: 189.50, isMaintenance: true, page: 1),
            .init(desc: "WATER SEPARATOR STARBOARD", part: "18-6391", system: "engine",
                  taskCode: "fuel_filter", cost: 96.00, isMaintenance: true, page: 1),
            .init(desc: "ZINC ANODE HULL", part: nil, system: "hull",
                  taskCode: "anode_service", cost: 14.50, isMaintenance: true, page: 2),
            .init(desc: "SHOP SUPPLIES", part: nil, system: nil,
                  taskCode: "other", cost: 0.00, isMaintenance: false, page: 2),
        ],
        hours: [
            .init(system: "PORT ENGINE", systemKind: "engine", value: 412.3, page: 1),
        ],
        bookkeeping: ["SHOP SUPPLIES"],
        totalRelationNote: "Σ lines 300.00 = subtotal"
    )

    static var pageTexts: [Int: String] {
        [
            1: "TEST MARINE LLC\nINVOICE T-77\nInvoice date 04/08/2026\n"
                + "ENGINE OIL CHANGE PORT 1 189.50 189.50\n"
                + "WATER SEPARATOR STARBOARD 18-6391 1 96.00 96.00\n",
            2: "ZINC ANODE HULL 1 14.50 14.50\nSHOP SUPPLIES 0.00\n"
                + "SUBTOTAL 300.00 TAX 15.00 TOTAL 315.00\nPAID 05/01/2026",
        ]
    }

    static func item(_ desc: String, _ cost: Double?, kind: String? = nil,
                     state: String = "needsReview", maint: Bool = true,
                     page: Int = 1) -> ExtractedDoc.Item {
        .init(desc: desc, cost: cost, systemKind: kind,
              systemName: kind.map { "\($0) system" }, taskCode: nil,
              state: state, isMaintenance: maint, page: page, quote: desc)
    }

    static var pristine: ExtractedDoc {
        ExtractedDoc(
            fixture: "mini_invoice", documentStatus: "needsReview",
            predictedClass: "finalInvoice",
            header: .init(vendor: "Test Marine LLC", invoiceNo: "T-77", date: "2026-04-08",
                          subtotal: 300.00, tax: 15.00, total: 315.00, paymentStatus: "paid"),
            items: [
                item("ENGINE OIL CHANGE PORT", 189.50, kind: "engine", page: 1),
                item("WATER SEPARATOR STARBOARD", 96.00, kind: "engine", page: 1),
                item("ZINC ANODE HULL", 14.50, kind: "hull", page: 2),
                item("SHOP SUPPLIES", 0.00, state: "excludedBookkeeping",
                     maint: false, page: 2),
            ],
            hours: [.init(systemKind: "engine", systemName: "Port engine",
                          value: 412.3, page: 1)],
            claims: [],
            mode: "textLayer", pageTexts: pageTexts,
            autoConfirmedRows: 0, failureMessage: nil
        )
    }
}

private func score(_ mutate: (inout ExtractedDoc) -> Void = { _ in }) -> DocMetrics {
    var extracted = Fixture.pristine
    mutate(&extracted)
    return DocScorer.score(gold: Fixture.gold, extracted: extracted)
}

// MARK: - Pristine baseline

@Test("pristine extract scores perfect on every docs/04 §5.1 metric")
func pristineScores1() {
    let m = score()
    #expect(m.classCorrect)
    #expect(m.lineRecall == 1.0)
    #expect(m.linePrecision == 1.0)
    #expect(m.systemTagCorrect == m.systemTaggedMatches && m.systemTaggedMatches == 3)
    #expect(m.costCoverage == 1.0)
    #expect(m.bookkeepingPrecision == 1.0)
    #expect(m.hoursF1 == 1.0)
    #expect(m.totalAbsErr == 0.0)
    #expect(m.headerExact.values.allSatisfy { $0 })
    #expect(!m.hardFailure)
}

// MARK: - Line precision / recall (token-Jaccard ≥ 0.82 + cost tolerance)

@Test("dropped gold line lowers recall and cost coverage")
func droppedLine() {
    let m = score { doc in doc.items.removeAll { $0.desc == "ZINC ANODE HULL" } }
    #expect(m.lineRecall == 0.75)
    #expect(m.matchedLineCount == 3)
    #expect(m.costCoverage! < 1.0)
    #expect(m.unmatchedGoldLines == ["ZINC ANODE HULL"])
}

@Test("spurious line lowers precision, not recall")
func spuriousLine() {
    let m = score { doc in
        doc.items.append(Fixture.item("FANTASY LINE NOT ON PAGE", 50.00))
    }
    #expect(m.lineRecall == 1.0)
    #expect(m.linePrecision == 4.0 / 5.0)
    #expect(m.spuriousExtractedLines == ["FANTASY LINE NOT ON PAGE"])
}

@Test("near-miss description (Jaccard < 0.82) does not match")
func similarityThreshold() {
    // Drop two of the three distinctive tokens: Jaccard = 2/5 = 0.4 < 0.82.
    let m = score { doc in
        doc.items[1].desc = "WATER SEPARATOR"
    }
    #expect(m.matchedLineCount == 3) // line 2 unmatched now
    #expect(m.unmatchedGoldLines.contains("WATER SEPARATOR STARBOARD"))
}

@Test("small desc edit (drop one token of 8) still matches at ≥ 0.82")
func similarityJustAboveThreshold() {
    // gold tokens {ENGINE,OIL,CHANGE,PORT,VOLVO,PENTA,5,7}; drop 3 of 11 tokens
    let gold = InvoiceGold(
        fixture: "g", document: "g.pdf", docClass: "finalInvoice", textLayer: true,
        header: .init(vendor: nil, invoiceNo: nil, date: nil, subtotal: nil, tax: nil,
                      total: nil, paymentStatus: nil),
        lines: [.init(desc: "ENGINE OIL CHANGE PORT VOLVO PENTA 5.7", part: nil,
                      system: "engine", taskCode: nil, cost: 10.0, isMaintenance: true,
                      page: 1)],
        hours: [], bookkeeping: [], totalRelationNote: nil
    )
    var doc = Fixture.pristine
    doc.items = [.init(desc: "ENGINE OIL CHANGE PORT VOLVO 5.7", cost: 10.0,
                       systemKind: "engine", systemName: "engine system", taskCode: nil,
                       state: "needsReview", isMaintenance: true, page: 1,
                       quote: "ENGINE OIL CHANGE PORT VOLVO 5.7")]
    let m = DocScorer.score(gold: gold, extracted: doc)
    // tokens 7∩6 / 7∪6 = 6/7 ≈ 0.857 ≥ 0.82 → match
    #expect(m.matchedLineCount == 1)
}

@Test("cost drift within max($1, 1%) still matches; beyond it does not")
func costTolerance() {
    let near = score { doc in doc.items[1].cost = 97.00 } // |Δ|=1 ≤ max($1, $0.96)
    #expect(near.matchedLineCount == 4)
    let far = score { doc in doc.items[1].cost = 98.10 } // |Δ|=2.10 > max($1, $0.96)
    #expect(far.matchedLineCount == 3)
}

// MARK: - Header + date allowance + total error

@Test("date +1 day passes header exact; +2 days fails")
func dateAllowance() {
    let plus1 = score { doc in doc.header?.date = "2026-04-09" }
    #expect(plus1.headerExact["date"] == true)
    #expect(plus1.dateStrictExact == false)
    let plus2 = score { doc in doc.header?.date = "2026-04-10" }
    #expect(plus2.headerExact["date"] == false)
}

@Test("total_abs_err boundary: $0.02 passes, $0.03 fails")
func totalBoundary() {
    let ok = score { doc in doc.header?.total = 315.02 }
    #expect(ok.totalWithinGate == true)
    #expect(ok.headerExact["total"] == true)
    let bad = score { doc in doc.header?.total = 315.03 }
    #expect(bad.totalWithinGate == false)
    #expect(bad.headerExact["total"] == false)
}

@Test("estimate classified as invoice = class miss (cardinal sin L2)")
func classError() {
    let m = score { doc in doc.predictedClass = "estimate" }
    #expect(!m.classCorrect)
    #expect(m.goldClass == "finalInvoice")
}

// MARK: - Bookkeeping exclusion (L6)

@Test("mis-flagging maintenance as bookkeeping drops exclusion precision")
func bookkeepingMisFlag() {
    let m = score { doc in doc.items[0].isMaintenance = false }
    #expect(m.bookkeepingFlagged == 2)
    #expect(m.bookkeepingCorrectFlags == 1)
    #expect(m.bookkeepingPrecision == 0.5)
}

@Test("missing bookkeeping flag drops recall-side coverage")
func bookkeepingUnflagged() {
    let m = score { doc in doc.items[3].isMaintenance = true }
    // flagging nothing → precision undefined (excluded from macro), and the
    // bookkeeping line now rides inside the maintenance Σ the cost_coverage
    // compares (0.00 here keeps the sum equal; the flag defect is the point).
    #expect(m.bookkeepingPrecision == nil)
    #expect(m.matchedMaintenanceSum == 300.00)
}

// MARK: - Hours ±0.1 / ±2 pages

@Test("hour reading tolerances: ±0.1 value, ±2 pages")
func hoursTolerances() {
    let exact = score()
    #expect(exact.hoursF1 == 1.0)
    let drift = score { doc in doc.hours[0].value = 412.45 } // +0.15
    #expect(drift.hoursTP == 0)
    #expect(drift.hoursF1 == 0.0)
    let pageNear = score { doc in doc.hours[0].page = 3 } // +2 pages ok
    #expect(pageNear.hoursTP == 1)
    let pageFar = score { doc in doc.hours[0].page = 4 } // +3 pages no
    #expect(pageFar.hoursTP == 0)
    let wrongSystem = score { doc in doc.hours[0].systemName = "Starboard engine" }
    #expect(wrongSystem.hoursTP == 0)
}

@Test("both-empty hours is vacuous perfection (1.0), one-sided is 0")
func hoursVacuous() {
    let bothEmpty = DocScorer.scoreHours(gold: [], extracted: [])
    #expect(bothEmpty.f1 == 1.0)
    let oneSided = DocScorer.scoreHours(gold: [], extracted: [
        .init(systemKind: "engine", systemName: "Port engine", value: 10, page: 1),
    ])
    #expect(oneSided.f1 == 0.0)
}

// MARK: - System tagging (per-system, L4)

@Test("wrong system tag counts against system_tag_acc")
func systemTagWrong() {
    let m = score { doc in doc.items[2].systemKind = "engine" } // gold hull
    #expect(m.systemTaggedMatches == 3)
    #expect(m.systemTagCorrect == 2)
}

@Test("untagged line counts as wrong (never silently right)")
func systemTagMissing() {
    let m = score { doc in doc.items[0].systemKind = nil; doc.items[0].systemName = nil }
    #expect(m.systemTagCorrect == 2)
}

// MARK: - hard_failure + auto-confirm invariant

@Test("visible job failure sets hardFailure; confirmed rows surface")
func failureAndInvariant() {
    let failed = score { doc in
        doc.documentStatus = "failed"
        doc.failureMessage = "could not read"
    }
    #expect(failed.hardFailure)
    let sneaky = score { doc in doc.autoConfirmedRows = 2 }
    #expect(sneaky.autoConfirmedRows == 2)
}
