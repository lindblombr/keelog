import KeelogPersistence
import SwiftUI

/// "What Keelog sends" — the trust screen (WI-014, design FR-8). Reads
/// only the rolling call log: last three calls, totals for ≤30 days,
/// honest redaction language. There is nothing here that could leak a
/// secret even if it wanted to: the log rows are summaries by
/// construction (`CallLogRepo`), and this view renders them verbatim.
struct WhatKeelogSendsView: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let vm = container.aiVM
        NavigationStack {
            Form {
                Text(UserCopy.whatSendsIntro)
                    .font(.callout)

                Section {
                    Label(UserCopy.whatSendsSecretLine, systemImage: "lock.shield.fill")
                        .font(.callout)
                    Text(UserCopy.whatSendsRetention)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("The last three") {
                    if vm.recentCalls.isEmpty {
                        Text(UserCopy.whatSendsEmpty)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(vm.recentCalls, id: \.id) { entry in
                        callRow(entry)
                    }
                }

                if let stats = vm.callStats, stats.calls > 0 {
                    Section("Totals") {
                        Text(UserCopy.whatSendsSummary(
                            calls: stats.calls, attachments: stats.attachments
                        ))
                        Text(UserCopy.whatSendsCostLine(UserCopy.money(stats.estimatedCostUSD)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Text(UserCopy.whatSendsFooter)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .navigationTitle(UserCopy.whatSendsTitle)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("what-sends-done")
                }
            }
            .task { await vm.refreshDisclosure() }
        }
        .frame(minWidth: 520, minHeight: 460)
        .accessibilityIdentifier("what-sends-view")
    }

    @ViewBuilder
    private func callRow(_ entry: CallLogRepo.Entry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(entry.purpose).font(.callout.weight(.semibold))
                Spacer()
                Text(entry.calledAt, style: .relative)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: 6) {
                Text(UserCopy.whatSendsInstructionsWord)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(entry.systemSummary)
                    .font(.caption)
            }
            HStack(alignment: .top, spacing: 6) {
                Text(UserCopy.whatSendsContentWord)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(entry.userSummary)
                    .font(.caption)
            }
            HStack {
                Text("\(entry.helper)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if let cost = entry.estimatedCostUSD {
                    Text(UserCopy.whatSendsAboutCost(UserCopy.money(cost)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("what-sends-row-\(entry.id)")
        .accessibilityElement(children: .combine)
    }
}
