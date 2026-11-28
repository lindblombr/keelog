import Foundation
import KeelogDomain
import KeelogPersistence
import Testing

@testable import KeelogPipelines

/// WI-007 JobQueue engine tests (card list): enqueue idempotency, cancel
/// mid-handler, resume-after-"relaunch" (persisted running row + fresh
/// queue), progress persistence + debounce coalescing, failed keeps error
/// text + raw payload reference, pause/resume, one-concurrent default.

/// Seed a `documents` row so job payloads can carry a real documentId.
private func seedDoc(_ h: IntakeHarness, sha: String? = nil) async throws -> VesselDocument {
    let digest = sha ?? (UUID().uuidString + UUID().uuidString).lowercased()
    return try await h.documents.insert(
        VesselDocument(
            kind: .invoice,
            filename: "seed-\(digest.prefix(6)).pdf",
            mime: "application/pdf",
            sha256: digest.replacingOccurrences(of: "-", with: "a"),
            storedPath: "documents/seed.pdf"
        )
    )
}

@Test("Enqueue idempotency: same (kind, documentId) while open returns the existing row")
func enqueueIdempotency() async throws {
    let h = try await makeIntakeHarness()
    let doc = try await seedDoc(h)
    let payload = try InvoiceExtractPayload(documentId: doc.id).encoded()

    let first = try await h.queue.enqueue(kind: .invoiceExtract, payload: payload, documentId: doc.id)
    let second = try await h.queue.enqueue(kind: .invoiceExtract, payload: payload, documentId: doc.id)
    #expect(first.id == second.id)
    #expect(try await h.jobs.list(includeFinished: true).count == 1)

    // Different document ⇒ different job (dedupe pair, not kind alone).
    let other = try await seedDoc(h)
    let third = try await h.queue.enqueue(
        kind: .invoiceExtract,
        payload: InvoiceExtractPayload(documentId: other.id).encoded(),
        documentId: other.id
    )
    #expect(third.id != first.id)
    #expect(try await h.jobs.list(includeFinished: true).count == 2)
}

@Test("Cancel mid-handler: cooperative flag observed, row lands cancelled")
func cancelMidHandler() async throws {
    let h = try await makeIntakeHarness()
    let recorder = RunRecorder()
    let doc = try await seedDoc(h)

    await h.queue.register(kind: .invoiceExtract) { _, ctx in
        await recorder.noteStart()
        while !(await ctx.isCancelled) && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 3_000_000)
        }
        await recorder.noteCancel()
        try await ctx.checkCancelled()  // boundary check ⇒ CancellationError
    }
    let job = try await h.queue.enqueue(
        kind: .invoiceExtract,
        payload: InvoiceExtractPayload(documentId: doc.id).encoded(),
        documentId: doc.id
    )
    // enqueue pumped inline — the handler owns the single slot by now.
    #expect((try await h.jobs.fetch(id: job.id))?.state == .running)

    try await h.queue.cancel(jobID: job.id)
    try await h.queue.waitForIdle(timeout: 10)

    let row = try #require(await h.jobs.fetch(id: job.id))
    #expect(row.state == .cancelled)
    #expect(await recorder.startCount == 1)
    #expect(await recorder.sawCancel)        // handler observed the flag itself
}

@Test("Resume after simulated relaunch: persisted running row re-runs via resumeAll")
func resumeAfterRelaunch() async throws {
    let h = try await makeIntakeHarness()
    let doc = try await seedDoc(h)
    // Simulate a crash mid-job: durable row stuck in `running`.
    let crashed = try await h.jobs.enqueue(
        kind: .manualLearn,
        payload: "{\"documentId\":\"\(doc.id.uuidString)\"}",
        documentId: doc.id
    )
    _ = try await h.jobs.setState(id: crashed.id, state: .running)

    // "Relaunch": a fresh queue over the same durable DB + store.
    let h2 = relaunch(h)
    let recorder = RunRecorder()
    await h2.queue.register(kind: .manualLearn) { _, _ in await recorder.noteStart() }
    let requeued = try await h2.queue.resumeAll()
    #expect(requeued == 1)
    try await h2.queue.waitForIdle(timeout: 10)

    let row = try #require(await h.jobs.fetch(id: crashed.id))
    #expect(row.state == .done)
    #expect(row.payload.contains(doc.id.uuidString))  // payload/checkpoint intact
    #expect(await recorder.startCount == 1)
}

