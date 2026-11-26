import Foundation

/// Text similarity (docs/04 §5.1): line match = normalized-desc
/// token-Jaccard ≥ 0.82 AND |cost| within max($1, 1%).
public enum TextSimilarity {
    /// Case-folded alphanumeric token set (the same normalization the
    /// pipeline uses for bookkeeping echo dedupe, plus punctuation folding).
    public static func tokens(_ text: String) -> Set<String> {
        Set(ProvenanceCheck.normalizeTokens(text))
    }

    public static func jaccard(_ a: String, _ b: String) -> Double {
        let ta = tokens(a), tb = tokens(b)
        if ta.isEmpty, tb.isEmpty { return 1.0 }
        if ta.isEmpty || tb.isEmpty { return 0.0 }
        let inter = ta.intersection(tb).count
        let union = ta.union(tb).count
        return Double(inter) / Double(union)
    }

    public static func costWithinTolerance(_ a: Double?, _ b: Double?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return abs(a - b) <= max(1.0, 0.01 * abs(b))
    }
}

/// One golden-vs-extracted line pairing.
public struct LineMatch: Sendable, Equatable {
    public var goldIndex: Int
    public var extractedIndex: Int
    public var similarity: Double
    public init(goldIndex: Int, extractedIndex: Int, similarity: Double) {
        self.goldIndex = goldIndex; self.extractedIndex = extractedIndex
        self.similarity = similarity
    }
}

public enum LineMatcher {
    /// Greedy best-similarity assignment (stable tie-break: gold index,
    /// then extracted index). Thresholds are the docs/04 §5.1 constants.
    public static func match(gold: [InvoiceGold.Line], extracted: [ExtractedDoc.Item]) -> [LineMatch] {
        struct Candidate: Comparable {
            var sim: Double; var g: Int; var e: Int
            static func < (l: Candidate, r: Candidate) -> Bool {
                if l.sim != r.sim { return l.sim > r.sim } // higher sim first
                if l.g != r.g { return l.g < r.g }
                return l.e < r.e
            }
        }
        var candidates: [Candidate] = []
        for (g, line) in gold.enumerated() {
            for (e, item) in extracted.enumerated() {
                let sim = TextSimilarity.jaccard(line.desc, item.desc)
                guard sim >= GateSet.descSimilarityMin,
                      TextSimilarity.costWithinTolerance(item.cost, line.cost)
                else { continue }
                candidates.append(Candidate(sim: sim, g: g, e: e))
            }
        }
        var usedGold = Set<Int>()
        var usedExtracted = Set<Int>()
        var matches: [LineMatch] = []
        for c in candidates.sorted() {
            guard !usedGold.contains(c.g), !usedExtracted.contains(c.e) else { continue }
            usedGold.insert(c.g); usedExtracted.insert(c.e)
            matches.append(LineMatch(goldIndex: c.g, extractedIndex: c.e, similarity: c.sim))
        }
        return matches
    }
}

