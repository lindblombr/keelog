import KeelogDomain
import SwiftUI

/// The live Jobs panel (FR-6/FR-11): progress, detail, error text,
/// pause / resume / cancel / retry per job. Shared by invoice reading today
/// and "Learning vessel features" (WI-012) later.
struct JobsView: View {
    @Environment(AppContainer.self) private var container

    var body: some View {
        let vm = container.jobsVM
        Group {
            if vm.jobs.isEmpty {
                ContentUnavailableView(
                    "No jobs yet",
                    systemImage: "gearshape.2",
                    description: Text("Imported invoices show their reading progress here.")
                )
            } else {
                VStack(spacing: 0) {
                    if let note = vm.actionNote {
                        HStack(spacing: 8) {
                            Text(note).font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            Button("Clear") { vm.actionNote = nil }
                                .accessibilityIdentifier("jobs-note-clear")
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.quaternary.opacity(0.5))
                        .accessibilityIdentifier("jobs-action-note")
                    }
                    List {
                        ForEach(vm.jobs) { job in
                            JobRow(
                                job: job,
                                waiting: vm.waitingToRetry,
                                action: { a in await vm.run(a, on: job) },
                                deleteRow: { await vm.delete(job) },
                                cancelThenDelete: { await vm.cancelThenDelete(job) }
                            )
                            .accessibilityIdentifier("job-row-\(job.id.uuidString)")
                        }
                    }
                    .accessibilityIdentifier("jobs-list")
                }
            }
        }
        .navigationTitle("Jobs")
        // 1 s while active, 2 s idle — NFR-6 rules out sub-second timers.
        .task {
            while !Task.isCancelled {
                await vm.refresh()
                try? await Task.sleep(nanoseconds: vm.hasActiveJobs ? 1_000_000_000 : 2_000_000_000)
            }
        }
    }
}

private struct JobRow: View {
    let job: JobRecord
    /// WI-014: the transport is currently in a backoff sleep (FR-11's
    /// "waiting to retry" moment) — shown on the running job only.
    let waiting: Bool
    let action: (JobAction) async -> Void
    /// Usability wave: terminal rows can be deleted; live rows get the
    /// honest cancel-then-delete door. Both confirm first.
    let deleteRow: () async -> Void
    let cancelThenDelete: () async -> Void
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(UserCopy.jobTitle(job.kind)).font(.headline)
                if waiting, job.state == .running {
                    Text(UserCopy.waitingToRetryChip)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.yellow.opacity(0.25), in: Capsule())
                        .accessibilityLabel(UserCopy.waitingToRetryLabel(seconds: 2))
                        .accessibilityIdentifier("job-waiting-chip")
                }
                Spacer()
                Text(UserCopy.jobStateLabel(job.state))
                    .font(.callout)
                    .foregroundStyle(stateColor)
            }
            if let progress = UserCopy.jobProgress(job) {
                if job.progressTotal > 0, job.state == .running {
                    ProgressView(value: Double(job.progressDone), total: Double(job.progressTotal)) {
                        Text(progress).font(.caption)
                    }
                } else {
                    Text(progress).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let detail = job.detail, !detail.isEmpty {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            if job.state == .failed, let error = job.error, !error.isEmpty {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            controls
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: 10) {
            switch job.state {
            case .queued, .running:
                Button("Pause") { Task { await action(.pause) } }
                Button("Cancel") { Task { await action(.cancel) } }
                deleteButton(
                    id: "job-cancel-delete-\(job.id.uuidString)",
                    label: UserCopy.jobCancelThenDeleteAction
                )
            case .paused:
                Button("Resume") { Task { await action(.resume) } }
                Button("Cancel") { Task { await action(.cancel) } }
                deleteButton(
                    id: "job-cancel-delete-\(job.id.uuidString)",
                    label: UserCopy.jobCancelThenDeleteAction
                )
            case .failed, .cancelled:
                Button("Retry") { Task { await action(.retry) } }
                deleteButton(id: "job-delete-\(job.id.uuidString)", label: UserCopy.jobDeleteAction)
            case .done:
                deleteButton(id: "job-delete-\(job.id.uuidString)", label: UserCopy.jobDeleteAction)
            }
        }
        .controlSize(.small)
        // Standing rule (user): anything with an actionable state carries
        // the button that resolves it — a finished or failed job row is
        // deletable from the row itself, and a live one is honestly
        // cancel-then-delete, never a silent rip. Both confirm first,
        // and the confirmation says TRUE about what stays (history, log).
        .confirmationDialog(
            UserCopy.jobDeleteDialogTitle(
                kind: UserCopy.jobTitle(job.kind), state: UserCopy.jobStateLabel(job.state)
            ),
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button(
                job.isTerminal
                    ? UserCopy.jobDeleteConfirmButton
                    : UserCopy.jobStopAndDeleteConfirmButton,
                role: .destructive
            ) {
                if job.isTerminal {
                    Task { await deleteRow() }
                } else {
                    Task { await cancelThenDelete() }
                }
            }
            Button(UserCopy.jobDeleteKeepButton, role: .cancel) {}
        } message: {
            Text(
                job.isTerminal
                    ? UserCopy.jobDeleteDialogBody(
                        kind: UserCopy.jobTitle(job.kind), state: UserCopy.jobStateLabel(job.state)
                      )
                    : UserCopy.jobDeleteLiveDialogBody(
                        kind: UserCopy.jobTitle(job.kind), state: UserCopy.jobStateLabel(job.state)
                      )
            )
        }
        .contextMenu {
            Button(
                job.isTerminal ? UserCopy.jobDeleteContextMenu : UserCopy.jobCancelThenDeleteAction
            ) {
                confirmDelete = true
            }
        }
    }

    /// Opens the (only) delete confirmation for this row. The button
    /// never deletes directly — a live job routes through cancel-first
    /// inside the same confirmation.
    private func deleteButton(id: String, label: String) -> some View {
        Button(label) { confirmDelete = true }
            .accessibilityIdentifier(id)
    }

    private var stateColor: Color {
        switch job.state {
        case .failed: .red
        case .done: .green
        case .running: .accentColor
        default: .secondary
        }
    }
}
