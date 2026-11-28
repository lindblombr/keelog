import AppKit
import SwiftUI
import KeelogAI

/// The Activity Log window: the volatile, redacted troubleshooting tape
/// (jobs state changes + helper call outcomes) in a secondary window opened
/// from the Window menu. Memory-only by design — closing the app loses the
/// tape; the durable "What Keelog sends" record stays in Settings.
struct ActivityLogView: View {
    private let store: ActivityStore

    @State private var snapshot: [ActivityStore.Entry] = []
    /// nil = All lanes.
    @State private var laneFilter: ActivityStore.Lane?
    @State private var autoScroll = true
    @State private var selection = Set<UUID>()

    init(store: ActivityStore = .shared) {
        self.store = store
    }

    private var visible: [ActivityStore.Entry] {
        guard let laneFilter else { return snapshot }
        return snapshot.filter { $0.lane == laneFilter }
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                controls
                Divider()
                if visible.isEmpty {
                    ContentUnavailableView(
                        UserCopy.activityLogEmpty,
                        systemImage: "list.bullet",
                        description: Text(UserCopy.activityLogEmptyDetail)
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    tape(proxy: proxy)
                }
            }
        }
        // Same cadence convention as the Jobs panel's live poller (1 s),
        // and NFR-6 still rules out anything faster.
        .task {
            while !Task.isCancelled {
                snapshot = await store.entries()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Picker(UserCopy.activityLogFilterAll, selection: $laneFilter) {
                Text(UserCopy.activityLogFilterAll).tag(ActivityStore.Lane?.none)
                ForEach(ActivityStore.Lane.allCases, id: \.self) { lane in
                    Text(UserCopy.activityLaneLabel(lane)).tag(Optional(lane))
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("activity-lane-filter")

            Toggle(UserCopy.activityLogAutoScroll, isOn: $autoScroll)
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("activity-autoscroll")

            Spacer()

            Button(UserCopy.activityLogCopySelected) { copySelection() }
                .disabled(selection.isEmpty)
                .accessibilityIdentifier("activity-copy")
            Button(UserCopy.activityLogClear) {
                selection.removeAll()
                snapshot = []
                Task { await store.clear() }
            }
            .accessibilityIdentifier("activity-clear")
        }
        .padding(8)
    }

    private func tape(proxy: ScrollViewProxy) -> some View {
        List(selection: $selection) {
            ForEach(visible) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(Self.clockTime.string(from: entry.at))
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(UserCopy.activityLaneLabel(entry.lane))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(laneTint(entry.lane).opacity(0.18), in: Capsule())
                    Text(entry.message)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
                .accessibilityIdentifier("activity-row")
            }
        }
        .accessibilityIdentifier("activity-list")
        .onChange(of: snapshot.count) { _, _ in
            guard autoScroll, let last = visible.last else { return }
            proxy.scrollTo(last.id, anchor: .bottom)
        }
    }

    private func laneTint(_ lane: ActivityStore.Lane) -> Color {
        switch lane {
        case .jobs: .accentColor
        case .helper: .orange
        case .app: .purple
        }
    }

    /// `time · lane · message` per selected row (chronological), straight
    /// onto the pasteboard — nothing written anywhere else.
    private func copySelection() {
        let rows = snapshot
            .filter { selection.contains($0.id) }
            .map { entry in
                "\(Self.clockTime.string(from: entry.at)) · "
                    + "\(UserCopy.activityLaneLabel(entry.lane)) · \(entry.message)"
            }
        guard !rows.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(rows.joined(separator: "\n"), forType: .string)
    }

    /// Local HH:mm:ss, stable regardless of locale preferences.
    private static let clockTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
