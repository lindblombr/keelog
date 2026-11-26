import Foundation
import KeelogDomain

/// Σ-lines-vs-subtotal invariant (design L9/§12, lessons L6/L9): totals are
/// checked in deterministic code — the AI never does arithmetic (L5). A
/// mismatch flags rows for review; it never drops them. Shared by the
/// extraction job (persisting the summary) and the review sheet (rendering
/// the banner + green/yellow grouping), so the two can never disagree.
public enum InvoiceReconciliation {
    /// Tolerance pinned by docs/02 §12: within ±$0.02 counts as agreeing.
    public static let tolerance = 0.02

    /// Minimal line view the checker needs (ids excluded so the same
    /// function serves payload-stage and row-stage checks).
    public struct CostedLine: Sendable, Equatable {
        public var description: String
        public var cost: Double?
        public var isMaintenance: Bool
        /// True when the maintenance-flag came from the document (not a default).
        public var maintenanceFlagStated: Bool
        public var hasSystem: Bool
        public var taskCodeKnown: Bool
        /// A new task category is proposed for this line (L10 review note).
        public var proposedNewCode: Bool
        /// The line arrived without a stated amount.
        public var costStated: Bool

        public init(
            description: String,
            cost: Double?,
            isMaintenance: Bool,
            maintenanceFlagStated: Bool = true,
            hasSystem: Bool = true,
            taskCodeKnown: Bool = true,
            proposedNewCode: Bool = false,
            costStated: Bool? = nil
        ) {
            self.description = description
            self.cost = cost
            self.isMaintenance = isMaintenance
            self.maintenanceFlagStated = maintenanceFlagStated
            self.hasSystem = hasSystem
            self.taskCodeKnown = taskCodeKnown
            self.proposedNewCode = proposedNewCode
            self.costStated = costStated ?? (cost != nil)
        }
    }

    public struct Summary: Codable, Sendable, Equatable {
        /// Σ of maintenance-line costs (what "Σ lines" means in the card's
        /// banner example — bookkeeping rows are the usual explanation).
        public var maintenanceLinesTotal: Double
        public var bookkeepingTotal: Double
        public var declaredSubtotal: Double?
        /// subtotal − (maintenance + bookkeeping); nil when no subtotal was read.
        public var unexplainedDifference: Double?
        /// True when everything agrees within tolerance.
        public var totalsAgree: Bool
        /// True when maintenance-lines alone miss the subtotal by exactly the
        /// bookkeeping total (the banner's "difference matches …" case).
        public var gapExplainedByBookkeeping: Bool
        /// Names for the banner, in invoice order.
        public var bookkeepingDescriptions: [String]
        /// Plain-language banner (nil when totals agree or unknowable).
        public var bannerText: String?
        /// Per-line yellow flags (index into the input `lines`).
        public var lineReasons: [Int: [String]]
    }

    public static func reconcile(subtotal: Double?, lines: [CostedLine]) -> Summary {
        let maintenanceTotal = sum(lines.filter { $0.isMaintenance })
        let bookkeepingTotal = sum(lines.filter { !$0.isMaintenance })
        var unexplained: Double?
        var agree = true
        var explained = false
        if let subtotal {
            let gap = round2(subtotal - (maintenanceTotal + bookkeepingTotal))
            unexplained = gap
            agree = abs(gap) <= tolerance
            // "Σ maintenance lines vs subtotal — difference matches the
            // bookkeeping lines" (card wording). Computed on a footing of
            // its own: a *consistent* invoice shows this banner because
            // maintenance lines alone sit below the subtotal by exactly the
            // bookkeeping rows.
            let maintenanceGap = round2(subtotal - maintenanceTotal)
            explained = abs(maintenanceGap) > tolerance
                && abs(maintenanceGap - bookkeepingTotal) <= tolerance
        }

        var reasons: [Int: [String]] = [:]
        for (index, line) in lines.enumerated() {
            var why = reasons[index] ?? []
            if !line.costStated { why.append("No amount printed for this line — please double-check.") }
            if !line.maintenanceFlagStated {
                why.append("Keelog isn’t sure if this line is maintenance — please double-check.")
            }
            if line.isMaintenance && !line.hasSystem {
                why.append("Which system on the boat? Please pick one.")
            }
            if line.isMaintenance && !line.taskCodeKnown {
                why.append("Keelog couldn’t match a task category you already have.")
            }
            if line.isMaintenance && line.proposedNewCode {
                why.append("Keelog suggests a new category — accept it to add it.")
            }
            if !agree && line.isMaintenance && !explained {
                why.append("The line amounts don’t add up to the printed subtotal — please double-check.")
            }
            if !why.isEmpty { reasons[index] = why }
        }

        var banner: String?
        if let subtotal {
            if !agree, let gap = unexplained {
                banner = "Line amounts don’t add up — \(money(abs(gap))) doesn’t match anything on the page. "
                    + "Keelog kept every line; please double-check the amounts."
            } else if explained {
                let bkpgNames = lines.filter { !$0.isMaintenance }.map(\.description)
                banner = "Σ lines \(money(maintenanceTotal)) vs subtotal \(money(subtotal)) — "
                    + "difference matches ‘\(bkpgNames.joined(separator: " + "))’ lines"
            }
        }

        return Summary(
            maintenanceLinesTotal: maintenanceTotal,
            bookkeepingTotal: bookkeepingTotal,
            declaredSubtotal: subtotal,
            unexplainedDifference: unexplained,
            totalsAgree: agree,
            gapExplainedByBookkeeping: explained,
            bookkeepingDescriptions: lines.filter { !$0.isMaintenance }.map(\.description),
            bannerText: banner,
            lineReasons: reasons
        )
    }

    private static func sum(_ lines: [CostedLine]) -> Double {
        round2(lines.reduce(0) { $0 + ($1.cost ?? 0) })
    }

    /// Currency-ish for copy ("1,275.41" like the card's banner example).
    public static func money(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSNumber(value: value)) ?? String(format: "%.2f", value)
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }
}
