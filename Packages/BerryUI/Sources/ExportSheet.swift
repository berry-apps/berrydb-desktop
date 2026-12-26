import SwiftUI

/// The dialog of every grid export: which rows to write, the options of the
/// format, then the rows written so far with a button to stop, and the
/// outcome. It stays open at the end, so an error is not lost with it.
struct ExportSheet<Options: View>: View {
    private let title: String
    private let systemImage: String
    private let source: ExportSource
    private let chooseDestination: @MainActor (_ everyRow: Bool) -> ExportDestination?
    private let options: Options

    @Environment(\.dismiss) private var dismiss
    @State private var run: ExportRun
    @State private var everyRow: Bool

    /// `chooseDestination` shows the save panel and returns nil when the user
    /// cancels it, which keeps the dialog open. It is told whether the rows
    /// are read again.
    init(
        title: String, systemImage: String, source: ExportSource, run: ExportRun = ExportRun(),
        chooseDestination: @escaping @MainActor (_ everyRow: Bool) -> ExportDestination?,
        @ViewBuilder options: () -> Options
    ) {
        _run = State(initialValue: run)
        self.title = title
        self.systemImage = systemImage
        self.source = source
        self.chooseDestination = chooseDestination
        self.options = options()
        _everyRow = State(initialValue: source.offersEveryRowFirst)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: systemImage).accessibilityHidden(true)
                Text(title).font(.headline)
            }

            VStack(alignment: .leading, spacing: 14) {
                rowChoice
                options
            }
            .disabled(run.isRunning || isFinished)

            status

            Divider()
            HStack {
                Spacer()
                buttons
            }
        }
        .padding(16)
        .frame(width: 400)
        .connectionWaitBanner(source.query?.session)
        .interactiveDismissDisabled(run.isRunning)
        // Closing the window ends the export with it.
        .onDisappear { run.cancel() }
    }

    @ViewBuilder
    private var rowChoice: some View {
        if source.query != nil {
            Picker(L("Rows to export:"), selection: $everyRow) {
                Text(source.everyRowLabel).tag(true)
                Text(source.loadedRowsLabel).tag(false)
            }
            .pickerStyle(.radioGroup)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(source.loadedRowsLabel)
                if let reason = source.loadedRowsOnlyReason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch run.state {
        case .idle:
            EmptyView()
        case .running(let rowsWritten):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("\(rowsWritten) rows written")).font(.caption).foregroundStyle(.secondary)
            }
        case .finished(let rowCount):
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Exported \(rowCount) rows"))
                if !run.columnsWrittenAsText.isEmpty {
                    let names = run.columnsWrittenAsText.joined(separator: ", ")
                    Text(L("Numbers and dates that a spreadsheet cannot hold exactly were written as text in: \(names)"))
                        .textSelection(.enabled)
                        .lineLimit(6)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        case .cancelled:
            Text(L("Export cancelled. No unfinished file was kept.")).font(.caption).foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        if isFinished {
            Button(L("Close")) { dismiss() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        } else {
            Button(L("Cancel")) {
                if run.isRunning { run.cancel() } else { dismiss() }
            }
            .keyboardShortcut(.cancelAction)
            Button(L("Export…")) {
                guard let destination = chooseDestination(everyRow && source.query != nil) else { return }
                run.start(source.rows(everyRow: everyRow), to: destination)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(run.isRunning)
        }
    }

    private var isFinished: Bool {
        if case .finished = run.state { return true }
        return false
    }
}

extension ExportSheet where Options == EmptyView {
    /// CSV, TSV, JSON or a workbook; the save panel asks which one.
    init(source: ExportSource, run: ExportRun = ExportRun()) {
        self.init(
            title: L("Export Rows"), systemImage: "square.and.arrow.up", source: source, run: run,
            chooseDestination: { _ in ExportPanel.chooseDestination(sheetName: source.sheetName) }, options: { EmptyView() }
        )
    }
}

extension ExportSource {
    var everyRowLabel: String {
        switch kind {
        case .table(isFiltered: false): L("Whole table")
        case .table(isFiltered: true): L("Every row that matches the filter")
        case .statement: L("Every row (runs the query again)")
        }
    }

    var loadedRowsLabel: String {
        switch kind {
        case .table: L("\(buffer.rowCount) rows shown")
        case .statement: L("\(buffer.rowCount) loaded rows")
        }
    }
}
