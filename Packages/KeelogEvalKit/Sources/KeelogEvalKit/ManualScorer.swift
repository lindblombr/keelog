import Foundation

/// Manual/schedule extraction eval (docs/04 §5.2). The `manualLearn` job
/// handler itself ships with WI-012; until then this scorer consumes any
/// proposed-schedule list (unit tests today, WI-012 replay recordings the
/// moment they exist) and validates the gold checklist itself
/// (quote-on-page deterministic — the same checker gates extractions).
public struct ProposedSchedule: Sendable, Equatable, Codable {
    public struct Interval: Sendable, Equatable, Codable {
        public var kind: String // "hours" | "months"
        public var value: Double
        public init(kind: String, value: Double) {
            self.kind = kind; self.value = value
        }
    }

    public var title: String
    public var system: String?
    public var interval: Interval?
    public var page: Int?
    public var quote: String?

    public init(title: String, system: String?, interval: Interval?, page: Int?, quote: String?) {
        self.title = title; self.system = system; self.interval = interval
        self.page = page; self.quote = quote
    }
}

/// Interval text normalization (§5.2: `100 h ≡ "one hundred hours"`,
/// `"annually" ≡ 12 months`).
public enum IntervalNormalization {
    static let words: [String: Double] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
        "eight": 8, "nine": 9, "ten": 10, "twelve": 12, "twenty": 20, "thirty": 30,
        "sixty": 60, "onehundred": 100, "twohundred": 200, "twohundredfifty": 250,
        "threehundred": 300, "fifty": 50, "hundred": 100,
    ]
    static let adverbs: [String: (Double, String)] = [
        "annually": (12, "months"), "annual": (12, "months"), "yearly": (12, "months"),
        "semiannually": (6, "months"), "biannually": (6, "months"),
        "quarterly": (3, "months"), "monthly": (1, "months"), "weekly": (0.25, "months"),
        "daily": (1.0 / 30.0, "months"),
    ]

    /// Parse a printed interval phrase; nil when nothing normalizes (which
    /// is the correct verdict for the no-interval checklist item).
    /// Numeric/word quantities win over adverbs so the primary bound of
    /// "every 100 operating hours or annually" is 100 hours (months goes to
    /// the gold's `monthsFallback`), not 12 months.
    public static func parse(_ text: String) -> ProposedSchedule.Interval? {
        let lowered = text.lowercased()
        let tokens = ProvenanceCheck.normalizeTokens(lowered)
        // Numeric run followed within two tokens by a unit: "100 OPERATING
        // HOURS", "250 HOURS", "2 YEARS".
        for (i, token) in tokens.enumerated() {
            guard let value = Double(token), i + 1 < tokens.count else { continue }
            for j in (i + 1)...min(i + 2, tokens.count - 1) {
                switch tokens[j] {
                case "H", "HR", "HRS", "HOUR", "HOURS": return .init(kind: "hours", value: value)
                case "MO", "MON", "MONTH", "MONTHS": return .init(kind: "months", value: value)
                case "Y", "YR", "YRS", "YEAR", "YEARS": return .init(kind: "months", value: value * 12)
                default: break
                }
            }
        }
        // Word numbers: "ONE HUNDRED HOURS" / "TWELVE MONTHS" / "EVERY TWO
        // YEARS" — non-numeric filler ("every", "or", …) is dropped.
        let unitTokens: Set<String> =
            ["H", "HR", "HRS", "HOUR", "HOURS", "MO", "MON", "MONTH", "MONTHS",
             "Y", "YR", "YRS", "YEAR", "YEARS"]
        if let unitIndex = tokens.firstIndex(where: { unitTokens.contains($0) }) {
            let leading = tokens[..<unitIndex]
                .filter { words[$0.lowercased()] != nil || Double($0) != nil }
                .map { $0.lowercased() }.joined()
            var value = words[leading]
            if value == nil, leading.hasSuffix("hundred"),
               let head = words[String(leading.dropLast(7))] { // "two"+"hundred"
                value = head == 1 ? 100 : head * 100
            }
            if value == nil, leading.hasSuffix("hundredfifty"),
               let head = words[String(leading.dropLast(12))] {
                value = head * 100 + 50
            }
            guard let value else { return nil }
            let unit = tokens[unitIndex]
            if ["H", "HR", "HRS", "HOUR", "HOURS"].contains(unit) {
                return .init(kind: "hours", value: value)
            }
            if ["YEAR", "YEARS", "Y", "YR", "YRS"].contains(unit) {
                return .init(kind: "months", value: value * 12)
            }
            return .init(kind: "months", value: value)
        }
        // Bare adverbs: longest first so "semiannually" is never captured
        // by "annual" (containment chains in this table are length-strict).
        for adverb in adverbs.keys.sorted(by: { $0.count > $1.count }) where lowered.contains(adverb) {
            let spec = adverbs[adverb]!
            return .init(kind: spec.1, value: spec.0)
        }
        return nil
    }

    public static func equivalent(
        _ a: ManualGold.Interval?,
        _ b: ProposedSchedule.Interval?
    ) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (g?, p?): return g.kind == p.kind && abs(g.value - p.value) < 0.01
        default: return false
        }
    }
}

public struct ManualScore: Sendable, Equatable {
    public var recall: Double            // scheduled gold statements found
    public var precision: Double
    public var intervalFieldAccuracy: Double // right trigger KIND among matches
    public var intervalValueAccuracy: Double // right kind AND value
    public var provenanceValidity: Double
    public var provenanceViolations: [String]
    public var missing: [String]         // gold ids not proposed
    public var spurious: [String]        // proposals matching no gold
    public var fabricatedIntervalOnNoIntervalItem: [String] // L-style defect
    public var passed: Bool              // both §5.4 manual gates

