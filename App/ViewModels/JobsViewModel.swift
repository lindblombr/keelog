import Foundation
import KeelogDomain
import KeelogPipelines
import Observation

/// Jobs panel feed (FR-6/FR-11): live progress list with retry / cancel /
/// pause / resume wired to the JobQueue actor. Refresh cadence is 1 s while
/// anything is active (NFR-6: no sub-second timers).
///
/// WI-014: `waitingToRetry` surfaces the transport's backoff wait (a
/// helper that answered "busy") on the running job — an honest chip, not
/// a new job state; the row stays `running` in the database.
@MainActor
@Observable
final class JobsViewModel {
    private let jobQueue: JobQueue
    private let waits: HelperWaitCenter

    private(set) var jobs: [JobRecord] = []
    var hasActiveJobs: Bool { jobs.contains { !$0.isTerminal } }
    /// Sidebar badge: everything the owner might still be waiting on.
    var activeCount: Int { jobs.filter { !$0.isTerminal }.count }
    var waitingToRetry: Bool { waits.isWaiting }
    /// One-line outcome of a delete attempt (the panel shows + clears it).
    var actionNote: String?

    init(jobQueue: JobQueue, waits: HelperWaitCenter) {
        self.jobQueue = jobQueue
        self.waits = waits
    }

    func refresh() async {
        jobs = (try? await jobQueue.list(includeFinished: true)) ?? []
        // A finished/wait-free refresh clears a stale wait marker.
        if !hasActiveJobs { waits.clear() }
    }

    func run(_ action: JobAction, on job: JobRecord) async {
        switch action {
        case .cancel: try? await jobQueue.cancel(jobID: job.id)
        case .pause: try? await jobQueue.pause(jobID: job.id)
        case .resume: try? await jobQueue.resume(jobID: job.id)
        case .retry: try? await jobQueue.retry(jobID: job.id)
        }
        await refresh()
    }

    // MARK: - Deleting rows (usability wave)

    /// Remove a TERMINAL job's row from the list. The queue is the only
    /// door (it refuses anything still in flight); the durable call log
    /// and every history row the job wrote are untouched — this clears
    /// the job row and nothing else.
    func delete(_ job: JobRecord) async {
        let removed = (try? await jobQueue.deleteIfTerminal(jobID: job.id)) ?? false
        actionNote = removed ? UserCopy.jobRowDeleted : UserCopy.jobRowNotDeletable
        await refresh()
    }

    /// "Cancel then delete" for queued/running/paused rows: stop the job
    /// through the existing cancel door, wait for it to LAND, then remove
    /// the row — the row is never ripped out mid-run. If the handler is
    /// still settling after a fair wait, the note says so honestly and
    /// the row stays.
    func cancelThenDelete(_ job: JobRecord) async {
        guard !job.isTerminal else { await delete(job); return }
        try? await jobQueue.cancel(jobID: job.id)
        // Poll the settle at a calm cadence (≈30 s ceiling). A queued
        // row is cancelled synchronously and lands on the first pass; a
        // running one lands at its next cooperative boundary.
        for _ in 0..<150 {
            if (try? await jobQueue.deleteIfTerminal(jobID: job.id)) == true {
                actionNote = UserCopy.jobRowCancelledAndDeleted
                await refresh()
                return
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        actionNote = UserCopy.jobRowStillSettling
        await refresh()
    }
}

enum JobAction: String {
    case cancel, pause, resume, retry
}
