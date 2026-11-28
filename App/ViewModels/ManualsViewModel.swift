import Foundation
import KeelogDomain
import KeelogPersistence
import KeelogPipelines
import Observation
import PDFKit
import os

/// Manual learning front door (WI-012b, FR-6): the per-vessel manuals list
/// (kind badge, page-count cost estimate, learn progress), the Learn /
/// Re-learn enqueue (the `manualLearn` payload `{documentId, webLookup,
/// relearn, variantScope?}` — the JobQueue's (kind, documentId) coalescing
/// keeps a second live job from existing), the auto-offer after an import,
/// and the web-lookup double-gate UI half (opt-in default off here; the
/// pipeline re-checks the live capability at run time).
///
/// Variant scoping (multi-product manuals): when the Learn sheet opens for
/// a manual with no saved scope, `prepareVariantScope` runs one quick
/// coverage check over the opening pages. Several products → the sheet
/// asks the owner which one is theirs before Start unlocks; the answer is
/// persisted on `documents.variant_scope` and travels in the job payload.
/// The check NEVER blocks learning — helper missing, failure or timeout
/// settles as "unscoped" with a plain log line.
@MainActor
@Observable
final class ManualsViewModel {
    private let documents: DocumentRepo
    private let vessels: VesselRepo
    private let settings: SettingsRepo
    private let providerSettings: ProviderSettingsService
    private let documentStore: DocumentStore
    private let jobQueue: JobQueue
    /// Usability wave: live per-manual draft counts (the "Review N drafts →"
    /// action). Optional so test fixtures don't need a DB; nil = no counts.
    private let maintenance: MaintenanceRepo?
    /// Same seam the learn job uses (AppContainer's plan builder): resolve
    /// the helper for the coverage check. `nil` answer = "no helper" =
    /// unscoped, silent.
    private let scopeHelper: @Sendable () async -> ManualLearningPipeline.ProviderPlan?

    /// The coverage-check flow state per manual (view-model state — the
    /// probed variant LIST deliberately never lands in the DB; only the
    /// owner's CHOICE does, on the document row).
    enum ScopeStage: Equatable {
        case checking
        case unscoped
        case choose([String])
    }

    /// Owner's answer in the picker (in-memory until Start taps; Start
    /// persists it honestly: variant → `variant_scope`, "all of it" → nil).
    enum ScopePick: Equatable {
        case all
        case variant(String)
    }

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
    private(set) var scopeStages: [UUID: ScopeStage] = [:]
    /// LIVE count of still-un-reviewed drafts each manual produced
    /// (usability wave: the row's "Review N drafts →" action only shows
    /// when this is > 0 — accepted/discarded drafts stop counting).
    private(set) var draftCounts: [UUID: Int] = [:]
    private(set) var scopePicks: [UUID: ScopePick] = [:]
    /// Probed variant names (survives sheet close so "change" can reopen
    /// the picker without re-asking the helper).
    private(set) var probedVariants: [UUID: [String]] = [:]
    var loadError: String?
    var actionNote: String?
    /// Non-nil right after a manual import: the sheet offering "Learn
    /// vessel features?" — nothing starts until the owner taps Start.
    var pendingLearnOffer: VesselDocument?

    private static let scopeLog = Logger(subsystem: "com.keelog.app", category: "learn")

