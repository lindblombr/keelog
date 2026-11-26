import SwiftUI
import UniformTypeIdentifiers
import KeelogPersistence

/// The two File-menu sheets (WI-014 / WI-010 deferral). Both are pure
/// views over `DataTransferViewModel` state — all decisions (what's in
/// the file, what the plan says) were made headlessly, so the hosted
/// walkthrough tests cover the same code paths.

// MARK: - Export

/// A `FileDocument` carrying pre-built canonical bytes; `fileExporter`
/// hands it to the save panel verbatim.
struct KeelogExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct ExportReportSheet: View {
    @Environment(DataTransferViewModel.self) private var vm
    let ticket: DataTransferViewModel.ExportTicket
    @State private var showSavePanel = false
    @State private var saveFailed = false

    var body: some View {
        @Bindable var vm = vm
        VStack(alignment: .leading, spacing: 14) {
            Text(UserCopy.exportSheetTitle)
                .font(.title2.weight(.semibold))
            Text(UserCopy.exportIncludesLine)
                .foregroundStyle(.secondary)
            Text(UserCopy.exportSizeLine(ticket.byteCount))
                .foregroundStyle(.secondary)
            ForEach(ticket.notes, id: \.self) { note in
                Label(note, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            if let saved = ticket.savedPath {
                Label(saved, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            if saveFailed {
                Text("The save didn’t go through. Nothing was changed — try again.")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button(UserCopy.exportCancelButton) { vm.dismiss() }
                Button(UserCopy.exportSaveButton) { showSavePanel = true }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("export-save-button")
            }
        }
        .padding(24)
        .frame(width: 480)
        .fileExporter(
            isPresented: $showSavePanel,
            document: KeelogExportDocument(data: ticket.data),
            contentType: .json,
            defaultFilename: ticket.fileName
        ) { result in
            switch result {
            case .success(let url):
                vm.markExportSaved(id: ticket.id, path: url.path)
            case .failure:
                saveFailed = true
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(UserCopy.exportSheetTitle)
        .accessibilityIdentifier("export-report-sheet")
    }
}

// MARK: - Import

struct ImportReportSheet: View {
    @Environment(DataTransferViewModel.self) private var vm
    let ticket: DataTransferViewModel.ImportTicket

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(UserCopy.importSheetTitle)
                .font(.title2.weight(.semibold))
            Text(ticket.fileName)
                .font(.caption)
                .foregroundStyle(.secondary)

            if let done = ticket.committed {
                committedView(done)
            } else if let refusal = ticket.refusal {
                Text(refusal)
                    .foregroundStyle(.red)
                HStack {
                    Spacer()
                    Button(UserCopy.importCancelButton) { vm.dismiss() }
                }
            } else if ticket.busy || ticket.plan == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(UserCopy.importPlanningLabel)
                        .foregroundStyle(.secondary)
                }
            } else {
                planView(ticket.plan!)
            }
        }
        .padding(24)
        .frame(width: 560)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(UserCopy.importSheetTitle)
        .accessibilityIdentifier("import-report-sheet")
    }

    @ViewBuilder
    private func planView(_ plan: ImportPlan) -> some View {
        Picker(UserCopy.importModeTitle, selection: Binding(
            get: { ticket.mode },
            set: { mode in Task { await vm.setImportMode(mode) } }
        )) {
            Text(UserCopy.importModeMerge).tag(ImportMode.merge)
            Text(UserCopy.importModeReplace).tag(ImportMode.replace)
        }
        .accessibilityIdentifier("import-mode-picker")
        if ticket.mode == .replace {
            Text(UserCopy.importReplaceWarning)
                .font(.callout)
                .foregroundStyle(.orange)
        }

        let lines = DataTransferViewModel.reportLines(plan.report)
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if lines.isEmpty {
                    Text(UserCopy.importEmptyPlan)
                        .foregroundStyle(.secondary)
                }
                ForEach(lines, id: \.self) { line in
                    Text(line).font(.body.monospacedDigit())
                }
                ForEach(plan.report.notes, id: \.self) { note in
                    Text(UserCopy.importSkippedLine(note.description))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(plan.report.issues, id: \.self) { issue in
                    Text(UserCopy.importRejectedLine(issue.description))
                        .font(.callout)
                        .foregroundStyle(.red)
                }
                ForEach(plan.report.fileErrors, id: \.self) { fileError in
                    Text(UserCopy.importRejectedLine(fileError))
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 260)

        if !plan.canCommit {
            Text(UserCopy.importCommitBlockedNote)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        HStack {
            Spacer()
            Button(UserCopy.importCancelButton) { vm.dismiss() }
            if plan.canCommit {
                Button {
                    Task { await vm.commitImport() }
                } label: {
                    if ticket.busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(UserCopy.importCommitButton)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("import-commit-button")
            }
        }
    }

    @ViewBuilder
    private func committedView(_ report: ImportReport) -> some View {
        Label(UserCopy.importDoneNotice(report.summary), systemImage: "checkmark.circle.fill")
            .foregroundStyle(.green)
        Text("Take a look at the Boats and History panes to see it all.")
            .font(.callout)
            .foregroundStyle(.secondary)
        if let failure = ticket.commitFailure {
            Text(failure).foregroundStyle(.red)
        }
        HStack {
            Spacer()
            Button(UserCopy.importDoneButton) { vm.dismiss() }
                .keyboardShortcut(.defaultAction)
        }
    }
}
