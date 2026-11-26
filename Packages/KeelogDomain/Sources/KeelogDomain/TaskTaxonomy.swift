import Foundation

/// Starter task taxonomy seeded from the keelog Python prototype
/// (design L10: the AI maps descriptions onto these codes; users extend).
/// Code list is pinned by the WI-002 card; labels/groups follow the
/// prototype's engine/drivetrain/hull/electrical practice so the Status and
/// History views have stable buckets.
public enum TaskTaxonomy: Sendable {
    /// One taxonomy row: the wire code (`task_codes.code`), a display label,
    /// and a display group.
    public struct Entry: Codable, Sendable, Hashable, Identifiable {
        public var code: String
        public var label: String
        public var group: String?

        public var id: String { code }

        public init(code: String, label: String, group: String?) {
            self.code = code
            self.label = label
            self.group = group
        }
    }

    /// Prototype lesson L10: low-confidence classifications must be
    /// correctable in place and the taxonomy grows — new codes enter only
    /// after user acceptance (`proposeNewCode` produces a `builtin == false`
    /// candidate; acceptance is the review queue's job, not this enum's).
    public static let isUserExtendable: Bool = true

    /// Starter set — order is stable (seed order = display order until users
    /// sort). Exactly the codes pinned on the WI-002 card.
    public static let starter: [Entry] = [
        Entry(code: "oil_change", label: "Engine oil & filter change", group: "Engine"),
        Entry(code: "fuel_filter", label: "Fuel filter change", group: "Engine"),
        Entry(code: "impeller", label: "Cooling impeller replacement", group: "Engine"),
        Entry(code: "anode_service", label: "Anode service", group: "Hull"),
        Entry(code: "exhaust_manifold_service", label: "Exhaust manifold / elbow service", group: "Engine"),
        Entry(code: "cooling_pump", label: "Cooling water pump service", group: "Engine"),
        Entry(code: "bilge_pump", label: "Bilge pump check / service", group: "Electrical"),
        Entry(code: "battery_service", label: "Battery service", group: "Electrical"),
        Entry(code: "through_hull", label: "Through-hull inspection / service", group: "Hull"),
        Entry(code: "gearcase_service", label: "Gearcase / lower-unit oil change", group: "Drivetrain"),
        Entry(code: "ujoint_service", label: "U-joint / shaft service", group: "Drivetrain"),
        Entry(code: "alignment", label: "Shaft alignment check", group: "Drivetrain"),
        Entry(code: "bottom_maintenance", label: "Bottom maintenance / antifouling", group: "Hull"),
        Entry(code: "electrical_service", label: "General electrical service", group: "Electrical"),
        Entry(code: "steering_service", label: "Steering system service", group: "Steering"),
        Entry(code: "safety_equipment", label: "Safety equipment inspection", group: "Safety"),
        Entry(code: "winterization", label: "Winterization", group: "General"),
        Entry(code: "diagnostic", label: "Diagnostic / troubleshooting", group: "General"),
        Entry(code: "other", label: "Other", group: "General"),
    ]

    /// Seed rows for `task_codes` (all `builtin == true`).
    public static func starterTaskCodes() -> [TaskCode] {
        starter.map { TaskCode(code: $0.code, label: $0.label, group: $0.group, builtin: true) }
    }

    public static func entry(forCode code: String) -> Entry? {
        starter.first { $0.code == code }
    }

    /// Normalization for wire codes: lowercase snake_case ASCII, no leading
    /// or trailing underscores.
    public static func normalizedCode(_ raw: String) -> String {
        var code = raw.lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "-", with: "_")
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        while code.hasPrefix("_") { code.removeFirst() }
        while code.hasSuffix("_") { code.removeLast() }
        return code
    }

    /// Propose a new code (L10 flow). Returns a non-builtin `TaskCode`
    /// candidate, or nil when the code is invalid or already exists.
    /// The candidate still requires user acceptance before insertion.
    public static func proposeNewCode(_ code: String, label: String, group: String? = nil) -> TaskCode? {
        let normalized = normalizedCode(code)
        guard isValidCode(normalized), entry(forCode: normalized) == nil else { return nil }
        return TaskCode(code: normalized, label: label, group: group, builtin: false)
    }

    /// snake_case, starts with a letter, at least 2 chars.
    public static func isValidCode(_ code: String) -> Bool {
        guard code.count >= 2, let first = code.first,
              first.isASCII && first.isLetter else { return false }
        return code.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }
}
