import SwiftUI

/// M1 shell (WI-007). The window content is `RootView`; the container is
/// bootstrapped asynchronously at launch (migration + taxonomy seed + the
/// §11 resume-on-launch all run before the app is interactive). The M0
/// Debug sandbox-probe menu stays in place for M2 packaging work.
@main
struct KeelogApp: App {
    @StateObject private var probeModel = ProbeModel()
    @State private var container: AppContainer?
    @State private var bootstrapErrorText: String?

    init() {
        SandboxProbe.runHeadlessProbeAndExitIfRequested()
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let container {
                    RootView()
                        .environment(container)
                        .environmentObject(probeModel)
                } else if let bootstrapErrorText {
                    VStack(spacing: 10) {
                        Text("Keelog couldn’t start")
                            .font(.title3.weight(.semibold))
                        Text(bootstrapErrorText)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                    }
                    .padding(40)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView("Starting Keelog…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 760, minHeight: 460)
            .task {
                guard container == nil, bootstrapErrorText == nil else { return }
                do {
                    let booted = try await AppContainer.bootstrap()
                    // WI-014: the first-run tour opens only for a fresh
                    // install; the Boat menu needs its first snapshot.
                    await booted.onboardingVM.restoreIfNeeded()
                    await booted.refreshBoatMenu()
                    container = booted
                } catch {
                    bootstrapErrorText = UserCopy.errorCopy(for: error)
                }
            }
        }
        .commands {
            // FR-1: File ▸ Import Invoice… / Import Manual… (multi-select,
            // pdf/jpeg/png/tiff/heic) behind the same ImportPipeline the
            // drop-target uses.
            CommandGroup(replacing: .newItem) {
                Button("Import Invoice…") { container?.intakeVM.requestInvoiceImport() }
                    .keyboardShortcut("i", modifiers: .command)
                    .disabled(container == nil)
                Button("Import Manual…") { container?.intakeVM.requestManualImport() }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .disabled(container == nil)
                Divider()
                // WI-014 (WI-010 deferral): the interchange file commands.
                // Export builds the file in memory first and shows what's
                // in it; Import only ever *plans* until the owner taps
                // Import on the report sheet.
                Button(UserCopy.exportMenuTitle) {
                    if let container {
                        Task { await container.dataVM.prepareExport() }
                    }
                }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(container == nil)
                Button(UserCopy.importMenuTitle) {
                    container?.shell.showImportDataPicker = true
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(container == nil)
            }
            // WI-014 (FR-11): the Jobs menu — ⌥-reachable list of what's
            // in flight, retry for failures, one tap into the panel.
            JobsCommands(container: container)
            // WI-014 (FR-1): vessels created/edited/archived/switched from
            // the menu bar, mirroring the Boats pane.
            BoatCommands(container: container)
            // Troubleshooting tape: opens the volatile Activity Log window
            // (memory-only lines; nothing it shows is stored by the app).
            //
            // Bug-fix (usability wave): the `Window` scene's own auto
            // entry in the Window menu is unreplaceable (verified live),
            // so this opener lives in View with the shortcut — the
            // Window menu now shows exactly ONE "Activity Log" entry
            // instead of two. See ActivityLogCommands.
            ActivityLogCommands()
            #if DEBUG
            CommandMenu("Debug") {
                Button("Sandbox Container Probe…") {
                    probeModel.runProbe()
                }
                .keyboardShortcut("d", modifiers: [.command, .option])
            }
            #endif
        }
        // The Activity Log window (Window menu ▸ Activity Log…): the live
        // redacted tape, opened as a secondary window over the main one.
        Window(UserCopy.activityLogWindowTitle, id: "activity-log") {
            ActivityLogView()
        }
        .defaultSize(width: 900, height: 480)
    }
}

/// The opener for the Activity Log (troubleshooting tape) — View ▸.
///
/// Why not the Window menu (verified live on macOS 27 beta, AX menu
/// dump): a `Window` scene contributes its own "Activity Log" entry to
/// the Window menu, and that entry is NOT inside any replaceable
/// command group — `CommandGroup(replacing: .windowList)` left BOTH
/// entries in place. So the Window menu keeps exactly the one auto
/// entry, and the keyboard shortcut (which the auto entry can't carry)
/// lives on this one in the View menu instead. One visible entry per
/// menu, no duplicate.
private struct ActivityLogCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Divider()
            Button(UserCopy.activityLogMenuTitle) {
                openWindow(id: "activity-log")
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
        }
    }
}