/// Per-doc date comparison with the docs/04 §5.1 allowance.
public enum DateFieldCompare {
    public static func daysBetween(_ a: String, _ b: String) -> Int? {
        guard let da = day(a), let db = day(b) else { return nil }
        return Int((da.timeIntervalSince(db) / 86_400).rounded())
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static func day(_ text: String) -> Date? { formatter.date(from: text) }
}

/// Per-document scores (docs/04 §5: "per doc, then macro-avg").
public struct DocMetrics: Sendable, Equatable, Codable {
    public var fixture: String
    public var goldClass: String
    public var predictedClass: String?
    public var classCorrect: Bool
    public var textLayerDoc: Bool
    /// Per header field: exact match (gold field non-nil). `date` uses the
    /// ±1-day allowance; `dateStrict` records the un-allowed comparison.
    public var headerExact: [String: Bool]
    public var dateStrictExact: Bool?
    public var totalAbsErr: Double?
    public var totalWithinGate: Bool?
    public var goldLineCount: Int
    public var extractedLineCount: Int
    public var matchedLineCount: Int
    public var lineRecall: Double
    public var linePrecision: Double
    /// Matched maintenance lines with a gold system tag whose extracted
    /// system kind differs (system-missing counts as wrong).
    public var systemTaggedMatches: Int
    public var systemTagCorrect: Int
    /// Σ extracted costs of matched maintenance lines ÷ gold maintenance Σ.
    public var costCoverage: Double?
    public var matchedMaintenanceSum: Double
    public var goldMaintenanceSubtotal: Double
    /// Bookkeeping-exclusion (L6): flagged non-maintenance ÷ actually
    /// non-maintenance. nil = nothing flagged (excluded from the macro).
    public var bookkeepingPrecision: Double?
    public var bookkeepingFlagged: Int
    public var bookkeepingCorrectFlags: Int
    public var hoursTP: Int
    public var hoursFP: Int
    public var hoursFN: Int
    public var hoursF1: Double
    public var hardFailure: Bool
    public var provenanceChecked: Int
    public var provenanceFound: Int
    public var provenanceSkipped: Int
    public var provenanceViolations: [String]
    /// Soft cited-page/layout notes (visible in report, gate-neutral).
    public var provenanceNotes: [String]
    /// §5.4 hard invariant: confirmed rows without review passage.
    public var autoConfirmedRows: Int
    public var docStatus: String
    public var mode: String?
    public var unmatchedGoldLines: [String]
    public var spuriousExtractedLines: [String]
    /// Variance tracking (docs/04 §5.3): misses + spurious at this run.
    public var lineErrorCount: Int { (goldLineCount - matchedLineCount) + spuriousExtractedLines.count }

