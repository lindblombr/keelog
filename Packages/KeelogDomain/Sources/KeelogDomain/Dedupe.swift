import Foundation

/// Invoice dedupe-key composition (design L3 / FR-2; architecture §5
/// `inv_dedupe` unique index: `vendor|invoice_no|date|total` normalized).
///
/// **Key composition only — pure strings.** SHA-256 content hashing lives in
/// KeelogPersistence (CryptoKit there, never here): this package imports
/// Foundation only (CONTEXT rule 2), so no `sha256(Data)` helper exists in
/// this file by design (WI-002 card).
public enum Dedupe: Sendable {
    /// Normalized composite dedupe key, fields joined with `|` in DDL order.
    ///
    /// Normalization (WI-002 card):
    /// - vendor: lowercased, whitespace **and punctuation** stripped
    ///   ("Coastal Wave Marine" → `coastalwavemarine`). Suffix variants like
    ///   "coastal wave marine llc" normalize to a *different* key on purpose:
    ///   two spellings may be two vendors; the importer surfaces near-matches,
    ///   the key stays conservative.
    /// - invoiceNo: a leading `#` is stripped ("#9282" == "9282"), lowercased.
    /// - date: UTC `YYYY-MM-DD`.
    /// - total: `%.2f` of the parsed amount, so "$1,497.39" == "1497.39".
    public static func normalizedInvoiceKey(
        vendor: String,
        invoiceNo: String,
        date: Date,
        total: String
    ) -> String {
        [
            normalizedVendor(vendor),
            normalizedInvoiceNo(invoiceNo),
            normalizedDate(date),
            normalizedTotal(total) ?? total.trimmingCharacters(in: .whitespaces).lowercased(),
        ]
        .joined(separator: "|")
    }

    /// Double overload — canonical `%.2f` formatting (preferred at call sites
    /// that already hold a parsed amount).
    public static func normalizedInvoiceKey(
        vendor: String,
        invoiceNo: String,
        date: Date,
        total: Double
    ) -> String {
        normalizedInvoiceKey(vendor: vendor, invoiceNo: invoiceNo, date: date, total: formatTotal(total))
    }

    // MARK: - Field normalizers (exposed for importer near-match reporting)

    /// Lowercase, keep ASCII letters/digits only (strip whitespace + punctuation).
    public static func normalizedVendor(_ vendor: String) -> String {
        vendor.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Trim, strip one or more leading `#`, lowercase.
    public static func normalizedInvoiceNo(_ invoiceNo: String) -> String {
        var trimmed = invoiceNo.trimmingCharacters(in: .whitespaces)
        while trimmed.hasPrefix("#") {
            trimmed = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        return trimmed.lowercased()
    }

    /// UTC `YYYY-MM-DD` from `Date` (persist layer formats ISO-8601; this key
    /// must be stable regardless of the user's local calendar).
    public static func normalizedDate(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Strip currency symbols/commas/space, parse, reformat `%.2f`.
    /// Returns nil when the string is not a parseable amount.
    public static func normalizedTotal(_ total: String) -> String? {
        var cleaned = total.trimmingCharacters(in: .whitespaces)
        let junk: Set<Character> = ["$", ",", " ", "\u{00A0}"]
        cleaned = String(cleaned.filter { !junk.contains($0) })
        guard let value = Double(cleaned) else { return nil }
        return formatTotal(value)
    }

    private static func formatTotal(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}
