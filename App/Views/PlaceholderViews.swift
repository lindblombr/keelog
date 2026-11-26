import SwiftUI

/// Clickable placeholders so every navigation flow exists end-to-end
/// today (WI-007 card). The real Review / History views land in WI-008 /
/// WI-011; Vessels, Status and Manuals get theirs per their cards. Each
/// pane keeps a stable accessibility identifier for the later UI tests.

struct VesselsPlaceholderView: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "sailboat")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("Your boats live here")
                .font(.title3.weight(.medium))
            Text("Drop an invoice anywhere in this window, or use File ▸ Import Invoice… — Keelog will ask which boat it belongs to.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Boats")
        .accessibilityIdentifier("placeholder-vessels")
    }
}

struct ReviewPlaceholderView: View {
    var body: some View {
        PlaceholderPane(
            symbol: "tray.and.arrow.down",
            title: "Review queue",
            note: "What Keelog reads from your documents lands here for a tap to accept — nothing enters history without one.",
            identifier: "placeholder-review"
        )
    }
}

struct HistoryPlaceholderView: View {
    var body: some View {
        PlaceholderPane(
            symbol: "clock.arrow.circlepath",
            title: "Work history",
            note: "Every accepted job, under its system and its boat.",
            identifier: "placeholder-history"
        )
    }
}

struct StatusPlaceholderView: View {
    var body: some View {
        PlaceholderPane(
            symbol: "calendar.badge.exclamationmark",
            title: "Maintenance status",
            note: "Overdue, due now, and coming up — computed from your logged work and hour readings.",
            identifier: "placeholder-status"
        )
    }
}

struct ManualsPlaceholderView: View {
    var body: some View {
        PlaceholderPane(
            symbol: "book",
            title: "Manuals",
            note: "Import a manual and Keelog learns its maintenance schedules as a background job (the Jobs panel shows its progress).",
            identifier: "placeholder-manuals"
        )
    }
}

private struct PlaceholderPane: View {
    let symbol: String
    let title: String
    let note: String
    let identifier: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title3.weight(.medium))
            Text(note)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(title)
        .accessibilityIdentifier(identifier)
    }
}