    public init(fixture: String, goldClass: String, predictedClass: String?, classCorrect: Bool,
                textLayerDoc: Bool, headerExact: [String: Bool], dateStrictExact: Bool?,
                totalAbsErr: Double?, totalWithinGate: Bool?, goldLineCount: Int,
                extractedLineCount: Int, matchedLineCount: Int, lineRecall: Double,
                linePrecision: Double, systemTaggedMatches: Int, systemTagCorrect: Int,
                costCoverage: Double?, matchedMaintenanceSum: Double,
                goldMaintenanceSubtotal: Double, bookkeepingPrecision: Double?,
                bookkeepingFlagged: Int, bookkeepingCorrectFlags: Int, hoursTP: Int,
                hoursFP: Int, hoursFN: Int, hoursF1: Double, hardFailure: Bool,
                provenanceChecked: Int, provenanceFound: Int, provenanceSkipped: Int,
                provenanceViolations: [String], autoConfirmedRows: Int, docStatus: String,
                mode: String?, unmatchedGoldLines: [String], spuriousExtractedLines: [String],
                provenanceNotes: [String] = []) {
        self.fixture = fixture; self.goldClass = goldClass; self.predictedClass = predictedClass
        self.classCorrect = classCorrect; self.textLayerDoc = textLayerDoc
        self.headerExact = headerExact; self.dateStrictExact = dateStrictExact
        self.totalAbsErr = totalAbsErr; self.totalWithinGate = totalWithinGate
        self.goldLineCount = goldLineCount; self.extractedLineCount = extractedLineCount
        self.matchedLineCount = matchedLineCount; self.lineRecall = lineRecall
        self.linePrecision = linePrecision; self.systemTaggedMatches = systemTaggedMatches
        self.systemTagCorrect = systemTagCorrect; self.costCoverage = costCoverage
        self.matchedMaintenanceSum = matchedMaintenanceSum
        self.goldMaintenanceSubtotal = goldMaintenanceSubtotal
        self.bookkeepingPrecision = bookkeepingPrecision
        self.bookkeepingFlagged = bookkeepingFlagged
        self.bookkeepingCorrectFlags = bookkeepingCorrectFlags
        self.hoursTP = hoursTP; self.hoursFP = hoursFP; self.hoursFN = hoursFN
        self.hoursF1 = hoursF1; self.hardFailure = hardFailure
        self.provenanceChecked = provenanceChecked; self.provenanceFound = provenanceFound
        self.provenanceSkipped = provenanceSkipped
        self.provenanceViolations = provenanceViolations
        self.provenanceNotes = provenanceNotes
        self.autoConfirmedRows = autoConfirmedRows; self.docStatus = docStatus
        self.mode = mode; self.unmatchedGoldLines = unmatchedGoldLines
        self.spuriousExtractedLines = spuriousExtractedLines
    }
}

public enum DocScorer {
    /// Score one extract against its gold annotation. Both are pure values —
    /// the same code path serves replay, live, and unit tests (perturbed
    /// extracts go through here unchanged).
    public static func score(gold: InvoiceGold, extracted: ExtractedDoc) -> DocMetrics {
        let classCorrect = extracted.predictedClass == gold.docClass

        var headerExact: [String: Bool] = [:]
        var dateStrict: Bool?
        let h = extracted.header
        if let want = gold.header.vendor {
            headerExact["vendor"] = normalizedEq(h?.vendor, want)
        }
        if let want = gold.header.invoiceNo {
            headerExact["invoiceNo"] = h?.invoiceNo?.trimmingCharacters(in: .whitespaces)
                .caseInsensitiveCompare(want) == .orderedSame
        }
        if let want = gold.header.date, let got = h?.date {
            let diff = DateFieldCompare.daysBetween(got, want)
            headerExact["date"] = diff.map { abs($0) <= 1 } ?? false
            dateStrict = diff == 0
        }
        if let want = gold.header.subtotal { headerExact["subtotal"] = approxEq(h?.subtotal, want) }
        if let want = gold.header.tax { headerExact["tax"] = approxEq(h?.tax, want) }
        if let want = gold.header.total {
            let err = (h?.total).map { abs($0 - want) }
            headerExact["total"] = err.map { $0 <= GateSet.totalAbsErrMax } ?? false
        }
        if let want = gold.header.paymentStatus {
            headerExact["paymentStatus"] = h?.paymentStatus?.lowercased() == want.lowercased()
        }
        let totalAbsErr: Double? = gold.header.total.flatMap { t in h?.total.map { abs($0 - t) } }

        let matches = LineMatcher.match(gold: gold.lines, extracted: extracted.items)
        let matchedSet = Set(matches.map(\.goldIndex))
        let extractedSet = Set(matches.map(\.extractedIndex))
        let recall = gold.lines.isEmpty ? 1.0 : Double(matches.count) / Double(gold.lines.count)
        let precision = extracted.items.isEmpty
            ? (gold.lines.isEmpty ? 1.0 : 0.0)
            : Double(matches.count) / Double(extracted.items.count)

        var sysTotal = 0
        var sysCorrect = 0
        var matchedMaintSum = 0.0
        for m in matches {
            let g = gold.lines[m.goldIndex]
            let item = extracted.items[m.extractedIndex]
            if g.isMaintenance, let want = g.system {
                sysTotal += 1
                if item.systemKind == want { sysCorrect += 1 }
            }
            if g.isMaintenance { matchedMaintSum += item.cost ?? 0 }
        }
        let goldMaint = gold.goldMaintenanceSubtotal
        let costCoverage: Double? = goldMaint > 0
            ? matchedMaintSum / goldMaint
            : (gold.lines.contains(where: \.isMaintenance) ? nil : 1.0)

        // Bookkeeping exclusion (L6): of rows the extract flagged
        // non-maintenance, how many are truly bookkeeping in gold. A
        // bookkeeping-flagged row is correct when it matches a gold line
        // with isMaintenance == false.
        let flagged = extracted.items.indices.filter { !extracted.items[$0].isMaintenance }
        var flaggedCorrect = 0
        for e in flagged where matchedSet.contains(
            matches.first { $0.extractedIndex == e }?.goldIndex ?? -1
        ) {
            let g = matches.first { $0.extractedIndex == e }.map { gold.lines[$0.goldIndex] }
            if g?.isMaintenance == false { flaggedCorrect += 1 }
        }
        let bkpgPrecision: Double? = flagged.isEmpty
            ? nil
            : Double(flaggedCorrect) / Double(flagged.count)

        let hours = scoreHours(gold: gold.hours, extracted: extracted.hours)

        let prov = ProvenanceCheck.verify(claims: extracted.claims, pageTexts: extracted.pageTexts)

        return DocMetrics(
            fixture: gold.fixture,
            goldClass: gold.docClass,
            predictedClass: extracted.predictedClass,
            classCorrect: classCorrect,
            textLayerDoc: gold.textLayer,
            headerExact: headerExact,
            dateStrictExact: dateStrict,
            totalAbsErr: totalAbsErr,
            totalWithinGate: totalAbsErr.map { $0 <= GateSet.totalAbsErrMax },
            goldLineCount: gold.lines.count,
            extractedLineCount: extracted.items.count,
            matchedLineCount: matches.count,
            lineRecall: recall,
            linePrecision: precision,
            systemTaggedMatches: sysTotal,
            systemTagCorrect: sysCorrect,
            costCoverage: costCoverage,
            matchedMaintenanceSum: matchedMaintSum,
            goldMaintenanceSubtotal: goldMaint,
            bookkeepingPrecision: bkpgPrecision,
            bookkeepingFlagged: flagged.count,
            bookkeepingCorrectFlags: flaggedCorrect,
            hoursTP: hours.tp, hoursFP: hours.fp, hoursFN: hours.fn, hoursF1: hours.f1,
            hardFailure: extracted.documentStatus == "failed" || extracted.failureMessage != nil,
            provenanceChecked: prov.checked,
            provenanceFound: prov.found,
            provenanceSkipped: prov.skipped,
            provenanceViolations: prov.violations,
            autoConfirmedRows: extracted.autoConfirmedRows,
            docStatus: extracted.documentStatus,
            mode: extracted.mode,
            unmatchedGoldLines: gold.lines.indices.filter { !matchedSet.contains($0) }
                .map { gold.lines[$0].desc },
            spuriousExtractedLines: extracted.items.indices.filter { !extractedSet.contains($0) }
                .map { extracted.items[$0].desc }
        )
    }

