import Foundation
import Testing

@testable import KeelogEvalKit

@Test("interval normalization: 100 h ≡ 'one hundred hours'; annually ≡ 12 months")
func intervalEquivalence() {
    #expect(IntervalNormalization.parse("every 100 operating hours") ==
            ProposedSchedule.Interval(kind: "hours", value: 100))
    #expect(IntervalNormalization.parse("ONE HUNDRED HOURS") ==
            ProposedSchedule.Interval(kind: "hours", value: 100))
    #expect(IntervalNormalization.parse("TWELVE MONTHS") ==
            ProposedSchedule.Interval(kind: "months", value: 12))
    #expect(IntervalNormalization.parse("annually, whichever occurs first") ==
            ProposedSchedule.Interval(kind: "months", value: 12))
    #expect(IntervalNormalization.parse("every two years") ==
            ProposedSchedule.Interval(kind: "months", value: 24))
    #expect(IntervalNormalization.parse("six months") ==
            ProposedSchedule.Interval(kind: "months", value: 6))
    #expect(IntervalNormalization.parse("semiannually") ==
            ProposedSchedule.Interval(kind: "months", value: 6))
    #expect(IntervalNormalization.parse("test periodically by the owner") == nil)
    #expect(IntervalNormalization.equivalent(.init(kind: "hours", value: 100, monthsFallback: 12),
                                             .init(kind: "hours", value: 100)))
    // NOTE: hoisted into a local — swift-testing 2074 mis-evaluates
    // `#expect(!f(.init(...), .init(...)))` (implicit-member args inside a
    // negated macro argument resolve wrongly; direct call returns false).
    let mismatch = IntervalNormalization.equivalent(.init(kind: "months", value: 12,
                                                          monthsFallback: nil),
                                                    .init(kind: "hours", value: 100))
    #expect(mismatch == false)
}

private let manualGold = ManualGold(
    fixture: "mini_manual", document: "mini_manual.pdf", pageCount: 4,
    toc: [.init(title: "Maintenance", page: 3)],
    statements: [
        .init(id: "oil", title: "Engine oil and filter", system: "engine",
              interval: .init(kind: "hours", value: 100, monthsFallback: 12),
              page: 1, quote: "Change the engine oil and filter every 100 operating hours",
              expectScheduled: true),
        .init(id: "anode", title: "Genset anode", system: "genset",
              interval: .init(kind: "hours", value: 250, monthsFallback: nil),
              page: 2, quote: "Replace the generator zinc anode every 250 operating hours",
              expectScheduled: true),
        .init(id: "float", title: "Bilge float switch", system: "electrical",
              interval: nil, page: 3,
              quote: "The bilge pump float switch should be tested periodically",
              expectScheduled: false),
    ]
)

private let pages: [Int: String] = [
    1: "ENGINE SECTION\nChange the engine oil and filter every 100 operating hours or annually.",
    2: "GENERATOR\nReplace the generator zinc anode every 250 operating hours.",
    3: "SAFETY\nThe bilge pump float switch should be tested periodically by the owner.",
    4: "INDEX",
]

private func propose(_ overrides: [ProposedSchedule]) -> ManualScore {
    ManualScorer.score(gold: manualGold, proposed: overrides, pageTexts: pages)
}

@Test("pristine manual extract passes the §5.2/§5.4 manual gates")
func manualPristine() {
    let s = propose([
        .init(title: "Engine oil and filter", system: "engine",
              interval: .init(kind: "hours", value: 100), page: 1,
              quote: "Change the engine oil and filter every 100 operating hours"),
        .init(title: "Genset anode", system: "genset",
              interval: .init(kind: "hours", value: 250), page: 2,
              quote: "Replace the generator zinc anode every 250 operating hours"),
        .init(title: "Bilge float switch", system: "electrical", interval: nil, page: 3,
              quote: "The bilge pump float switch should be tested periodically"),
    ])
    #expect(s.recall == 1.0)
    #expect(s.provenanceValidity == 1.0)
    #expect(s.fabricatedIntervalOnNoIntervalItem.isEmpty)
    #expect(s.missing.isEmpty)
    #expect(s.passed)
}

@Test("missing one schedule statement lowers recall but keeps §5.4 headroom")
func manualOneMiss() {
    let s = propose([
        .init(title: "Engine oil and filter", system: "engine",
              interval: .init(kind: "hours", value: 100), page: 1,
              quote: "Change the engine oil and filter every 100 operating hours"),
    ])
    #expect(s.recall == 0.5)
    #expect(s.missing == ["anode"])
    #expect(!s.passed) // below the 0.80 recall gate
}

@Test("fabricated interval on the no-interval statement is a tracked defect")
func manualFabrication() {
    let s = propose([
        .init(title: "Engine oil and filter", system: "engine",
              interval: .init(kind: "hours", value: 100), page: 1,
              quote: "Change the engine oil and filter every 100 operating hours"),
        .init(title: "Genset anode", system: "genset",
              interval: .init(kind: "hours", value: 250), page: 2,
              quote: "Replace the generator zinc anode every 250 operating hours"),
        .init(title: "Bilge float switch", system: "electrical",
              interval: .init(kind: "months", value: 6), page: 3,
              quote: "The bilge pump float switch should be tested periodically"),
    ])
    #expect(s.fabricatedIntervalOnNoIntervalItem == ["float"])
    #expect(!s.passed)
}

@Test("wrong interval kind fails interval_field_accuracy")
func manualWrongKind() {
    let s = propose([
        .init(title: "Engine oil and filter", system: "engine",
              interval: .init(kind: "months", value: 4), page: 1,
              quote: "Change the engine oil and filter every 100 operating hours"),
        .init(title: "Genset anode", system: "genset",
              interval: .init(kind: "months", value: 8), page: 2,
              quote: "Replace the generator zinc anode every 250 operating hours"),
    ])
    #expect(s.recall == 1.0)
    #expect(s.intervalFieldAccuracy == 0.0)
    #expect(s.intervalValueAccuracy == 0.0)
}

@Test("off-page quote fails provenance_validity deterministically")
func manualProvenance() {
    let s = propose([
        .init(title: "Engine oil and filter", system: "engine",
              interval: .init(kind: "hours", value: 100), page: 2,
              quote: "Change the engine oil and filter every 100 operating hours"),
        .init(title: "Genset anode", system: "genset",
              interval: .init(kind: "hours", value: 250), page: 2,
              quote: "Replace the generator zinc anode every 250 operating hours"),
    ])
    // The oil quote is not on page 2.
    #expect(s.provenanceValidity < 1.0)
    #expect(s.provenanceViolations.contains { $0.contains("oil") })
}
