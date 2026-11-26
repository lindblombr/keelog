import Foundation
import KeelogDomain
import Testing

@testable import KeelogPipelines

/// docs/02 §18 (owner ruling): engines and gensets come in any count and
/// carry the owner's own names. The matcher must resolve named variants,
/// numbered twins and must stay silent (nil) when two nodes are equally
/// good — never a coin flip.
@Suite("Multi-engine / multi-genset resolution (§18)")
struct SystemMultiMatchTests {
    private func node(_ kind: SystemNode.SystemKind, _ name: String, sort: Int = 0) -> SystemNode {
        SystemNode(id: UUID(), vesselId: UUID(), kind: kind, name: name, sort: sort)
    }

    @Test("numbered gensets: 'GENSET 2 HOURS' lands on Genset 2")
    func numberedGensets() {
        let g1 = node(.genset, "Genset 1")
        let g2 = node(.genset, "Genset 2")
        let got = SystemMatcher.resolveHourSystem(label: "GENSET 2 HOURS", systems: [g1, g2])
        #expect(got?.id == g2.id)
    }

    @Test("'GEN #2' hits Genset 2 via base word + number")
    func hashNumber() {
        let g1 = node(.genset, "Genset 1")
        let g2 = node(.genset, "Genset 2")
        let got = SystemMatcher.resolveHourSystem(label: "GEN #2", systems: [g1, g2])
        #expect(got?.id == g2.id)
    }

    @Test("longest name of record wins over its own prefix")
    func longestName() {
        let plain = node(.genset, "Genset")
        let two = node(.genset, "Genset 2")
        let got = SystemMatcher.resolveHourSystem(label: "genset 2 hrs", systems: [plain, two])
        #expect(got?.id == two.id)
    }

    @Test("two nodes named identically: honest nil, never a coin flip")
    func identicalNamesAmbiguous() {
        let a = node(.genset, "Genset")
        let b = node(.genset, "Genset")
        let got = SystemMatcher.resolveHourSystem(label: "GENSET HOURS", systems: [a, b])
        #expect(got == nil)
    }

    @Test("owner names: 'Left engine' resolves from 'left engine hrs'")
    func ownerNames() {
        let l = node(.engine, "Left engine")
        let r = node(.engine, "Right engine")
        let got = SystemMatcher.resolveHourSystem(label: "LEFT ENGINE HRS", systems: [l, r])
        #expect(got?.id == l.id)
    }

    @Test("'IMPORTANT' never claims the port engine (word boundary)")
    func wordBoundary() {
        let port = node(.engine, "Port engine")
        let gen = node(.genset, "Genset")
        let got = SystemMatcher.resolve(
            kindHint: nil, hintText: "IMPORTANT SERVICE NOTE — repaint",
            systems: [port, gen]
        )
        #expect(got == nil)
    }

    @Test("four engines, hint with one name: unique pick")
    func fourEngines() {
        let e1 = node(.engine, "No.1 main")
        let e2 = node(.engine, "No.2 main")
        let e3 = node(.engine, "No.3 main")
        let bow = node(.engine, "Bow thruster motor")
        let got = SystemMatcher.resolve(
            kindHint: "engine", hintText: "overhauled the bow thruster motor",
            systems: [e1, e2, e3, bow]
        )
        #expect(got?.id == bow.id)
    }

    @Test("bare kind with many same-kind nodes stays untagged (yellow row)")
    func bareKindAmbiguous() {
        let e1 = node(.engine, "Red")
        let e2 = node(.engine, "Blue")
        let got = SystemMatcher.resolve(kindHint: "engine", hintText: "zinc replaced", systems: [e1, e2])
        #expect(got == nil)
    }
}
