import SwiftUI

/// Placeholder window content (WI-001). Feature views arrive in later cards.
struct ContentView: View {
    @EnvironmentObject private var probeModel: ProbeModel

    var body: some View {
        VStack(spacing: 12) {
            Text("Keelog")
                .font(.largeTitle)
                .accessibilityIdentifier("keelog-placeholder-title")
            Text("Vessel maintenance tracker — scaffold build")
                .foregroundStyle(.secondary)
        }
        .frame(minWidth: 480, minHeight: 300)
        .alert("Sandbox container probe", isPresented: Binding(
            get: { probeModel.lastResult != nil },
            set: { if !$0 { probeModel.lastResult = nil } }
        )) {
            Button("OK") { probeModel.lastResult = nil }
        } message: {
            Text(probeModel.lastResult ?? "")
        }
    }
}

#Preview {
    ContentView().environmentObject(ProbeModel())
}
