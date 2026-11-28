import Foundation
import KeelogAI
import KeelogDomain
import KeelogPersistence
import Testing

@testable import KeelogPipelines

/// The troubleshooting tape contract on the Pipelines side: a failed job
/// leaves jobs-lane evidence on the tape — the state-change lines plus the
/// same `job failed id=… error=… rawBytes=… rawHead=…` trail the os_log
/// carries. Runs against a FRESH ActivityStore instance (the seam on
/// JobQueue's init), never the process-wide singleton, so tests stay
/// isolated from each other and from the app.
@Test("Failed job leaves its failure reason on its own tape")
func failedJobLeavesTapeTrail() async throws {
    let db = try SQLDB.openMemory()
    try await db.migrate()
    let jobs = JobRepo(db: db)
    let documents = DocumentRepo(db: db)
    let tape = ActivityStore()
    let queue = JobQueue(
        jobRepo: jobs,
        documents: documents,
        progressDebounceNanoseconds: 20_000_000,
        activity: tape
    )
    await queue.register(kind: .manualLearn) { _, _ in
        throw JobQueue.JobFailure(
            message: "the helper gave up mid-page",
            rawPayload: "RAW HEAD\nraw tail continues here"
        )
    }

    _ = try await queue.enqueue(kind: .manualLearn, payload: "{}")
    try await queue.waitForIdle(timeout: 10)

    // The tape lines land at the terminal transition; poll briefly so the
    // assertion reads the finished tape, not a half-written one.
    var messages: [String] = []
    for _ in 0..<50 {
        messages = await tape.entries().map(\.message)
        if messages.contains(where: { $0.contains("Couldn’t finish") }) { break }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    let entries = await tape.entries()
    #expect(entries.allSatisfy { $0.lane == .jobs })

    // Lifecycle lines, in order, in the Jobs panel's own words.
    let queued = try #require(messages.firstIndex(of: "Learning vessel features → Waiting its turn"))
    let started = try #require(messages.firstIndex(of: "Learning vessel features → Working"))
    let failed = try #require(messages.firstIndex(of: "Learning vessel features → Couldn’t finish"))
    #expect(queued < started && started < failed)

    // The evidence line carries the failure reason + raw-payload trail,
    // with newlines flattened into the head.
    let trail = try #require(messages.first { $0.contains("job failed id=") })
    #expect(trail.contains("error=the helper gave up mid-page"))
    #expect(trail.contains("rawBytes="))
    #expect(trail.contains("rawHead=RAW HEAD raw tail continues here"))
}

/// Progress belongs on the tape per DETAIL change (a new phase worth
/// reading), not per debounce tick — and a done job still lands its
/// terminal line.
@Test("Progress lands on the tape per detail change, then the finish line")
func progressTapeDeduplicatesDetails() async throws {
    let db = try SQLDB.openMemory()
    try await db.migrate()
    let jobs = JobRepo(db: db)
    let documents = DocumentRepo(db: db)
    let tape = ActivityStore()
    let queue = JobQueue(
        jobRepo: jobs,
        documents: documents,
        progressDebounceNanoseconds: 20_000_000,   // one write per explicit pause
        activity: tape
    )
    await queue.register(kind: .scheduleLookup) { _, ctx in
        // Sleeps clear the debounce window so each intended state reaches
        // the DB (and the tape check below) without racing the coalescer.
        await ctx.progress(done: 0, of: 3, detail: "Reading the first page")
        try? await Task.sleep(nanoseconds: 80_000_000)
        await ctx.progress(done: 1, of: 3, detail: "Reading the first page")  // same phase
        try? await Task.sleep(nanoseconds: 80_000_000)
        await ctx.progress(done: 2, of: 3, detail: "Reading the next page")   // new phase
        try? await Task.sleep(nanoseconds: 80_000_000)
        await ctx.progress(done: 3, of: 3, detail: nil)
    }

    _ = try await queue.enqueue(kind: .scheduleLookup, payload: "{}")
    try await queue.waitForIdle(timeout: 10)
    try await Task.sleep(nanoseconds: 100_000_000)  // let the last flush land

    let messages = await tape.entries().map(\.message)
    let progressLines = messages.filter { $0.contains("Looking up maintenance info:") }
    #expect(progressLines.count == 2)   // one per DETAIL change, not per tick
    #expect(messages.contains("Looking up maintenance info → Done"))
}
