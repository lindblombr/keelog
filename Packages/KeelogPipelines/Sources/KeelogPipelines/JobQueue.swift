import Foundation
import KeelogAI
import KeelogDomain
import KeelogKeychain
import KeelogPersistence
import os

/// Persistent job runner (architecture §11) — the engine every pipeline
/// (WI-008 invoice extraction, WI-012 manual learning, WI-013 schedule
/// lookup) plugs into via ``register(kind:handler:)``.
///
/// Contract highlights (WI-007 → WI-008+):
/// - Dispatch is event-driven (enqueue / completion / manual controls pump
///   the queue). No polling, no timers driving state.
/// - One concurrent job by default (`maxConcurrent`, configurable).
/// - Enqueue is idempotent per (kind, documentId) while non-terminal —
///   the JobRepo rule, unchanged.
/// - Handlers cooperate through ``JobContext``: ``JobContext/isCancelled``,
///   ``JobContext/checkCancelled()`` at chunk/page boundaries, and
///   ``JobContext/progress(done:of:detail:)`` (debounced DB writes,
///   always flushed before the job's terminal state is written).
/// - Throwing ``JobFailure`` records the message on `jobs.error` and, when a
///   raw model payload is attached and the job payload carries a
///   `documentId`, persists it to `documents.raw_extraction` (§12) — a
///   `failed` job keeps its error text and its raw-payload reference.
///   Any other error maps through `description` / `localizedDescription`
///   (both already secret-redacted by their producers; redacted again here).
/// - ``resumeAll()`` at launch flips persisted `running` rows back to
///   `queued` and re-dispatches every queued row with a registered handler
///   (jobs survive app quit, FR-11). Per-job pause/resume/cancel/retry act
///   on the row *and* the cooperative flag.
public actor JobQueue {
    /// Handler signature (card-exact shape): `register(kind:) { job, ctx in … }`.
    public typealias JobHandler = @Sendable (JobRecord, JobContext) async throws -> Void

    /// Structured failure a handler throws when it wants a specific
    /// plain-language error text and/or a raw payload persisted (§12).
    public struct JobFailure: Error, Sendable, Equatable {
        public let message: String
        /// Raw model payload to persist to `documents.raw_extraction`
        /// (nil = nothing extra to keep beyond the job's own payload).
        public let rawPayload: String?
        /// Usability wave: which helper call (if any) the failure came
        /// out of — e.g. "reading the line items via Big Mac". The queue
        /// puts it on the jobs-lane tape line so a failed job names the
        /// call that sank it; nil = the failure wasn't a helper call.
        public let helperCall: String?

        public init(message: String, rawPayload: String? = nil, helperCall: String? = nil) {
            self.message = message
            self.rawPayload = rawPayload
            self.helperCall = helperCall
        }
    }

    /// Thrown by ``waitForIdle(timeout:)`` when the deadline passes.
    public struct IdleTimeout: Error, Sendable {
        public init() {}
    }

    // MARK: - Dependencies

    private let repo: JobRepo
    private let documents: DocumentRepo
    private let maxConcurrent: Int
    private let nowProvider: @Sendable () -> Date
    private let sink: ProgressSink
    /// Volatile troubleshooting tape (memory only, never persisted).
    /// Defaults to the process-wide store; tests pass a fresh instance.
    private let activity: ActivityStore
    private static let log = Logger(subsystem: "com.keelog.app", category: "jobs")

    // MARK: - Actor state

    private var handlers: [JobRecord.Kind: JobHandler] = [:]
    private struct Running {
        let task: Task<Void, Never>
        let box: ControlBox
    }
    private var running: [UUID: Running] = [:]
    /// Jobs past their handler but not yet terminal in the DB. `isIdle()`
    /// treats them as busy: the dict entry is gone and the row still says
    /// `running`, so without this set a waiter could observe a false idle
    /// mid-finish and read stale state.
    private var finishing: Set<UUID> = []
    private enum ControlIntent { case cancel, pause }
    /// Control requested for a job the queue couldn't complete yet (running
    /// task or not-yet-claimed row); applied when the state transition lands.
    private var intents: [UUID: ControlIntent] = [:]
    private var idleWaiters: [UUID: OnceResume] = [:]

    // MARK: - Init

    /// `documents` is used only for the §12 raw-payload persistence on
    /// failure; `progressDebounceNanoseconds` bounds how often progress hits
    /// the DB (tests pass a small value; production default 250 ms).
    public init(
        jobRepo: JobRepo,
        documents: DocumentRepo,
        maxConcurrent: Int = 1,
        progressDebounceNanoseconds: UInt64 = 250_000_000,
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        activity: ActivityStore = ActivityStore.shared
    ) {
        precondition(maxConcurrent >= 1, "JobQueue needs at least one worker slot")
        self.repo = jobRepo
        self.documents = documents
        self.maxConcurrent = maxConcurrent
        self.nowProvider = nowProvider
        self.activity = activity
        self.sink = ProgressSink(
            repo: jobRepo,
            debounceNanoseconds: progressDebounceNanoseconds,
            nowProvider: nowProvider,
            activity: activity
        )
    }

    // MARK: - Registration

    /// Register the handler for a job kind. Registering replaces a previous
    /// handler for the same kind. Kinds without a registered handler are
    /// left `queued` untouched (never claimed, never failed) so a slim build
    /// (e.g. before WI-008) can persist jobs it cannot yet run.
    public func register(kind: JobRecord.Kind, handler: @escaping JobHandler) {
        handlers[kind] = handler
    }

    // MARK: - Enqueue

    /// Idempotent enqueue (JobRepo rule: same (kind, documentId) while
    /// non-terminal returns the existing row), then pumps the dispatcher.
    @discardableResult
    public func enqueue(
        kind: JobRecord.Kind,
        payload: String,
        vesselId: UUID? = nil,
        documentId: UUID? = nil
    ) async throws -> JobRecord {
        // Idempotent replays must not put a second tape line on the same
        // open job: note prior open rows before the repo call.
        let openBefore = try? await repo.list(includeFinished: false)
        let job = try await repo.enqueue(
            kind: kind,
            payload: payload,
            vesselId: vesselId,
            documentId: documentId,
            now: nowProvider()
        )
        if openBefore?.contains(where: { $0.id == job.id }) != true {
            await tape("\(Self.kindTitle(job.kind)) → \(Self.stateTitle(.queued))")
        }
        await pump()
        return job
    }

    // MARK: - Launch / lifecycle

    /// Launch hook (architecture §11): persisted `running` rows go back to
    /// `queued`, then everything queued with a registered handler runs.
    /// Call once at app launch after registering handlers.
    /// Returns the number of rows that were re-rescued from `running`.
    @discardableResult
    public func resumeAll() async throws -> Int {
        let requeued = try await repo.requeueRunningOnLaunch(now: nowProvider())
        if requeued > 0 {
            Self.log.info("resumeAll requeued \(requeued) interrupted job rows")
            await tape("\(requeued) interrupted job(s) put back in line at launch")
        }
        await pump()
        return requeued
    }

    /// Pause one job. A running job finishes cooperatively (its handler
    /// observes ``JobContext/isCancelled`` / Swift cancellation) and then
    /// lands in `paused`, which ``resume(jobID:)`` re-queues. A queued job
    /// is paused directly.
    public func pause(jobID: UUID) async throws {
        if let entry = running[jobID] {
            intents[jobID] = .pause
            await entry.box.cancel()
            entry.task.cancel()
            return
        }
        guard let job = try await repo.fetch(id: jobID), !job.isTerminal else { return }
        _ = try await repo.setState(id: jobID, state: .paused, now: nowProvider())
        await tape("\(Self.kindTitle(job.kind)) → \(Self.stateTitle(.paused))")
        await notifyIfIdle()
    }

    /// Re-queue a paused job (or pump an already-queued one).
    public func resume(jobID: UUID) async throws {
        guard let job = try await repo.fetch(id: jobID) else { return }
        if job.state == .paused {
            _ = try await repo.setState(id: jobID, state: .queued, now: nowProvider())
            await tape("\(Self.kindTitle(job.kind)) → \(Self.stateTitle(.queued)) (resumed)")
        }
        if job.state == .paused || job.state == .queued {
            await pump()
        }
    }

    /// Cancel one job (queued/paused rows immediately; running handlers
    /// cooperatively). Terminal rows are left alone.
    public func cancel(jobID: UUID) async throws {
        if let entry = running[jobID] {
            intents[jobID] = .cancel
            await entry.box.cancel()
            entry.task.cancel()
            return
        }
        guard let job = try await repo.fetch(id: jobID), !job.isTerminal else { return }
        _ = try await repo.setState(id: jobID, state: .cancelled, now: nowProvider())
        Self.log.info("job \(jobID.uuidString, privacy: .public) → cancelled (not running)")
        await tape("\(Self.kindTitle(job.kind)) → \(Self.stateTitle(.cancelled)) (not started)")
        await notifyIfIdle()
    }

    /// Retry a `failed` or `cancelled` job: back to `queued`, error cleared.
    public func retry(jobID: UUID) async throws {
        guard var job = try await repo.fetch(id: jobID),
              job.state == .failed || job.state == .cancelled
        else { return }
        job.state = .queued
        job.error = nil
        job.detail = nil
        job.progressDone = 0
        job.progressTotal = 0
        job.updatedAt = nowProvider()
        _ = try await repo.update(job)
        await tape("\(Self.kindTitle(job.kind)) → \(Self.stateTitle(.queued)) (retry)")
        await pump()
    }

    /// Jobs list for the Jobs panel (thin pass-through to the repo).
    public func list(includeFinished: Bool = false) async throws -> [JobRecord] {
        try await repo.list(includeFinished: includeFinished)
    }

    /// Delete ONE terminal job row (Jobs panel trash button). The door is
    /// deliberately narrow: a row still in flight — running now, past its
    /// handler but not yet terminal in the DB, or simply non-terminal —
    /// is refused here (false), so no caller can rip a live job out from
    /// under its handler. Cancel first (``cancel(jobID:)``), let it
    /// settle, then delete. This deletes the job row ONLY: the durable
    /// call log (`provider_call_log`) and every history row the job
    /// already wrote stay exactly where they are.
    @discardableResult
    public func deleteIfTerminal(jobID: UUID) async throws -> Bool {
        guard running[jobID] == nil, !finishing.contains(jobID) else { return false }
        guard let job = try await repo.fetch(id: jobID), job.isTerminal else { return false }
        let removed = try await repo.delete(id: jobID)
        if removed {
            await tape(
                "Deleted job row — \(Self.kindTitle(job.kind)) (\(Self.stateTitle(job.state))) "
                    + "— what it already saved stays"
            )
        }
        return removed
    }

    public func fetch(jobID: UUID) async throws -> JobRecord? {
        try await repo.fetch(id: jobID)
    }

    // MARK: - Idle waiting (test / automation seam)

    /// Suspends until no job is running and nothing claimable is queued
    /// (queued jobs whose kind has no handler don't count — they'd never
    /// run). Throws ``IdleTimeout`` after `timeout` seconds.
    public func waitForIdle(timeout: TimeInterval = 30) async throws {
        if await isIdle() { return }
        let id = UUID()
        let waiter = OnceResume()
        idleWaiters[id] = waiter
        Task { [nanoseconds = UInt64(max(0.001, timeout) * 1_000_000_000)] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            self.timeoutWaiter(id)
        }
        let outcome = await withCheckedContinuation { (cont: CheckedContinuation<JobQueueWaitOutcome, Never>) in
            waiter.install(cont)
        }
        idleWaiters[id] = nil
        switch outcome {
        case .idle: return
        case .timedOut: throw IdleTimeout()
        }
    }

    private func timeoutWaiter(_ id: UUID) {
        if let waiter = idleWaiters.removeValue(forKey: id) {
            waiter.fire(.timedOut)
        }
    }

    private func isIdle() async -> Bool {
        guard running.isEmpty, finishing.isEmpty else { return false }
        guard let claimable = try? await claimableQueued() else { return true }
        return claimable.isEmpty
    }

    private func notifyIfIdle() async {
        guard running.isEmpty, finishing.isEmpty else { return }
        guard let claimable = try? await claimableQueued(), claimable.isEmpty else { return }
        let waiters = Array(idleWaiters.values)
        idleWaiters.removeAll()
        for waiter in waiters { waiter.fire(.idle) }
    }

    // MARK: - Dispatch (event-driven, no polling)

    /// Claim queued rows (oldest first) up to `maxConcurrent` and start
    /// their handler tasks. Called only from state-change points (enqueue,
    /// completion, resume/resumeAll/retry) — never from a timer.
    private func pump() async {
        do {
            let candidates = try await claimableQueued()
            for job in candidates {
                guard running.count < maxConcurrent else { break }
                // A control that arrived between listing and claiming wins.
                if let intent = intents.removeValue(forKey: job.id) {
                    let state: JobRecord.State = intent == .pause ? .paused : .cancelled
                    _ = try await repo.setState(id: job.id, state: state, now: nowProvider())
                    continue
                }
                // Re-read inside the claim to defeat stale reads (§WI-003
                // actor-reentrancy note).
                guard let fresh = try await repo.fetch(id: job.id), fresh.state == .queued
                else { continue }
                guard try await repo.setState(id: fresh.id, state: .running, now: nowProvider())
                else { continue }
                // Re-dispatch (initial run, resume, retry, or relaunch
                // requeue): the sink must accept progress for this run.
                await sink.reopen(jobID: fresh.id, title: Self.kindTitle(fresh.kind))
                await startJob(fresh)
            }
            await notifyIfIdle()
        } catch {
            Self.log.error("pump failed: \(Self.redact(String(describing: error)), privacy: .public)")
            await tape("job queue hiccup: \(Self.redact(Self.describe(error)))")
            await notifyIfIdle()
        }
    }

    private func claimableQueued() async throws -> [JobRecord] {
        let rows = try await repo.list(includeFinished: false)
        return rows
            .filter { $0.state == .queued && handlers[$0.kind] != nil }
            .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }

    private func startJob(_ job: JobRecord) async {
        guard let handler = handlers[job.kind] else { return }
        let box = ControlBox(jobID: job.id, sink: sink)
        let context = JobContext(jobID: job.id, box: box)
        let task = Task {
            do {
                try await handler(job, context)
                let sawFlag = await box.isCancelledFlag
                await self.finish(jobID: job.id, box: box, result: sawFlag ? .returnedCancelled : .returned)
            } catch let failure as JobFailure {
                await self.finish(
                    jobID: job.id, box: box,
                    result: .failed(
                        message: failure.message, rawPayload: failure.rawPayload,
                        helperCall: failure.helperCall
                    )
                )
            } catch is CancellationError {
                await self.finish(jobID: job.id, box: box, result: .threwCancellation)
            } catch {
                await self.finish(
                    jobID: job.id, box: box,
                    result: .failed(
                        message: Self.describe(error), rawPayload: nil, helperCall: nil
                    )
                )
            }
        }
        running[job.id] = Running(task: task, box: box)
        Self.log.info("job \(job.id.uuidString, privacy: .public) (\(job.kind.rawValue, privacy: .public)) started")
        await tape("\(Self.kindTitle(job.kind)) → \(Self.stateTitle(.running))")
    }

    private enum FinishResult {
        case returned
        case returnedCancelled  // handler saw ctx.isCancelled and returned voluntarily
        case threwCancellation  // Swift CancellationError (task.cancel path)
        case failed(message: String, rawPayload: String?, helperCall: String?)
    }

    private func finish(jobID: UUID, box: ControlBox, result: FinishResult) async {
        finishing.insert(jobID)
        // Flush debounced progress BEFORE the terminal write so the final
        // progress numbers land in the same durable row. The job stays in
        // `running` across this await deliberately: `isIdle()` reads the
        // dict and the DB state as two steps, so dropping the dict entry
        // before the terminal row is written lets a waiter observe a
        // false idle (job neither running nor queued) mid-finish.
        await box.close()
        running[jobID] = nil
        let intent = intents.removeValue(forKey: jobID)
        let cancelledRequested = intent == .cancel
        let pauseRequested = intent == .pause
        let cooperativeCancel = await box.isCancelledFlag

        let finalState: JobRecord.State
        var errorText: String?
        var rawPayload: String?
        /// Tape evidence line for a failed run (appended after the
        /// terminal write — see the note at the bottom of this method).
        var trailMessage: String?
        /// Usability wave: which helper call the failure came out of
        /// (nil = not a helper-call failure). Appended to the trail line.
        var helperCallNote: String?
        switch result {
        case .returned:
            finalState = cancelledRequested || cooperativeCancel ? .cancelled : (pauseRequested ? .paused : .done)
        case .returnedCancelled:
            finalState = pauseRequested ? .paused : .cancelled
        case .threwCancellation:
            finalState = pauseRequested ? .paused : .cancelled
        case let .failed(message, raw, helperCall):
            if cancelledRequested || cooperativeCancel {
                finalState = .cancelled
            } else if pauseRequested {
                finalState = .paused
            } else {
                finalState = .failed
                errorText = Self.redact(message)
                rawPayload = raw
                // Usability wave: the failure trail names the helper call
                // that sank the job (plain label from the pipeline; the
                // endpoint + call metadata ride on the adjacent helper-
                // lane tape lines).
                helperCallNote = helperCall
            }
        }

        if finalState == .failed {
            // Permanent diagnosis trail (§12 spirit): the copy the owner
            // sees is intentionally vague; the log carries the evidence.
            let raw = rawPayload ?? ""
            let head = String(raw.prefix(240)).replacingOccurrences(of: "\n", with: " ")
            Self.log.error(
                "job failed id=\(jobID.uuidString, privacy: .public) error=\(Self.redact(errorText ?? ""), privacy: .public) rawBytes=\(raw.utf8.count, privacy: .public) rawHead=\(Self.redact(head), privacy: .public)"
            )
            trailMessage =
                "job failed id=\(jobID.uuidString) error=\(Self.redact(errorText ?? "")) "
                    + "rawBytes=\(raw.utf8.count) rawHead=\(Self.redact(head))"
            if let helperCallNote {
                trailMessage? += " — failed during helper call: \(Self.redact(helperCallNote))"
                Self.log.error(
                    "job failed during helper call id=\(jobID.uuidString, privacy: .public) call=\(Self.redact(helperCallNote), privacy: .public)"
                )
            }
            if let rawPayload {
                await persistRawPayloadReference(jobID: jobID, raw: rawPayload)
            }
        }

        var tapeTitle = "Job"
        if var job = try? await repo.fetch(id: jobID) {
            tapeTitle = Self.kindTitle(job.kind)
            job.state = finalState
            if finalState == .failed { job.error = errorText }
            job.updatedAt = nowProvider()
            _ = try? await repo.update(job)
        }
        // The row is terminal now: a reader can no longer mistake this job
        // for idle-and-done vs running, so it leaves `finishing` here.
        finishing.remove(jobID)
        Self.log.info("job \(jobID.uuidString, privacy: .public) → \(finalState.rawValue, privacy: .public)")
        // Tape AFTER the terminal DB write (deliberate: nothing may be
        // awaited between clearing `running` and the state write, or
        // `isIdle()` can report false idle mid-finish and tests/panels
        // read a still-`running` row).
        if let trailMessage {
            await tape(trailMessage)
        }
        await tape("\(tapeTitle) → \(Self.stateTitle(finalState))")
        await pump()
        await notifyIfIdle()
    }

    /// §12: raw payloads always land in `documents.raw_extraction`. The
    /// reference is the document row itself — the failed `jobs` row keeps
    /// `payload` (params incl. documentId) + `error` text.
    private func persistRawPayloadReference(jobID: UUID, raw: String) async {
        guard let job = try? await repo.fetch(id: jobID),
              let documentID = Self.documentId(inPayload: job.payload)
        else { return }
        _ = try? await documents.setRawExtraction(id: documentID, raw: raw)
    }

    /// Payload `documentId` probe (payloads are our own job-params JSON;
    /// mirrors JobRepo's internal matcher, which is not `public`).
    public static func documentId(inPayload payload: String) -> UUID? {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              let text = dict["documentId"] as? String
        else { return nil }
        return UUID(uuidString: text)
    }

    // MARK: - Error text + redaction

    /// Plain, secret-safe error text. Both `KeelogError` taxonomies
    /// (Persistence + AI) already redact their payloads at throw time;
    /// redaction at the storage boundary is the belt-and-braces pass.
    static func describe(_ error: Error) -> String {
        switch error {
        case let keelog as KeelogPersistence.KeelogError: return keelog.description
        case let keelog as KeelogAI.KeelogError: return keelog.description
        case is CancellationError: return "cancelled"
        default:
            if let local = error as? LocalizedError, let text = local.errorDescription { return text }
            return String(describing: error)
        }
    }

    static func redact(_ message: String) -> String {
        SecretRedaction.shared.redact(message)
    }

    // MARK: - Troubleshooting tape (volatile, redacted, memory only)

    /// Plain-language job titles for the tape — mirrors the Jobs panel
    /// wording (App `UserCopy.jobTitle`; the App lane can't be imported
    /// from here, so the table is duplicated by contract, not by accident).
    private static func kindTitle(_ kind: JobRecord.Kind) -> String {
        switch kind {
        case .invoiceExtract: "Reading invoice"
        case .manualLearn: "Learning vessel features"
        case .scheduleLookup: "Looking up maintenance info"
        // SchemaV6 wave: exhaustive switch — the copy line the App's
        // UserCopy.jobTitle mirrors (adds no queue logic).
        case .partEnrich: "Drafting a part description"
        }
    }

    /// Mirrors the Jobs panel state words (App `UserCopy.jobStateLabel`).
    private static func stateTitle(_ state: JobRecord.State) -> String {
        switch state {
        case .queued: "Waiting its turn"
        case .running: "Working"
        case .paused: "Paused"
        case .done: "Done"
        case .failed: "Couldn’t finish"
        case .cancelled: "Cancelled"
        }
    }

    /// One jobs-lane tape line. Redaction happens inside the store.
    private func tape(_ message: String, at date: Date? = nil) async {
        await activity.append(lane: .jobs, message: message, at: date ?? nowProvider())
    }

    /// Test seam: total debounced progress writes actually performed.
    func debugProgressWriteCount() async -> Int {
        await sink.writeCountSnapshot()
    }
}

