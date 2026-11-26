import SwiftUI

@main
struct KeelogApp: App {
    @StateObject private var probeModel = ProbeModel()

    init() {
        // Headless CI mode: probe + exit before AppKit comes up (make probe).
        SandboxProbe.runHeadlessProbeAndExitIfRequested()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(probeModel)
        }
        .commands {
            // Debug tooling per WI-001; remove-able later (WI-014 polish pass).
            CommandMenu("Debug") {
                Button("Sandbox Container Probe…") {
                    probeModel.runProbe()
                }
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
