import Foundation
import KeelogDomain
import KeelogPersistence
import Testing

@testable import KeelogPipelines

/// WI-007 headless intake tests (card list): happy drop, duplicate refusal
/// naming vessel + import date, unsupported-type refusal, the vessel-prompt
/// decision matrix (3 settings states), manual routing, prompt follow-up
/// (existing / create-new with engine chips), and 20-file non-blocking.

// MARK: - Happy path

@Test("Happy drop: stored copy + pending→queued row + invoiceExtract job")
func happyDrop() async throws {
    let h = try await makeIntakeHarness()
    let vessel = try await seedVessel(h)
    try await h.settings.setCurrentVesselId(vessel.id)
    try await h.settings.setAskEveryImport(false)
    let pdf = try writeFixturePDF(in: h.storeRoot.appendingPathComponent("inbox"), name: "Invoice 9282.pdf")

    let outcomes = await h.pipeline.ingest(urls: [pdf], via: .drop, policy: .invoice())
    #expect(outcomes.count == 1)
    guard case let .imported(documentId, jobID, needsVessel) = outcomes[0] else {
        Issue.record("expected .imported, got \(outcomes[0])"); return
    }
    #expect(jobID != nil)
    #expect(!needsVessel)

    let doc = try #require(await h.documents.fetch(id: documentId))
    #expect(doc.vesselId == vessel.id)
    #expect(doc.kind == .invoice)
    #expect(doc.status == .queued)          // pending on insert, queued on enqueue
    #expect(doc.filename == "Invoice 9282.pdf")
    #expect(doc.mime == "application/pdf")
    #expect(doc.sha256.count == 64 && doc.sha256.allSatisfy(\.isHexDigit))
    #expect(doc.storedPath == "documents/" + doc.sha256 + ".pdf")
    #expect(doc.importedAt == h.clock.now)
    #expect(await h.store.exists(sha256: doc.sha256))

    let unwrappedJobID = try #require(jobID)
    let job = try #require(await h.jobs.fetch(id: unwrappedJobID))
    #expect(job.kind == .invoiceExtract)
    #expect(job.state == .queued)           // no handler registered yet
    #expect(job.vesselId == vessel.id)
    #expect(job.payload.contains(doc.id.uuidString))
}

// MARK: - Duplicate refusal

@Test("Duplicate SHA refusal names the existing vessel + first import date")
func duplicateRefusal() async throws {
    let h = try await makeIntakeHarness()
    let vessel = try await seedVessel(h, name: "Sea Ray 280")
    try await h.settings.setCurrentVesselId(vessel.id)
    try await h.settings.setAskEveryImport(false)
    let inbox = h.storeRoot.appendingPathComponent("inbox")
    // Same bytes, different filename — dedupe is content, not name (L8).
    let first = try writeFixturePDF(in: inbox, name: "Invoice 9282.pdf", contents: "COASTAL-WAVE-9282")
    let second = try writeFixturePDF(in: inbox, name: "scan-copy.pdf", contents: "COASTAL-WAVE-9282")

    let firstOutcomes = await h.pipeline.ingest(urls: [first], via: .drop, policy: .invoice())
    guard case let .imported(documentId, _, _) = firstOutcomes[0] else {
        Issue.record("first import should succeed"); return
    }

    // Move the clock: the refusal must name the FIRST import's date.
    h.clock.set(isoDate("2026-04-18T08:30:00Z"))
    let rejected = await h.pipeline.ingest(urls: [second], via: .menu, policy: .invoice())
    guard case let .duplicateOf(dupID, filename, vesselName, importedAt) = rejected[0] else {
        Issue.record("expected .duplicateOf, got \(rejected[0])"); return
    }
    #expect(dupID == documentId)
    #expect(filename == "Invoice 9282.pdf")
    #expect(vesselName == "Sea Ray 280")
    #expect(importedAt == isoDate("2026-03-01T10:00:00Z"))

    // Nothing doubled: one documents row, one store retain.
    let rows = try await h.documents.list(vesselID: vessel.id)
    #expect(rows.count == 1)
    let sha = try #require(await h.documents.fetch(id: documentId)).sha256
    #expect(await h.store.referenceCount(sha256: sha) == 1)
}