// MARK: - JobContext

/// One handler run's cooperative-cancellation + progress surface.
/// Handlers MUST call ``checkCancelled()`` at chunk/page boundaries (FR-6
/// "per-chunk requests with cancel-at-boundary") and report ``progress``
/// for the Jobs panel.
public struct JobContext: Sendable {
    public let jobID: UUID
    fileprivate let box: ControlBox

    fileprivate init(jobID: UUID, box: ControlBox) {
        self.jobID = jobID
        self.box = box
    }

    /// True once cancel/pause was requested. Cheap; safe in tight loops.
    public var isCancelled: Bool {
        get async { await box.isCancelledFlag }
    }

    /// Throw `CancellationError()` when cancellation was requested — call
    /// at every chunk/page boundary (the queue maps the throw to
    /// `cancelled`/`paused` state).
    public func checkCancelled() async throws {
        if await box.isCancelledFlag { throw CancellationError() }
    }

    /// Report progress for the Jobs panel. Returns immediately; DB writes
    /// are coalesced (at most one per debounce window) and always flushed
    /// before the job's terminal state is persisted.
    public func progress(done: Int, of total: Int, detail: String? = nil) async {
        await box.report(done: done, total: total, detail: detail)
    }
}

// MARK: - Internals

/// Per-run cancel flag + progress funnel. One box per handler invocation.
fileprivate actor ControlBox {
    private let jobID: UUID
    private let sink: ProgressSink
    fileprivate var isCancelledFlag = false

    init(jobID: UUID, sink: ProgressSink) {
        self.jobID = jobID
        self.sink = sink
    }

    func cancel() { isCancelledFlag = true }

    func report(done: Int, total: Int, detail: String?) async {
        await sink.report(jobID: jobID, done: done, total: total, detail: detail)
    }

    /// Job finished: write any pending progress, then ignore later reports.
    func close() async {
        await sink.close(jobID: jobID)
    }
}

