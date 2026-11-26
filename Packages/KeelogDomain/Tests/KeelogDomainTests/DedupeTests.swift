import Foundation
import Testing

@testable import KeelogDomain

/// Normalization cases pinned by the WI-002 acceptance criteria, plus the
/// DDL key shape from architecture §5 (`vendor|invoice_no|date|total`).
@Suite("Dedupe — normalizedInvoiceKey")
struct DedupeTests {
    private func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: y, month: m, day: d))!
    }
    private let june5 = Date(timeIntervalSince1970: 1_780_000_000)  // arbitrary instant

    @Test("\"Coastal Wave Marine\" vs \"coastal wave marine llc\" — NOT equal by design")
    func suffixVariantsDiffer() {
        let a = Dedupe.normalizedInvoiceKey(
            vendor: "Coastal Wave Marine", invoiceNo: "9282", date: june5, total: "1497.39")
        let b = Dedupe.normalizedInvoiceKey(
            vendor: "coastal wave marine llc", invoiceNo: "9282", date: june5, total: "1497.39")
        #expect(a != b)
        #expect(Dedupe.normalizedVendor("Coastal Wave Marine") == "coastalwavemarine")
        #expect(Dedupe.normalizedVendor("coastal wave marine llc") == "coastalwavemarinellc")
    }

    @Test("same vendor, different punctuation/case — equal")
    func vendorPunctuationStripped() {
        let a = Dedupe.normalizedInvoiceKey(
            vendor: "SOUTHEASTERN  Marine & Yacht-Power", invoiceNo: "R-112", date: june5, total: "800")
        let b = Dedupe.normalizedInvoiceKey(
            vendor: "southeastern marine yacht power", invoiceNo: "R-112", date: june5, total: "800.00")
        #expect(a == b)
    }

    @Test("#9282 == 9282")
    func hashPrefixStripped() {
        let a = Dedupe.normalizedInvoiceKey(vendor: "ACME", invoiceNo: "#9282", date: june5, total: "10.00")
        let b = Dedupe.normalizedInvoiceKey(vendor: "ACME", invoiceNo: "9282", date: june5, total: "10.00")
        #expect(a == b)
        #expect(Dedupe.normalizedInvoiceNo("  # #12 ") == "12")
    }

    @Test("total \"$1,497.39\" == \"1497.39\"")
    func totalFormatsEqual() {
        let a = Dedupe.normalizedInvoiceKey(vendor: "ACME", invoiceNo: "1", date: june5, total: "$1,497.39")
        let b = Dedupe.normalizedInvoiceKey(vendor: "ACME", invoiceNo: "1", date: june5, total: "1497.39")
        #expect(a == b)
    }

    @Test("Double total formats %.2f and matches string forms")
    func doubleOverload() {
        let d = Dedupe.normalizedInvoiceKey(vendor: "ACME", invoiceNo: "1", date: june5, total: 1497.4)
        let s = Dedupe.normalizedInvoiceKey(vendor: "ACME", invoiceNo: "1", date: june5, total: "1497.40")
        #expect(d == s)
        #expect(d.hasSuffix("|1497.40"))
    }

    @Test("key shape is vendor|invoice|YYYY-MM-DD|total (UTC)")
    func keyShapeAndUTC() {
        let key = Dedupe.normalizedInvoiceKey(
            vendor: "Coastal Wave Marine", invoiceNo: "9282", date: day(2026, 6, 5), total: "1497.39")
        #expect(key == "coastalwavemarine|9282|2026-06-05|1497.39")
        // An instant late in the UTC day still formats as that UTC date
        // regardless of the machine's local timezone.
        let lateUTC = day(2026, 6, 5).addingTimeInterval(86_399)
        #expect(Dedupe.normalizedDate(lateUTC) == "2026-06-05")
    }

    @Test("unparseable total falls back to cleaned lowercase text")
    func unparseableTotal() {
        let key = Dedupe.normalizedInvoiceKey(vendor: "ACME", invoiceNo: "1", date: june5, total: "TBD")
        #expect(key.hasSuffix("|tbd"))
        #expect(Dedupe.normalizedTotal("$12.5") == "12.50")
        #expect(Dedupe.normalizedTotal("n/a") == nil)
    }
}