@Test("Progress persists (debounced, coalesced) and flushes before `done`")
func progressPersistence() async throws {
    let h = try await makeIntakeHarness(progressDebounceNanoseconds: 20_000_000)
    let recorder = RunRecorder()
    let jobs = h.jobs
    let doc = try await seedDoc(h)

    await h.queue.register(kind: .invoiceExtract) { job, ctx in
        // Burst of 3 → at most one write after the debounce window.
        for step in 1...3 {
            await ctx.progress(done: step, of: 5, detail: "chunk \(step)")
        }
        try await Task.sleep(nanoseconds: 150_000_000)   // > debounce
        let mid = try await jobs.fetch(id: job.id)
        await recorder.noteMid(done: mid?.progressDone ?? -1, total: mid?.progressTotal ?? -1)
        // Final reports + immediate return: close() must flush BEFORE done.
        await ctx.progress(done: 4, of: 5, detail: "chunk 4")
        await ctx.progress(done: 5, of: 5, detail: "finished")
    }
    let job = try await h.queue.enqueue(
        kind: .invoiceExtract,
        payload: InvoiceExtractPayload(documentId: doc.id).encoded(),
        documentId: doc.id
    )
    try await h.queue.waitForIdle(timeout: 10)

    // Mid-run: the debounced write landed while the job was still running.
    #expect(await recorder.midProgress?.done == 3)
    #expect(await recorder.midProgress?.total == 5)
    // Terminal: last numbers flushed.
    let row = try #require(await h.jobs.fetch(id: job.id))
    #expect(row.state == .done)
    #expect(row.progressDone == 5)
    #expect(row.progressTotal == 5)
    #expect(row.detail == "finished")
    // Coalescing: 5 reports ⇒ exactly 2 DB writes (1 debounced + 1 flush).
    let writes = await h.queue.debugProgressWriteCount()
    #expect(writes == 2)
}

@Test("Failed job keeps error text + raw payload reference; retry re-runs clean")
func failureKeepsErrorAndRawReference() async throws {
    let h = try await makeIntakeHarness()
    let recorder = RunRecorder()
    let doc = try await seedDoc(h)

    await h.queue.register(kind: .invoiceExtract) { _, _ in
        await recorder.noteStart()
        if await recorder.shouldThrow() {
            throw JobQueue.JobFailure(
                message: "Keelog couldn't read this document.",
                rawPayload: "{\"broken\": "
            )
        }
    }
    let job = try await h.queue.enqueue(
        kind: .invoiceExtract,
        payload: InvoiceExtractPayload(documentId: doc.id).encoded(),
        documentId: doc.id
    )
    try await h.queue.waitForIdle(timeout: 10)

    var row = try #require(await h.jobs.fetch(id: job.id))
    #expect(row.state == .failed)
    #expect(row.error == "Keelog couldn't read this document.")
    #expect(row.payload.contains(doc.id.uuidString))  // job params (payload ref) kept
    // §12: raw model payload persisted to the document row.
    let stored = try #require(await h.documents.fetch(id: doc.id))
    #expect(stored.rawExtraction == "{\"broken\": ")

    // Retry: back to running → clean pass → done, error cleared.
    await recorder.setThrow(false)
    try await h.queue.retry(jobID: job.id)
    try await h.queue.waitForIdle(timeout: 10)
    row = try #require(await h.jobs.fetch(id: job.id))
    #expect(row.state == .done)
    #expect(row.error == nil)
    #expect(await recorder.startCount == 2)
}

@Test("Pause stops the running handler (→ paused); resume re-queues and finishes")
func pauseThenResume() async throws {
    let h = try await makeIntakeHarness()
    let recorder = RunRecorder()
    let doc = try await seedDoc(h)

    await h.queue.register(kind: .invoiceExtract) { _, ctx in
        await recorder.noteStart()
        // Work loop with boundary checks (~200 ms total).
        for _ in 0..<50 {
            try await ctx.checkCancelled()
            try await Task.sleep(nanoseconds: 4_000_000)
        }
    }
    let job = try await h.queue.enqueue(
        kind: .invoiceExtract,
        payload: InvoiceExtractPayload(documentId: doc.id).encoded(),
        documentId: doc.id
    )
    try await h.queue.pause(jobID: job.id)
    try await h.queue.waitForIdle(timeout: 10)
    #expect((try await h.jobs.fetch(id: job.id))?.state == .paused)

    try await h.queue.resume(jobID: job.id)
    try await h.queue.waitForIdle(timeout: 10)
    #expect((try await h.jobs.fetch(id: job.id))?.state == .done)
    #expect(await recorder.startCount == 2)   // paused job re-ran from its payload
}

