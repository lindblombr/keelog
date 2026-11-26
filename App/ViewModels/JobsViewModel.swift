import Foundation
import KeelogDomain
import KeelogPipelines
import Observation

/// Jobs panel feed (FR-6/FR-11): live progress list with retry / cancel /
/// pause / resume wired to the JobQueue actor. Refresh cadence is 1 s while
/// anything is active (NFR-6: no sub-second timers).
@MainActor
@Observable
final class JobsViewModel {
    private let jobQueue: JobQueue

    private(set) var jobs: [JobRecord] = []
    var hasActiveJobs: Bool { jobs.contains { !$0.isTerminal } }

    init(jobQueue: JobQueue) {
        self.jobQueue = jobQueue
    }

    func refresh() async {
        jobs = (try? await jobQueue.list(includeFinished: true)) ?? []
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