/// The Jobs menu (WI-014, FR-11): what's in flight, retry for failures,
/// and one tap into the panel. Badge counts live off the view-model's
/// slow global poller (RootView), so the menu reflects the same snapshot.
private struct JobsCommands: Commands {
    let container: AppContainer?

    var body: some Commands {
        CommandMenu(UserCopy.jobsMenuTitle) {
            Button(UserCopy.jobsMenuOpen) {
                container?.shell.selection = .jobs
            }
            .keyboardShortcut("j", modifiers: [.command, .option])
            .disabled(container == nil)
            Divider()
            if let container {
                let relevant = container.jobsVM.jobs
                    .filter { !$0.isTerminal || $0.state == .failed }
                    .prefix(8)
                if relevant.isEmpty {
                    Button(UserCopy.jobsMenuEmpty) {}.disabled(true)
                }
                ForEach(Array(relevant)) { job in
                    Button {
                        container.shell.selection = .jobs
                    } label: {
                        Text("\(UserCopy.jobTitle(job.kind)) — \(UserCopy.jobStateLabel(job.state))")
                    }
                    if job.state == .failed || job.state == .cancelled {
                        Button("Retry “\(UserCopy.jobTitle(job.kind))”") {
                            Task { await container.jobsVM.run(.retry, on: job) }
                        }
                    }
                }
            }
        }
    }
}

/// The Boat menu (WI-014): create, edit, archive, switch (⌥-reachable
/// menu), and re-show the first-run tour.
private struct BoatCommands: Commands {
    let container: AppContainer?

    var body: some Commands {
        CommandMenu("Boat") {
            Button("New Boat…") {
                container?.shell.boatSheet = .create
            }
            .keyboardShortcut("b", modifiers: [.command, .option])
            .disabled(container == nil)
            Button("Edit Current Boat…") {
                guard let container, let id = container.shell.currentVesselID else { return }
                container.shell.boatSheet = .edit(id)
            }
            .disabled(container?.shell.currentVesselID == nil)
            Button("Archive Current Boat") {
                guard let container, let id = container.shell.currentVesselID else { return }
                Task {
                    _ = try? await container.vessels.setArchived(id: id, archived: true)
                    await container.archiveHandoff(archivedID: id)
                }
            }
            .disabled(container?.shell.currentVesselID == nil)
            Divider()
            // Switch boat straight from the menu (⌥ access for the whole
            // panel lives on the Jobs item; the pane itself is one click).
            Section("Switch boat") {
                if let container {
                    if container.shell.menuVessels.isEmpty {
                        Button("No boats yet") {}.disabled(true)
                    }
                    ForEach(container.shell.menuVessels) { vessel in
                        Button {
                            Task {
                                try? await container.settings.setCurrentVesselId(vessel.id)
                                container.shell.notice = UserCopy.boatsSwitchedNotice(vessel.name)
                                await container.refreshBoatMenu()
                            }
                        } label: {
                            Label(
                                vessel.name,
                                systemImage: vessel.id == container.shell.currentVesselID
                                    ? "checkmark.circle.fill" : "circle"
                            )
                        }
                        .accessibilityIdentifier("menu-switch-\(vessel.id.uuidString)")
                    }
                }
            }
            Divider()
            Button("Show the Welcome Tour Again") {
                container?.onboardingVM.showTourAgain()
            }
            .disabled(container == nil)
        }
    }
}

/// Holds the last sandbox-probe result for the alert. Placeholder-simple;
/// real `@Observable @MainActor` view-models arrive with feature cards.
@MainActor
final class ProbeModel: ObservableObject {
    @Published var lastResult: String?

    func runProbe() {
        let result = SandboxProbe.run()
        lastResult = result.wroteAndReadBack
            ? "Writable ✓\n\n\(result.directory.path)"
            : "FAILED — could not write/read in \(result.directory.path)"
    }
}
