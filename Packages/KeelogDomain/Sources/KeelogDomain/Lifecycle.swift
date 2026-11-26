import Foundation

/// Lifecycle state machine (architecture §1 principle 3, WI-002 card):
///
/// - main chain: `draft → needsReview → confirmed | rejected`
/// - WorkItem-only side states: **any** state may move to
///   `excludedBookkeeping` or `pendingEstimate` (bookkeeping exclusion L6,
///   estimate handling L2).
///
/// Rules implemented exactly as specced:
/// - transitions not listed are forbidden (no direct draft→confirmed);
/// - self-transitions are rejected (a no-op is not a transition);
/// - `any →` includes the terminal states `confirmed`/`rejected` (a confirmed
///   line can later be reclassified as bookkeeping), but never to itself.
public enum Lifecycle: Sendable {
    /// Allowed WorkItem transitions out of `from` (excluding self).
    public static func allowedTransitions(from: WorkItem.State) -> Set<WorkItem.State> {
        var allowed: Set<WorkItem.State> = [.excludedBookkeeping, .pendingEstimate]
        switch from {
        case .draft:
            allowed.insert(.needsReview)
        case .needsReview:
            allowed.insert(.confirmed)
            allowed.insert(.rejected)
        case .confirmed, .rejected, .excludedBookkeeping, .pendingEstimate:
            break
        }
        allowed.remove(from)
        return allowed
    }

    /// Allowed MaintenanceItem transitions out of `from` (excluding self).
    public static func allowedTransitions(from: MaintenanceItem.State) -> Set<MaintenanceItem.State> {
        switch from {
        case .draft: return [.needsReview]
        case .needsReview: return [.confirmed, .rejected]
        case .confirmed, .rejected: return []
        }
    }

    public static func canTransition(_ from: WorkItem.State, to: WorkItem.State) -> Bool {
        allowedTransitions(from: from).contains(to)
    }

    public static func canTransition(_ from: MaintenanceItem.State, to: MaintenanceItem.State) -> Bool {
        allowedTransitions(from: from).contains(to)
    }
}
