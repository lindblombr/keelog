import Foundation
import Testing

@testable import KeelogDomain

@Suite("TaskTaxonomy seed")
struct TaskTaxonomyTests {
    /// Codes pinned verbatim by the WI-002 card.
    private let pinnedCodes = [
        "oil_change", "fuel_filter", "impeller", "anode_service",
        "exhaust_manifold_service", "cooling_pump", "bilge_pump", "battery_service",
        "through_hull", "gearcase_service", "ujoint_service", "alignment",
        "bottom_maintenance", "electrical_service", "steering_service",
        "safety_equipment", "winterization", "diagnostic", "other",
    ]

    @Test("starter set == pinned code list, unique, labeled, grouped")
    func starterSeed() {
        #expect(TaskTaxonomy.starter.map(\.code) == pinnedCodes)
        #expect(Set(TaskTaxonomy.starter.map(\.code)).count == pinnedCodes.count)
        for entry in TaskTaxonomy.starter {
            #expect(!entry.label.isEmpty, "label for \(entry.code)")
            #expect(entry.group != nil, "group for \(entry.code)")
            #expect(TaskTaxonomy.isValidCode(entry.code), "code shape \(entry.code)")
        }
        let rows = TaskTaxonomy.starterTaskCodes()
        #expect(rows.count == pinnedCodes.count)
        #expect(rows.allSatisfy { $0.builtin })
    }

    @Test("taxonomy is user-extendable (L10)")
    func extendable() {
        #expect(TaskTaxonomy.isUserExtendable)
    }

    @Test("proposeNewCode normalizes, rejects builtin collisions and junk")
    func propose() {
        let proposed = TaskTaxonomy.proposeNewCode("Transom-Serial Numbers ", label: "Transom numbers")
        #expect(proposed?.code == "transom_serial_numbers")
        #expect(proposed?.builtin == false)
        #expect(proposed?.label == "Transom numbers")

        #expect(TaskTaxonomy.proposeNewCode("OIL_CHANGE", label: "dup") == nil) // collides with builtin
        #expect(TaskTaxonomy.proposeNewCode("9lives", label: "bad") == nil)     // must start letter
        #expect(TaskTaxonomy.proposeNewCode("!!", label: "junk") == nil)        // nothing left after filter
        #expect(TaskTaxonomy.proposeNewCode("Oil Change", label: "dup") == nil) // normalizes into builtin
        #expect(TaskTaxonomy.proposeNewCode("oil_change", label: "dup") == nil)
        // 'other' is the catch-all builtin; proposals never overwrite it.
        #expect(TaskTaxonomy.entry(forCode: "other") != nil)
    }
}
