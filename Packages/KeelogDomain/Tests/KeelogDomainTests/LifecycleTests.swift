import Foundation
import Testing

@testable import KeelogDomain

/// Full 6×6 transition matrix for WorkItem states (WI-002 AC).
/// Allowed: draft→needsReview, needsReview→confirmed|rejected,
/// any→excludedBookkeeping|pendingEstimate (WorkItem only), no self-loops.
@Suite("Lifecycle — WorkItem matrix")
struct WorkItemLifecycleTests {
    private static let all = WorkItem.State.allCases

    /// The complete allowed set, written out (not derived) so a regression in
    /// `Lifecycle` is caught, not mirrored.
    private static let allowed: Set<String> = [
        "draft>needsReview",
        "draft>excludedBookkeeping",
        "draft>pendingEstimate",
        "needsReview>confirmed",
        "needsReview>rejected",
        "needsReview>excludedBookkeeping",
        "needsReview>pendingEstimate",
        "confirmed>excludedBookkeeping",
        "confirmed>pendingEstimate",
        "rejected>excludedBookkeeping",
        "rejected>pendingEstimate",
        "excludedBookkeeping>pendingEstimate",
        "pendingEstimate>excludedBookkeeping",
    ]

    @Test("every pair matches the pinned matrix", arguments: all, all)
    func matrix(from: WorkItem.State, to: WorkItem.State) {
        let expected = Self.allowed.contains("\(from.rawValue)>\(to.rawValue)")
        #expect(Lifecycle.canTransition(from, to: to) == expected, "\(from)→\(to)")
    }

    @Test("no self-transitions")
    func noSelfTransitions() {
        for state in Self.all {
            #expect(!Lifecycle.canTransition(state, to: state))
        }
    }

    @Test("side states reachable from every state (WorkItem only)")
    func anyToSideStates() {
        for state in Self.all {
            let others = Set(Self.all).subtracting([state])
            for side in [WorkItem.State.excludedBookkeeping, .pendingEstimate] where side != state {
                #expect(others.contains(side))
                #expect(Lifecycle.canTransition(state, to: side), "\(state)→\(side)")
            }
        }
    }

    @Test("main chain forbids skipping review")
    func noDraftToConfirmed() {
        let draft: WorkItem.State = .draft
        #expect(!Lifecycle.canTransition(draft, to: .confirmed))
        #expect(!Lifecycle.canTransition(draft, to: .rejected))
    }
}

/// 4×4 matrix for MaintenanceItem: draft→needsReview→confirmed|rejected only.
@Suite("Lifecycle — MaintenanceItem matrix")
struct MaintenanceLifecycleTests {
    private static let all = MaintenanceItem.State.allCases
    private static let allowed: Set<String> = [
        "draft>needsReview",
        "needsReview>confirmed",
        "needsReview>rejected",
    ]

    @Test("every pair matches the pinned matrix", arguments: all, all)
    func matrix(from: MaintenanceItem.State, to: MaintenanceItem.State) {
        let expected = Self.allowed.contains("\(from.rawValue)>\(to.rawValue)")
        #expect(Lifecycle.canTransition(from, to: to) == expected, "\(from)→\(to)")
    }

    @Test("bookkeeping/estimate states are WorkItem-only")
    func maintenanceHasFourStatesOnly() {
        #expect(MaintenanceItem.State.allCases.count == 4)
        #expect(!MaintenanceItem.State.allCases.contains { $0.rawValue == "excludedBookkeeping" })
        #expect(!MaintenanceItem.State.allCases.contains { $0.rawValue == "pendingEstimate" })
    }
}
