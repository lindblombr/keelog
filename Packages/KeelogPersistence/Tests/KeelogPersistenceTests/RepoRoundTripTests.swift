import Foundation
import Testing

@testable import KeelogPersistence
import KeelogDomain

/// Per-repo round-trips against `:memory:` (WI-004 card test list).
@Suite("repository round-trips")
struct RepoRoundTripTests {
    // MARK: Vessels + systems

    @Test("vessel insert/fetch/update round-trip preserves every field")
    func vesselRoundTrip() async throws {
        let db = try await migratedMemoryDB()
        let repo = VesselRepo(db: db)
        var vessel = Vessel(
            name: "Serenity", make: "Tahoe", model: "440", year: 1987,
            hullId: "T440XXX887", notes: "raw-water hose due",
            archived: false, createdAt: fixedDate("2026-01-02T10:30:00Z")
        )
        try await repo.insert(vessel)
        let fetched = try await #require(repo.fetch(id: vessel.id))
        #expect(fetched == vessel)

        vessel.archived = true
        vessel.year = 1988
        #expect(try await repo.update(vessel))
        let updated = try await #require(repo.fetch(id: vessel.id))
        #expect(updated.archived)
        #expect(updated.year == 1988)
        #expect(!(try await repo.update(Vessel(name: "ghost"))))
    }

    @Test("vessel list honours the archived filter; delete works")
    func vesselArchivedFilter() async throws {
        let db = try await migratedMemoryDB()
        let repo = VesselRepo(db: db)
        let live = try await repo.insert(Vessel(name: "Live"))
        let dead = try await repo.insert(Vessel(name: "Sold"))
        _ = try await repo.setArchived(id: dead.id, archived: true)

        let visible = try await repo.list()
        #expect(visible.map(\.id) == [live.id])
        let everything = try await repo.list(includeArchived: true)
        #expect(everything.count == 2)
        let onlyArchived = try await repo.list(showArchivedOnly: true)
        #expect(onlyArchived.map(\.id) == [dead.id])

        #expect(try await repo.delete(id: live.id))
        #expect(!(try await repo.delete(id: live.id)))
    }

