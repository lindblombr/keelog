import Foundation
import Testing

@testable import KeelogDomain

/// Boundary cases pinned by WI-002 AC: same-date entry wins, unconfirmed
/// ignored, gaps → nil.
@Suite("HoursResolver — hours(at:systemId:entries:)")
struct HoursResolverTests {
    private let vessel = UUID()
    private let port = UUID()
    private let genset = UUID()

    private func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: y, month: m, day: d))!
    }

    private func reading(
        system: UUID, hours: Double, on date: Date, confirmed: Bool = true, source: HourEntry.Source = .manual
    ) -> HourEntry {
        HourEntry(vesselId: vessel, systemId: system, hours: hours, recordedOn: date, source: source, confirmed: confirmed)
    }

    @Test("same-date entry wins (boundary inclusive), beating earlier readings")
    func sameDateWins() {
        let target = day(2026, 6, 5)
        let entries = [
            reading(system: port, hours: 400, on: day(2026, 5, 1)),
            reading(system: port, hours: 412, on: target),  // recordedOn == at
        ]
        #expect(HoursResolver.hours(at: target, systemId: port, entries: entries) == 412)
    }

    @Test("unconfirmed entries are ignored entirely")
    func unconfirmedIgnored() {
        let target = day(2026, 6, 5)
        let entries = [
            reading(system: port, hours: 450, on: target, confirmed: false),
            reading(system: port, hours: 400, on: day(2026, 5, 1), confirmed: true),
            reading(system: port, hours: 440, on: day(2026, 6, 1), confirmed: false, source: .extracted),
        ]
        #expect(HoursResolver.hours(at: target, systemId: port, entries: entries) == 400)
    }

    @Test("gap → nil: no confirmed entry at or before the date")
    func gapsYieldNil() {
        let target = day(2026, 1, 15)
        let entries = [
            reading(system: port, hours: 100, on: day(2026, 3, 1)),   // after target
            reading(system: port, hours: 90, on: day(2025, 12, 1), confirmed: false), // unconfirmed
        ]
        #expect(HoursResolver.hours(at: target, systemId: port, entries: entries) == nil)
        #expect(HoursResolver.hours(at: target, systemId: port, entries: []) == nil)
    }

    @Test("systems never leak into each other (design L4)")
    func perSystem() {
        let target = day(2026, 9, 30)
        let entries = [
            reading(system: port, hours: 412, on: day(2026, 9, 1)),
            reading(system: genset, hours: 4.8, on: day(2026, 9, 30)),
        ]
        #expect(HoursResolver.hours(at: target, systemId: port, entries: entries) == 412)
        #expect(HoursResolver.hours(at: target, systemId: genset, entries: entries) == 4.8)
    }

    @Test("same-date tie: larger reading wins (deterministic)")
    func sameDateTieBreak() {
        let target = day(2026, 6, 5)
        let first = reading(system: port, hours: 412, on: target)
        let second = reading(system: port, hours: 413.5, on: target)
        #expect(HoursResolver.hours(at: target, systemId: port, entries: [first, second]) == 413.5)
        #expect(HoursResolver.hours(at: target, systemId: port, entries: [second, first]) == 413.5)
    }
}