    struct HoursScore { var tp: Int, fp: Int, fn: Int, f1: Double }

    /// Hour meter match = same system kind + side + value ±0.1 + page ±2
    /// (docs/04 §5.1 `hours_f1`). Both-empty is vacuous perfection (1.0).
    static func scoreHours(gold: [InvoiceGold.Hour], extracted: [ExtractedDoc.HourReading]) -> HoursScore {
        var usedE = Set<Int>()
        var tp = 0
        for g in gold {
            let goldSide = side(of: g.system)
            if let e = extracted.indices.first(where: { i in
                guard !usedE.contains(i) else { return false }
                let item = extracted[i]
                guard item.systemKind == g.systemKind else { return false }
                if abs(item.value - g.value) > GateSet.hoursValueTol { return false }
                if let page = item.page, abs(page - g.page) > GateSet.hoursPageTol { return false }
                if item.page == nil { return false } // page provenance required for ±2 check
                if let side = goldSide, !(item.systemName?.lowercased().contains(side) ?? false) {
                    return false
                }
                return true
            }) {
                usedE.insert(e); tp += 1
            }
        }
        let fp = extracted.count - tp
        let fn = gold.count - tp
        let f1 = (gold.isEmpty && extracted.isEmpty)
            ? 1.0
            : (tp == 0 ? 0.0 : 2.0 * Double(tp) / Double(2 * tp + fp + fn))
        return HoursScore(tp: tp, fp: fp, fn: fn, f1: f1)
    }

    static func side(of label: String) -> String? {
        let l = label.lowercased()
        if l.contains("starboard") || l.contains("stbd") { return "starboard" }
        if l.contains("port") { return "port" }
        return nil
    }

    static func normalizedEq(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        return ProvenanceCheck.normalizeTokens(a) == ProvenanceCheck.normalizeTokens(b)
    }

    static func approxEq(_ a: Double?, _ b: Double) -> Bool {
        guard let a else { return false }
        return abs(a - b) <= 0.005
    }
}
