import Foundation
import Observation

/// WI-014 (FR-11): when a provider request hits a busy server and the
/// transport sleeps before retrying, the wait happens *inside* the client
/// (the `ProviderTransport.sleeper` seam). This tiny actor lets the App
/// surface that wait honestly — the Jobs panel shows a "Waiting to retry"
/// chip on the running job while a wait is live — without inventing a new
/// durable job state (the row stays `running`, exactly as WI-007 defined).
@MainActor
@Observable
final class HelperWaitCenter {
    private(set) var waitingSince: Date?
    private(set) var waitingUntil: Date?

    /// Called from the transport's sleeper (any thread) before sleeping.
    func noteWait(seconds: TimeInterval) {
        let now = Date()
        waitingSince = now
        waitingUntil = now.addingTimeInterval(seconds)
    }

    /// A wait is live if one started and its horizon hasn't passed (a
    /// small grace covers clock skew between note and poll).
    var isWaiting: Bool {
        guard let since = waitingSince, let until = waitingUntil else { return false }
        let now = Date()
        return now >= since.addingTimeInterval(-1) && now <= until.addingTimeInterval(1)
    }

    func clear() {
        waitingSince = nil
        waitingUntil = nil
    }
}
