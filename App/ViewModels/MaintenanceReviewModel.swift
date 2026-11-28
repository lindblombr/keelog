import AppKit
import Foundation
import KeelogDomain
import KeelogPersistence
import KeelogPipelines
import Observation

/// The maintenance review queue (WI-012b, FR-6 "everything lands as a
/// draft"): `maintenance_items` rows still at `needsReview`, grouped by
/// basis (manual / web / other), each with editable triggers, the quote +
/// a link into the stored manual, and Accept / Edit / Discard.
///
/// Accept-policy ruling (docs/ENV-NOTES.md 2026-11-26, binding): a
/// `quoteVerified == false` manual row can ONLY be accepted through the
/// explicit informed-confirm (`informedConfirm: true` from the card's
/// "are you sure?" toggle). The accepted row KEEPS its provenance flag,
/// so the "unverified" badge is permanent in every view that shows it.
/// Zero-confirmed-without-tap is absolute: nothing in this type runs
/// without a call from a user action.
@MainActor
@Observable
final class MaintenanceReviewModel {
    private let maintenance: MaintenanceRepo
    private let systems: SystemRepo
    private let vessels: VesselRepo
    private let documents: DocumentRepo
    private let taskCodes: TaskCodeRepo
    private let settings: SettingsRepo
    private let documentStore: DocumentStore

    private(set) var vesselsList: [Vessel] = []
    var selectedVesselID: UUID?
    /// All maintenance rows for the vessel (any state) — the queue filters.
    private(set) var items: [MaintenanceItem] = []
    private(set) var boatSystems: [SystemNode] = []
    private(set) var knownCodes: [TaskCode] = []
    /// Manual filename per document id (quote source lines).
    private(set) var sourceNames: [UUID: String] = [:]
    /// Loaded document rows (for opening the stored PDF off the load pass).
    private var cachedDocuments: [UUID: VesselDocument] = [:]
    var loadError: String?
    var actionNote: String?

    init(
        maintenance: MaintenanceRepo,
        systems: SystemRepo,
        vessels: VesselRepo,
        documents: DocumentRepo,
        taskCodes: TaskCodeRepo,
        settings: SettingsRepo,
        documentStore: DocumentStore
    ) {
        self.maintenance = maintenance
        self.systems = systems
        self.vessels = vessels
        self.documents = documents
        self.taskCodes = taskCodes
        self.settings = settings
        self.documentStore = documentStore
    }

    // MARK: - Grouping

    /// Usability wave: when set (from a manual row's "Review N drafts →"
    /// action), the queue shows ONLY that manual's rows. The filter
    /// narrows what the surface shows; it never hides data from the
    /// accept/discard plumbing itself.
    var documentFilter: UUID?

    private var visibleItems: [MaintenanceItem] {
        guard let documentFilter else { return items }
        return items.filter { $0.provenance?.documentId == documentFilter }
    }

    /// Banner text while the queue is filtered (nil = unfiltered).
    var filterBanner: String? {
        guard let documentFilter else { return nil }
        if let name = sourceNames[documentFilter] {
            return UserCopy.reviewFilterBanner(manual: name, count: pendingCount)
        }
        return UserCopy.reviewFilterUnknownManual
    }

    func clearDocumentFilter() { documentFilter = nil }

    private var pending: [MaintenanceItem] { visibleItems.filter { $0.state == .needsReview } }
    var manualDrafts: [MaintenanceItem] { pending.filter { $0.basis == .manual } }
    var webDrafts: [MaintenanceItem] { pending.filter { $0.basis == .web } }
    var otherDrafts: [MaintenanceItem] {
        pending.filter { $0.basis != .manual && $0.basis != .web }
    }
    var acceptedRows: [MaintenanceItem] { visibleItems.filter { $0.state == .confirmed } }
    var pendingCount: Int { pending.count }

    /// Accepted rows still carrying an unverified quote — the permanent
    /// badge population (accept-policy ruling).
    func isUnverified(_ item: MaintenanceItem) -> Bool {
        item.basis == .manual && item.provenance?.quoteVerified == false
    }