    @Test("systems are ordered by sort")
    func systemsOrdered() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let repo = SystemRepo(db: db)
        _ = try await repo.insert(SystemNode(vesselId: vessel.id, kind: .hull, name: "Hull", sort: 2))
        _ = try await repo.insert(SystemNode(vesselId: vessel.id, kind: .engine, name: "Port engine", sort: 0))
        _ = try await repo.insert(SystemNode(vesselId: vessel.id, kind: .genset, name: "Genset", sort: 1))
        let list = try await repo.list(vesselID: vessel.id)
        #expect(list.map(\.name) == ["Port engine", "Genset", "Hull"])
        let system = try await #require(repo.fetch(id: list[1].id))
        #expect(system.kind == .genset)
    }

    // MARK: Documents + invoices

    @Test("document round-trip keeps status, classification, provenance blob, raw payload")
    func documentRoundTrip() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let repo = DocumentRepo(db: db)
        let basis = Provenance(documentId: nil, page: 1, quote: "TOTAL DUE 1,497.39")
        let doc = VesselDocument(
            kind: .invoice, filename: "marsh-marine.pdf", mime: "application/pdf",
            sha256: String(repeating: "ab", count: 32), storedPath: "documents/ab.pdf",
            importedAt: fixedDate("2026-03-01T12:00:00Z"), status: .pending,
            classBasis: basis, rawExtraction: "{\"vendor\":\"Marsh Marine\"}"
        )
        try await repo.insert(doc)
        let fetched = try await #require(repo.fetch(id: doc.id))
        #expect(fetched == doc)

        #expect(try await repo.setStatus(id: doc.id, status: .queued))
        #expect(try await repo.fetch(id: doc.id)?.status == .queued)
        #expect(try await repo.setVessel(id: doc.id, vesselID: vessel.id))
        #expect(try await repo.fetch(id: doc.id)?.vesselId == vessel.id)
        #expect(try await repo.setClassification(id: doc.id, docClass: .finalInvoice, classBasis: basis))
        let classified = try await #require(repo.fetch(id: doc.id))
        #expect(classified.docClass == .finalInvoice)
        #expect(classified.classBasis == basis)
        #expect(try await repo.setRawExtraction(id: doc.id, raw: nil))
        #expect(try await repo.fetch(id: doc.id)?.rawExtraction == nil)
    }

    @Test("findBySha hits the unique index collision as KeelogError.duplicate")
    func documentShaUniqueness() async throws {
        let db = try await migratedMemoryDB()
        let repo = DocumentRepo(db: db)
        let sha = String(repeating: "cd", count: 32)
        _ = try await seedDocument(db, sha: sha)
        let collision = VesselDocument(
            kind: .other, filename: "again.png", mime: "image/png", sha256: sha,
            storedPath: "documents/again.png"
        )
        await #expect(throws: KeelogError.duplicate(what: "document sha256 " + sha)) {
            try await repo.insert(collision)
        }
        let found = try await repo.findBySha(sha)
        #expect(found?.storedPath != nil)
        #expect(try await repo.isReferenced(sha256: sha))
        #expect(!(try await repo.isReferenced(sha256: String(repeating: "00", count: 32))))
    }

    @Test("documents list filters by vessel and kind, newest first")
    func documentListFilters() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let repo = DocumentRepo(db: db)
        let invoiceOld = VesselDocument(
            vesselId: vessel.id, kind: .invoice, filename: "old.pdf", mime: "application/pdf",
            sha256: UUID().uuidString, storedPath: "documents/a.pdf",
            importedAt: fixedDate("2026-01-01T00:00:00Z")
        )
        let invoiceNew = VesselDocument(
            vesselId: vessel.id, kind: .invoice, filename: "new.pdf", mime: "application/pdf",
            sha256: UUID().uuidString, storedPath: "documents/b.pdf",
            importedAt: fixedDate("2026-02-01T00:00:00Z")
        )
        let manual = VesselDocument(
            vesselId: vessel.id, kind: .manual, manualKind: .owner, filename: "manual.pdf",
            mime: "application/pdf", sha256: UUID().uuidString, storedPath: "documents/c.pdf",
            importedAt: fixedDate("2026-03-01T00:00:00Z")
        )
        for doc in [invoiceOld, invoiceNew, manual] { try await repo.insert(doc) }
        let all = try await repo.list(vesselID: vessel.id)
        #expect(all.map(\.filename) == ["manual.pdf", "new.pdf", "old.pdf"])
        let invoices = try await repo.list(vesselID: vessel.id, kind: .invoice)
        #expect(invoices.map(\.filename) == ["new.pdf", "old.pdf"])
    }

    @Test("invoice upsert replaces the header; dedupe key lookup + collision")
    func invoiceUpsertAndDedupe() async throws {
        let db = try await migratedMemoryDB()
        let doc = try await seedDocument(db)
        let repo = InvoiceRepo(db: db)
        var header = InvoiceHeader(
            documentId: doc.id, vendor: "Marsh Marine", invoiceNo: "#9282",
            invoiceDate: fixedDate("2026-02-10"), subtotal: 1400, tax: 97.39,
            total: 1497.39, currency: "USD", paymentStatus: .paid,
            dedupeKey: "marshmarine|9282|2026-02-10|1497.39"
        )
        try await repo.upsert(header)
        let fetched = try await #require(repo.fetch(documentId: doc.id))
        #expect(fetched.vendor == "Marsh Marine")
        #expect(fetched.invoiceDate == fixedDate("2026-02-10"))
        #expect(fetched.total == 1497.39)

        header.vendor = "Marsh Marine LLC"
        header.paymentStatus = .unknown
        try await repo.upsert(header)
        let updated = try await #require(repo.fetch(documentId: doc.id))
        #expect(updated.vendor == "Marsh Marine LLC")
        #expect((try await repo.matchesDedupe(header.dedupeKey))?.documentId == doc.id)
        #expect(try await repo.matchesDedupe("nonexistent|key") == nil)

        // Another document with the same normalized key violates inv_dedupe.
        let other = try await seedDocument(db)
        let rival = InvoiceHeader(documentId: other.id, dedupeKey: header.dedupeKey)
        await #expect(throws: KeelogError.duplicate(what: "invoice dedupe key " + header.dedupeKey)) {
            try await repo.upsert(rival)
        }
    }

    // MARK: Hours

    @Test("hour entry round-trip keeps source/note/confirmed")
    func hourRoundTrip() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let system = try await seedSystem(db, vessel: vessel)
        let repo = HourRepo(db: db)
        let entry = HourEntry(
            vesselId: vessel.id, systemId: system.id, hours: 412.7,
            recordedOn: fixedDate("2026-01-20"), source: .extracted,
            note: "from invoice meter line", confirmed: false
        )
        try await repo.insert(entry)
        #expect(try await repo.fetch(id: entry.id) == entry)
        #expect(try await repo.setConfirmed(id: entry.id, confirmed: true))
        #expect(try await repo.fetch(id: entry.id)?.confirmed == true)
    }

    // MARK: Maintenance / parts / matches / task codes

    @Test("maintenance item round-trip keeps JSON array, triggers, basis/state, provenance")
    func maintenanceRoundTrip() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let system = try await seedSystem(db, vessel: vessel)
        let repo = MaintenanceRepo(db: db)
        _ = try await TaskCodeRepo(db: db).seedBuiltinTaxonomy()
        let item = MaintenanceItem(
            vesselId: vessel.id, systemId: system.id,
            title: "Impeller every 2 years or 200 h",
            detail: "also check thermostat", taskCode: "impeller",
            partNumbers: ["18-6342", "18-6343"],
            intervalMonths: 24, intervalHours: 200, dueMonth: 4, warnDays: 45,
            baselineDate: fixedDate("2025-04-01"), baselineHours: 12.5,
            basis: .manual, state: .needsReview,
            provenance: Provenance(documentId: nil, page: 41, quote: "impeller every two seasons", sourceName: "Owner manual"),
            enabled: true
        )
        try await repo.insert(item)
        let fetched = try await #require(repo.fetch(id: item.id))
        #expect(fetched == item)
        #expect(fetched.interval == Interval(months: 24, hours: 200, calendarMonth: 4))

        #expect(try await repo.setEnabled(id: item.id, enabled: false))
        #expect(try await repo.list(vesselID: vessel.id, state: nil, enabledOnly: true).isEmpty)
        _ = try await repo.update(variant(of: fetched, state: .confirmed, enabled: true))
        #expect(try await repo.list(vesselID: vessel.id).count == 1)
    }

    @Test("parts index round-trip, case-insensitive part lookup, delete-by-document")
    func partsRoundTrip() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let doc = try await seedDocument(db, vessel: vessel)
        let repo = PartsRepo(db: db)
        let part = PartRef(
            vesselId: vessel.id, documentId: doc.id, partNumber: "18-6342",
            name: "Impeller kit", provenance: Provenance(documentId: doc.id, page: 1, quote: "P/N 18-6342")
        )
        try await repo.insert(part)
        #expect(try await repo.fetch(id: part.id) == part)
        let hits = try await repo.matching(partNumber: "18-6342".uppercased(), vesselID: vessel.id)
        #expect(hits.count == 1)
        let byDoc = try await repo.list(vesselID: vessel.id, documentID: doc.id)
        #expect(byDoc.map(\.id) == [part.id])
        #expect(try await repo.delete(documentID: doc.id) == 1)
        #expect(try await repo.list(vesselID: vessel.id).isEmpty)
    }

    @Test("parts update rewrites every stored column; missing id reports false")
    func partsUpdate() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let otherVessel = try await seedVessel(db, name: "Second boat")
        let system = try await seedSystem(db, vessel: vessel)
        let doc = try await seedDocument(db, vessel: vessel)
        let repo = PartsRepo(db: db)
        let part = PartRef(
            vesselId: vessel.id, documentId: doc.id, partNumber: "18-6342",
            name: "Impeller kit", provenance: Provenance(documentId: doc.id, page: 1, quote: "P/N 18-6342"),
            category: "Engine"
        )
        try await repo.insert(part)

        var edited = part
        edited.documentId = nil
        edited.partNumber = "18-6094"
        edited.name = "Thermostat"
        edited.systemId = system.id
        edited.provenance = nil
        edited.category = "Hull"
        // SchemaV6 storage-local columns ride the same full-row write.
        edited.notes = "Spin-on oil filter for the port engine."
        edited.notesDraft = "Sits behind the raw-water pump cover."
        edited.offersJSON = "[{\"retailer\":\"West Marine\",\"title\":\"Oil filter 18-6094\"}]"
        edited.offersAt = KeelogDate.parseDateTime("2026-11-27T09:00:00Z")
        // SchemaV7 storage-local columns likewise.
        edited.fitment = "Mercruiser 4.3 MPI"
        edited.partsGroup = "Group 7 — Steering and Controls"
        #expect(try await repo.update(edited))

        let fetched = try await repo.fetch(id: part.id)
        // `==` ignores the storage-local fields (interchange-round-trip
        // rule) — each is asserted separately.
        #expect(fetched == edited)
        #expect(fetched?.category == "Hull")
        #expect(fetched?.notes == "Spin-on oil filter for the port engine.")
        #expect(fetched?.notesDraft == "Sits behind the raw-water pump cover.")
        #expect(fetched?.offersJSON == "[{\"retailer\":\"West Marine\",\"title\":\"Oil filter 18-6094\"}]")
        #expect(fetched?.offersAt == KeelogDate.parseDateTime("2026-11-27T09:00:00Z"))
        #expect(fetched?.fitment == "Mercruiser 4.3 MPI")
        #expect(fetched?.partsGroup == "Group 7 — Steering and Controls")
        // A move to another vessel's id keeps the row keyed by id.
        edited.documentId = nil
        edited.vesselId = otherVessel.id
        #expect(try await repo.update(edited))
        #expect(try await repo.list(vesselID: vessel.id).isEmpty)
        #expect(try await repo.list(vesselID: otherVessel.id).map(\.id) == [part.id])
        // Unknown id: false, nothing written.
        #expect(try await repo.update(PartRef(id: UUID(), vesselId: vessel.id)) == false)
    }

    @Test("match upsert on a pair updates method/score/confirmed; pair fetch works")
    func matchUpsert() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let system = try await seedSystem(db, vessel: vessel)
        let doc = try await seedDocument(db, vessel: vessel)
        let maintenance = try await MaintenanceRepo(db: db).insert(
            MaintenanceItem(vesselId: vessel.id, systemId: system.id, title: "Impeller", basis: .user, state: .confirmed)
        )
        _ = try await TaskCodeRepo(db: db).seedBuiltinTaxonomy()
        let work = try await WorkItemRepo(db: db).insert(makeWorkItem(vessel: vessel, documentID: doc.id))
        let repo = MatchRepo(db: db)
        let pair = WorkMatch(maintenanceItemId: maintenance.id, workItemId: work.id, method: .taxonomy, score: 0.62)
        try await repo.upsert(pair)
        let stored = try await #require(repo.fetch(maintenanceItemID: maintenance.id, workItemID: work.id))
        #expect(stored.method == .taxonomy)

        // Re-run with a better verdict — same pair, updated columns (card).
        let upgrade = WorkMatch(
            id: stored.id, maintenanceItemId: maintenance.id, workItemId: work.id,
            method: .partNumber, score: 1.0
        )
        try await repo.upsert(upgrade)
        let after = try await #require(repo.fetch(maintenanceItemID: maintenance.id, workItemID: work.id))
        #expect(after.method == .partNumber)
        #expect(after.score == 1.0)
        #expect(!(after.confirmed))
        #expect(try await repo.confirm(id: after.id))
        #expect(try await repo.fetch(id: after.id)?.confirmed == true)
        #expect(try await repo.list(maintenanceItemID: maintenance.id).count == 1)
        #expect(try await repo.delete(maintenanceItemID: maintenance.id) == 1)
    }

    @Test("task code repo fetch/list/delete round-trip (user codes included)")
    func taskCodeRoundTrip() async throws {
        let db = try await migratedMemoryDB()
        let repo = TaskCodeRepo(db: db)
        _ = try await repo.seedBuiltinTaxonomy()
        _ = try await repo.upsert(TaskCode(code: "zfc_service", label: "ZF box service", group: "Drivetrain"))
        let user = try await #require(repo.fetch(code: "zfc_service"))
        #expect(!(user.builtin))
        let group = try await repo.list(group: "Drivetrain")
        #expect(group.contains { $0.code == "zfc_service" })
        #expect(try await repo.delete(code: "zfc_service"))
    }

    // MARK: Settings

    @Test("typed settings round-trip; currentVesselId and askEveryImport defaults")
    func settingsTypedKeys() async throws {
        let db = try await migratedMemoryDB()
        let repo = SettingsRepo(db: db)
        // Defaults before anything is stored.
        #expect(try await repo.askEveryImport() == true)
        #expect(try await repo.currentVesselId() == nil)

        let vessel = try await seedVessel(db)
        try await repo.setCurrentVesselId(vessel.id)
        #expect(try await repo.currentVesselId() == vessel.id)
        try await repo.setAskEveryImport(false)
        #expect(try await repo.askEveryImport() == false)

        try await repo.setInt("chunkOverlap", to: 3)
        #expect(try await repo.int(forKey: "chunkOverlap") == 3)
        try await repo.setDouble("matchThreshold", to: 0.75)
        #expect(try await repo.double(forKey: "matchThreshold") == 0.75)
        try await repo.setUUID("someEndpointId", to: vessel.id)
        #expect(try await repo.uuid(forKey: "someEndpointId") == vessel.id)

        // set nil deletes → default returns
        try await repo.setCurrentVesselId(nil)
        #expect(try await repo.currentVesselId() == nil)
        let all = try await repo.all()
        #expect(all.keys.contains("askEveryImport"))

        // Stored raw strings are tolerant on read.
        try await repo.setString(SettingsKey.askEveryImport.rawValue, to: "0")
        #expect(try await repo.askEveryImport() == false)
    }

    private func variant(of item: MaintenanceItem, state: MaintenanceItem.State, enabled: Bool) -> MaintenanceItem {
        var copy = item
        copy.state = state
        copy.enabled = enabled
        return copy
    }
}
