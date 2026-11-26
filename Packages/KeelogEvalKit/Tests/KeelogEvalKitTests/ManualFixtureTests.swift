import Foundation
import KeelogPipelines
import Testing

@testable import KeelogEvalKit

/// The shipped 40-page synthetic manual + gold checklist (docs/04 §5.2):
/// the checklist's quotes must be findable ON THEIR CITED PAGES by the
/// deterministic checker (that is the §5.2 hard 100% gate), the intervals
/// must self-normalize from the printed sentence, and the interval-less
/// item must exist and stay unschedulable.
struct ManualFixtureTests {
    static let manuals = EvalLayout.manualsDir()
    static let gold: ManualGold = {
        guard let data = try? Data(
            contentsOf: manuals
                .appendingPathComponent("gold", isDirectory: true)
                .appendingPathComponent("sea_ray_280_manual.gold.json")
        ) else { fatalError("manual gold checklist missing — run scripts/make_manual_fixture.swift") }
        return try! JSONDecoder().decode(ManualGold.self, from: data)
    }()

    static let pageTexts: [Int: String] = {
        let url = manuals.appendingPathComponent("sea_ray_280_manual.pdf")
        let doc = DocReading.read(fileURL: url, mime: "application/pdf")
        var texts: [Int: String] = [:]
        for page in doc.pages { texts[page.pageNumber] = page.text }
        return texts
    }()

    @Test("manual fixture: 40 pages, 6 statements, one interval-less")
    func shape() throws {
        #expect(Self.gold.pageCount == 40)
        #expect(Self.pageTexts.count == 40)
        #expect(Self.gold.statements.count == 6)
        #expect(Self.gold.statements.filter { !$0.expectScheduled }.count == 1)
        #expect(Self.gold.statements.filter { $0.interval == nil }.count == 1)
        #expect(Self.gold.statements.first { $0.interval == nil }?.expectScheduled == false)
    }

    @Test("every gold quote is findable on its cited page (hard §5.2 gate)")
    func quotesOnCitedPages() throws {
        for statement in Self.gold.statements {
            let ok = ProvenanceCheck.quote(
                statement.quote, foundOnPage: Self.pageTexts[statement.page] ?? ""
            )
            #expect(ok, "\(statement.id): quote not on cited page \(statement.page)")
        }
    }

    @Test("printed intervals self-normalize to the gold values (§5.2 equivalences)")
    func intervalSelfConsistency() throws {
        for statement in Self.gold.statements {
            guard let interval = statement.interval else {
                #expect(IntervalNormalization.parse(statement.quote) == nil,
                        "[\(statement.id)] interval-less item must not normalize")
                continue
            }
            let parsed = try #require(IntervalNormalization.parse(statement.quote))
            #expect(parsed.kind == interval.kind, "[\(statement.id)] kind")
            #expect(abs(parsed.value - interval.value) < 0.01, "[\(statement.id)] value")
        }
    }

    @Test("TOC entries point at pages that carry the section title")
    func tocIntegrity() throws {
        for entry in Self.gold.toc {
            let tokens = ProvenanceCheck.normalizeTokens(entry.title)
            let pageTokens = ProvenanceCheck.normalizeTokens(Self.pageTexts[entry.page] ?? "")
            #expect(ProvenanceCheck.containsRun(pageTokens, tokens),
                    "TOC: \(entry.title) not found on page \(entry.page)")
        }
    }

    @Test("gold-as-proposed manual extract passes every §5.2/§5.4 manual gate")
    func pristineScoresGreen() throws {
        let proposed = Self.gold.statements.map {
            ProposedSchedule(
                title: $0.title, system: $0.system,
                interval: $0.interval.map { ProposedSchedule.Interval(kind: $0.kind, value: $0.value) },
                page: $0.page, quote: $0.quote
            )
        }
        let score = ManualScorer.score(gold: Self.gold, proposed: proposed,
                                       pageTexts: Self.pageTexts)
        #expect(score.recall == 1.0)
        #expect(score.provenanceValidity == 1.0)
        #expect(score.intervalValueAccuracy == 1.0)
        #expect(score.fabricatedIntervalOnNoIntervalItem.isEmpty)
        #expect(score.passed)
    }
}
