import Foundation
import Testing

@testable import KeelogPersistence
import KeelogDomain

@Suite("WorkItemRepo queries")
struct WorkItemRepoTests {
    @Test("work item round-trip preserves provenance JSON and all numerics")
    func roundTrip() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let system = try await seedSystem(db, vessel: vessel)
        let doc = try await seedDocument(db, vessel: vessel)
        let repo = WorkItemRepo(db: db)
        _ = try await TaskCodeRepo(db: db).seedBuiltinTaxonomy()
        let item = makeWorkItem(
            vessel: vessel, systemID: system.id, documentID: doc.id,
            description: "Replaced heat exchanger zinc anode — 3/4\" M16",
            provenance: Provenance(documentId: doc.id, page: 3, quote: "1 EA ZINC ANODE M16X3/4"),
            lineCost: 189.5
        )
        try await repo.insert(item)
        #expect(try await repo.fetch(id: item.id) == item)

        var edited = item
        edited.state = .confirmed
        edited.updatedAt = fixedDate("2026-02-20T08:00:00Z")
        edited.qty = 1
        edited.unitCost = 189.5
        #expect(try await repo.update(edited))
        let fetched = try await #require(repo.fetch(id: item.id))
        #expect(fetched.state == .confirmed)
        #expect(fetched.qty == 1)
        #expect(fetched.provenance == edited.provenance)
    }

    @Test("batch insert of 500 draft items in one transaction (card stress case)")
    func batchFiveHundred() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let repo = WorkItemRepo(db: db)
        _ = try await TaskCodeRepo(db: db).seedBuiltinTaxonomy()
        let day = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 1, day: 1))!
        let drafts = (0..<500).map { index in
            var item = makeWorkItem(vessel: vessel, state: .needsReview)
            item.id = UUID()
            item.description = "Draft line item #" + String(index)
            item.performedOn = day.addingTimeInterval(TimeInterval(index * 86_400))
            item.lineCost = Double(index)
            return item
        }
        #expect(try await repo.insertBatch(drafts) == 500)
        let all = try await repo.list(WorkItemQuery(vesselId: vessel.id))
        #expect(all.count == 500)
    }

    @Test("filters: vessel / system / date range / taskCode / state / free-text")
    func filters() async throws {
        let db = try await migratedMemoryDB()
        let boat = try await seedVessel(db, name: "A")
        let other = try await seedVessel(db, name: "B")
        let port = try await seedSystem(db, vessel: boat, name: "Port")
        let stbd = try await seedSystem(db, vessel: boat, name: "Stbd")
        let repo = WorkItemRepo(db: db)
        _ = try await TaskCodeRepo(db: db).seedBuiltinTaxonomy()
        let items = [
            makeWorkItem(vessel: boat, systemID: port.id, performedOn: "2026-01-10",
                         description: "Oil change port side", taskCode: "oil_change"),
            makeWorkItem(vessel: boat, systemID: stbd.id, performedOn: "2026-02-10",
                         description: "Fuel filter starboard", taskCode: "fuel_filter"),
            makeWorkItem(vessel: boat, systemID: port.id, performedOn: "2026-03-10",
                         description: "Impeller — check hoses", taskCode: "impeller",
                         state: .confirmed),
            makeWorkItem(vessel: other, systemID: nil, performedOn: "2026-04-10",
                         description: "Oil change other boat", taskCode: "oil_change"),
        ]
        for item in items { try await repo.insert(item) }

        #expect(try await repo.list(WorkItemQuery(vesselId: boat.id)).count == 3)
        #expect(try await repo.list(WorkItemQuery(systemId: port.id)).count == 2)
        let ranged = try await repo.list(
            WorkItemQuery(vesselId: boat.id, performedFrom: fixedDate("2026-02-01"), performedThrough: fixedDate("2026-03-31"))
        )
        #expect(ranged.map(\.description) == ["Impeller — check hoses", "Fuel filter starboard"])
        #expect(try await repo.list(WorkItemQuery(taskCode: "oil_change")).count == 2)
        #expect(try await repo.list(WorkItemQuery(state: .confirmed)).count == 1)
        let textHits = try await repo.list(WorkItemQuery(freeText: "impeller"))
        #expect(textHits.count == 1) // unicode em-dash nearby does not break LIKE
        // Newest-first ordering:
        let all = try await repo.list(WorkItemQuery(vesselId: boat.id))
        #expect(all.first?.performedOn == fixedDate("2026-03-10"))
    }

    @Test("bookkeeping lines hidden by default; totals exclude them (+ rejected, pendingEstimate)")
    func totalsExcludeNonMaintenance() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let repo = WorkItemRepo(db: db)
        _ = try await TaskCodeRepo(db: db).seedBuiltinTaxonomy()
        var bookkeeping = makeWorkItem(vessel: vessel, description: "Marina slip fee", isMaintenance: false)
        bookkeeping.lineCost = 500
        var maintenance = makeWorkItem(vessel: vessel, description: "Oil & filter")
        maintenance.lineCost = 200
        var rejected = makeWorkItem(vessel: vessel, description: "Bad extraction", state: .rejected)
        rejected.lineCost = 999
        var estimate = makeWorkItem(vessel: vessel, description: "Estimate for shaft seal", state: .pendingEstimate, source: .extraction)
        estimate.lineCost = 400
        for item in [bookkeeping, maintenance, rejected, estimate] { try await repo.insert(item) }

        // Default view hides the bookkeeping line; rejected and estimate rows
        // stay visible (the review queues own them) but never count in totals.
        let maintenanceOnly = try await repo.list(WorkItemQuery(vesselId: vessel.id))
        #expect(Set(maintenanceOnly.map(\.description)) == ["Oil & filter", "Bad extraction", "Estimate for shaft seal"])
        let everything = try await repo.list(WorkItemQuery(vesselId: vessel.id, includeNonMaintenance: true))
        #expect(everything.count == 4)

        // L2 rule (WI-010 fix): pendingEstimate excluded from *both* totals —
        // estimates are not maintenance spend even when non-maintenance
        // lines are included.
        #expect(try await repo.totalCost(vesselID: vessel.id) == 200)
        #expect(try await repo.totalCost(vesselID: vessel.id, includeNonMaintenance: true) == 700)
    }

    @Test("totalCost excludes pendingEstimate rows (L2 ruling)")
    func totalCostExcludesPendingEstimate() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let repo = WorkItemRepo(db: db)
        _ = try await TaskCodeRepo(db: db).seedBuiltinTaxonomy()
        var estimate = makeWorkItem(vessel: vessel, description: "Quote: regear drive", state: .pendingEstimate)
        estimate.lineCost = 1_500
        var confirmed = makeWorkItem(vessel: vessel, description: "Replaced impeller", state: .confirmed)
        confirmed.lineCost = 189.50
        try await repo.insert(estimate)
        try await repo.insert(confirmed)
        #expect(try await repo.totalCost(vesselID: vessel.id) == 189.50)
        // Confirming the estimate (the only legal way it counts) moves it in.
        var promoted = estimate
        promoted.state = .confirmed
        #expect(try await repo.update(promoted))
        #expect(try await repo.totalCost(vesselID: vessel.id) == 1_689.50)
    }

    @Test("delete-by-document returns count; pendingEstimates query")
    func deleteByDocumentAndPendingEstimates() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let doc = try await seedDocument(db, vessel: vessel)
        let repo = WorkItemRepo(db: db)
        _ = try await TaskCodeRepo(db: db).seedBuiltinTaxonomy()
        try await repo.insert(makeWorkItem(vessel: vessel, documentID: doc.id))
        try await repo.insert(makeWorkItem(vessel: vessel, documentID: doc.id, description: "second line"))
        try await repo.insert(makeWorkItem(vessel: vessel, documentID: nil, description: "manual entry", state: .pendingEstimate, source: .manual))

        #expect(try await repo.pendingEstimates(vesselID: vessel.id).count == 1)
        #expect(try await repo.pendingEstimates().count == 1)
        #expect(try await repo.list(documentID: doc.id).count == 2)
        #expect(try await repo.delete(documentID: doc.id) == 2)
        #expect(try await repo.list(documentID: doc.id).isEmpty)
        #expect(try await repo.list(WorkItemQuery(vesselId: vessel.id)).count == 1)
    }

    @Test("invalid enum string in DB surfaces KeelogError.storageCorrupt(id:)")
    func corruptEnumRow() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let itemID = UUID()
        try await db.run(
            "INSERT INTO work_items(id, vessel_id, performed_on, description, state, source,"
                + " created_at, updated_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?);",
            params: [
                itemID.uuidString, vessel.id.uuidString, "2026-01-01", "mystery",
                "quantumState", "manual", "2026-01-01T00:00:00Z", "2026-01-01T00:00:00Z",
            ]
        )
        await #expect(throws: KeelogError.storageCorrupt(id: itemID.uuidString)) {
            _ = try await WorkItemRepo(db: db).fetch(id: itemID)
        }
    }

    @Test("corrupt provenance blob surfaces KeelogError.storageCorrupt(id:)")
    func corruptProvenanceRow() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let itemID = UUID()
        try await db.run(
            "INSERT INTO work_items(id, vessel_id, performed_on, description, state, source,"
                + " provenance, created_at, updated_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?);",
            params: [
                itemID.uuidString, vessel.id.uuidString, "2026-01-01", "ok row",
                "confirmed", "manual", "{not json",
                "2026-01-01T00:00:00Z", "2026-01-01T00:00:00Z",
            ]
        )
        await #expect(throws: KeelogError.storageCorrupt(id: itemID.uuidString)) {
            _ = try await WorkItemRepo(db: db).fetch(id: itemID)
        }
    }
}