// MARK: - Unsupported type

@Test("Unsupported types are refused specifically — nothing silently vanishes")
func unsupportedTypes() async throws {
    let h = try await makeIntakeHarness()
    let vessel = try await seedVessel(h)
    try await h.settings.setCurrentVesselId(vessel.id)
    try await h.settings.setAskEveryImport(false)
    let inbox = h.storeRoot.appendingPathComponent("inbox")
    let notes = try writeFixtureFile(in: inbox, name: "notes.txt")
    let noExt = try writeFixtureFile(in: inbox, name: "README")
    let folder = inbox.appendingPathComponent("papers", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    let outcomes = await h.pipeline.ingest(urls: [notes, noExt, folder], via: .drop, policy: .invoice())
    #expect(outcomes == [
        .unsupported(reason: "txt"),
        .unsupported(reason: "missing"),
        .unsupported(reason: "folder"),
    ])
    let rows = try await h.documents.list(vesselID: vessel.id)
    #expect(rows.isEmpty)
    let jobs = try await h.jobs.list(includeFinished: true)
    #expect(jobs.isEmpty)
}

@Test("Every FR-2 extension imports (pdf/jpeg/png/tiff/heic)")
func allSupportedExtensions() async throws {
    let h = try await makeIntakeHarness()
    let vessel = try await seedVessel(h)
    try await h.settings.setCurrentVesselId(vessel.id)
    try await h.settings.setAskEveryImport(false)
    let inbox = h.storeRoot.appendingPathComponent("inbox")
    let names = ["a.pdf", "b.jpg", "c.png", "d.tif", "e.heic"]
    var urls: [URL] = []
    for name in names { urls.append(try writeFixtureFile(in: inbox, name: name)) }

    let outcomes = await h.pipeline.ingest(urls: urls, via: .drop, policy: .invoice())
    for outcome in outcomes {
        guard case .imported = outcome else {
            Issue.record("all FR-2 types must import, got \(outcome)"); break
        }
    }
    let mimes = Set(try await h.documents.list(vesselID: vessel.id).map(\.mime))
    #expect(mimes == ["application/pdf", "image/jpeg", "image/png", "image/tiff", "image/heic"])
}

// MARK: - Vessel prompt decision matrix (SettingsRepo truth)

@Test("Prompt matrix 1/3: askEveryImport default (unset ⇒ ask) prompts")
func promptMatrixAskDefault() async throws {
    let h = try await makeIntakeHarness()
    let vessel = try await seedVessel(h)
    // A current vessel EXISTS but askEveryImport is unset (= ask).
    try await h.settings.setCurrentVesselId(vessel.id)
    let pdf = try writeFixturePDF(in: h.storeRoot.appendingPathComponent("inbox"), name: "i.pdf")

    let outcomes = await h.pipeline.ingest(urls: [pdf], via: .drop, policy: .invoice())
    guard case let .imported(documentId, jobID, needsVessel) = outcomes[0] else {
        Issue.record("expected .imported"); return
    }
    #expect(needsVessel)
    #expect(jobID == nil)
    let doc = try #require(await h.documents.fetch(id: documentId))
    #expect(doc.vesselId == nil)            // never mis-assigned before the answer
    #expect(doc.status == .pending)
    #expect(try await h.jobs.list(includeFinished: true).isEmpty)
}

@Test("Prompt matrix 2/3: ask off + current vessel ⇒ auto-assigns EXACTLY it")
func promptMatrixAutoAssign() async throws {
    let h = try await makeIntakeHarness()
    let vessel = try await seedVessel(h)
    try await h.settings.setCurrentVesselId(vessel.id)
    try await h.settings.setAskEveryImport(false)
    let pdf = try writeFixturePDF(in: h.storeRoot.appendingPathComponent("inbox"), name: "i.pdf")

    let outcomes = await h.pipeline.ingest(urls: [pdf], via: .drop, policy: .invoice())
    guard case let .imported(documentId, jobID, needsVessel) = outcomes[0] else {
        Issue.record("expected .imported"); return
    }
    #expect(!needsVessel)
    // FR-1/FR-2 acceptance: final row vessel_id is exactly the current vessel.
    let doc = try #require(await h.documents.fetch(id: documentId))
    #expect(doc.vesselId == vessel.id)
    #expect(doc.status == .queued)
    let unwrappedJobID = try #require(jobID)
    let job = try #require(await h.jobs.fetch(id: unwrappedJobID))
    #expect(job.vesselId == vessel.id)
    #expect(try await h.settings.currentVesselId() == vessel.id)
}

