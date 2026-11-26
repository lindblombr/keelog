import Foundation
import Testing

@testable import KeelogDomain

/// WI-013 acceptance: "recompute <50 ms for 200 items × 5 000 work
/// items". Real timings are PRINTED for the contract note; the assert
/// enforces <50 ms on release builds (what ships) and documents the
/// debug-build figure without gating it (debug is ~5–10× slower by
/// design, `#expect` there only guards the 5×-sanity bound).
@Suite("Scheduler performance (WI-013)")
struct SchedulerPerformanceTests {
    @Test("200 items × 5 000 work items recomputes under 50 ms (release)")
    func recomputePerf() {
        let vessel = UUID()
        let systems = (0..<6).map { _ in UUID() }

        var items: [MaintenanceItem] = []
        var work: [WorkItem] = []
        var matches: [WorkMatch] = []
        var hours: [HourEntry] = []

        for i in 0..<200 {
            let sys = systems[i % systems.count]
            let anchorWork = WorkItem(
                vesselId: vessel, systemId: sys,
                performedOn: Date(timeIntervalSince1970: 1_700_000_000 + Double(i) * 86_400),
                description: "job \(i)", partNumber: "P-\(i)",
                taskCode: "T\(i % 40)", state: .confirmed, source: .manual
            )
            work.append(anchorWork)
            let it = MaintenanceItem(
                vesselId: vessel, systemId: sys, title: "Item \(i)",
                taskCode: "T\(i % 40)", partNumbers: ["P-\(i)"],
                intervalMonths: 3 + (i % 9),              // months trigger
                intervalHours: 50 + Double(i % 7) * 10,   // hours trigger
                dueMonth: 1 + (i % 12),                   // calendar trigger
                baselineDate: Date(timeIntervalSince1970: 1_690_000_000),
                baselineHours: 300, basis: .user, state: .confirmed
            )
            items.append(it)
            matches.append(WorkMatch(
                maintenanceItemId: it.id, workItemId: anchorWork.id,
                method: .partNumber, score: 1, confirmed: true
            ))
            // per-system meter history: 2 000 readings across 6 systems
        }
        for s in 0..<6 {
            for r in 0..<834 {
                hours.append(HourEntry(
                    vesselId: vessel, systemId: systems[s],
                    hours: 300 + Double(r),
                    recordedOn: Date(timeIntervalSince1970: 1_600_000_000 + Double(r) * 86_400),
                    source: .manual
                ))
            }
        }
        // Pad the log to 5 000 work items: unconfirmed filler jobs.
        while work.count < 5_000 {
            work.append(WorkItem(
                vesselId: vessel, systemId: systems[work.count % systems.count],
                performedOn: Date(timeIntervalSince1970: 1_750_000_000),
                description: "filler \(work.count)", taskCode: "FILL",
                state: work.count % 3 == 0 ? .confirmed : .draft, source: .manual
            ))
        }
        #expect(work.count == 5_000 && items.count == 200)

        let now = Date(timeIntervalSince1970: 1_780_000_000)
        // Warm-up, then 11 timed runs.
        _ = Scheduler.snapshot(items: items, matches: matches, work: work, hours: hours, as: now)
        var samples: [Double] = []
        for _ in 0..<11 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let rows = Scheduler.snapshot(
                items: items, matches: matches, work: work, hours: hours, as: now
            )
            let ns = DispatchTime.now().uptimeNanoseconds - t0
            samples.append(Double(ns) / 1_000_000)
            _ = rows.count
        }
        samples.sort()
        let median = samples[samples.count / 2]
        let min = samples.first!
        print("PERF 200×5k recompute: min \(String(format: "%.1f", min)) ms, "
              + "median \(String(format: "%.1f", median)) ms (n=11, debug=\(isDebug))")
        #expect(median > 0)
        if isDebug {
            #expect(median < 250, "debug recompute sanity bound")
        } else {
            #expect(median < 50, "release must recompute <50 ms (WI-013 AC)")
        }
    }

    private var isDebug: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }
}
