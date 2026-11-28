import KeelogDomain
import KeelogPipelines
import SwiftUI

/// The Manuals pane (WI-012b, FR-6): per vessel, every imported manual
/// with its kind badge, an offline page-count cost-estimate chip, the
/// learn status/progress line, and Learn / Re-learn buttons that open the
/// opt-in sheet. Nothing here starts a job without a tap.
struct ManualsView: View {
    @Environment(AppContainer.self) private var container
    @State private var learnTarget: LearnTarget?

    struct LearnTarget: Identifiable {
        let id = UUID()
        let document: VesselDocument
        let relearn: Bool
    }

    var body: some View {
        @Bindable var vm = container.manualsVM
        Group {
            if vm.vesselsList.isEmpty {
                ContentUnavailableView(
                    "No boats yet",
                    systemImage: "sailboat",
                    description: Text("Import an invoice or a manual and Keelog will ask which boat it belongs to.")
                )
            } else if vm.manuals.isEmpty {
                ContentUnavailableView(
                    "No manuals yet",
                    systemImage: "book",
                    description: Text("Import the owner's, engine or parts manual — Keelog learns its maintenance schedule as a background job and drafts suggestions for your tap.")
                )
            } else {
                List {
                    ForEach(vm.manuals) { document in
                        ManualRow(document: document, vm: vm) { relearn in
                            learnTarget = LearnTarget(document: document, relearn: relearn)
                        }
                        .accessibilityIdentifier("manual-row-\(document.id.uuidString)")
                    }
                }
            }
        }
        .navigationTitle("Manuals")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Import Manual…") { container.intakeVM.requestManualImport() }
                    .accessibilityIdentifier("manual-import-button")
            }
            ToolbarItem(placement: .navigation) {
                vesselPicker(vm)
            }
        }
        // 1 s while a learn job is live, 2 s idle (NFR-6: no sub-second timers).
        .task {
            while !Task.isCancelled {
                await vm.load()
                try? await Task.sleep(nanoseconds: vm.hasActiveLearnJobs ? 1_000_000_000 : 2_000_000_000)
            }
        }
        .sheet(item: $learnTarget) { target in
            ManualLearnSheet(viewModel: vm, document: target.document, relearn: target.relearn)
        }
        .overlay(alignment: .top) {
            if let note = vm.actionNote {
                HStack {
                    Text(note).font(.callout)
                    Button("OK") { vm.actionNote = nil }.buttonStyle(.borderless)
                }
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding(8)
                .accessibilityIdentifier("manuals-note")
            }
        }
        .accessibilityIdentifier("manuals-list")
    }

    private func vesselPicker(_ vm: ManualsViewModel) -> some View {
        Picker("Boat", selection: Binding<UUID?>(
            get: { vm.selectedVesselID },
            set: { vm.selectVessel($0) }
        )) {
            ForEach(vm.vesselsList) { vessel in
                Text(vessel.name).tag(Optional(vessel.id))
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
        .accessibilityIdentifier("manuals-vessel-picker")
    }
}

private struct ManualRow: View {
    let document: VesselDocument
    let vm: ManualsViewModel
    let startLearn: (_ relearn: Bool) -> Void
    @Environment(AppContainer.self) private var container

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(document.filename).font(.headline)
                Spacer()
                statusPill
            }
            HStack(spacing: 8) {
                badge(UserCopy.manualKindBadge(document.manualKind), tint: .blue)
                if let pages = vm.pageCounts[document.id],
                   let rounds = vm.estimatedReadRounds(for: document) {
                    badge(UserCopy.costEstimateChip(pages: pages, rounds: rounds), tint: .gray)
                        .accessibilityIdentifier("manual-cost-chip-\(document.id.uuidString)")
                }
            }
            if let job = vm.activeLearnJob(for: document),
               let progress = UserCopy.jobProgress(job) {
                HStack(spacing: 8) {
                    if job.state == .running {
                        ProgressView(value: Double(job.progressDone), total: Double(max(1, job.progressTotal)))
                            .frame(maxWidth: 180)
                    }
                    Text(progress + " · " + UserCopy.jobStateLabel(job.state))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("manual-progress-\(document.id.uuidString)")
            }
            if let drafted = vm.draftedCount(for: document) {
                Text(UserCopy.learnFoundItems(drafted))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("manual-result-\(document.id.uuidString)")
            }
            if document.status == .failed, let error = vm.latestLearnJob(for: document)?.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack(spacing: 10) {
                Button("Learn") {
                    startLearn(false)
                }
                .disabled(vm.activeLearnJob(for: document) != nil)
                .accessibilityIdentifier("manual-learn-\(document.id.uuidString)")
                Button("Re-learn") { startLearn(true) }
                    .disabled(vm.activeLearnJob(for: document) != nil)
                    .accessibilityIdentifier("manual-relearn-\(document.id.uuidString)")
                // Standing rule (user): an actionable state — here the
                // orange "Drafts waiting for you" the manual produced —
                // carries the button INTO the queue that clears it,
                // filtered to this manual's drafts.
                if let waiting = vm.draftsWaiting(for: document), waiting > 0 {
                    Button(UserCopy.docsManualReviewAction(count: waiting)) {
                        container.maintenanceReviewVM.documentFilter = document.id
                        container.shell.reviewOpenMaintenance = true
                        container.shell.selection = .review
                    }
                    .accessibilityIdentifier("manual-review-drafts-\(document.id.uuidString)")
                }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    private var statusPill: some View {
        Text(UserCopy.manualStatusBadge(document.status))
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(pillColor.opacity(0.15), in: Capsule())
            .foregroundStyle(pillColor)
            .accessibilityIdentifier("manual-status-\(document.id.uuidString)")
    }

    private var pillColor: Color {
        switch document.status {
        case .failed: .red
        case .needsReview: .orange
        case .done: .green
        case .running, .queued: .accentColor
        default: .secondary
        }
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tint.opacity(0.10), in: Capsule())
            .foregroundStyle(.secondary)
    }
}

/// The Learn sheet (Flow C): plain-language intro, the offline cost-estimate
/// chip, the coverage check for multi-product manuals (which engine is
/// yours? — Start stays locked until the owner answers), and the FR-6
/// web-lookup opt-in — default OFF, plainly disclosed, greyed with a
/// one-line explanation when the chosen helper can't search.
/// Tapping Start is the only thing that enqueues.
struct ManualLearnSheet: View {
    let viewModel: ManualsViewModel
    let document: VesselDocument
    let relearn: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var webLookup = false   // FR-6: default off, always
    /// "" = nothing chosen yet, `Self.allKey` = "All of it", else the variant name.
    @State private var scopePick = ""

    private static let allKey = "\u{0}all"

    private var stage: ManualsViewModel.ScopeStage? { viewModel.scopeStages[document.id] }
    private var isCheckingCoverage: Bool {
        if case .checking = stage { return true }
        return false
    }
    /// Non-nil while the owner must choose their engine/product.
    private var variantsToChoose: [String]? {
        if case .choose(let variants) = stage { return variants }
        return nil
    }
    private var savedScope: String? { ManualsViewModel.scrub(document.variantScope) }
    private var startBlocked: Bool {
        if isCheckingCoverage { return true }
        if variantsToChoose != nil { return scopePick.isEmpty }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(relearn ? "Re-learn “\(document.filename)”" : "Learn “\(document.filename)”")
                .font(.headline)
            Text(UserCopy.manualLearnIntro)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let pages = viewModel.pageCounts[document.id],
               let rounds = viewModel.estimatedReadRounds(for: document) {
                Label(UserCopy.costEstimateChip(pages: pages, rounds: rounds), systemImage: "doc.on.doc")
                    .font(.caption)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("learn-cost-chip")
            }
            coverageSection
            VStack(alignment: .leading, spacing: 6) {
                Toggle(UserCopy.webLookupToggleLabel, isOn: $webLookup)
                    .disabled(!viewModel.webSearchAvailable)
                    .accessibilityIdentifier("learn-web-toggle")
                if viewModel.webSearchAvailable {
                    Text(UserCopy.webLookupDisclosure)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("learn-web-disclosure")
                } else {
                    Text(UserCopy.webLookupUnavailable)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("learn-web-note")
                }
            }
            HStack {
                Spacer()
                Button("Later") { dismiss() }
                    .accessibilityIdentifier("learn-later")
                Button(relearn ? "Re-learn now" : "Start learning") {
                    Task {
                        await viewModel.learn(
                            document, webLookup: webLookup, relearn: relearn,
                            variantScope: viewModel.effectiveScope(for: document)
                        )
                        dismiss()
                    }
                }
                .disabled(startBlocked)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("learn-start")
            }
        }
        .padding(16)
        .frame(width: 420)
        .accessibilityIdentifier("manual-learn-sheet")
        // Quick coverage check while the sheet opens. Never blocks: any
        // failure settles as "unscoped" and Start stays where it always was.
        .task { await viewModel.prepareVariantScope(for: document) }
        .onAppear { seedScopePick() }
    }

    /// The three coverage states, one section: checking → picker (only
    /// when the manual covers several products) → one-line saved note.
    @ViewBuilder
    private var coverageSection: some View {
        if isCheckingCoverage {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(UserCopy.scopeCheckingNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityIdentifier("learn-scope-checking")
        } else if let variants = variantsToChoose {
            VStack(alignment: .leading, spacing: 8) {
                Text(UserCopy.variantQuestion(vesselName: viewModel.selectedVessel?.name ?? "boat"))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("learn-scope-question")
                Picker("Which one is yours?", selection: scopePickBinding) {
                    Text(UserCopy.variantAllOption).tag(Self.allKey)
                    ForEach(variants, id: \.self) { variant in
                        Text(variant).tag(variant)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .accessibilityIdentifier("learn-scope-picker")
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        } else if let saved = savedScope {
            HStack(spacing: 6) {
                Text(UserCopy.scopedLearningNote(variant: saved))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("change") {
                    Task { await viewModel.reopenVariantChoice(for: document) }
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .accessibilityIdentifier("learn-scope-change")
            }
            .accessibilityIdentifier("learn-scope-note")
        }
    }

    private var scopePickBinding: Binding<String> {
        Binding(
            get: { scopePick },
            set: { newValue in
                scopePick = newValue
                let pick: ManualsViewModel.ScopePick? = newValue.isEmpty ? nil
                    : newValue == Self.allKey ? .all : .variant(newValue)
                viewModel.setScopePick(pick, for: document)
            }
        )
    }

    /// Reopening the picker (or opening it with a saved scope) starts from
    /// the owner's last answer so the radios are never silently blank on a
    /// choice they already made.
    private func seedScopePick() {
        guard scopePick.isEmpty, let seeded = viewModel.scopePick(for: document) else { return }
        switch seeded {
        case .all: scopePick = Self.allKey
        case .variant(let variant): scopePick = variant
        }
    }
}
