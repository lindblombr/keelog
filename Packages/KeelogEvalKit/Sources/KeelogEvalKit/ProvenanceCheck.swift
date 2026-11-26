import Foundation

/// Deterministic quote verification (docs/04 §5.2: "checked by code, not a
/// judge"; §5.4 gate `provenance_validity = 1.0`).
///
/// Two-tier policy, both tiers fully deterministic:
///
/// * **Work-item line claims** (`pageStrict == true`, docs/04 §5.2 wording):
///   the quote's token run must appear as a *contiguous* token subsequence of
///   the *cited* page.
/// * **Header / class claims** (`pageStrict == false`): header blocks span
///   multi-column layout and totals pages, so the tier is a
///   no-fabrication check — contiguous on the cited page, else an *ordered
///   token subsequence* of the cited page (PDFKit text order reflows across
///   columns), else present on any page of the document (cited-page mismatch
///   recorded as a soft note, not a violation).
///
/// Normalization: upper-case; comma thousands separators transparent
/// ("1,352.41" ≡ "1352.41"); decimal points inside numbers kept, so numeric
/// tokens compare by value ("709.5" ≡ "709.50"). One documented special
/// case: an ISO `YYYY-MM-DD` quote (the header date field records the
/// normalized value, not the printed text) passes when the page contains an
/// equal calendar date in `YYYY-MM-DD`, `M/D/YYYY`, or `M-D-YYYY` form.
public enum ProvenanceCheck {
    public static func normalizeTokens(_ text: String) -> [String] {
        // Thousands separators are transparent ("1,352.41" ≡ "1352.41").
        let chars = Array(text.uppercased().replacingOccurrences(of: ",", with: ""))
        var tokens: [String] = []
        var i = 0
        while i < chars.count {
            let c = chars[i]
            guard c.isLetter || c.isNumber else { i += 1; continue }
            var token = String(c)
            i += 1
            while i < chars.count {
                let n = chars[i]
                if n.isLetter || n.isNumber {
                    token.append(n); i += 1
                } else if n == ".", token.last?.isNumber == true,
                          i + 1 < chars.count, chars[i + 1].isNumber {
                    token.append(n); i += 1     // 897.00 / 5.7 stay ONE token
                } else {
                    break
                }
            }
            tokens.append(token)
        }
        return tokens
    }

    /// Case-folded string equality with numeric-token value equivalence.
    static func tokenEquals(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        if let x = Double(a), let y = Double(b), a.contains(".") || b.contains(".") {
            return x == y
        }
        return false
    }

    /// True when `quote` appears on the page described by `pageTokens`
    /// (contiguous-run policy, plus the ISO-date special case).
    public static func quote(_ quote: String, foundOn pageTokens: [String]) -> Bool {
        let q = normalizeTokens(quote)
        if q.isEmpty { return true }
        if containsRun(pageTokens, q) { return true }
        if let date = isoParts(quote) {
            return pageContainsDate(pageTokens, equal: date)
        }
        return false
    }

    public static func quote(_ quoteText: String, foundOnPage pageText: String) -> Bool {
        quote(quoteText, foundOn: normalizeTokens(pageText))
    }

    static func containsRun(_ haystack: [String], _ needle: [String]) -> Bool {
        guard !needle.isEmpty else { return true }
        guard haystack.count >= needle.count else { return false }
        for start in 0...(haystack.count - needle.count)
        where zip(haystack[start..<start + needle.count], needle).allSatisfy { tokenEquals($0, $1) } {
            return true
        }
        return false
    }

    /// Every needle token appears in order (gaps allowed).
    static func subsequence(_ haystack: [String], _ needle: [String]) -> Bool {
        var next = 0
        for token in haystack where next < needle.count && tokenEquals(token, needle[next]) {
            next += 1
        }
        return next == needle.count
    }

