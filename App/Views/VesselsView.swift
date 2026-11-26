import KeelogDomain
import SwiftUI

/// WI-014 (FR-1): the real Boats pane — switch, edit, put away (archive),
/// and a Put-away section with Bring-back. Switching here switches every
/// other view: all panes re-read `settings.currentVesselId` on appear and
/// the Boats pane itself reloads after every mutation.
struct VesselsView: View {
    @Environment(AppContainer.self) private var container

    @State private var live: [Vessel] = []
    @State private var archived: [Vessel] = []
    @State private var currentID: UUID?
    @State private var confirmArchive: Vessel?
    @State private var notice: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text(UserCopy.boatsTitle)
                        .font(.title2.weight(.semibold))
                    Spacer()
                    Button {
                        container.shell.boatSheet = .create
                    } label: {
                        Label(UserCopy.boatsAdd, systemImage: "plus")
                    }
                    .accessibilityIdentifier("boats-add")
                }
                if live.isEmpty {
                    Text(UserCopy.boatsNoneYet)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("boats-empty")
                } else {
                    ForEach(live) { vessel in
                        BoatRow(
                            vessel: vessel,
                            isCurrent: vessel.id == currentID,
                            onUse: { await use(vessel) },
                            onEdit: { container.shell.boatSheet = .edit(vessel.id) },
                            onArchive: { confirmArchive = vessel }
                        )
                        .accessibilityIdentifier("boat-row-\(vessel.id.uuidString)")
                    }
                }
                if !archived.isEmpty {
                    Text(UserCopy.boatsArchivedSection)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(archived) { vessel in
                        ArchivedBoatRow(vessel: vessel) { await restore(vessel) }
                            .accessibilityIdentifier("archived-row-\(vessel.id.uuidString)")
                    }
                }
                if let notice {
                    Text(notice)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("boats-notice")
                }
                HomeHoursStrip()
            }
            .padding(20)
            .frame(maxWidth: 640, alignment: .leading)
        }
        .navigationTitle("Boats")
        .task { await load() }
        .confirmationDialog(
            UserCopy.boatsArchiveConfirmTitle,
            isPresented: Binding(
                get: { confirmArchive != nil },
                set: { if !$0 { confirmArchive = nil } }
            ),
            titleVisibility: .visible,
            presenting: confirmArchive
        ) { vessel in
            Button(UserCopy.boatsArchiveAction, role: .destructive) {
                Task {
                    await archive(vessel)
                    confirmArchive = nil
                }
            }
            Button(UserCopy.boatsKeepAction, role: .cancel) { confirmArchive = nil }
        } message: { vessel in
            Text(UserCopy.boatsArchiveConfirmBody(vessel.name))
        }
        .accessibilityIdentifier("vessels-view")
    }

    @MainActor
    private func load() async {
        live = (try? await container.vessels.list()) ?? []
        archived = (try? await container.vessels.list(showArchivedOnly: true)) ?? []
        currentID = try? await container.settings.currentVesselId()
        notice = container.shell.notice
        container.shell.notice = nil
        await container.refreshBoatMenu()
    }

    @MainActor
    private func use(_ vessel: Vessel) async {
        try? await container.settings.setCurrentVesselId(vessel.id)
        container.shell.notice = UserCopy.boatsSwitchedNotice(vessel.name)
        await load()
    }

    @MainActor
    private func archive(_ vessel: Vessel) async {
        _ = try? await container.vessels.setArchived(id: vessel.id, archived: true)
        // Archiving the working boat hands the keys to the next live one.
        if vessel.id == currentID {
            let rest = live.filter { $0.id != vessel.id }
            try? await container.settings.setCurrentVesselId(rest.first?.id)
        }
        container.shell.notice = UserCopy.boatsArchivedNotice(vessel.name)
        await load()
    }

    @MainActor
    private func restore(_ vessel: Vessel) async {
        _ = try? await container.vessels.setArchived(id: vessel.id, archived: false)
        let current = (try? await container.settings.currentVesselId()) ?? nil
        if current == nil {
            try? await container.settings.setCurrentVesselId(vessel.id)
        }
        container.shell.notice = UserCopy.boatsRestoredNotice(vessel.name)
        await load()
    }
}

private struct ArchivedBoatRow: View {
    let vessel: Vessel
    let onRestore: () async -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(vessel.name)
                Text(vessel.year.map(String.init) ?? " ")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(UserCopy.boatsRestoreAction) { Task { await onRestore() } }
                .controlSize(.small)
                .accessibilityLabel("Bring “\(vessel.name)” back into use")
                .accessibilityIdentifier("boat-restore-\(vessel.id.uuidString)")
        }
        .padding(10)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct BoatRow: View {
    let vessel: Vessel
    let isCurrent: Bool
    let onUse: () async -> Void
    let onEdit: () -> Void
    let onArchive: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(vessel.name)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if isCurrent {
                    Text(UserCopy.boatsCurrentBadge)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tint)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                if !isCurrent {
                    Button(UserCopy.boatsUseButton(vessel.name)) { Task { await onUse() } }
                        .controlSize(.small)
                        .accessibilityLabel(UserCopy.boatsUseButton(vessel.name))
                        .accessibilityIdentifier("boat-use-\(vessel.id.uuidString)")
                }
                HStack(spacing: 6) {
                    Button(UserCopy.boatsEditButton(vessel.name)) { onEdit() }
                        .controlSize(.small)
                        .accessibilityLabel(UserCopy.boatsEditButton(vessel.name))
                        .accessibilityIdentifier("boat-edit-\(vessel.id.uuidString)")
                    Button(UserCopy.boatsArchiveButton(vessel.name)) { onArchive() }
                        .controlSize(.small)
                        .accessibilityLabel(UserCopy.boatsArchiveButton(vessel.name))
                        .accessibilityIdentifier("boat-archive-\(vessel.id.uuidString)")
                }
            }
        }
        .padding(12)
        .background(
            (isCurrent ? Color.accentColor.opacity(0.08) : Color.clear),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator.opacity(0.6)))
    }

    private var subtitle: String {
        var parts: [String] = []
        if let make = vessel.make, !make.isEmpty { parts.append(make) }
        if let model = vessel.model, !model.isEmpty { parts.append(model) }
        if let year = vessel.year { parts.append(String(year)) }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }
}
