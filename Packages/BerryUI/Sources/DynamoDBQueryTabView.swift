import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// Sends requests to the item API of DynamoDB, for tables a connection may
/// read and write without a PartiQL permission: a form or JSON on top, the
/// items below, and what they cost under them.
struct DynamoDBQueryTabView: View {
    @Bindable var state: DynamoDBQueryTabState
    let session: Session?
    let tables: [String]

    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = false
    @State private var selectedRow: Int?
    @State private var viewedCell: CellTarget?

    private var details: DynamoDBTableDetails? { state.details[state.form.table] }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            VSplitView {
                request
                    .frame(minHeight: 110, idealHeight: 250, maxHeight: .infinity)
                results
                    .frame(minHeight: 110, maxHeight: .infinity)
            }
        }
        .task(id: tableToDescribe) {
            guard let session, let table = tableToDescribe else { return }
            await state.loadDetails(of: table, on: session)
        }
        .onChange(of: state.resultID) { selectedRow = nil }
        .sheet(item: $state.editor) { editor in
            if let session {
                DynamoDBItemSheet(editor: editor, session: session) { change in
                    Task { await state.finishEditing(editor, change) }
                }
            }
        }
        .sheet(item: $viewedCell) { cell in
            CellViewerSheet(value: cell.value, columnName: cell.columnName, isJSONColumn: cell.isJSON, onSave: nil)
        }
    }

    /// The table of a JSON request can be another than the form's.
    private var tableToDescribe: String? {
        guard session != nil else { return nil }
        let asked = state.pendingScan?.table ?? state.ran?.table
        if let asked, state.details[asked] == nil, state.detailsErrors[asked] == nil { return asked }
        return state.form.table.isEmpty ? nil : state.form.table
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        QueryTabToolbar(
            canRun: session != nil && !state.isRunning,
            isRunning: state.isRunning,
            onRun: run,
            onStop: { state.cancel() },
            leading: {
                Button { state.newItem() } label: {
                    Label(L("New Item…"), systemImage: "plus")
                }
                .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
                .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
                .iconName(L("New Item…"))
                .disabled(session == nil || !state.canAddItems)
                .startsWrite()
            },
            trailing: {
                Picker(L("Write the request as"), selection: Binding { state.mode } set: { state.choose($0) }) {
                    Text(L("Form")).tag(DynamoDBQueryTabState.Mode.form)
                    Text(L("JSON")).tag(DynamoDBQueryTabState.Mode.json)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        )
    }

    // MARK: - Request

    @ViewBuilder
    private var request: some View {
        VStack(spacing: 0) {
            switch state.mode {
            case .form:
                DynamoDBReadFormView(state: state, tables: tables, details: details, onSubmit: run)
            case .json:
                MongoShellTextView(
                    text: $state.json, documentID: state.id, onCursorMove: { _ in }, onRun: run,
                    pendingFocus: state.pendingFocus, onDidFocus: { state.pendingFocus = false }
                )
            }
            if let message = requestProblem {
                Divider()
                WrappingBar(spacing: 8) {
                    problemLine(message)
                    if let session, let table = state.tableWithoutKeys {
                        Button(L("Try Again")) { Task { await state.loadDetails(of: table, on: session) } }
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
    }

    private var requestProblem: String? {
        if let problem = state.problem { return DynamoDBQueryText.problem(problem) }
        if state.staysJSON { return L("The form cannot show all of this request, so it stays JSON.") }
        guard let table = state.tableWithoutKeys, let error = state.detailsErrors[table] else { return nil }
        return L("The keys and indexes of the table could not be read: \(error)")
    }

    private func problemLine(_ message: String) -> some View {
        Label { Text(verbatim: message).textSelection(.enabled) } icon: { StatusSymbol(mark: .failed) }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Results

    @ViewBuilder
    private var results: some View {
        VStack(spacing: 0) {
            if let scan = state.pendingScan {
                scanNotice(scan)
            } else if let failure = state.failure {
                QueryErrorView(failure: failure)
            } else if state.ran != nil {
                grid
            } else {
                VStack {
                    if state.isRunning {
                        ProgressView()
                    } else {
                        Text(L("No results yet")).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            statusLine
        }
    }

    private func scanNotice(_ scan: DynamoDBItemRequest) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Label(L("This request is a Scan"), systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                ForEach(notes(for: scan), id: \.self) { note in
                    Text(verbatim: note).fixedSize(horizontal: false, vertical: true)
                }
                Text(L("A Query by key or index reads only the items of one key and costs less."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(L("Run Scan")) { if let session { state.startScan(on: session) } }
                        .disabled(session == nil)
                    Button(L("Cancel"), role: .cancel) { state.dismissScan() }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.top, 4)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { NSAccessibility.announce(notes(for: scan).joined(separator: " ")) }
    }

    private func notes(for scan: DynamoDBItemRequest) -> [String] {
        DynamoDBQueryText.scanNotes(scan, size: state.details[scan.table]?.size(ofIndex: scan.index))
    }

    private var grid: some View {
        var grid = DataGridView(buffer: state.buffer)
        grid.copyFormats = [.csv, .json, .markdown, .html]
        grid.onCopy = { rows, format in
            GridCopy.copy(format: format, buffer: state.buffer, rowIndexes: rows, tableRef: nil, dialect: nil)
        }
        grid.onViewCell = { viewedCell = $0 }
        grid.onSelectRow = { selectedRow = $0 }
        if state.canOpenItems { grid.onViewRow = { state.openItem(at: $0) } }
        return grid.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var statusLine: some View {
        WrappingBar(spacing: 12) {
            HStack(spacing: 8) {
                if state.isRunning { ProgressView().controlSize(.small) }
                if let outcome = state.outcome { Text(verbatim: DynamoDBQueryText.outcome(outcome)) }
                if let ran = state.ran, !ran.operation.writes {
                    Text(verbatim: DynamoDBQueryText.totals(state.totals)).textSelection(.enabled)
                }
            }
            if state.hasOnlyMisses { Text(L("No match so far. There is more to read.")) }
            if let error = state.pageError {
                Label { Text(verbatim: error).lineLimit(1) } icon: { StatusSymbol(mark: .failed) }
                    .help(error)
            }
            if state.canLoadMore {
                Button(L("Load Next Page")) { if let session { state.loadMore(on: session) } }
                    .buttonStyle(.link)
                    .help(L("Sends one more request, which is billed like the first."))
            }
            if state.canOpenItems, state.buffer.rowCount > 0 {
                Button(L("Open Item…")) { if let selectedRow { state.openItem(at: selectedRow) } }
                    .buttonStyle(.link)
                    .disabled(selectedRow == nil)
                    .help(L("Shows the item with the type of each value, to change or delete it."))
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.bar)
    }

    private func run() {
        guard let session else { return }
        state.run(on: session)
    }
}
