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
                List {
                    ForEach(vm.jobs) { job in
                        JobRow(job: job) { action in
                            await vm.run(action, on: job)
                        }
                        .accessibilityIdentifier("job-row-\(job.id.uuidString)")
                    }
                }
                .accessibilityIdentifier("jobs-list")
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
    let action: (JobAction) async -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(UserCopy.jobTitle(job.kind)).font(.headline)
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
            case .paused:
                Button("Resume") { Task { await action(.resume) } }
                Button("Cancel") { Task { await action(.cancel) } }
            case .failed, .cancelled:
                Button("Retry") { Task { await action(.retry) } }
            case .done:
                EmptyView()
            }
        }
        .controlSize(.small)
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
