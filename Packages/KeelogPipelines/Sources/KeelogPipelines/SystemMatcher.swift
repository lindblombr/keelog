import Foundation
import KeelogDomain

/// Deterministic vessel-system tagging (design L4: "collapsing is a
/// defect"). The wire schema carries the system *kind* enum; port/stbd/genset
/// nuance lives in the printed text. Resolution order: explicit name tokens
/// (port/starboard/gen/hull/…) from the line or reading text, then a unique
/// match on the system kind, then nil — an untagged line is a yellow
/// needs-check row, never a wrong-system row.
public enum SystemMatcher {
    /// Map the wire system enum (`engine|genset|drivetrain|…`) onto the
    /// domain kind; unknown/nil when the model didn't tag the line.
    public static func kind(fromWireValue raw: String?) -> SystemNode.SystemKind? {
        guard let raw else { return nil }
        return switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "engine": .engine
        case "genset", "generator": .genset
        case "drivetrain", "drvetrain": .drivetrain // §5 DDL typo tolerated
        case "hull": .hull
        case "electrical": .electrical
        case "fuel": .fuel
        case "steering": .steering
        case "safety": .safety
        case "other", "general": .other
        default: nil
        }
    }

    /// Resolve a line: wire kind + free-text hints (the line description or
    /// the hour reading's system label) against the vessel's systems.
    public static func resolve(
        kindHint wireKind: String?,
        hintText: String?,
        systems: [SystemNode]
    ) -> SystemNode? {
        let hint = (hintText ?? "").lowercased()
        // 1. Name/side tokens win outright (multi-engine boats: "port"/"stbd").
        if let named = nameMatch(hint: hint, systems: systems) { return named }
        // 2. Kind match; unique ⇒ accept, ambiguous ⇒ nil (yellow flag).
        guard let kind = kind(fromWireValue: wireKind) else { return nil }
        let sameKind = systems.filter { $0.kind == kind }
        if sameKind.count == 1 { return sameKind[0] }
        if sameKind.isEmpty, kind == .other { return systems.first { $0.kind == .other } }
        return nil
    }

    /// Hour readings carry only a free-text system label ("GENSET HRS",
    /// "PORT ENGINE", "5.7GI-A PORT").
    public static func resolveHourSystem(label: String, systems: [SystemNode]) -> SystemNode? {
        if let named = nameMatch(hint: label.lowercased(), systems: systems) { return named }
        if let kind = kind(fromWireValue: label.lowercased()) {
            let sameKind = systems.filter { $0.kind == kind }
            if sameKind.count == 1 { return sameKind[0] }
        }
        return nil
    }

    // MARK: - Token rules

    private static func nameMatch(hint: String, systems: [SystemNode]) -> SystemNode? {
        // Pass 0 (§18.5): the name of record outranks side/keyword heuristics.
        // "genset 2 hours" must land on "Genset 2", never on whichever genset
        // sorts first; two nodes sharing the hit name stay honest → nil.
        let named = systems
            .filter { $0.name.count >= 3 && hint.contains($0.name.lowercased()) }
            .sorted { $0.name.count > $1.name.count }
        if let first = named.first {
            let rivals = named.filter { $0.name.lowercased() == first.name.lowercased() }
            return rivals.count == 1 ? first : nil
        }
        // Pass 0.5 (§18.5): numbered variants — "gen 2" / "GEN #2" hit
        // "Genset 2" when the base word and the number both appear.
        let words = Set(hint.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let numbered = systems.filter { sys in
            let name = sys.name.lowercased()
            guard let split = name.lastIndex(where: { !$0.isNumber }),
                  name[name.index(after: split)...].isEmpty == false,
                  words.contains(String(name[name.index(after: split)...]))
            else { return false }
            let base = String(name[...split]).trimmingCharacters(in: .whitespaces)
            // "GEN #2" must still find "Genset 2": accept a >=3-char word
            // that is the base itself or a prefix of it.
            return base.count >= 3 && words.contains { $0 == base || ($0.count >= 3 && base.hasPrefix($0)) }
        }
        if numbered.count == 1 { return numbered[0] }
        if numbered.count > 1 { return nil }
        let wordsList = hint.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let hintHasPort = wordsList.contains("port") || hint == "l" || hint.contains("l h")
            // word-boundary: "IMPORTANT" must never claim the port engine
        let hintHasStbd = wordsList.contains("starboard") || wordsList.contains("stbd")
            || hint.contains("st b") || hint == "r"
        let hintHasGen = wordsList.contains("gen") || wordsList.contains("genset")
            || wordsList.contains("generator")
        let hintHasHull = wordsList.contains("hull") || wordsList.contains("bottom")

        var candidates = systems
        if hintHasPort || hintHasStbd {
            candidates = candidates.filter { system in
                let name = system.name.lowercased()
                return hintHasPort
                    ? name.contains("port") || name == "l"
                    : name.contains("starboard") || name.contains("stbd") || name == "r"
            }
        } else if hintHasGen {
            candidates = candidates.filter {
                $0.kind == .genset || $0.name.lowercased().contains("gen")
            }
        } else if hintHasHull {
            candidates = candidates.filter {
                $0.kind == .hull || $0.name.lowercased().contains("hull")
            }
        } else {
            return nil // no discriminating token — fall through to kind rules
        }
        // Prefer kind-consistent candidates when both sides exist.
        if candidates.count > 1 {
            // §18.5 honest ambiguity: identical names ⇒ human decides.
            if Set(candidates.map { $0.name.lowercased() }).count == 1 { return nil }
            let engines = candidates.filter { $0.kind == .engine || $0.kind == .genset }
            if engines.count == 1 { return engines[0] }
        }
        return candidates.first { $0.kind == .engine || $0.kind == .genset }
            ?? candidates.first { $0.kind == .hull }
            ?? candidates.first
    }
}
