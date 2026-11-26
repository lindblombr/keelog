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
}

enum JobAction: String {
    case cancel, pause, resume, retry
}
