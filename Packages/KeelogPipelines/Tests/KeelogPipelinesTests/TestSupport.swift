import Foundation
import os
import KeelogDomain
import KeelogPersistence
import Testing

@testable import KeelogPipelines

/// Shared fixtures for the WI-007 intake + JobQueue tests. Everything goes
/// through the real repos on a migrated `:memory:` DB plus a temp-rooted
/// DocumentStore (architecture §16 seams).

/// Injectable clock (docs/02 §16: `nowProvider` everywhere dates are read).
/// Sync `Date` read because `nowProvider` is a plain `@Sendable` closure.
final class ClockBox: Sendable {
    private let lock = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 0))

    init(_ start: Date) { lock.withLock { $0 = start } }

    var now: Date { lock.withLock { $0 } }

    func set(_ date: Date) { lock.withLock { $0 = date } }
}

func isoDate(_ text: String) -> Date {
    guard let date = ISO8601DateFormatter().date(from: text) else {
        preconditionFailure("bad test date literal: \(text)")
    }
    return date
}

func makeTempDir(tag: String) throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("keelog-pipeline-tests-" + tag + "-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

/// Write a fixture file with unique content (unique content ⇒ unique SHA-256).
func writeFixtureFile(in dir: URL, name: String, contents: String = UUID().uuidString) throws -> URL {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(name)
    try contents.write(to: url, atomically: true, encoding: .utf8)
    return url
}

/// PDF-flavored fixture (intake only type-checks via the extension — bytes
/// are DocReading/WI-008 territory — but a real header keeps fixtures honest).
func writeFixturePDF(in dir: URL, name: String, contents: String = UUID().uuidString) throws -> URL {
    try writeFixtureFile(in: dir, name: name, contents: "%PDF-1.4\n" + contents + "\n%%EOF\n")
}

struct IntakeHarness {
    let db: SQLDB
    let storeRoot: URL
    let store: DocumentStore
    let queue: JobQueue
    let pipeline: ImportPipeline
    let clock: ClockBox
    let settings: SettingsRepo
    let documents: DocumentRepo
    let vessels: VesselRepo
    let systems: SystemRepo
    let jobs: JobRepo
}

func makeIntakeHarness(
    now: Date = isoDate("2026-03-01T10:00:00Z"),
    progressDebounceNanoseconds: UInt64 = 20_000_000,
    maxConcurrent: Int = 1
) async throws -> IntakeHarness {
    let db = try SQLDB.openMemory()
    try await db.migrate()
    let documents = DocumentRepo(db: db)
    let vessels = VesselRepo(db: db)
    let systems = SystemRepo(db: db)
    let settings = SettingsRepo(db: db)
    let jobs = JobRepo(db: db)
    let clock = ClockBox(now)
    let storeRoot = try makeTempDir(tag: "store")
    let store = DocumentStore(root: storeRoot)
    let queue = JobQueue(
        jobRepo: jobs,
        documents: documents,
        maxConcurrent: maxConcurrent,
        progressDebounceNanoseconds: progressDebounceNanoseconds,
        nowProvider: { clock.now }
    )
    let pipeline = ImportPipeline(
        store: store,
        documents: documents,
        vessels: vessels,
        systems: systems,
        settings: settings,
        queue: queue,
        nowProvider: { clock.now }
    )
    return IntakeHarness(
        db: db, storeRoot: storeRoot, store: store, queue: queue, pipeline: pipeline,
        clock: clock, settings: settings, documents: documents, vessels: vessels,
        systems: systems, jobs: jobs
    )
}

/// Simulated app relaunch: fresh JobQueue + ImportPipeline over the SAME
/// database and store (the durable state a new process would open).
struct Relaunch {
    let queue: JobQueue
    let pipeline: ImportPipeline
}

func relaunch(_ h: IntakeHarness) -> Relaunch {
    let queue = JobQueue(
        jobRepo: h.jobs,
        documents: h.documents,
        progressDebounceNanoseconds: 20_000_000,
        nowProvider: { h.clock.now }
    )
    let pipeline = ImportPipeline(
        store: h.store,
        documents: h.documents,
        vessels: h.vessels,
        systems: h.systems,
        settings: h.settings,
        queue: queue,
        nowProvider: { h.clock.now }
    )
    return Relaunch(queue: queue, pipeline: pipeline)
}

/// Seed a vessel through the repo (never raw SQL — repos are the fixture path).
@discardableResult
func seedVessel(_ h: IntakeHarness, name: String = "Sea Ray 280") async throws -> Vessel {
    try await h.vessels.insert(Vessel(name: name))
}

actor RunRecorder {
    private(set) var startCount = 0
    private(set) var sawCancel = false
    private(set) var midProgress: (done: Int, total: Int)?
    private var throwFirst = true

    func noteStart() { startCount += 1 }
    func noteCancel() { sawCancel = true }
    func noteMid(done: Int, total: Int) { midProgress = (done, total) }
    func setThrow(_ value: Bool) { throwFirst = value }
    func shouldThrow() -> Bool { throwFirst }
}

/// Concurrency gate for the "one concurrent by default" test. The small
/// poll inside `waitOpen` lives in TEST code — the queue dispatcher itself
/// stays polling-free.
actor Gate {
    private(set) var active = 0
    private(set) var maxActive = 0
    private var open = false

    func arrive() {
        active += 1
        maxActive = max(maxActive, active)
    }

    func leave() { active -= 1 }
    func openGate() { open = true }
    func activeCount() -> Int { active }

    func waitOpen(limit: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while !open {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return true
    }
}
