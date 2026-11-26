import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogPersistence
import KeelogPipelines

/// WI-012b: the Jobs panel controls exercised through `JobsViewModel`
/// against the REAL `JobQueue` on `manualLearn` rows. (The real-handler
/// cancel→resume no-duplicate-drafts proof lives in the KeelogPipelines
/// end-to-end suite; this covers the App-side plumbing per kind.)
@Suite("JobsViewModel × manualLearn (WI-012b)")
@MainActor
struct JobsPanelManualTests {
    private func queuedLearnJob(_ fixture: ManualFixture, documentID: UUID) async throws -> JobRecord {
        try await fixture.queue.enqueue(
            kind: .manualLearn,
            payload: try ManualLearningPipeline.Payload(documentId: documentID).encoded(),
            vesselId: fixture.vessel.id,
            documentId: documentID
        )
    }

    @Test("pause, resume, cancel and retry drive a manualLearn row")
    func panelControls() async throws {
        let fixture = try await makeManualFixture()
        // No handler is registered: rows stay put instead of running, so
        // every state transition below is the control's doing alone.
        let document = try await seedManualDocument(fixture)
        let job = try await queuedLearnJob(fixture, documentID: document.id)
        let vm = JobsViewModel(jobQueue: fixture.queue, waits: HelperWaitCenter())
        await vm.refresh()
        #expect(vm.jobs.contains { $0.id == job.id && $0.state == .queued })

        await vm.run(.pause, on: job)
        #expect(try #require(await fixture.jobs.fetch(id: job.id)).state == .paused)

        await vm.run(.resume, on: try #require(await fixture.jobs.fetch(id: job.id)))
        #expect(try #require(await fixture.jobs.fetch(id: job.id)).state == .queued)

        await vm.run(.cancel, on: try #require(await fixture.jobs.fetch(id: job.id)))
        #expect(try #require(await fixture.jobs.fetch(id: job.id)).state == .cancelled)

        await vm.run(.retry, on: try #require(await fixture.jobs.fetch(id: job.id)))
        let retried = try #require(await fixture.jobs.fetch(id: job.id))
        #expect(retried.state == .queued)
        #expect(retried.error == nil)
    }

    @Test("a second Learn tap on a live job coalesces (Jobs panel shows one row)")
    func oneRowPerManual() async throws {
        let fixture = try await makeManualFixture()
        let document = try await seedManualDocument(fixture)
        let vm = fixture.makeManualsVM()
        await vm.learn(document)
        await vm.learn(document, relearn: true)
        let jobsVM = JobsViewModel(jobQueue: fixture.queue, waits: HelperWaitCenter())
        await jobsVM.refresh()
        #expect(jobsVM.jobs.filter { $0.kind == .manualLearn }.count == 1)
    }
}
