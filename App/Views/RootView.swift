import KeelogDomain
import KeelogPipelines
import SwiftUI

/// Root window content (WI-007): the drop target for invoice drags
/// (macOS 14 `.dropDestination`, architecture §2), the file-importers
/// behind File ▸ Import…, the vessel-prompt sheet, the refusal notice,
/// and navigation to the placeholder + live feature views.
struct RootView: View {
    enum Destination: String, CaseIterable, Identifiable {
        case boats, review, history, hours, status, manuals, parts, jobs, settings
        var id: String { rawValue }

        var title: String {
            switch self {
            case .boats: "Boats"
            case .review: "Review"
            case .history: "History"
            case .hours: "Hours"
            case .status: "Maintenance Status"
            case .manuals: "Manuals"
            case .parts: "Parts"
            case .jobs: "Jobs"
            case .settings: "Settings"
            }
        }
    }

    @Environment(AppContainer.self) private var container
    @EnvironmentObject private var probeModel: ProbeModel
    @State private var showProbeAlert = false

    var body: some View {
        @Bindable var intake = container.intakeVM
        @Bindable var manuals = container.manualsVM
        @Bindable var shell = container.shell
        @Bindable var data = container.dataVM

        NavigationSplitView {
            List(selection: $shell.selection) {
                ForEach(Destination.allCases) { destination in
                    // macOS 27 beta pitfall (user-reported): `.badge()` on
                    // List rows silently KILLS click-selection in a
                    // NavigationSplitView sidebar (the List stops behaving
                    // as a source list). The Jobs count therefore renders
                    // inline in the label text instead (FR-11 kept).
                    let count = destination == .jobs ? container.jobsVM.activeCount : 0
                    Label(count > 0 ? "\(destination.title) (\(count))" : destination.title,
                          systemImage: icon(for: destination))
                        .tag(destination)
                        .accessibilityIdentifier("nav-\(destination.rawValue)")
                }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
            // Badge needs a life of its own: a slow global poller (5 s —
            // no sub-second timers, NFR-6) so it ticks even while the
            // Jobs pane is closed.
            .task {
                await container.jobsVM.refresh()
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    await container.jobsVM.refresh()
                }
            }
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .dropDestination(for: URL.self) { urls, _ in
            container.intakeVM.importFiles(urls, source: .drop)
            return true
        }
        .fileImporter(
            isPresented: $intake.showInvoiceImporter,
            allowedContentTypes: UserCopy.importAllowedTypes,
            allowsMultipleSelection: true
        ) { result in
            container.intakeVM.handlePicker(result, kind: .invoice)
        }
        .fileImporter(
            isPresented: $intake.showManualImporter,
            allowedContentTypes: UserCopy.importAllowedTypes,
            allowsMultipleSelection: true
        ) { result in
            container.intakeVM.handlePicker(result, kind: .manual)
        }
        .sheet(item: $intake.pendingPrompt) { prompt in
            VesselPromptSheet(documentIDs: prompt.documentIDs, container: container)
        }
        // WI-012b (FR-6 Flow C): the post-import "Learn vessel features?"
        // offer, mounted at the root so it answers from any pane. Tapping
        // Later (or nothing) changes nothing on disk.
        .sheet(item: $manuals.pendingLearnOffer) { document in
            ManualLearnSheet(viewModel: container.manualsVM, document: document, relearn: false)
        }
        // WI-014: first-run tour (welcome → boat → drop nudge), skippable
        // from every step, re-showable from the Boat menu.
        .sheet(isPresented: Binding(
            get: { container.onboardingVM.showingTour },
            set: { if !$0 { Task { await container.onboardingVM.skip() } } }
        )) {
            OnboardingSheets()
                .interactiveDismissDisabled(false)
        }
        // WI-014: boat create/edit raised from the Boats pane or the menu.
        .sheet(item: $shell.boatSheet) { sheet in
            VesselEditorSheet(editingID: sheet.editingID)
        }
        // WI-014 (WI-010 deferral): File ▸ Export/Import Vessel Data….
        // The picker hands bytes to the view-model, which only *plans*
        // them; the database waits for the sheet's Import tap.
        .fileImporter(
            isPresented: $shell.showImportDataPicker,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            shell.showImportDataPicker = false
            if case .success(let urls) = result, let url = urls.first {
                if let data = try? Data(contentsOf: url) {
                    container.dataVM.beginImport(data: data, fileName: url.lastPathComponent)
                } else {
                    container.dataVM.errorNotice =
                        "Keelog couldn’t read that file. Nothing was changed."
                }
            }
        }
        .sheet(item: $data.exportTicket) { ticket in
            ExportReportSheet(ticket: ticket)
                .environment(container.dataVM)
        }
        .sheet(item: $data.importTicket) { ticket in
            ImportReportSheet(ticket: ticket)
                .environment(container.dataVM)
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { data.errorNotice != nil },
            set: { if !$0 { data.errorNotice = nil } }
        )) {
            Button("OK") { data.errorNotice = nil }
        } message: {
            Text(data.errorNotice ?? "")
        }
        // FR-11: a big picture-mode read asks before it burns the
        // helper's allowance.
        .alert(
            "Read this scan anyway?",
            isPresented: .init(
                get: { container.costGuard.pending != nil },
                set: { if !$0 { container.costGuard.respond(false) } }
            )
        ) {
            Button("Read it anyway") { container.costGuard.respond(true) }
                .accessibilityIdentifier("cost-guard-approve")
            Button("Not now", role: .cancel) { container.costGuard.respond(false) }
                .accessibilityIdentifier("cost-guard-decline")
        } message: {
            Text(container.costGuard.pending.map { ExtractionCopy.costGuardQuestion(pageCount: $0.pageCount) } ?? "")
        }
        .overlay(alignment: .top) { noticeBanner }
        .alert("Sandbox container probe", isPresented: $showProbeAlert) {
            Button("OK") { probeModel.lastResult = nil }
        } message: {
            Text(probeModel.lastResult ?? "")
        }
        .onChange(of: probeModel.lastResult) { _, newValue in
            showProbeAlert = newValue != nil
        }
        .accessibilityIdentifier("keelog-root")
    }

    @ViewBuilder
    private var detail: some View {
        switch container.shell.selection ?? .boats {
        case .boats: VesselsView()
        case .review: ReviewPaneView()
        case .history: HistoryView()
        case .hours: HoursView()
        case .status: StatusView()
        case .manuals: ManualsView()
        case .parts: PartsListView()
        case .jobs: JobsView()
        case .settings: SettingsView()
        }
    }

    @ViewBuilder
    private var noticeBanner: some View {
        @Bindable var intake = container.intakeVM
        if let notice = intake.notice {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(notice.split(separator: "\n").map(String.init), id: \.self) { line in
                        Text(line).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Button("OK") { intake.notice = nil }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("notice-dismiss")
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
            .padding(8)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("import-notice-banner")
        }
    }

    private func icon(for destination: Destination) -> String {
        switch destination {
        case .boats: "sailboat"
        case .review: "tray.and.arrow.down"
        case .history: "clock.arrow.circlepath"
        case .hours: "speedometer"
        case .status: "calendar.badge.exclamationmark"
        case .manuals: "book"
        case .parts: "shippingbox"
        case .jobs: "gearshape.2"
        case .settings: "gear"
        }
    }
}
