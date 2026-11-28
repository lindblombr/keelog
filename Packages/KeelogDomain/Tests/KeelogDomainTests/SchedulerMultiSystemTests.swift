import Foundation
import Testing

@testable import KeelogDomain

/// SchemaV8: one clubbed work row (primary Port + extra Starboard) that
/// is CONFIRMED-matched to both engines' schedule items must credit
/// BOTH — anchor date from the row, and the hours trigger measured on
/// each item's OWN meter (not the primary system's).
private let vessel = UUID()
private let port = UUID()
private let starboard = UUID()

private let day = Date(timeIntervalSince1970: 1_765_000_000)  // UTC day anchor

@Suite("Scheduler multi-system credits (SchemaV8)")
struct SchedulerMultiSystemTests {
    private func item(system s: UUID, title: String) -> MaintenanceItem {
        MaintenanceItem(
            vesselId: vessel, systemId: s, title: title,
            intervalHours: 50, basis: .manual, state: .confirmed
        )
    }

    private func reading(system s: UUID, hours: Double, on when: Date) -> HourEntry {
        HourEntry(
            vesselId: vessel, systemId: s, hours: hours, recordedOn: when,
            source: .manual, confirmed: true
        )
    }

    @Test("one confirmed multi-system row anchors BOTH engines' items on their own meters")
    func clubbedRowCreditsBothEngines() throws {
        let portItem = item(system: port, title: "Oil change — Port")
        let stbdItem = item(system: starboard, title: "Oil change — Starboard")
        // Work: primary Port, extra Starboard, hours-at-service differs
        // per engine (300 vs 800) so a wrong meter is visible.
        let work = WorkItem(
            vesselId: vessel, systemId: port, additionalSystemIds: [starboard],
            performedOn: day, description: "oil change — both engines",
            state: .confirmed, source: .manual
        )
        let matches = [
            WorkMatch(maintenanceItemId: portItem.id, workItemId: work.id,
                      method: .user, score: 1.0, confirmed: true),
            WorkMatch(maintenanceItemId: stbdItem.id, workItemId: work.id,
                      method: .user, score: 1.0, confirmed: true),
        ]
        let hours = [
            reading(system: port, hours: 300, on: day),
            reading(system: starboard, hours: 800, on: day),
        ]
        let statuses = Scheduler.snapshot(
            items: [portItem, stbdItem], matches: matches, work: [work],
            hours: hours, as: day.addingTimeInterval(86_400)
        )
        let portStatus = try #require(statuses.first { $0.itemID == portItem.id })
        let stbdStatus = try #require(statuses.first { $0.itemID == stbdItem.id })
        // Both are anchored by the SAME row (confirmed-match, its date).
        #expect(portStatus.anchor?.source == .confirmedMatch)
        #expect(stbdStatus.anchor?.source == .confirmedMatch)
        #expect(portStatus.anchor?.date == day)
        #expect(stbdStatus.anchor?.date == day)
        #expect(portStatus.anchor?.workItemId == work.id)
        #expect(stbdStatus.anchor?.workItemId == work.id)
        // And the hours-at-service anchors came from EACH engine's own
        // meter — 300 for Port, 800 for Starboard, never Port's 300 for
        // the Starboard item.
        #expect(portStatus.anchor?.hours == 300)
        #expect(stbdStatus.anchor?.hours == 800)
        // Neither is needsInput: both got real credit for the work.
        #expect(portStatus.status != .needsInput)
        #expect(stbdStatus.status != .needsInput)
    }

    @Test("single-system rows keep the pre-v8 meter pick (row's system beats the item's)")
    func singleSystemUnchanged() throws {
        // Work tagged Port only, matched (by hand) to the Starboard
        // item: the documented pre-v8 rule stands — the anchor row's
        // system's meter measures, item.system only as fallback.
        let stbdItem = item(system: starboard, title: "Oil change — Starboard")
        let work = WorkItem(
            vesselId: vessel, systemId: port,
            performedOn: day, description: "oil change — port",
            state: .confirmed, source: .manual
        )
        let status = Scheduler.status(
            for: stbdItem,
            matches: [WorkMatch(maintenanceItemId: stbdItem.id, workItemId: work.id,
                                method: .user, score: 1.0, confirmed: true)],
            work: [work],
            hours: [
                reading(system: port, hours: 300, on: day),
                reading(system: starboard, hours: 800, on: day),
            ],
            now: day.addingTimeInterval(86_400)
        )
        #expect(status.anchor?.hours == 300)
    }
}