    init(
        documents: DocumentRepo,
        vessels: VesselRepo,
        settings: SettingsRepo,
        providerSettings: ProviderSettingsService,
        documentStore: DocumentStore,
        jobQueue: JobQueue,
        scopeHelper: @escaping @Sendable () async -> ManualLearningPipeline.ProviderPlan? = { nil },
        maintenance: MaintenanceRepo? = nil
    ) {
        self.documents = documents
        self.vessels = vessels
        self.settings = settings
        self.providerSettings = providerSettings
        self.documentStore = documentStore
        self.jobQueue = jobQueue
        self.scopeHelper = scopeHelper
        self.maintenance = maintenance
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
            // Live draft counts per manual (fresh reads — accepted or
            // discarded drafts stop counting immediately).
            if let maintenance, let vesselID = selectedVesselID {
                var counts: [UUID: Int] = [:]
                let drafts = (try? await maintenance.list(
                    vesselID: vesselID, state: .needsReview, enabledOnly: false
                )) ?? []
                for item in drafts {
                    if let docID = item.provenance?.documentId { counts[docID, default: 0] += 1 }
                }
                draftCounts = counts
            } else {
                draftCounts = [:]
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
    /// Still-un-reviewed drafts from this manual (usability wave).
    func draftsWaiting(for document: VesselDocument) -> Int? {
        draftCounts[document.id]
    }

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
    /// capability gate on top. `variantScope` is the owner's answer to
    /// the coverage question (nil = learn everything); the choice is
    /// persisted on the document row before the job is queued, so a
    /// re-learn can honor it even with a payload from before the field.
    func learn(
        _ document: VesselDocument, webLookup: Bool = false, relearn: Bool = false,
        variantScope: String? = nil
    ) async {
        guard let vesselID = document.vesselId else {
            actionNote = UserCopy.needsBoatFirst
            return
        }
        do {
            let scope = Self.scrub(variantScope)
            try await persistScope(scope, on: document)
            let payload = ManualLearningPipeline.Payload(
                documentId: document.id, webLookup: webLookup, relearn: relearn,
                variantScope: scope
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

    /// `documents.variant_scope` write-through: chosen variant → the string;
    /// "all of it" → nil (nothing was filtered, nothing is recorded).
    private func persistScope(_ scope: String?, on document: VesselDocument) async throws {
        guard Self.scrub(document.variantScope) != scope else { return }
        var updated = document
        updated.variantScope = scope
        _ = try await documents.update(updated)
    }

    static func scrub(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Coverage check (before learning a possibly multi-product manual)

    /// The Learn sheet calls this when it opens. A manual that already
    /// carries a saved scope is never re-probed (the sheet shows the
    /// one-line note instead). Outcomes: `.unscoped` (single product, or
    /// the check could not be answered — learning proceeds normally),
    /// `.choose(variants)` (the sheet asks the owner which one is theirs).
    func prepareVariantScope(for document: VesselDocument) async {
        guard document.kind == .manual, document.vesselId != nil else { return }
        guard scopeStages[document.id] == nil else { return }
        guard Self.scrub(document.variantScope) == nil else { return }
        scopeStages[document.id] = .checking
        let answer = await probeCoverage(of: document)
        guard let answer, answer.needsOwnerChoice else {
            scopeStages[document.id] = .unscoped
            return
        }
        probedVariants[document.id] = answer.variants
        scopeStages[document.id] = .choose(answer.variants)
    }

    /// "change" next to a saved scope: reopen the picker with the full
    /// variant list — the saved list if the view-model still has it,
    /// otherwise re-probed lazily here (never read back from the DB).
    func reopenVariantChoice(for document: VesselDocument) async {
        let saved = Self.scrub(document.variantScope)
        scopeStages[document.id] = .checking
        let variants: [String]
        if let remembered = probedVariants[document.id] {
            variants = remembered
        } else if let answer = await probeCoverage(of: document) {
            variants = answer.variants
            probedVariants[document.id] = variants
        } else {
            variants = []
        }
        var options = variants
        if let saved, !options.contains(where: { $0.lowercased() == saved.lowercased() }) {
            options.append(saved)
        }
        scopeStages[document.id] = .choose(options)
    }

    func setScopePick(_ pick: ManualsViewModel.ScopePick?, for document: VesselDocument) {
        if let pick {
            scopePicks[document.id] = pick
        } else {
            scopePicks[document.id] = nil
        }
    }

    /// What the sheet should pre-select: the owner's in-memory pick, or
    /// the saved scope when reopening the picker to change it.
    func scopePick(for document: VesselDocument) -> ScopePick? {
        if let stored = scopePicks[document.id] { return stored }
        guard let saved = Self.scrub(document.variantScope) else { return nil }
        return .variant(saved)
    }

    /// Effective scope for an enqueue: the picker's answer if one was
    /// given, else whatever the document already records.
    func effectiveScope(for document: VesselDocument) -> String? {
        switch scopePicks[document.id] {
        case .variant(let variant): Self.scrub(variant)
        case .all: nil
        case nil: Self.scrub(document.variantScope)
        }
    }

    /// One cheap call over the opening pages. Every failure path answers
    /// `nil` — the coverage check never blocks, never fails a learn; the
    /// only trace is this plain log line (design §3 vocabulary).
    private func probeCoverage(of document: VesselDocument) async -> VariantScopeProbe.Answer? {
        guard let plan = await scopeHelper() else {
            Self.scopeLog.info("Coverage check has no reading helper available for \"\(document.filename, privacy: .public)\" — learning the whole manual")
            return nil
        }
        let fileURL = documentStore.url(for: document.storedPath)
        let mime = document.mime
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            Self.scopeLog.info("Coverage check could not open \"\(document.filename, privacy: .public)\" — learning the whole manual")
            return nil
        }
        // Page text is read OFF the main actor with PDFKit/Vision, exactly
        // like the page-count chip; only the first pages are ever used.
        let preview = await Task.detached(priority: .utility) {
            VariantScopeProbe.preview(pages: DocReading.read(fileURL: fileURL, mime: mime).pages)
        }.value
        var vessel: Vessel?
        if let vesselID = document.vesselId {
            vessel = try? await vessels.fetch(id: vesselID)
        }
        let request = VariantScopeProbe.request(
            vessel: vessel, filename: document.filename, preview: preview
        )
        guard let answer = await VariantScopeProbe.check(client: plan.client, request: request) else {
            // `check` already logged the plain "answered nothing" line.
            return nil
        }
        return answer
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