@Test("Prompt matrix 3/3: ask off but NO current vessel ⇒ still prompts")
func promptMatrixNoCurrentVessel() async throws {
    let h = try await makeIntakeHarness()
    try await seedVessel(h)                   // boats exist, none is "current"
    try await h.settings.setAskEveryImport(false)
    let pdf = try writeFixturePDF(in: h.storeRoot.appendingPathComponent("inbox"), name: "i.pdf")

    let outcomes = await h.pipeline.ingest(urls: [pdf], via: .drop, policy: .invoice())
    guard case let .imported(_, jobID, needsVessel) = outcomes[0] else {
        Issue.record("expected .imported"); return
    }
    #expect(needsVessel)
    #expect(jobID == nil)
}

@Test("Prompt override: explicit policy assignment skips the matrix")
func explicitAssignmentSkipsMatrix() async throws {
    let h = try await makeIntakeHarness()
    let vessel = try await seedVessel(h)      // askEveryImport stays default (ask)
    let pdf = try writeFixturePDF(in: h.storeRoot.appendingPathComponent("inbox"), name: "i.pdf")

    let outcomes = await h.pipeline.ingest(
        urls: [pdf], via: .menu, policy: .invoice(vessel: .existing(vessel.id))
    )
    guard case let .imported(documentId, _, needsVessel) = outcomes[0] else {
        Issue.record("expected .imported"); return
    }
    #expect(!needsVessel)
    let doc = try #require(await h.documents.fetch(id: documentId))
    #expect(doc.vesselId == vessel.id)
    // Unknown vessel ids are caller errors, not silent drops.
    let ghost = UUID()
    await #expect(throws: IntakeError.unknownVessel(ghost.uuidString)) {
        try await h.pipeline.assignVessel(.existing(ghost), to: [])
    }
}

// MARK: - Prompt follow-up (sheet actions)

@Test("Prompt answer: existing vessel ⇒ row vessel exact, invoice enqueued, current set")
func promptAnswerExisting() async throws {
    let h = try await makeIntakeHarness()
    let vessel = try await seedVessel(h, name: "Wind Dancer")
    let pdf = try writeFixturePDF(in: h.storeRoot.appendingPathComponent("inbox"), name: "i.pdf")
    let outcomes = await h.pipeline.ingest(urls: [pdf], via: .drop, policy: .invoice())
    guard case let .imported(documentId, _, true) = outcomes[0] else {
        Issue.record("expected needsVessel import"); return
    }

    let assigned = try await h.pipeline.assignVessel(.existing(vessel.id), to: [documentId])
    #expect(assigned == vessel.id)
    let doc = try #require(await h.documents.fetch(id: documentId))
    #expect(doc.vesselId == vessel.id)        // final row vessel — never mis-assigned
    #expect(doc.status == .queued)
    let jobs = try await h.jobs.list(includeFinished: true)
    #expect(jobs.count == 1)
    #expect(jobs[0].kind == .invoiceExtract)
    #expect(jobs[0].vesselId == vessel.id)
    #expect(try await h.settings.currentVesselId() == vessel.id)
}

