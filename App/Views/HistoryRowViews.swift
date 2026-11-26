import KeelogDomain
import SwiftUI

/// Header row: tapping a sortable title sorts by it (tap again flips the
/// direction) — "sort by any column" per the WI-011 card.
struct HistoryTableHeader: View {
    let vm: HistoryViewModel

    var body: some View {
        HStack(spacing: 10) {
            sortButton(.date, "Date", width: 96, alignment: .leading)
            sortButton(.system, "System", width: 120, alignment: .leading)
            sortButton(.description, "Description", width: nil, alignment: .leading)
            sortButton(.part, "Part #", width: 90, alignment: .leading)
            sortButton(.task, "Category", width: 140, alignment: .leading)
            sortButton(.cost, "Cost", width: 84, alignment: .trailing)
            sortButton(.hours, "At service", width: 110, alignment: .trailing)
            Text("Source")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 116, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.bar)
        .accessibilityIdentifier("history-table-header")
    }

    private func sortButton(
        _ column: HistorySortColumn, _ title: String,
        width: CGFloat?, alignment: Alignment
    ) -> some View {
        let active = vm.sortColumn == column
        return Button {
            if vm.sortColumn == column {
                vm.sortAscending.toggle()
            } else {
                vm.sortColumn = column
                vm.sortAscending = column == .date ? false : true
            }
        } label: {
            HStack(spacing: 3) {
                Text(title)
                if active {
                    Image(systemName: vm.sortAscending ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                }
            }
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: alignment)
            .frame(width: width)
        }
        .buttonStyle(.plain)
        .font(.caption.weight(active ? .semibold : .regular))
        .foregroundStyle(active ? .primary : .secondary)
        .accessibilityIdentifier("history-sort-\(column.rawValue)")
    }
}

/// One history line: date · system · description (+part) · task · cost ·
/// "≈N h at service" · source badge (FR-4's column set).
struct HistoryDataRow: View {
    let row: HistoryRow

    var body: some View {
        HStack(spacing: 10) {
            Text(shortDay)
                .frame(width: 96, alignment: .leading)
            Text(row.systemName ?? "No system yet")
                .frame(width: 120, alignment: .leading)
                .foregroundStyle(row.systemName == nil ? .secondary : .primary)
                .lineLimit(1)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.item.description)
                    .lineLimit(1)
                if row.item.qty != nil || row.item.unitCost != nil {
                    Text(qtyNote)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(row.item.partNumber ?? "—")
                .font(.callout.monospaced())
                .frame(width: 90, alignment: .leading)
                .lineLimit(1)
            Text(row.taskLabel ?? "—")
                .frame(width: 140, alignment: .leading)
                .foregroundStyle(row.taskLabel == nil ? .secondary : .primary)
                .lineLimit(1)
            Text(UserCopy.historyMoney(row.item.lineCost))
                .frame(width: 84, alignment: .trailing)
            Text(UserCopy.hoursAtServiceText(row.hoursAtService))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 110, alignment: .trailing)
                .help("Latest hour reading at or before the day this work was done")
            SourceBadge(source: row.item.source)
                .frame(width: 116, alignment: .leading)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var shortDay: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, yyyy"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: row.item.performedOn)
    }

    private var qtyNote: String {
        let qty = row.item.qty.map { $0 == $0.rounded() ? String(Int($0)) : String(format: "%g", $0) }
        let unit = row.item.unitCost.map { UserCopy.historyMoney($0) }
        switch (qty, unit) {
        case let (q?, u?): return "×\(q) @ \(u)"
        case let (q?, nil): return "×\(q)"
        case let (nil, u?): return "each \(u)"
        default: return ""
        }
    }
}

/// A muted line inside "Not counted as maintenance" (bookkeeping /
/// estimate lines stay reviewable, never in totals — L6).
struct HistoryNotCountedRow: View {
    let row: HistoryRow

    var body: some View {
        HStack(spacing: 8) {
            Text(why)
                .font(.caption)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.quaternary.opacity(0.6), in: Capsule())
            Text(row.item.description)
                .lineLimit(1)
            Spacer()
            Text(UserCopy.historyMoney(row.item.lineCost))
                .font(.callout)
            Text(UserCopy.dayTitle(row.item.performedOn))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(.secondary)
        .padding(.vertical, 1)
        .accessibilityElement(children: .combine)
    }

    private var why: String {
        switch row.item.state {
        case .pendingEstimate: "Estimate — not work yet"
        case .excludedBookkeeping: "Bookkeeping"
        default: "Not maintenance"
        }
    }
}

struct SourceBadge: View {
    let source: WorkItem.Source

    var body: some View {
        Label(UserCopy.sourceBadge(source), systemImage: icon)
            .font(.caption)
            .labelStyle(.titleAndIcon)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityIdentifier("history-badge-\(source.rawValue)")
    }

    private var icon: String {
        switch source {
        case .extraction: "doc.text"
        case .manual: "square.and.pencil"
        case .estimateConfirmed: "checklist"
        }
    }
}
