import Foundation
import KeelogDomain
import KeelogPipelines
import Observation
import SwiftUI

/// Owns the intake front door on the MainActor: importer presentation,
/// the drop route, the vessel-prompt sheet state, and the notice banner.
/// The heavy lifting happens inside `ImportPipeline` (background actor) —
/// FR-11: import never blocks the UI.
@MainActor
@Observable
final class IntakeViewModel {
    struct PromptRequest: Identifiable {
        let id = UUID()
        let documentIDs: [UUID]
    }

    private let intake: ImportPipeline

    var showInvoiceImporter = false
    var showManualImporter = false
    /// Non-nil while documents sit unassigned waiting for "Which boat?".
    var pendingPrompt: PromptRequest?
    var notice: String?
    var busy = false
    /// WI-012b: fired with the document ids after every import batch and
    /// after vessel-prompt resolution — the Manuals view filters these for
    /// learnable manuals and offers "Learn vessel features?" (never an
    /// auto-start; the owner taps).
    var onManualCandidates: (([UUID]) -> Void)?

    init(intake: ImportPipeline) {
        self.intake = intake
    }

    // MARK: - Entry points

    func requestInvoiceImport() { showInvoiceImporter = true }
    func requestManualImport() { showManualImporter = true }

    /// `.fileImporter` result. Files are staged (copied) synchronously while
    /// the panel's sandbox grant is still alive, then handed to the actor.
    func handlePicker(_ result: Result<[URL], Error>, kind: VesselDocument.DocumentKind) {
        guard case .success(let urls) = result else { return }
        importFiles(stageForSandbox(urls), source: .menu, kind: kind)
    }

    /// Drop-target route (`via: .drop` → invoice intent; heuristic
    /// manual-detection deferred per the WI-007 card).
    func importFiles(_ urls: [URL], source: ImportSource, kind: VesselDocument.DocumentKind = .invoice) {
        guard !urls.isEmpty, !busy else { return }
        busy = true
        notice = nil
        let policy: ImportPolicy = kind == .manual ? .manual() : .invoice()
        let pipeline = intake
        Task { [weak self] in
            let outcomes = await pipeline.ingest(urls: urls, via: source, policy: policy)
            self?.absorb(outcomes)
        }
    }

    private func absorb(_ outcomes: [ImportOutcome]) {
        busy = false
        var unassigned: [UUID] = []
        var imported: [UUID] = []
        var refusals: [String] = []
        for outcome in outcomes {
            switch outcome {
            case let .imported(documentId, _, needsVessel):
                imported.append(documentId)
                if needsVessel { unassigned.append(documentId) }
            case .duplicateOf, .unsupported, .failed:
                let text = UserCopy.importOutcomeNotice(outcome)
                if !text.isEmpty { refusals.append(text) }
            }
        }
        if !refusals.isEmpty {
            notice = refusals.joined(separator: "\n")
        }
        if !unassigned.isEmpty {
            pendingPrompt = PromptRequest(documentIDs: unassigned)
        }
        // WI-012b: manuals among these may deserve a Learn offer (the
        // receiver filters; nothing starts on its own).
        if !imported.isEmpty { onManualCandidates?(imported) }
    }

    // MARK: - Vessel-prompt sheet actions

    func promptChoseExisting(vesselID: UUID) async {
        await resolvePrompt(.existing(vesselID))
    }

    func promptCreatedVessel(name: String, quickAdd: [EngineChip]) async {
        await resolvePrompt(.newVessel(NewVesselSpec(name: name, quickAdd: quickAdd)))
    }

    /// "Not now": the documents stay stored + unassigned (`pending`),
    /// visible again through a later import prompt — nothing is lost.
    func promptDeferred() {
        pendingPrompt = nil
        notice = "Saved. Those documents still need a boat — pick one next time you import."
    }

    private func resolvePrompt(_ assignment: VesselAssignment) async {
        guard let prompt = pendingPrompt else { return }
        do {
            _ = try await intake.assignVessel(assignment, to: prompt.documentIDs)
            pendingPrompt = nil
            // WI-012b: the boat just landed — a manual among these can now
            // be offered for learning.
            onManualCandidates?(prompt.documentIDs)
        } catch {
            notice = UserCopy.errorCopy(for: error)
        }
    }

    func dismissNotice() { notice = nil }

    /// Copy picked files into a staging directory while the powerbox
    /// permission is guaranteed alive (sandbox-friendly; filenames kept).
    private func stageForSandbox(_ urls: [URL]) -> [URL] {
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("keelog-intake-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(
            at: staging, withIntermediateDirectories: true
        )) != nil else { return urls }
        return urls.map { url in
            let dest = staging.appendingPathComponent(url.lastPathComponent)
            if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                return dest
            }
            return url    // best-effort; ingest will refuse cleanly if access is gone
        }
    }
}
