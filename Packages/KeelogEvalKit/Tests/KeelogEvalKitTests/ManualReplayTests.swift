import Foundation
import Testing
@testable import KeelogEvalKit
import KeelogPipelines

/// WI-012 (ticket 3): the manual axis of replay. Discovers gold under
/// `Eval/Fixtures/manuals/`, replays it through the REAL `manualLearn`
/// job against the generated recording, and scores with `ManualScorer`
/// against the §5.2 gates. Hash-keyed recordings: prompt/schema/page-text
/// drift fails here loudly, never silently.
@Suite("Manual replay (WI-012)")
struct ManualReplayTests {
    static let manualsDir = EvalLayout.manualsDir()

    @Test("gold + document + generated recording are discovered (no silent skips)")
    func discovery() throws {
        let fixtures = try ManualFixtureLoader.loadManualFixtures(
            from: Self.manualsDir, requireRecording: true
        )
        #expect(!fixtures.isEmpty)
        #expect(fixtures.allSatisfy { FileManager.default.fileExists(atPath: $0.recordingURL.path) })
    }

    @Test("full manual replay: drafts land needsReview, every quote verified, gates pass")
    func replay() async throws {
        let fixtures = try ManualFixtureLoader.loadManualFixtures(
            from: Self.manualsDir, requireRecording: true
        )
        for fixture in fixtures {
            let extracted = try await ManualEvalHarness.runManualFixture(
                fixture, source: .replay(recording: fixture.recordingURL),
                usageCounter: nil
            )
            // A harness-level refusal is a visible failure (docs/04 §4.4).
            #expect(extracted.failureMessage == nil, "\(extracted.failureMessage ?? "")")
            // L3: nothing auto-confirms.
            #expect(extracted.confirmedRows == 0)
            // Every gold statement (incl. the interval-less one) drafted.
            #expect(extracted.drafted == fixture.gold.statements.count)
            // Doc parked at needs-review (the review queue is the only exit).
            #expect(extracted.documentStatus == "needsReview")

            let score = ManualScorer.score(
                gold: fixture.gold, proposed: extracted.proposed,
                pageTexts: extracted.pageTexts
            )
            #expect(score.missing.isEmpty, "missing: \(score.missing)")
            #expect(score.fabricatedIntervalOnNoIntervalItem.isEmpty)
            #expect(score.provenanceViolations.isEmpty, "violations: \(score.provenanceViolations)")
            // §5.2 gates (constants live on ManualScorer).
            #expect(score.recall >= ManualScorer.recallMin)
            #expect(score.precision >= ManualScorer.precisionMin)
            #expect(score.intervalValueAccuracy >= ManualScorer.intervalAccuracyMin)
            #expect(score.provenanceValidity == 1.0)
            #expect(score.passed)
        }
    }

    @Test("replay is deterministic: two runs draft the same normalized titles")
    func determinism() async throws {
        let fixtures = try ManualFixtureLoader.loadManualFixtures(
            from: Self.manualsDir, requireRecording: true
        )
        guard let fixture = fixtures.first else { return }
        let a = try await ManualEvalHarness.runManualFixture(
            fixture, source: .replay(recording: fixture.recordingURL), usageCounter: nil
        )
        let b = try await ManualEvalHarness.runManualFixture(
            fixture, source: .replay(recording: fixture.recordingURL), usageCounter: nil
        )
        #expect(a.proposed == b.proposed)
        #expect(a.drafted == b.drafted)
    }
}
