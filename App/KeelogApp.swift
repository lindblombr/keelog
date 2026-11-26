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
                    container = try await AppContainer.bootstrap()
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
            }
            CommandMenu("Debug") {
                Button("Sandbox Container Probe…") {
                    probeModel.runProbe()
                }
                .keyboardShortcut("d", modifiers: [.command, .option])
            }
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