@Test("One concurrent by default: second job waits its turn")
func oneConcurrentDefault() async throws {
    let h = try await makeIntakeHarness()
    let gate = Gate()
    let docA = try await seedDoc(h)
    let docB = try await seedDoc(h)

    await h.queue.register(kind: .invoiceExtract) { _, ctx in
        await gate.arrive()
        _ = await gate.waitOpen()
        try await ctx.checkCancelled()
        await gate.leave()
    }
    let jobA = try await h.queue.enqueue(
        kind: .invoiceExtract,
        payload: InvoiceExtractPayload(documentId: docA.id).encoded(),
        documentId: docA.id
    )
    let jobB = try await h.queue.enqueue(
        kind: .invoiceExtract,
        payload: InvoiceExtractPayload(documentId: docB.id).encoded(),
        documentId: docB.id
    )

    // A holds the single slot; B must still be queued.
    let deadline = Date().addingTimeInterval(3)
    while (await gate.activeCount()) == 0, Date() < deadline {
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    #expect((await gate.activeCount()) == 1)
    #expect((try await h.jobs.fetch(id: jobB.id))?.state == .queued)

    await gate.openGate()
    try await h.queue.waitForIdle(timeout: 15)
    #expect((try await h.jobs.fetch(id: jobA.id))?.state == .done)
    #expect((try await h.jobs.fetch(id: jobB.id))?.state == .done)
    #expect(await gate.maxActive == 1)        // never two at once
}

@Test("Queued jobs of unregistered kinds wait patiently and can be cancelled")
func unregisteredKindStaysQueued() async throws {
    let h = try await makeIntakeHarness()
    let doc = try await seedDoc(h)
    let job = try await h.queue.enqueue(
        kind: .scheduleLookup,
        payload: "{\"documentId\":\"\(doc.id.uuidString)\"}",
        documentId: doc.id
    )
    // Never claimed (no handler); idle still resolves.
    try await h.queue.waitForIdle(timeout: 5)
    #expect((try await h.jobs.fetch(id: job.id))?.state == .queued)
    try await h.queue.cancel(jobID: job.id)
    #expect((try await h.jobs.fetch(id: job.id))?.state == .cancelled)
}

@Test("WI-013 defect fix: a resumed run reports progress past the pre-pause values")
func resumedRunUnsealsProgressSink() async throws {
    let h = try await makeIntakeHarness(progressDebounceNanoseconds: 1_000_000)
    let recorder = RunRecorder()
    let doc = try await seedDoc(h)

    await h.queue.register(kind: .invoiceExtract) { _, ctx in
        await recorder.noteStart()
        let run = await recorder.startCount
        if run == 1 {
            // Pre-pause progress must persist (it does today), then spin
            // until the test pauses us.
            await ctx.progress(done: 2, of: 5, detail: "pre-pause")
            while true {
                try await Task.sleep(nanoseconds: 4_000_000)
                try await ctx.checkCancelled()
            }
        } else {
            // The re-run's reports are exactly what the sealed sink used
            // to swallow (ENV-NOTES defect: jobID never left `closed`).
            await ctx.progress(done: 4, of: 5, detail: "resumed-4")
            await ctx.progress(done: 5, of: 5, detail: "resumed-5")
        }
    }
    let job = try await h.queue.enqueue(
        kind: .invoiceExtract,
        payload: InvoiceExtractPayload(documentId: doc.id).encoded(),
        documentId: doc.id
    )
    // Wait until the pre-pause progress write is durable.
    let deadline = Date().addingTimeInterval(3)
    while ((try? await h.jobs.fetch(id: job.id))?.progressDone ?? 0) < 2, Date() < deadline {
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    try await h.queue.pause(jobID: job.id)
    try await h.queue.waitForIdle(timeout: 10)
    var row = try #require(await h.jobs.fetch(id: job.id))
    #expect(row.state == .paused)
    #expect(row.progressDone == 2)  // baseline before resume

    try await h.queue.resume(jobID: job.id)
    try await h.queue.waitForIdle(timeout: 10)
    row = try #require(await h.jobs.fetch(id: job.id))
    #expect(row.state == .done)
    #expect(row.progressDone == 5)          // advanced past pre-pause 2
    #expect(row.progressTotal == 5)
    #expect(row.detail == "resumed-5")      // written by the SECOND run
    #expect(await recorder.startCount == 2)
}

@Test("deleteIfTerminal: refuses live rows; cancel-then-delete removes only after the handler lands")
func deleteIfTerminalGuards() async throws {
    let h = try await makeIntakeHarness()
    let recorder = RunRecorder()
    let doc = try await seedDoc(h)
    await h.queue.register(kind: .invoiceExtract) { _, ctx in
        await recorder.noteStart()
        while !(await ctx.isCancelled) && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 3_000_000)
        }
        try await ctx.checkCancelled()  // boundary check ⇒ CancellationError
    }
    let job = try await h.queue.enqueue(
        kind: .invoiceExtract,
        payload: InvoiceExtractPayload(documentId: doc.id).encoded(),
        documentId: doc.id
    )
    // Running: the door refuses outright — nothing is ripped mid-run.
    #expect(!(try await h.queue.deleteIfTerminal(jobID: job.id)))
    #expect(try await h.jobs.fetch(id: job.id) != nil)

    // Queued-but-unhandled rows are equally refused (non-terminal).
    let idle = try await h.queue.enqueue(kind: .scheduleLookup, payload: "{}")
    #expect(!(try await h.queue.deleteIfTerminal(jobID: idle.id)))

    // The panel's cancel-then-delete path: cancel, let it LAND, then the
    // row goes; a second attempt honestly says nothing was there.
    try await h.queue.cancel(jobID: job.id)
    try await h.queue.waitForIdle(timeout: 10)
    #expect((try await h.jobs.fetch(id: job.id))?.state == .cancelled)
    #expect(try await h.queue.deleteIfTerminal(jobID: job.id))
    #expect(try await h.jobs.fetch(id: job.id) == nil)
    #expect(!(try await h.queue.deleteIfTerminal(jobID: job.id)))
}
