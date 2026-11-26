import KeelogDomain
import KeelogPipelines
import SwiftUI

/// The Review sheet — Keelog's trust surface (design §6 FR-3): every read
/// row shows where it came from, totals are reconciled in plain words, and
/// nothing enters history without a tap.
struct InvoiceReviewPane: View {
    let documentID: UUID
    @Environment(AppContainer.self) private var container
    @State private var model: InvoiceReviewModel?
    @State private var addCategoryRow: WorkItem?

    var body: some View {
        Group {
            if let model {
                content(model)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            let vm = model ?? InvoiceReviewModel(container: container)
            model = vm
            await vm.load(documentID: documentID)
        }
        .sheet(item: $addCategoryRow) { row in
            if let model {
                AddCategorySheet(model: model, row: row)
            }
        }
        .accessibilityIdentifier("invoice-review-pane")
    }

    @ViewBuilder
    private func content(_ model: InvoiceReviewModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if model.isLoading, model.document == nil {
                    ProgressView()
                }
                if let error = model.loadError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
                if let document = model.document {
                    headerCard(document, model)
                    if document.status == .failed || model.failedJob != nil,
                       model.rows.isEmpty {
                        failedState(model)
                    }
                    if let banner = model.summary?.bannerText {
                        reconciliationBanner(banner)
                    }
                    proposedCodesSection(model)
                    groupsSection(model)
                    hoursSection(model)
                    notesSection(model)
                    actionBar(model)
                }
            }
            .padding(16)
            .frame(maxWidth: 860, alignment: .leading)
        }
    }

    // MARK: - Header + provenance card

    @ViewBuilder
    private func headerCard(_ document: VesselDocument, _ model: InvoiceReviewModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(document.filename).font(.headline)
                Spacer()
                paymentPill(model)
            }
            if let invoice = model.invoice {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                    headerRow("Vendor", invoice.vendor,
                              model.fieldProvenance(model.headerFields?.header?.vendor))
                    headerRow("Invoice #", invoice.invoiceNo,
                              model.fieldProvenance(model.headerFields?.header?.invoiceNo))
                    headerRow("Date", invoice.invoiceDate?.formatted(date: .numeric, time: .omitted) ?? "—",
                              model.fieldProvenance(model.headerFields?.header?.date))
                    headerRow("Subtotal", invoice.subtotal.map(Self.money),
                              model.fieldProvenance(model.headerFields?.header?.subtotal))
                    headerRow("Total", invoice.total.map(Self.money),
                              model.fieldProvenance(model.headerFields?.header?.total))
                }
                if let basis = document.classBasis, let quote = basis.quote {
                    Text(classNote(document, quote))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("No line details were read from this document yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("review-header-card")
    }

    @ViewBuilder
    private func headerRow(_ label: String, _ value: String?, _ provenance: String?) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value ?? "—")
                .help(provenance ?? "No printed quote was captured for this")
                .textSelection(.enabled)
        }
    }

    /// Money reads through the single home for currency copy (WI-014
    /// ruling: one helper, USD v1).
    static func money(_ value: Double) -> String {
        UserCopy.money(value)
    }

    private func classNote(_ document: VesselDocument, _ quote: String) -> String {
        let basis = document.classBasis?.page.map { "page \($0)" } ?? "the document"
        let kind = switch document.docClass {
        case .estimate: "an estimate"
        case .deposit: "a deposit"
        case .finalInvoice: "a final invoice"
        default: "a document"
        }
        return "Keelog read this as \(kind), because of “\(quote)” (\(basis))."
    }

    @ViewBuilder
    private func paymentPill(_ model: InvoiceReviewModel) -> some View {
        if let status = model.invoice?.paymentStatus {
            let (text, color): (String, Color) = switch status {
            case .paid: ("Paid", .green)
            case .unpaid: ("Unpaid", .orange)
            case .unknown: ("Payment unclear", .gray)
            }
            Text(text)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(color.opacity(0.15), in: Capsule())
                .foregroundStyle(color)
        }
    }

    @ViewBuilder
    private func reconciliationBanner(_ banner: String) -> some View {
        Label(banner, systemImage: "sum")
            .font(.callout)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.yellow.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityIdentifier("review-reconciliation-banner")
    }

    // MARK: - Failed state

    @ViewBuilder
    private func failedState(_ model: InvoiceReviewModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(model.failedJob?.error ?? ExtractionCopy.couldNotRead,
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("The document is still saved — Keelog kept what came back so this can be retried.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Try reading it again") {
                Task { await model.retryJob() }
            }
            .accessibilityIdentifier("review-retry")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("review-failed-state")
    }

    // MARK: - Proposed categories (L10)

    @ViewBuilder
    private func proposedCodesSection(_ model: InvoiceReviewModel) -> some View {
        if !model.proposedCodes.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Keelog suggests a new category").font(.headline)
                ForEach(model.proposedCodes, id: \.taskCode) { proposal in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(proposal.label).fontWeight(.medium)
                            Text("For “\(proposal.lineDescription)”")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Add “\(proposal.label)”") {
                            Task { await model.acceptProposedCode(proposal) }
                        }
                        .accessibilityIdentifier("review-add-code-\(proposal.taskCode)")
                    }
                }
            }
            .padding(12)
            .background(.blue.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    // MARK: - Green / yellow / grey groups

    @ViewBuilder
    private func groupsSection(_ model: InvoiceReviewModel) -> some View {
        if !model.greenRows.isEmpty { group("Looks good — tap to add", rows: model.greenRows, tint: .green, model) }
        if !model.yellowRows.isEmpty {
            group("Please double-check these", rows: model.yellowRows, tint: .yellow, model)
        }
        if !model.bookkeepingRows.isEmpty {
            group("Not maintenance work (kept, not counted)", rows: model.bookkeepingRows, tint: .gray, model)
        }
        if !model.estimateRows.isEmpty {
            group("Estimate — not work you had done yet", rows: model.estimateRows, tint: .blue, model)
        }
    }

    @ViewBuilder
    private func group(_ title: String, rows: [WorkItem], tint: Color, _ model: InvoiceReviewModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: tint == .green ? "checkmark.circle.fill" :
                tint == .yellow ? "exclamationmark.circle.fill" :
                tint == .blue ? "hourglass" : "circle.dashed")
                .font(.headline)
                .foregroundStyle(tint == .gray ? .secondary : tint)
            ForEach(rows) { row in
                ReviewRowView(model: model, row: row, onAddCategory: { addCategoryRow = row })
            }
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("review-group-\(title)")
    }

    // MARK: - Hours (L7)

    @ViewBuilder
    private func hoursSection(_ model: InvoiceReviewModel) -> some View {
        let proposals = model.hourRows.filter { !$0.confirmed }
        if !proposals.isEmpty || !model.hourNotes.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label("Hour readings Keelog found", systemImage: "gauge.with.dots.needle.bottom.50percent")
                    .font(.headline)
                ForEach(proposals) { entry in
                    HStack {
                        Text(model.systemName(for: entry.systemId) ?? "A system")
                        Text(entry.hours, format: .number.precision(.fractionLength(1)))
                            + Text(" hours").foregroundStyle(.secondary)
                        Spacer()
                        if let note = entry.note {
                            Text(note).font(.caption).foregroundStyle(.secondary).help(note)
                        }
                        Button("Yes, count this") {
                            Task { await model.confirmHour(entry) }
                        }
                        .accessibilityIdentifier("review-hour-confirm-\(entry.id.uuidString)")
                    }
                }
                ForEach(model.hourNotes, id: \.self) { note in
                    Label(note, systemImage: "questionmark.circle").font(.callout)
                }
                Text("Hours only start counting after you tap — nothing moves on its own.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(12)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
            .accessibilityIdentifier("review-hours")
        }
    }

    @ViewBuilder
    private func notesSection(_ model: InvoiceReviewModel) -> some View {
        if let note = model.actionNote {
            Label(note, systemImage: "checkmark.seal")
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("review-action-note")
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private func actionBar(_ model: InvoiceReviewModel) -> some View {
        HStack(spacing: 12) {
            Button {
                Task { await model.acceptAll() }
            } label: {
                Text("Accept all").frame(minWidth: 90)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(model.remainingNeedsReview.isEmpty)
            .accessibilityIdentifier("review-accept-all")

            Button {
                Task { await model.acceptSelected() }
            } label: {
                Text("Accept these").frame(minWidth: 90)
            }
            .disabled(model.selection.isEmpty)
            .accessibilityIdentifier("review-accept-selected")

            Button(role: .destructive) {
                Task { await model.discardAll() }
            } label: {
                Text("Discard").frame(minWidth: 70)
            }
            .disabled(model.remainingNeedsReview.isEmpty)
            .accessibilityIdentifier("review-discard")

            Spacer()
            Text("Nothing enters your history until you tap Accept.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 4)
    }
}
