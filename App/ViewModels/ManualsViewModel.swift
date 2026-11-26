import Foundation
import KeelogDomain
import KeelogPersistence
import KeelogPipelines
import Observation
import PDFKit

/// Manual learning front door (WI-012b, FR-6): the per-vessel manuals list
/// (kind badge, page-count cost estimate, learn progress), the Learn /
/// Re-learn enqueue (the `manualLearn` payload `{documentId, webLookup,
/// relearn}` — the JobQueue's (kind, documentId) coalescing keeps a second
/// live job from existing), the auto-offer after an import, and the
/// web-lookup double-gate UI half (opt-in default off here; the pipeline
/// re-checks the live capability at run time).
@MainActor
@Observable
final class ManualsViewModel {
    private let documents: DocumentRepo
    private let vessels: VesselRepo
    private let settings: SettingsRepo
    private let providerSettings: ProviderSettingsService
    private let documentStore: DocumentStore
    private let jobQueue: JobQueue

    private(set) var vesselsList: [Vessel] = []
    var selectedVesselID: UUID?
    private(set) var manuals: [VesselDocument] = []
    /// Page counts read OFFLINE with PDFKit (never through the AI helper);
    /// image manuals count as one page.
    private(set) var pageCounts: [UUID: Int] = [:]
    private(set) var learnJobs: [JobRecord] = []
    /// FR-6 grey-out half of the double gate: the current helper's
    /// `webSearch` capability. The opt-in itself stays a view decision.
    private(set) var webSearchAvailable = false
    var loadError: String?
    var actionNote: String?
    /// Non-nil right after a manual import: the sheet offering "Learn
    /// vessel features?" — nothing starts until the owner taps Start.
    var pendingLearnOffer: VesselDocument?

    init(
        documents: DocumentRepo,
        vessels: VesselRepo,
        settings: SettingsRepo,
        providerSettings: ProviderSettingsService,
        documentStore: DocumentStore,
        jobQueue: JobQueue
    ) {
        self.documents = documents
        self.vessels = vessels
        self.settings = settings
        self.providerSettings = providerSettings
        self.documentStore = documentStore
        self.jobQueue = jobQueue
    }

    var selectedVessel: Vessel? {
        vesselsList.first { $0.id == selectedVesselID }
    }

    var hasActiveLearnJobs: Bool { learnJobs.contains { !$0.isTerminal } }

    // MARK: - Loading

    func load() async {
        loadError = nil
        do {
            vesselsList = try await vessels.list()
            if selectedVesselID == nil || !vesselsList.contains(where: { $0.id == selectedVesselID }) {
                selectedVesselID = try await settings.currentVesselId() ?? vesselsList.first?.id
            }
            if let vesselID = selectedVesselID {
                manuals = try await documents.list(vesselID: vesselID, kind: .manual)
            } else {
                manuals = []
            }
            learnJobs = ((try? await jobQueue.list(includeFinished: true)) ?? [])
                .filter { $0.kind == .manualLearn }
            webSearchAvailable =
                (try? await providerSettings.firstEnabled())?.capabilities?.webSearch ?? false
        } catch {
            manuals = []
            loadError = UserCopy.manualsLoadFailed
        }
        await refreshPageCounts()
    }

    func selectVessel(_ id: UUID?) {
        selectedVesselID = id
    }

    /// PDFKit page counts read OFF the main actor (page-count only — the
    /// file's text is never touched here); awaited so callers see a
    /// consistent list when `load()` returns.
    private func refreshPageCounts() async {
        for doc in manuals where pageCounts[doc.id] == nil {
            if doc.mime.lowercased() != "application/pdf" {
                pageCounts[doc.id] = 1
                continue
            }
            let url = documentStore.url(for: doc.storedPath)
            let count = await Task.detached(priority: .utility) {
                PDFDocument(url: url)?.pageCount ?? 0
            }.value
            if count > 0 { pageCounts[doc.id] = count }
        }
    }

    // MARK: - Cost estimate (offline, from page count)

    /// Read-rounds estimate ≈ the fixed-window fallback the structure pass
    /// uses when a manual has no usable TOC (20 pages, 3 overlap).
    func estimatedReadRounds(for document: VesselDocument) -> Int? {
        guard let pages = pageCounts[document.id], pages > 0 else { return nil }
        let step = max(1, ManualLearningPipeline.fallbackWindow - ManualLearningPipeline.fallbackOverlap)
        return max(1, (pages + step - 1) / step)
    }

    // MARK: - Jobs

    func activeLearnJob(for document: VesselDocument) -> JobRecord? {
        learnJobs.first { !$0.isTerminal && JobQueue.documentId(inPayload: $0.payload) == document.id }
    }

    func latestLearnJob(for document: VesselDocument) -> JobRecord? {
        learnJobs
            .filter { JobQueue.documentId(inPayload: $0.payload) == document.id }
            .max { ($0.updatedAt, $0.createdAt) < ($1.updatedAt, $1.createdAt) }
    }

    /// Drafted-item count from the pipeline's `ManualLearnEnvelope`
    /// (`documents.raw_extraction`), Flow C's "Keelog found N…" line.
    func draftedCount(for document: VesselDocument) -> Int? {
        guard document.status == .needsReview, let raw = document.rawExtraction,
              let data = raw.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(ManualLearnEnvelope.self, from: data)
        else { return nil }
        return envelope.drafted
    }

    // MARK: - Enqueue (the only path a learn job starts)

    /// Enqueue `manualLearn` for this manual (idempotent per
    /// (kind, documentId) while non-terminal — the WI-007 rule). The
    /// opt-in travels in the payload; the pipeline applies its own
    /// capability gate on top.
    func learn(_ document: VesselDocument, webLookup: Bool = false, relearn: Bool = false) async {
        guard let vesselID = document.vesselId else {
            actionNote = UserCopy.needsBoatFirst
            return
        }
        do {
            let payload = ManualLearningPipeline.Payload(
                documentId: document.id, webLookup: webLookup, relearn: relearn
            )
            _ = try await jobQueue.enqueue(
                kind: .manualLearn,
                payload: try payload.encoded(),
                vesselId: vesselID,
                documentId: document.id
            )
            actionNote = UserCopy.learnQueuedNote
            learnJobs = ((try? await jobQueue.list(includeFinished: true)) ?? [])
                .filter { $0.kind == .manualLearn }
        } catch {
            actionNote = UserCopy.errorCopy(for: error)
        }
    }

    // MARK: - Auto-offer after import (FR-6 Flow C; never auto-starts)

    /// Called after imports/vessel assignment with the document ids that
    /// just landed. A manual with a boat and no live learn job becomes the
    /// pending offer — a suggestion the owner answers, nothing more.
    func offerLearnAfterImport(documentIDs: [UUID]) async {
        guard pendingLearnOffer == nil else { return }
        for id in documentIDs {
            guard let doc = try? await documents.fetch(id: id),
                  doc.kind == .manual, doc.vesselId != nil,
                  doc.status == .pending || doc.status == .failed,
                  activeLearnJob(for: doc) == nil
            else { continue }
            pendingLearnOffer = doc
            return
        }
    }

    func dismissLearnOffer() { pendingLearnOffer = nil }
}
