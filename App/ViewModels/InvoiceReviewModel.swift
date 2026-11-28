import Foundation
import KeelogDomain
import KeelogPersistence
import KeelogPipelines
import Observation

/// View-model behind the Review sheet (design §6 "the trust surface").
/// Everything here is read-only until the user taps: rows arrive
/// `needsReview` and only this view-model's explicit accept actions move
/// them to `confirmed` through the Lifecycle guard (FR-3/FR-5).
@MainActor
@Observable
final class InvoiceReviewModel {
    private let documents: DocumentRepo
    private let invoices: InvoiceRepo
    private let workItems: WorkItemRepo
    private let hours: HourRepo
    private let taskCodes: TaskCodeRepo
    private let systems: SystemRepo
    private let vessels: VesselRepo
    private let jobQueue: JobQueue

    private(set) var documentID: UUID?
    private(set) var document: VesselDocument?
    private(set) var invoice: InvoiceHeader?
    private(set) var vesselName: String?
    private(set) var rows: [WorkItem] = []
    private(set) var hourRows: [HourEntry] = []
    private(set) var boatSystems: [SystemNode] = []
    private(set) var knownCodes: [TaskCode] = []
    private(set) var summary: InvoiceReconciliation.Summary?
    /// The header call's per-field quotes + pages (L11 provenance card).
    private(set) var headerFields: HeaderEnvelope?
    private(set) var proposedCodes: [RawExtractionEnvelope.ProposedCode] = []
    private(set) var hourNotes: [String] = []
    /// Set when the extraction job failed — the sheet shows the visible
    /// failed state and a retry, never an empty pane (L9/FR-11).
    private(set) var failedJob: JobRecord?
    private(set) var isLoading = false
    var loadError: String?

    /// Rows ticked for "Accept these".
    var selection: Set<UUID> = []
    /// One-shot status line after an action.
    var actionNote: String?

    /// WI-013: accept-path matching hook needs the container-level repos.
    private let container: AppContainer

    init(container: AppContainer) {
        self.container = container
        documents = container.documents
        invoices = container.invoices
        workItems = container.workItems
        hours = container.hours
        taskCodes = container.taskCodes
        systems = container.systems
        vessels = container.vessels
        jobQueue = container.jobQueue
    }

    // MARK: - Loading