    public init(recall: Double, precision: Double, intervalFieldAccuracy: Double,
                intervalValueAccuracy: Double, provenanceValidity: Double,
                provenanceViolations: [String], missing: [String], spurious: [String],
                fabricatedIntervalOnNoIntervalItem: [String], passed: Bool) {
        self.recall = recall; self.precision = precision
        self.intervalFieldAccuracy = intervalFieldAccuracy
        self.intervalValueAccuracy = intervalValueAccuracy
        self.provenanceValidity = provenanceValidity
        self.provenanceViolations = provenanceViolations
        self.missing = missing; self.spurious = spurious
        self.fabricatedIntervalOnNoIntervalItem = fabricatedIntervalOnNoIntervalItem
        self.passed = passed
    }
}

public enum ManualScorer {
    /// §5.4 ship gates for the manual axis.
    public static let recallMin = 0.80
    public static let precisionMin = 0.85
    public static let intervalAccuracyMin = 0.90

    /// Match = desc-similarity of title-vs-gold-title (same token-Jaccard
    /// floor) or a quote found on the cited page. The no-interval item is
    /// excluded from recall (it must NOT be scheduled); proposing it with a
    /// concrete interval is a precision/fabrication defect.
    public static func score(
        gold: ManualGold,
        proposed: [ProposedSchedule],
        pageTexts: [Int: String]
    ) -> ManualScore {
        let schedulable = gold.statements.filter(\.expectScheduled)
        let noInterval = gold.statements.filter { !$0.expectScheduled }

        var usedP = Set<Int>()
        var matched: [(gold: ManualGold.Statement, proposed: ProposedSchedule)] = []
        for statement in schedulable {
            if let index = proposed.indices.first(where: { p in
                // Page equality is NOT a matching criterion: a proposal
                // citing the wrong page must still MATCH so the provenance
                // tier can flag its quote (§5.2 hard 100% gate).
                guard !usedP.contains(p) else { return false }
                let byQuote = (proposed[p].quote).map {
                    ProvenanceCheck.quote($0, foundOnPage: pageTexts[statement.page] ?? "")
                } ?? false
                let byTitle = TextSimilarity.jaccard(proposed[p].title, statement.title) >= 0.5
                return byQuote || byTitle
            }) {
                usedP.insert(index)
                matched.append((statement, proposed[index]))
            }
        }
        let missing = schedulable.filter { s in !matched.contains { $0.gold.id == s.id } }
            .map(\.id)
        let spurious = proposed.indices.filter { !usedP.contains($0) }
            .filter { i in !noInterval.contains { $0.id == proposed[i].title } }
            .map { proposed[$0].title }

        // Fabrication check: the no-interval statement proposed WITH a
        // concrete interval anywhere in the output.
        let fabricated = noInterval.filter { statement in
            proposed.contains { p in
                (p.page == statement.page && p.interval != nil)
                    || TextSimilarity.jaccard(p.title, statement.title) >= 0.5 && p.interval != nil
            }
        }.map(\.id)

        let matchedWithKind = matched.filter { $0.proposed.interval != nil }
        let rightKind = matchedWithKind.filter { $0.proposed.interval?.kind == $0.gold.interval?.kind }
        let rightValue = rightKind.filter {
            IntervalNormalization.equivalent($0.gold.interval, $0.proposed.interval)
        }

        // Provenance of matched proposals (quote must be on cited page).
        var provChecked = 0
        var provFound = 0
        var violations: [String] = []
        for pair in matched {
            guard let quote = pair.proposed.quote, let page = pair.proposed.page else { continue }
            provChecked += 1
            if ProvenanceCheck.quote(quote, foundOnPage: pageTexts[page] ?? "") {
                provFound += 1
            } else {
                violations.append("\(pair.gold.id): “\(quote)” not on page \(page)")
            }
        }
        let validity = provChecked == 0 ? 1.0 : Double(provFound) / Double(provChecked)

        let recall = schedulable.isEmpty ? 1.0 : Double(matched.count) / Double(schedulable.count)
        let totalProposals = proposed.count - noIntervalMatched(proposed, gold: gold)
        let precision = proposed.isEmpty ? (gold.statements.isEmpty ? 1.0 : 0.0)
            : Double(matched.count) / Double(max(totalProposals, 1))
        let fieldAcc = matchedWithKind.isEmpty ? (matched.isEmpty ? 1.0 : 0.0)
            : Double(rightKind.count) / Double(matchedWithKind.count)
        let valueAcc = rightKind.isEmpty ? (matched.isEmpty ? 1.0 : 0.0)
            : Double(rightValue.count) / Double(rightKind.count)

        return ManualScore(
            recall: recall, precision: precision,
            intervalFieldAccuracy: fieldAcc, intervalValueAccuracy: valueAcc,
            provenanceValidity: validity, provenanceViolations: violations,
            missing: missing, spurious: spurious,
            fabricatedIntervalOnNoIntervalItem: fabricated,
            passed: recall >= recallMin && precision >= precisionMin
                && valueAcc >= intervalAccuracyMin && validity >= 1.0 && fabricated.isEmpty
        )
    }

    /// Proposals that correspond to no-interval items must not count as
    /// spurious *precision* hits (they are tracked separately as
    /// fabrication); returns how many to exclude from the denominator.
    static func noIntervalMatched(_ proposed: [ProposedSchedule], gold: ManualGold) -> Int {
        let noInterval = gold.statements.filter { !$0.expectScheduled }
        return proposed.filter { p in
            noInterval.contains { $0.page == p.page
                || TextSimilarity.jaccard($0.title, p.title) >= 0.5 }
        }.count
    }
}
