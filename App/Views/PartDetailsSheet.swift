import AppKit
import KeelogDomain
import KeelogPipelines
import SwiftUI

/// The Parts pane's detail sheet (same style as `PartEditSheet`): what
/// Keelog's reader found on the web for one part. Three blocks, each
/// shown only when there is something to show:
///
/// * **Suggested note** — a draft description written by the
///   background reader. It is a suggestion, never a fact: the owner's
///   Accept tap is the only way it becomes a note; Discard clears it.
/// * **Notes** — descriptions the owner accepted or typed. Plain text.
/// * **Offers** — curated retail listings with the honest stamp
///   "From the web — Keelog can't verify prices or availability ·
///   <date>", each with a row that opens the listing in the browser.
struct PartDetailsSheet: View {
    @Bindable var vm: PartsViewModel
    let partID: UUID

    @Environment(\.dismiss) private var dismiss

    /// Re-read live: accept/discard and offer reloads update the sheet.
    private var part: PartRef? {
        vm.allParts.first { $0.id == partID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.title3.weight(.semibold))
                Text(PartDetailsSheet.Copy.subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let message = vm.researchMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("part-detail-message")
                }
            }
            .padding(16)

            Form {
                if let part {
                    if let draft = text(part.notesDraft) {
                        Section(PartDetailsSheet.Copy.draftHeader) {
                            Text(draft)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("part-detail-draft")
                            HStack(spacing: 10) {
                                Button(PartDetailsSheet.Copy.accept) {
                                    Task { await vm.acceptSuggestedNote(partID: partID) }
                                }
                                .keyboardShortcut(.defaultAction)
                                .accessibilityIdentifier("part-detail-accept")
                                Button(PartDetailsSheet.Copy.discard) {
                                    Task { await vm.discardSuggestedNote(partID: partID) }
                                }
                                .accessibilityIdentifier("part-detail-discard")
                            }
                            .padding(.top, 2)
                        }
                    }
                    if let notes = text(part.notes) {
                        Section(PartDetailsSheet.Copy.notesHeader) {
                            Text(notes)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("part-detail-notes")
                        }
                    }
                    offersSection(part)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            HStack {
                if vm.researchingOffers {
                    ProgressView().controlSize(.small)
                    Text(PartDetailsSheet.Copy.searching)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(PartDetailsSheet.Copy.close) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("part-detail-close")
            }
            .padding(16)
        }
        .frame(width: 520, height: 460)
        .accessibilityIdentifier("part-details-sheet")
    }

    @ViewBuilder
    private func offersSection(_ part: PartRef) -> some View {
        Section {
            if part.offersAt == nil {
                Text(PartDetailsSheet.Copy.noOffersYet)
                    .foregroundStyle(.secondary)
            } else {
                Text(PartDetailsSheet.Copy.webStamp(offeredOn: Self.stampDate(part.offersAt)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("part-detail-offers-stamp")
                let offers = PartsViewModel.storedOffers(in: part)
                if offers.isEmpty {
                    Text(PartDetailsSheet.Copy.noOffersFound)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("part-detail-offers-empty")
                }
                ForEach(Array(offers.enumerated()), id: \.offset) { _, offer in
                    offerRow(offer)
                    Divider()
                }
            }
        } header: {
            Text(PartDetailsSheet.Copy.offersHeader)
        }
    }

    private func offerRow(_ offer: PartOffer) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(offer.title)
                .font(.body.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Text(factsLine(offer))
                .font(.callout)
                .foregroundStyle(.secondary)
            if let url = offer.url.flatMap(URL.init(string:)) {
                Button(PartDetailsSheet.Copy.openListing) {
                    NSWorkspace.shared.open(url)  // the user's default browser
                }
                .buttonStyle(.link)
                .accessibilityIdentifier("part-detail-offer-link")
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("part-detail-offer")
    }

    /// "West Marine · $34.99 · In stock" — only the halves that exist.
    private func factsLine(_ offer: PartOffer) -> String {
        [offer.retailer, offer.price, offer.availability]
            .compactMap { text($0) }
            .joined(separator: " · ")
    }

    private var title: String {
        guard let part else { return PartDetailsSheet.Copy.titleGeneric }
        let name = text(part.name)
        let number = text(part.partNumber)
        switch (name, number) {
        case (.some(let n), .some(let num)): return n + " — " + num
        case (.some(let n), nil): return n
        case (nil, .some(let num)): return PartDetailsSheet.Copy.titleNumber(num)
        default: return PartDetailsSheet.Copy.titleGeneric
        }
    }

    private func text(_ raw: String?) -> String? {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Local calendar day the offers were last refreshed ("Nov 27, 2026").
    private static func stampDate(_ date: Date?) -> String {
        guard let date else { return "" }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }
}

// Part details sheet copy
extension PartDetailsSheet {
    /// Every user-facing word in this sheet lives here (design §3: plain
    /// boat-owner language; help is attributed to "the web").
    enum Copy {
        static let titleGeneric = "Part details"
        static func titleNumber(_ number: String) -> String { "Part \(number)" }
        static let subtitle =
            "What Keelog’s reader found for this part. Nothing here changes your logbook — you decide what to keep."
        static let draftHeader = "Suggested note"
        static let notesHeader = "Notes"
        static let offersHeader = "Offers"
        static let accept = "Accept"
        static let discard = "Discard"
        static let close = "Close"
        static let searching = "Asking the web…"
        static let openListing = "Open the listing"
        static let noOffersYet =
            "No web search for this part yet. Use “Find Offers Online…” from the part’s right-click menu."
        static let noOffersFound = "The web turned up no offer for this part on the last look."
        static func webStamp(offeredOn: String) -> String {
            "From the web — Keelog can’t verify prices or availability"
                + (offeredOn.isEmpty ? "" : " · \(offeredOn)")
        }
    }
}