    func load(documentID: UUID) async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            guard let doc = try await documents.fetch(id: documentID) else {
                loadError = "That document is no longer in the list."
                return
            }
            self.documentID = documentID
            document = doc
            invoice = try await invoices.fetch(documentId: documentID)
            if let vesselID = doc.vesselId {
                vesselName = try await vessels.fetch(id: vesselID)?.name
                boatSystems = try await systems.list(vesselID: vesselID)
                hourRows = await allHourProposals(vesselID: vesselID)
            }
            rows = try await workItems.list(documentID: documentID)
            knownCodes = try await taskCodes.list()
            if let raw = doc.rawExtraction, let envelope = RawExtractionEnvelope.decode(raw) {
                summary = envelope.reconciliation
                proposedCodes = envelope.proposedCodes
                hourNotes = envelope.skippedHourNotes
                if let data = envelope.headerRaw?.data(using: .utf8) {
                    headerFields = try? JSONDecoder().decode(HeaderEnvelope.self, from: data)
                }
            }
            failedJob = await fetchFailedJob(documentID: documentID)
            selection = []
            actionNote = nil
        } catch {
            loadError = "Keelog couldn’t open this review right now. Try again in a moment."
        }
    }

    /// Re-read rows + reconciliation after edits (never clobbers selection).
    private func reloadRows() async {
        guard let documentID else { return }
        rows = (try? await workItems.list(documentID: documentID)) ?? rows
        summary = recomputedSummary
    }

    /// The Σ banner recomputed from the *current* rows so inline cost edits
    /// update it live; extraction-time grouping stays as fallback.
    var recomputedSummary: InvoiceReconciliation.Summary? {
        guard invoice != nil else { return summary }
        let lines = rows.map { row in
            InvoiceReconciliation.CostedLine(
                description: row.description,
                cost: row.lineCost,
                isMaintenance: row.isMaintenance,
                hasSystem: row.systemId != nil,
                taskCodeKnown: row.taskCode != nil,
                proposedNewCode: proposedCodes.contains { $0.lineDescription == row.description }
            )
        }
        return InvoiceReconciliation.reconcile(subtotal: invoice?.subtotal, lines: lines)
    }

    // MARK: - Grouping (green / yellow / grey)

    /// Green: accepted-quality rows; yellow: same rows with a needs-check
    /// reason (design §3 badges — never a confidence number).
    var maintenanceRows: [WorkItem] { rows.filter(\.isMaintenance) }
    var greenRows: [WorkItem] { maintenanceRows.filter { reasons(for: $0).isEmpty } }
    var yellowRows: [WorkItem] { maintenanceRows.filter { !reasons(for: $0).isEmpty } }
    var bookkeepingRows: [WorkItem] {
        rows.filter { !$0.isMaintenance && $0.state == .excludedBookkeeping }
    }
    var estimateRows: [WorkItem] {
        rows.filter { $0.state == .pendingEstimate }
    }
    var remainingNeedsReview: [WorkItem] {
        rows.filter { $0.state == .needsReview }
    }

    func reasons(for row: WorkItem) -> [String] {
        guard row.isMaintenance else { return [] }
        var why: [String] = []
        if row.lineCost == nil { why.append("No amount printed for this line — please double-check.") }
        if row.systemId == nil { why.append("Which system on the boat? Please pick at least one.") }
        if row.taskCode == nil {
            if proposedCodes.contains(where: { $0.lineDescription == row.description }) {
                why.append("Keelog suggests a new category — accept it to add it.")
            } else {
                why.append("Keelog couldn’t match a task category you already have.")
            }
        }
        if let summary, !summary.totalsAgree {
            why.append("The line amounts don’t add up to the printed subtotal — please double-check.")
        }
        return why
    }

    func provenanceText(for row: WorkItem) -> String {
        guard let provenance = row.provenance else { return "Added by hand" }
        let page = provenance.page.map { "page \($0)" } ?? "the document"
        let who = invoice?.vendor.map { " from \($0)" } ?? ""
        return "From \(page) of the \(document?.filename ?? "document")\(who)"
    }

    func fieldProvenance(_ field: ProvenancedText?) -> String? {
        guard let quote = field?.quote, !quote.isEmpty else { return nil }
        let page = field?.page.map { ", page \($0)" } ?? ""
        return "“\(quote)”\(page)"
    }

    func fieldProvenance(_ field: ProvenancedNumber?) -> String? {
        guard let quote = field?.quote, !quote.isEmpty else { return nil }
        let page = field?.page.map { ", page \($0)" } ?? ""
        return "“\(quote)”\(page)"
    }

    func systemName(for id: UUID?) -> String? {
        guard let id else { return nil }
        return boatSystems.first { $0.id == id }?.name
    }

    // MARK: - Accept / discard (the only path to "confirmed")

    /// Accept all rows Keelog read (needsReview only — estimates and
    /// bookkeeping rows are states of their own, L2/L6).
    func acceptAll() async {
        await accept(rows: remainingNeedsReview)
        actionNote = "Added \(count(of: .confirmed)) work rows to history. The rest stays in this review."
    }

    /// Accept the ticked subset.
    func acceptSelected() async {
        let picked = remainingNeedsReview.filter { selection.contains($0.id) }
        guard !picked.isEmpty else {
            actionNote = "Tick the rows you mean, then tap Accept these."
            return
        }
        await accept(rows: picked)
        actionNote = "Added \(picked.count) rows to history."
    }

    /// Discard = reject every still-unaccepted read row (rows stay in the
    /// database, clearly marked, and never count toward history).
    func discardAll() async {
        var count = 0
        for row in remainingNeedsReview {
            if await transition(row, to: .rejected) { count += 1 }
        }
        selection = []
        await reloadRows()
        actionNote = "Discarded \(count) rows — nothing from them counts as work."
    }

    private func accept(rows accepted: [WorkItem]) async {
        for row in accepted {
            var updated = row
            guard Lifecycle.canTransition(row.state, to: .confirmed) else { continue }
            updated.state = .confirmed
            updated.updatedAt = Date()
            if (try? await workItems.update(updated)) ?? false {
                // WI-013: the pair matcher runs the moment a row becomes
                // official history (deterministic; assist only if the
                // owner turned it on). Best-effort — never blocks accept.
                await MatchHooks.afterWorkAccepted(updated, container)
            }
        }
        selection = []
        await reloadRows()
        await markDocumentSettledIfNeeded()
    }

    /// Once nothing is left needing a tap, the document leaves the review
    /// queue (status `confirmed`); estimates/deposits keep their own rows
    /// and the document only settles when every row is decided.
    private func markDocumentSettledIfNeeded() async {
        guard let documentID,
              rows.allSatisfy({ $0.state != .needsReview && $0.state != .draft })
        else { return }
        _ = try? await documents.setStatus(id: documentID, status: .done)
        document = try? await documents.fetch(id: documentID)
    }

    @discardableResult
    private func transition(_ row: WorkItem, to state: WorkItem.State) async -> Bool {
        guard Lifecycle.canTransition(row.state, to: state) else { return false }
        var updated = row
        updated.state = state
        updated.updatedAt = Date()
        return (try? await workItems.update(updated)) ?? false
    }

    func count(of state: WorkItem.State) -> Int {
        rows.filter { $0.state == state }.count
    }

    // MARK: - Inline edits

    func updateRow(
        _ row: WorkItem, description: String? = nil, cost: Double? = nil,
        qty: Double? = nil, partNumber: String?? = nil, systemID: UUID?? = nil,
        taskCode: String?? = nil
    ) async {
        var updated = row
        if let description { updated.description = description }
        if let cost { updated.lineCost = cost }
        if let qty { updated.qty = qty }
        if let partNumber { updated.partNumber = partNumber }
        if let systemID { updated.systemId = systemID }
        if let taskCode { updated.taskCode = taskCode }
        updated.updatedAt = Date()
        _ = try? await workItems.update(updated)
        await reloadRows()
    }

    /// Reclassify a row between maintenance / bookkeeping (L6 user override;
    /// Lifecycle allows either direction).
    func setRow(_ row: WorkItem, isMaintenance: Bool) async {
        let target: WorkItem.State = isMaintenance ? .needsReview : .excludedBookkeeping
        guard row.state != target else { return }
        var updated = row
        if Lifecycle.canTransition(row.state, to: target) { updated.state = target }
        updated.isMaintenance = isMaintenance
        updated.updatedAt = Date()
        _ = try? await workItems.update(updated)
        await reloadRows()
    }

    /// SchemaV8 multi-system edit: ONE update rewrites the row's whole
    /// association set — the first id is the main/display system (and
    /// stays the interchange's `systemId`, v1 semantics untouched), the
    /// rest become the extra join tags in tick order.
    func setRow(_ row: WorkItem, systemIDs: [UUID]) async {
        var updated = row
        updated.systemId = systemIDs.first
        updated.additionalSystemIds = Array(systemIDs.dropFirst())
        updated.updatedAt = Date()
        _ = try? await workItems.update(updated)
        await reloadRows()
    }

    // MARK: - Task categories (L10: new codes only enter after acceptance)

    func acceptProposedCode(_ proposal: RawExtractionEnvelope.ProposedCode) async {
        let code = TaskCode(code: proposal.taskCode, label: proposal.label, group: nil, builtin: false)
        _ = try? await taskCodes.upsert(code)
        knownCodes = (try? await taskCodes.list()) ?? knownCodes
        // Assign to every still-unmatched row it was proposed for.
        for row in rows where row.taskCode == nil && row.description == proposal.lineDescription {
            await updateRow(row, taskCode: proposal.taskCode)
        }
        proposedCodes.removeAll { $0.taskCode == proposal.taskCode }
        actionNote = "Added “\(proposal.label)” to your categories."
    }

    /// "Add category" from a row picker: create the code and put the row on it.
    func addCategory(code: String, label: String, assignTo row: WorkItem) async {
        let trimmedCode = TaskTaxonomy.normalizedCode(code)
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TaskTaxonomy.isValidCode(trimmedCode), !trimmedLabel.isEmpty else {
            actionNote = "That category name didn’t work — try a short one."
            return
        }
        _ = try? await taskCodes.upsert(
            TaskCode(code: trimmedCode, label: trimmedLabel, group: nil, builtin: false)
        )
        knownCodes = (try? await taskCodes.list()) ?? knownCodes
        await updateRow(row, taskCode: trimmedCode)
        actionNote = "Added “\(trimmedLabel)” and used it for that row."
    }

    // MARK: - Hour proposals (L7/FR-5)

    func confirmHour(_ entry: HourEntry) async {
        _ = try? await hours.setConfirmed(id: entry.id, confirmed: true)
        if let vesselID = document?.vesselId {
            hourRows = await allHourProposals(vesselID: vesselID)
        }
    }

    private func allHourProposals(vesselID: UUID) async -> [HourEntry] {
        var found: [HourEntry] = []
        for system in boatSystems {
            found += (try? await hours.timeline(vesselID: vesselID, systemID: system.id)) ?? []
        }
        return found
    }

    // MARK: - Failed extraction

    private func fetchFailedJob(documentID: UUID) async -> JobRecord? {
        let jobs = (try? await jobQueue.list(includeFinished: true)) ?? []
        return jobs.first { job in
            job.kind == .invoiceExtract
                && job.state == .failed
                && JobQueue.documentId(inPayload: job.payload) == documentID
        }
    }

    func retryJob() async {
        guard let failedJob else { return }
        try? await jobQueue.retry(jobID: failedJob.id)
        actionNote = "Queued again — watch the Jobs tab for progress."
    }
}
