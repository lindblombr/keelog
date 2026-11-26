import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogPersistence

/// WI-014 hosted: File ▸ Export/Import Vessel Data… through the real
/// view-model — the same code the menu buttons call. Proves the WI-010
/// deferral ruling: picking a file only ever *plans*; the database first
/// changes when the owner taps Import on the report sheet.
@Suite("WI-014 export/import (hosted)")
struct DataTransferTests {
    private struct Rig {
        var db: SQLDB
        var store: DocumentStore
        var vessels: VesselRepo
        var vm: DataTransferViewModel
    }

    @MainActor
    private static func makeRig() async throws -> Rig {
        let db = try SQLDB.openMemory()
        try await db.migrate()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("keelog-dt-\(UUID().uuidString)", isDirectory: true)
        let store = DocumentStore(root: root)
        let vessels = VesselRepo(db: db)
        return Rig(
            db: db, store: store, vessels: vessels,
            vm: DataTransferViewModel(db: db, store: store, vessels: vessels)
        )
    }

    /// The VM plans in a Task hop; wait for it to settle.
    @MainActor
    private static func settled(_ vm: DataTransferViewModel) async throws -> DataTransferViewModel.ImportTicket {
        for _ in 0..<200 {
            if let t = vm.importTicket, t.plan != nil || t.refusal != nil { return t }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("import plan never settled")
        return vm.importTicket ?? DataTransferViewModel.ImportTicket(fileName: "?", data: Data())
    }

    @MainActor
    @Test("export builds an in-memory file and a report ticket; nothing is written")
    func exportProducesTicket() async throws {
        let t = try await Self.makeRig()
        _ = try await t.vessels.insert(Vessel(name: "Dawn Treader", year: 2007))
        await t.vm.prepareExport()
        let ticket = try #require(t.vm.exportTicket)
        #expect(ticket.fileName.hasPrefix("keelog-export-all-"))
        #expect(ticket.fileName.hasSuffix(".json"))
        #expect(ticket.savedPath == nil)                 // save panel not run
        // The bytes really are an interchange file.
        let json = try #require(
            JSONSerialization.jsonObject(with: ticket.data) as? [String: Any]
        )
        #expect(json["format"] as? String == "keelog-export")
        #expect(ticket.notes.isEmpty)                    // small clean export
    }

    @MainActor
    @Test("picking the file only PLANS; commit is the owner's tap")
    func planThenCommit() async throws {
        // Source: a database with one boat.
        let source = try await Self.makeRig()
        _ = try await source.vessels.insert(Vessel(name: "Windward", year: 2019))
        await source.vm.prepareExport()
        let data = try #require(source.vm.exportTicket?.data)

        // Target: an empty database.
        let target = try await Self.makeRig()
        let before = try await target.vessels.list(includeArchived: true).count
        target.vm.beginImport(data: data, fileName: "keelog-export-all-2026-11-26.json")
        let planned = try await Self.settled(target.vm)
        #expect(planned.refusal == nil)
        let plan = try #require(planned.plan)
        #expect(plan.canCommit)
        #expect(plan.report.inserted[.vessels] == 1)
        // Dry run: the target database has NOT changed.
        #expect(try await target.vessels.list(includeArchived: true).count == before)

        // The owner taps Import.
        await target.vm.commitImport()
        let after = try #require(target.vm.importTicket?.committed)
        #expect(after.inserted[.vessels] == 1)
        let names = try await target.vessels.list(includeArchived: true).map(\.name)
        #expect(names.contains("Windward"))
    }

    @MainActor
    @Test("re-importing the same file is all skips, still safe to import")
    func idempotentMerge() async throws {
        let t = try await Self.makeRig()
        _ = try await t.vessels.insert(Vessel(name: "Windward", year: 2019))
        await t.vm.prepareExport()
        let data = try #require(t.vm.exportTicket?.data)
        t.vm.beginImport(data: data, fileName: "again.json")
        let planned = try await Self.settled(t.vm)
        let plan = try #require(planned.plan)
        #expect(plan.canCommit)
        #expect((plan.report.inserted[.vessels] ?? 0) == 0)
        #expect((plan.report.skipped[.vessels] ?? 0) == 1)
    }

    @MainActor
    @Test("a file that isn't a Keelog export is refused in plain language, DB untouched")
    func refusalChangesNothing() async throws {
        let t = try await Self.makeRig()
        _ = try await t.vessels.insert(Vessel(name: "Keep Me"))
        t.vm.beginImport(data: Data("not json at all".utf8), fileName: "junk.json")
        let planned = try await Self.settled(t.vm)
        #expect(planned.plan == nil)
        let refusal = try #require(planned.refusal)
        #expect(refusal.lowercased().contains("keelog")
            || refusal.lowercased().contains("file"))
        // Nothing changed, and commit refuses without a plan.
        await t.vm.commitImport()
        #expect(try await t.vessels.list(includeArchived: true).map(\.name) == ["Keep Me"])
    }

    @MainActor
    @Test("switching merge/replace re-plans before anything is offered")
    func modeSwitchReplans() async throws {
        let t = try await Self.makeRig()
        let windward = try await t.vessels.insert(Vessel(name: "Windward", year: 2019))
        await t.vm.prepareExport()
        let data = try #require(t.vm.exportTicket?.data)
        // Own file, replace mode: the same boat would be cleared then
        // rewritten — the sheet's warning copy covers that honestly.
        t.vm.beginImport(data: data, fileName: "self.json")
        _ = try await Self.settled(t.vm)
        await t.vm.setImportMode(.replace)
        let planned = try await Self.settled(t.vm)
        #expect(planned.mode == .replace)
        let plan = try #require(planned.plan)
        #expect(plan.report.replacedVessels.contains(exportID(windward)))
        // Until the settle finished the plan was nil — proven by settled()
        // only ever returning once a fresh plan arrived.
    }

    /// docs/05: ids are lowercase-hyphenated UUIDs in the file.
    private func exportID(_ vessel: Vessel) -> String {
        vessel.id.uuidString.lowercased()
    }
}