/// Debounced progress→DB writer shared by one queue instance. At most one
/// write per debounce window per job; `close` flushes and seals a job.
fileprivate actor ProgressSink {
    private struct Pending {
        var done: Int
        var total: Int
        var detail: String?
    }

    private let repo: JobRepo
    private let debounceNanoseconds: UInt64
    private let nowProvider: @Sendable () -> Date
    private let activity: ActivityStore
    private var pending: [UUID: Pending] = [:]
    private var timers: [UUID: Task<Void, Never>] = [:]
    private var closed: Set<UUID> = []
    private var writes = 0
    /// Tape plumbing: the tape-readable job title (set at re-dispatch) and
    /// the last progress detail put on the tape, so a line lands only on
    /// state CHANGES worth reading — not on every debounce tick.
    private var tapeTitles: [UUID: String] = [:]
    private var lastTapeDetail: [UUID: String] = [:]

    init(
        repo: JobRepo,
        debounceNanoseconds: UInt64,
        nowProvider: @escaping @Sendable () -> Date,
        activity: ActivityStore
    ) {
        self.repo = repo
        self.debounceNanoseconds = debounceNanoseconds
        self.nowProvider = nowProvider
        self.activity = activity
    }

    func report(jobID: UUID, done: Int, total: Int, detail: String?) {
        guard !closed.contains(jobID) else { return }
        pending[jobID] = Pending(done: done, total: total, detail: detail)
        guard timers[jobID] == nil else { return }
        timers[jobID] = Task { [debounceNanoseconds] in
            // Cancellation is swallowed: a cancelled job's last progress
            // still belongs in the DB.
            try? await Task.sleep(nanoseconds: debounceNanoseconds)
            await self.fire(jobID)
        }
    }

    func close(jobID: UUID) async {
        timers.removeValue(forKey: jobID)?.cancel()
        if let latest = pending.removeValue(forKey: jobID) {
            await performWrite(jobID, latest)
        }
        closed.insert(jobID)
        lastTapeDetail[jobID] = nil
        tapeTitles[jobID] = nil
    }

    /// Lift the terminal seal from a previous run at a re-dispatch point
    /// (queued→running). WI-013 fix for the defect flagged in ENV-NOTES
    /// after WI-012b: without this, a cancelled/paused job's re-run had
    /// its jobID still in `closed`, so every progress report was
    /// silently dropped and the Jobs panel showed a dead counter.
    func reopen(jobID: UUID, title: String) {
        closed.remove(jobID)
        // Stale debounce state from the sealed run (if any) is cleared;
        // close() already flushed or cancelled it.
        pending.removeValue(forKey: jobID)
        // A re-run earns a fresh set of tape lines.
        tapeTitles[jobID] = title
        lastTapeDetail[jobID] = nil
    }

    func writeCountSnapshot() -> Int { writes }

    private func fire(_ jobID: UUID) async {
        timers[jobID] = nil
        guard let latest = pending.removeValue(forKey: jobID) else { return }
        await performWrite(jobID, latest)
    }

    private func performWrite(_ jobID: UUID, _ progress: Pending) async {
        guard !closed.contains(jobID) else { return }
        writes += 1
        // Progress must never take a job down; a failed write shows up as a
        // stale Jobs panel at worst.
        _ = try? await repo.setProgress(
            id: jobID,
            done: progress.done,
            total: progress.total,
            detail: progress.detail,
            now: nowProvider()
        )
        // Tape: one line per progress DETAIL change (a new phase worth
        // reading), never per debounce tick. Detail text is the same
        // plain-language string the Jobs panel already shows.
        if let detail = progress.detail, !detail.isEmpty, detail != lastTapeDetail[jobID] {
            lastTapeDetail[jobID] = detail
            let title = tapeTitles[jobID] ?? "Job"
            await activity.append(
                lane: .jobs,
                message: "\(title): \(progress.done)/\(progress.total) — \(detail)",
                at: nowProvider()
            )
        }
    }
}

/// Fire-once continuation wrapper for idle waiters (resume exactly once,
/// from either the idle path or the timeout path).
private final class OnceResume: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<JobQueueWaitOutcome, Never>?

    func install(_ continuation: CheckedContinuation<JobQueueWaitOutcome, Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func fire(_ outcome: JobQueueWaitOutcome) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: outcome)
    }
}

/// Mirror of the queue's private `WaitOutcome` at file scope so `OnceResume`
/// can name it without crossing access levels.
enum JobQueueWaitOutcome: Sendable {
    case idle
    case timedOut
}