@Test("Prompt answer: create-new with engine quick-add chips")
func promptAnswerNewVessel() async throws {
    let h = try await makeIntakeHarness()
    let pdf = try writeFixturePDF(in: h.storeRoot.appendingPathComponent("inbox"), name: "i.pdf")
    let outcomes = await h.pipeline.ingest(urls: [pdf], via: .drop, policy: .invoice())
    guard case let .imported(documentId, _, true) = outcomes[0] else {
        Issue.record("expected needsVessel import"); return
    }

    let spec = NewVesselSpec(name: "  Coastal Drift  ", quickAdd: [.port, .genset, .port])
    let vesselID = try await h.pipeline.assignVessel(.newVessel(spec), to: [documentId])

    let vessel = try #require(await h.vessels.fetch(id: vesselID))
    #expect(vessel.name == "Coastal Drift")   // trimmed
    let systems = try await h.systems.list(vesselID: vesselID)
    #expect(systems.count == 2)               // duplicate chip deduped
    #expect(systems.map(\.name) == ["Port engine", "Generator"])
    #expect(systems.map(\.kind) == [.engine, .genset])
    #expect(systems.map(\.sort) == [0, 1])

    let doc = try #require(await h.documents.fetch(id: documentId))
    #expect(doc.vesselId == vesselID)
    #expect(doc.status == .queued)
    #expect(try await h.settings.currentVesselId() == vesselID)
    let jobs = try await h.jobs.list(includeFinished: true)
    #expect(jobs.count == 1)
    #expect(jobs[0].vesselId == vesselID)
}

// MARK: - Kind routing

@Test("Import Manual… stores kind=manual, no invoiceExtract job")
func manualImportRouting() async throws {
    let h = try await makeIntakeHarness()
    let vessel = try await seedVessel(h)
    let pdf = try writeFixturePDF(in: h.storeRoot.appendingPathComponent("inbox"), name: "volvo-manual.pdf")

    let outcomes = await h.pipeline.ingest(
        urls: [pdf], via: .menu, policy: .manual(.engine, vessel: .existing(vessel.id))
    )
    guard case let .imported(documentId, jobID, needsVessel) = outcomes[0] else {
        Issue.record("expected .imported"); return
    }
    #expect(jobID == nil)
    #expect(!needsVessel)
    let doc = try #require(await h.documents.fetch(id: documentId))
    #expect(doc.kind == .manual)
    #expect(doc.manualKind == .engine)
    #expect(doc.vesselId == vessel.id)
    #expect(doc.status == .pending)           // WI-012 wires manualLearn later
    #expect(try await h.jobs.list(includeFinished: true).isEmpty)
}

// MARK: - FR-11 responsiveness

@Test("20-file ingest: all imported, main actor keeps ticking (UI non-blocking)")
func twentyFilesNonBlocking() async throws {
    let h = try await makeIntakeHarness()
    let vessel = try await seedVessel(h)
    try await h.settings.setCurrentVesselId(vessel.id)
    try await h.settings.setAskEveryImport(false)
    let inbox = h.storeRoot.appendingPathComponent("inbox")
    var urls: [URL] = []
    for index in 1...20 {
        urls.append(try writeFixturePDF(in: inbox, name: "invoice-\(index).pdf"))
    }

    actor Heartbeat {
        private(set) var ticks = 0
        func tick() { ticks += 1 }
    }
    actor StopFlag {
        private var stopped = false
        func stop() { stopped = true }
        func isStopped() -> Bool { stopped }
    }
    let beat = Heartbeat()
    let stop = StopFlag()
    // Main-actor loop: while intake grinds on background actors, the main
    // actor must keep running UI work.
    let loop = Task { @MainActor in
        while (await stop.isStopped()) == false {
            await beat.tick()
            await Task.yield()
        }
    }
    try await Task.sleep(nanoseconds: 5_000_000)

    let outcomes = await h.pipeline.ingest(urls: urls, via: .drop, policy: .invoice())
    await stop.stop()
    await loop.value

    #expect(outcomes.count == 20)
    var importedIDs: Set<UUID> = []
    for outcome in outcomes {
        guard case let .imported(documentId, jobID, needsVessel) = outcome else {
            Issue.record("every file must import or refuse; got \(outcome)")
            continue
        }
        importedIDs.insert(documentId)
        #expect(jobID != nil && !needsVessel)
    }
    #expect(importedIDs.count == 20)
    let jobs = try await h.jobs.list(includeFinished: true)
    #expect(jobs.count == 20)                 // one job per document
    #expect(await beat.ticks > 0)             // main actor was never wedged
}
