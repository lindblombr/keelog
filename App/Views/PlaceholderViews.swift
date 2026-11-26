import KeelogDomain
import SwiftUI

/// Clickable placeholders so every navigation flow exists end-to-end
/// today (WI-007 card). The real Review / History views land in WI-008 /
/// WI-011; Vessels, Status and Manuals get theirs per their cards. Each
/// pane keeps a stable accessibility identifier for the later UI tests.

struct VesselsPlaceholderView: View {
    @Environment(AppContainer.self) private var container

    var body: some View {
        VStack(spacing: 14) {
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
            // WI-009 (FR-5): the hour trend at a glance — the latest
            // confirmed reading per system, big number first.
            HomeHoursStrip()
                .frame(maxWidth: 560)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Boats")
        .accessibilityIdentifier("placeholder-vessels")
    }
}

/// "Latest reading big number per system on vessel home" (WI-009 card).
/// A system with no confirmed reading shows "no readings yet" — never a
/// fabricated 0 (FR-5 AC). Full home/onboarding lands with WI-014.
struct HomeHoursStrip: View {
    @Environment(AppContainer.self) private var container

    var body: some View {
        let hoursVM = container.hoursVM
        return Group {
            if hoursVM.selectedVesselID != nil, !hoursVM.latestPerSystem.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Latest meter readings")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(hoursVM.latestPerSystem) { latest in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(latest.system.name)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if let entry = latest.entry {
                                    Text("\(HoursViewModel.hoursText(entry.hours)) h")
                                        .font(.title.weight(.bold).monospacedDigit())
                                    Text(UserCopy.meterReadingDateText(entry.recordedOn))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("no readings yet")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .italic()
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityIdentifier("home-latest-\(latest.id.uuidString)")
                        }
                    }
                }
                .padding(12)
                .accessibilityIdentifier("home-hours-strip")
            }
        }
        .task { await hoursVM.load() }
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