    /// Bulk-accept eligibility: manual rows whose quote WAS verified.
    /// Unverified and web rows are never in this set (ruling + FR-6:
    /// online suggestions land "like everything else" — one tap each).
    static func bulkAcceptable(_ item: MaintenanceItem) -> Bool {
        item.state == .needsReview && item.basis == .manual
            && item.provenance?.quoteVerified == true
    }

    var bulkAcceptableCount: Int { visibleItems.filter(Self.bulkAcceptable).count }

    func hasNoTrigger(_ item: MaintenanceItem) -> Bool {
        item.intervalMonths == nil && item.intervalHours == nil && item.dueMonth == nil
    }

    // MARK: - Loading

    func load() async {
        loadError = nil
        do {
            vesselsList = try await vessels.list()
            if selectedVesselID == nil || !vesselsList.contains(where: { $0.id == selectedVesselID }) {
                selectedVesselID = try await settings.currentVesselId() ?? vesselsList.first?.id
            }
            guard let vesselID = selectedVesselID else {
                items = []
                boatSystems = []
                return
            }
            items = try await maintenance.list(vesselID: vesselID, state: nil, enabledOnly: false)
            boatSystems = try await systems.list(vesselID: vesselID)
            knownCodes = try await taskCodes.list()
            for item in items {
                if let docID = item.provenance?.documentId, sourceNames[docID] == nil,
                   let doc = try await documents.fetch(id: docID) {
                    sourceNames[docID] = doc.filename
                    cachedDocuments[docID] = doc
                }
            }
        } catch {
            items = []
            loadError = UserCopy.maintenanceLoadFailed
        }
    }

    func selectVessel(_ id: UUID?) {
        selectedVesselID = id
    }

    private func reloadItems() async {
        guard let vesselID = selectedVesselID else { return }
        items = (try? await maintenance.list(vesselID: vesselID, state: nil, enabledOnly: false)) ?? items
    }

    // MARK: - Provenance display

    func sourceFileName(for item: MaintenanceItem) -> String? {
        item.provenance?.documentId.flatMap { sourceNames[$0] }
            ?? item.provenance?.sourceName
    }

    func systemName(for id: UUID?) -> String? {
        guard let id else { return nil }
        return boatSystems.first { $0.id == id }?.name
    }

    /// Opens the stored manual (the "manual p.N" link). Best-effort; the
    /// quote/page text is shown on the card regardless.
    func openManual(for item: MaintenanceItem) async {
        guard let docID = item.provenance?.documentId else { return }
        let doc: VesselDocument?
        if let cached = cachedDocuments[docID] {
            doc = cached
        } else {
            doc = try? await documents.fetch(id: docID)
        }
        guard let doc else { return }
        cachedDocuments[docID] = doc
        sourceNames[docID] = doc.filename
        NSWorkspace.shared.open(documentStore.url(for: doc.storedPath))
    }

    /// WI-013: set by AppContainer — runs the work↔schedule matcher for
    /// every item that just became official. Optional by design: the
    /// model works standalone (tests) without it.
    var onScheduleConfirmed: ((MaintenanceItem) async -> Void)?

    // MARK: - Accept (the ONLY path to confirmed)

    /// Accept one draft. An unverified manual quote needs the explicit
    /// informed-confirm tap — refusing here is the accept-policy rule; the
    /// view's toggle is what passes `informedConfirm: true`.
    @discardableResult
    func accept(_ item: MaintenanceItem, informedConfirm: Bool = false) async -> Bool {
        guard Lifecycle.canTransition(item.state, to: .confirmed) else {
            actionNote = UserCopy.transitionNotPossible
            return false
        }
        if isUnverified(item), !informedConfirm {
            actionNote = UserCopy.informedConfirmBlockedNote
            return false
        }
        var updated = item
        updated.state = .confirmed
        // Provenance and detail stay EXACTLY as-is: the unverified flag
        // (and the "quote not verified" note) is the permanent badge.
        guard (try? await maintenance.update(updated)) ?? false else {
            actionNote = UserCopy.historySaveFailed
            return false
        }
        await onScheduleConfirmed?(updated)   // WI-013 matcher pass
        await reloadItems()
        return true
    }