    /// `(y, m, d)` when the whole quote is exactly `YYYY-MM-DD`.
    static func isoParts(_ text: String) -> (Int, Int, Int)? {
        let t = text.trimmingCharacters(in: .whitespaces)
        let p = t.split(separator: "-")
        guard p.count == 3, p[0].count == 4,
              let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]),
              (1...12).contains(m), (1...31).contains(d)
        else { return nil }
        return (y, m, d)
    }

    /// Scan for three numeric tokens forming the same calendar date in
    /// `Y M D` or `M D Y` order (day/month may be 1- or 2-digit).
    static func pageContainsDate(_ tokens: [String], equal date: (Int, Int, Int)) -> Bool {
        guard tokens.count >= 3 else { return false }
        for i in 0..<(tokens.count - 2) {
            guard let a = Int(tokens[i]), let b = Int(tokens[i + 1]), let c = Int(tokens[i + 2])
            else { continue }
            if a >= 1000, a == date.0, b == date.1, c == date.2 { return true } // Y M D
            if c >= 1000, c == date.0, a == date.1, b == date.2 { return true } // M D Y
        }
        return false
    }

    /// Quote verification over claims vs the document's page texts.
    /// Claims with a null page or an empty quote are *skipped* (no verifiable
    /// citation exists — the row itself shows provenance-absent to the user;
    /// the recorded skip count keeps that visible in the report).
    public struct Result: Sendable, Equatable {
        public var checked: Int
        public var found: Int
        public var skipped: Int
        public var violations: [String] // "<field>: <quote> (page N)" — gate-breaking
        public var notes: [String]      // soft cited-page mismatches (visible, not gated)
        public var validity: Double { checked == 0 ? 1.0 : Double(found) / Double(checked) }

        public init(checked: Int, found: Int, skipped: Int,
                    violations: [String], notes: [String] = []) {
            self.checked = checked; self.found = found; self.skipped = skipped
            self.violations = violations; self.notes = notes
        }
    }

    public static func verify(claims: [ExtractedDoc.QuoteClaim], pageTexts: [Int: String]) -> Result {
        var res = Result(checked: 0, found: 0, skipped: 0, violations: [], notes: [])
        let pageIndex = pageTexts.mapValues { normalizeTokens($0) }
        for claim in claims {
            guard !claim.quote.trimmingCharacters(in: .whitespaces).isEmpty, let page = claim.page
            else { res.skipped += 1; continue }
            res.checked += 1
            if claim.pageStrict {
                if quote(claim.quote, foundOn: pageIndex[page] ?? []) {
                    res.found += 1
                } else {
                    res.violations.append("\(claim.field): “\(claim.quote)” not found on page \(page)")
                }
                continue
            }
            // Layout-spanning tier (header/class).
            let q = normalizeTokens(claim.quote)
            if containsRun(pageIndex[page] ?? [], q) { res.found += 1; continue }
            if isoParts(claim.quote) != nil, pageContainsDate(pageIndex[page] ?? [], equal: isoParts(claim.quote)!) {
                res.found += 1; continue
            }
            if subsequence(pageIndex[page] ?? [], q) {
                res.found += 1
                res.notes.append("\(claim.field): quote spans reflowed layout on page \(page)")
                continue
            }
            if let other = pageIndex.keys.sorted().first(where: { $0 != page && containsRun(pageIndex[$0] ?? [], q) }) {
                res.found += 1
                res.notes.append("\(claim.field): cited page \(page), quote found on page \(other)")
                continue
            }
            if let other = pageIndex.keys.sorted().first(where: { $0 != page && subsequence(pageIndex[$0] ?? [], q) }) {
                res.found += 1
                res.notes.append("\(claim.field): cited page \(page), quote spans reflowed layout on page \(other)")
                continue
            }
            if isoParts(claim.quote) != nil,
               let other = pageIndex.keys.sorted().first(where: { $0 != page && pageContainsDate(pageIndex[$0] ?? [], equal: isoParts(claim.quote)!) }) {
                res.found += 1
                res.notes.append("\(claim.field): cited page \(page), equal date found on page \(other)")
                continue
            }
            res.violations.append("\(claim.field): “\(claim.quote)” not found in document (cited page \(page))")
        }
        return res
    }
}