@Suite("HourRepo latest ≤ date mirrors HoursResolver")
struct HourMirrorTests {
    @Test("timeline is oldest-first")
    func timelineOrder() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let system = try await seedSystem(db, vessel: vessel)
        let repo = HourRepo(db: db)
        for (day, hours) in [("2026-03-01", 300.0), ("2026-01-01", 100.0), ("2026-02-01", 200.0)] {
            try await repo.insert(HourEntry(
                vesselId: vessel.id, systemId: system.id, hours: hours,
                recordedOn: fixedDate(day), source: .manual, confirmed: true
            ))
        }
        let timeline = try await repo.timeline(vesselID: vessel.id, systemID: system.id)
        #expect(timeline.map(\.hours) == [100, 200, 300])
    }

    @Test("latest(onOrBefore:) — inclusive boundary, larger-on-tie, ignores unconfirmed")
    func latestSemantics() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let system = try await seedSystem(db, vessel: vessel)
        let repo = HourRepo(db: db)
        func add(_ day: String, _ hours: Double, confirmed: Bool = true) async throws {
            try await repo.insert(HourEntry(
                vesselId: vessel.id, systemId: system.id, hours: hours,
                recordedOn: fixedDate(day), source: .manual, confirmed: confirmed
            ))
        }
        try await add("2026-01-01", 100)
        try await add("2026-02-15", 250)
        try await add("2026-02-15", 240) // same-day tie, smaller
        try await add("2026-04-01", 400) // after the query window
        try await add("2026-02-20", 300, confirmed: false) // never counts (HoursResolver)

        let atBoundary = try await #require(repo.latest(onOrBefore: fixedDate("2026-02-15"), systemID: system.id))
        #expect(atBoundary.hours == 250) // inclusive + larger-wins
        let before = try await #require(repo.latest(onOrBefore: fixedDate("2026-02-14"), systemID: system.id))
        #expect(before.hours == 100)
        let none = try await repo.latest(onOrBefore: fixedDate("2025-12-31"), systemID: system.id)
        #expect(none == nil) // never fabricate
    }

    @Test("SQL mirror agrees with the pure HoursResolver on generated entries")
    func mirrorMatchesResolver() async throws {
        let db = try await migratedMemoryDB()
        let vessel = try await seedVessel(db)
        let system = try await seedSystem(db, vessel: vessel)
        let repo = HourRepo(db: db)
        var entries: [HourEntry] = []
        var rng = IndexDist()
        for dayOffset in 0..<40 {
            let day = fixedDate("2026-01-01").addingTimeInterval(TimeInterval(dayOffset * 86_400))
            let entry = HourEntry(
                vesselId: vessel.id, systemId: system.id,
                hours: rng.next(), recordedOn: day, source: .manual,
                confirmed: dayOffset % 3 != 0 // unconfirmed every third day
            )
            entries.append(entry)
            try await repo.insert(entry)
        }
        // A second system's entries must not leak into the answer.
        let other = try await seedSystem(db, vessel: vessel, kind: .genset, name: "Genset")
        try await repo.insert(HourEntry(
            vesselId: vessel.id, systemId: other.id, hours: 9_999,
            recordedOn: fixedDate("2026-02-10"), source: .manual, confirmed: true
        ))
        entries.append(HourEntry(
            id: UUID(), vesselId: vessel.id, systemId: other.id, hours: 9_999,
            recordedOn: fixedDate("2026-02-10"), source: .manual, confirmed: true
        ))

        for dayOffset in stride(from: -2, to: 42, by: 3) {
            let query = fixedDate("2026-01-01").addingTimeInterval(TimeInterval(dayOffset * 86_400))
            let expected = HoursResolver.hours(at: query, systemId: system.id, entries: entries)
            let actual = try await repo.latest(onOrBefore: query, systemID: system.id)?.hours
            #expect(actual == expected, "day offset \(dayOffset)")
        }
    }
}

/// Tiny deterministic pseudo-random generator (no external state, stable
/// across runs — property-style test without flakes).
struct IndexDist {
    private var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    mutating func next() -> Double {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double(state >> 40) / 1_000
    }
}