    /// Bulk accept: manual rows with quote-verified provenance ONLY.
    /// Unverified and web rows are untouched — no silent accepts.
    @discardableResult
    func acceptAllVerified() async -> Int {
        var count = 0
        for item in items where Self.bulkAcceptable(item) {
            var updated = item
            updated.state = .confirmed
            if (try? await maintenance.update(updated)) ?? false {
                count += 1
                await onScheduleConfirmed?(updated)   // WI-013 matcher pass
            }
        }
        await reloadItems()
        if count > 0 { actionNote = UserCopy.maintenanceAccepted(count) }
        return count
    }

    // MARK: - Discard

    func discard(_ item: MaintenanceItem) async {
        guard Lifecycle.canTransition(item.state, to: .rejected) else {
            actionNote = UserCopy.transitionNotPossible
            return
        }
        var updated = item
        updated.state = .rejected
        if (try? await maintenance.update(updated)) ?? false {
            actionNote = UserCopy.maintenanceDiscarded(item.title)
        } else {
            actionNote = UserCopy.historySaveFailed
        }
        await reloadItems()
    }

    // MARK: - Edits (in place; the row stays needsReview until accepted)

    /// Replace the trigger bundle from the card's fields. Validation:
    /// months ≥ 1, hours > 0, dueMonth 1–12 (the pipeline validated on
    /// insert; user edits re-check here). Empty = cleared.
    func setTrigger(
        _ item: MaintenanceItem, months: Int?, hours: Double?, dueMonth: Int?
    ) async {
        if let months, months < 1 {
            actionNote = UserCopy.maintenanceTriggerInvalid
            return
        }
        if let hours, hours <= 0 || hours != hours {   // NaN guard
            actionNote = UserCopy.maintenanceTriggerInvalid
            return
        }
        if let dueMonth, !(1...12).contains(dueMonth) {
            actionNote = UserCopy.maintenanceTriggerInvalid
            return
        }
        var updated = item
        updated.intervalMonths = months
        updated.intervalHours = hours
        updated.dueMonth = dueMonth
        if (try? await maintenance.update(updated)) ?? false {
            actionNote = UserCopy.maintenanceTriggerSaved
        } else {
            actionNote = UserCopy.historySaveFailed
        }
        await reloadItems()
    }

    func setTitle(_ item: MaintenanceItem, title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { await reloadItems(); return }
        var updated = item
        updated.title = trimmed
        _ = try? await maintenance.update(updated)
        await reloadItems()
    }

    func setSystem(_ item: MaintenanceItem, systemID: UUID?) async {
        var updated = item
        updated.systemId = systemID
        _ = try? await maintenance.update(updated)
        await reloadItems()
    }

    func setTaskCode(_ item: MaintenanceItem, taskCode: String?) async {
        var updated = item
        updated.taskCode = taskCode
        _ = try? await maintenance.update(updated)
        await reloadItems()
    }

    // MARK: - Categories (WI-008 parity: new codes only via user tap)

    func addCategory(code: String, label: String, assignTo item: MaintenanceItem) async {
        let trimmedCode = TaskTaxonomy.normalizedCode(code)
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TaskTaxonomy.isValidCode(trimmedCode), !trimmedLabel.isEmpty else {
            actionNote = UserCopy.categoryRejected
            return
        }
        _ = try? await taskCodes.upsert(
            TaskCode(code: trimmedCode, label: trimmedLabel, group: nil, builtin: false)
        )
        knownCodes = (try? await taskCodes.list()) ?? knownCodes
        var updated = item
        updated.taskCode = trimmedCode
        _ = try? await maintenance.update(updated)
        await reloadItems()
        actionNote = "Added “\(trimmedLabel)” and used it for that item."
    }
}
