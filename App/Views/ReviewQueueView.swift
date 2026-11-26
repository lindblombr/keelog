import KeelogDomain
import KeelogPipelines
import SwiftUI

/// Review queue pane (replaces the WI-007 placeholder): every document
/// Keelog read and is waiting on, plus the visible “didn’t go well” state.
/// Selecting a document opens the review sheet in the same pane.
struct ReviewQueueView: View {
    @Environment(AppContainer.self) private var container
    @State private var reviewDocs: [QueueEntry] = []
    @State private var failedDocs: [QueueEntry] = []
    @State private var selectedDocument: UUID?

    struct QueueEntry: Identifiable, Hashable {
        var document: VesselDocument
        var vesselName: String?
        var id: UUID { document.id }
    }

    var body: some View {
        HSplitView {
            list
                .frame(minWidth: 260, idealWidth: 300)
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Review")
        .task {
            // Poll at a calm cadence — fresh reads land while you work.
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        .accessibilityIdentifier("review-queue")
    }

    private var list: some View {
        List(selection: $selectedDocument) {
            Section("Waiting for your tap") {
                if reviewDocs.isEmpty {
                    Text("Nothing to review — drop an invoice in and Keelog will read it.")
                        .foregroundStyle(.secondary)
                }
                ForEach(reviewDocs) { entry in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.document.filename)
                            Text(subline(entry))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: icon(for: entry.document.docClass))
                    }
                    .tag(entry.id)
                    .accessibilityIdentifier("review-doc-\(entry.id.uuidString)")
                }
            }
            if !failedDocs.isEmpty {
                Section("Didn’t go well") {
                    ForEach(failedDocs) { entry in
                        Label(entry.document.filename, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .tag(entry.id)
                            .accessibilityIdentifier("review-failed-\(entry.id.uuidString)")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let selectedDocument,
           reviewDocs.contains(where: { $0.id == selectedDocument })
            || failedDocs.contains(where: { $0.id == selectedDocument }) {
            InvoiceReviewPane(documentID: selectedDocument)
                .id(selectedDocument)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "tray.and.arrow.down")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                Text("Pick a document to check what Keelog read.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func subline(_ entry: QueueEntry) -> String {
        let who = entry.vesselName.map { "\($0) · " } ?? ""
        let kind = switch entry.document.docClass {
        case .estimate: "estimate"
        case .deposit: "deposit"
        case .manual: "manual"
        case .unclear: "needs a look"
        case .finalInvoice: "invoice"
        case .none: "document"
        }
        return "\(who)\(kind)"
    }

    private func icon(for docClass: VesselDocument.DocumentClass?) -> String {
        switch docClass {
        case .estimate: "doc.text"
        case .deposit: "banknote"
        case .manual: "book"
        case .unclear, .none: "questionmark.doc"
        case .finalInvoice: "doc.plaintext"
        }
    }

    private func refresh() async {
        var review: [QueueEntry] = []
        var failed: [QueueEntry] = []
        let vessels = (try? await container.vessels.list()) ?? []
        for vessel in vessels {
            let docs = (try? await container.documents.list(vesselID: vessel.id)) ?? []
            for doc in docs {
                switch doc.status {
                case .needsReview:
                    review.append(QueueEntry(document: doc, vesselName: vessel.name))
                case .failed:
                    failed.append(QueueEntry(document: doc, vesselName: vessel.name))
                default:
                    break
                }
            }
        }
        review.sort { $0.document.importedAt > $1.document.importedAt }
        failed.sort { $0.document.importedAt > $1.document.importedAt }
        reviewDocs = review
        failedDocs = failed
        // Keep the pane honest when the selected doc leaves the queue.
        if let selectedDocument,
           !review.contains(where: { $0.id == selectedDocument }),
           !failed.contains(where: { $0.id == selectedDocument }) {
            self.selectedDocument = review.first?.id ?? failed.first?.id
        } else if selectedDocument == nil {
            selectedDocument = review.first?.id ?? failed.first?.id
        }
    }
}
