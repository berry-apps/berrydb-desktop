import BerryCore
import BerryDriverKit
import BerryGraph
import SwiftUI

/// The tab of an object with what the workspace does for it.
struct WorkspaceObjectTab: View {
    let viewModel: WorkspaceViewModel
    let state: ObjectTabState

    var body: some View {
        ObjectTabView(
            state: state, isConnectionLost: viewModel.isConnectionLost, openFindings: viewModel.openFindings(about: state.object),
            hasHistory: viewModel.canHaveHistory(state.object), routineReading: viewModel.routineReadingNotice
        ) { action in
            viewModel.open(from: WorkspaceTab.object(state).id) { viewModel.perform(action, on: state) }
        }
            // Also when the schema was listed again, or a transaction ended,
            // while another tab was shown here.
            .task(id: state.readingKey) { state.readIfNeeded() }
            .task(id: state.names?.work.revision()) { await state.names?.load() }
            .task(id: viewModel.objectRoutinesKey(of: state.object)) { await state.readStored() }
            .task(id: viewModel.findingsKey.checked) { await viewModel.countFindings(about: state.object) }
    }
}

/// What a table, view, routine or trigger is, and its definition: a bar with
/// what can be done, the shown section, and a line that says when it was read.
struct ObjectTabView: View {
    let state: ObjectTabState
    let isConnectionLost: Bool
    /// How many findings about the object are open. Nil where there is nothing
    /// to say.
    var openFindings: Int?
    /// Whether the schema history can have the object.
    var hasHistory = false
    var routineReading = RoutineReadingNotice()
    let onAction: (ObjectAction) -> Void

    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = true

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            notice
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            statusBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Bar

    /// Without the labels where a narrow pane has no room for them.
    private var headerBar: some View {
        ViewThatFits(in: .horizontal) {
            if showButtonLabels { headerButtons(showsLabels: true) }
            headerButtons(showsLabels: false)
        }
    }

    private func headerButtons(showsLabels: Bool) -> some View {
        HStack(spacing: BerryTheme.Space.xs) {
            ReloadButton { state.read() }
                .disabled(isConnectionLost)
            sectionPicker
            switch state.section {
            case .overview: overviewButtons
            case .definition: definitionButtons
            }
            Spacer(minLength: 0)
        }
        .buttonStyle(IconButtonStyle(showsLabel: showsLabels))
        .labelStyle(IconOrTitledLabelStyle(showsTitle: showsLabels))
        // The buttons have a margin of their own, with which their text is in
        // line with the page below.
        .padding(.horizontal, 6)
        .frame(height: 24)
        .background(.bar)
    }

    private var sectionPicker: some View {
        Picker(L("Section"), selection: Bindable(state).section) {
            Text(L("Overview")).tag(ObjectTabState.Section.overview)
            Text(L("Definition")).tag(ObjectTabState.Section.definition)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .padding(.horizontal, BerryTheme.Space.xs)
    }

    /// Neither the data nor the design of an object that is gone can be
    /// opened.
    @ViewBuilder
    private var overviewButtons: some View {
        Group {
            if state.hasRows { button(L("Open Data"), "tablecells", help: L("Show the rows")) { onAction(.openData(nil)) } }
            if state.hasForeignKeys {
                button(L("Diagram"), DiagramText.systemImage, help: L("Show the tables that foreign keys connect to this one")) {
                    onAction(.openDiagram(nil))
                }
            }
            if state.object.kind == .table {
                button(L("Edit Table…"), "tablecells.badge.ellipsis", help: L("Change the columns, indexes and keys")) {
                    onAction(.editTable)
                }
                .startsWrite()
            }
        }
        .disabled(state.isGone || isConnectionLost)
        // It is read from the store, and one that is gone has its last text
        // there.
        if !state.hasRows, hasHistory {
            button(L("Schema History"), WorkspaceToolKind.timeline.systemImage, help: L("Show Changes in Schema History")) {
                onAction(.showHistory(nil))
            }
        }
    }

    @ViewBuilder
    private var definitionButtons: some View {
        Group {
            button(L("Copy"), "doc.on.doc", help: L("Copy the definition")) { state.copyDefinition() }
            button(L("Open in a Query Tab"), "curlybraces.square", help: L("Open the definition in a query tab, to change it")) {
                onAction(.openDefinitionInQueryTab)
            }
            button(L("Save as .sql…"), "square.and.arrow.down", help: L("Save the definition as a file")) { state.saveDefinition() }
        }
        .disabled(!state.canCopy)
    }

    private func button(_ title: String, _ image: String, help: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: image, action: action).help(help)
    }

    // MARK: Notice

    @ViewBuilder
    private var notice: some View {
        if state.hasContent {
            switch state.obstacle {
            case .gone:
                TabNotice(ObjectText.goneReason(keepsContent: true), symbol: "exclamationmark.triangle.fill", color: .orange) { tryAgain }
            case .waiting(let waiting):
                TabNotice(ObjectText.reason(for: waiting, keepsContent: true)) { readNow }
            case .failed(let failure):
                TabNotice(ObjectText.notReadAgain(failure), symbol: "exclamationmark.triangle.fill", color: .orange) { readAfterFailure }
            case nil:
                EmptyView()
            }
            if state.section == .overview, let names = state.names { AnnotationNotices(editor: names, driver: state.driver) }
        }
    }

    /// Reads where the failed reading was, and says so.
    @ViewBuilder
    private var readAfterFailure: some View {
        if state.waiting == nil { tryAgain } else { readNow }
    }

    private var tryAgain: some View {
        Button(L("Try Again")) { state.read() }.disabled(state.isReading || isConnectionLost)
    }

    private var readNow: some View {
        Button(L("Read Now")) { state.read() }
            .help(L("Read on the connection of the transaction, with the changes it has made"))
            .disabled(state.isReading || isConnectionLost)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch state.section {
        case .overview where !state.hasRows:
            RoutineOverview(
                state: state, isUsable: !state.isGone && !isConnectionLost, hasHistory: hasHistory, reading: routineReading, onAction: onAction
            ) { missing }
        case .overview:
            ObjectOverviewView(
                state: state, detail: state.detail.value, isUsable: !state.isGone && !isConnectionLost,
                openFindings: openFindings, routineReading: routineReading, onAction: onAction
            ) { missing }
        case .definition:
            if let text = state.definition.value {
                if text.isEmpty { noDefinition } else { definition(text) }
            } else {
                missing
            }
        }
    }

    private var noDefinition: some View {
        ContentUnavailableView(
            L("No definition"), systemImage: "curlybraces",
            description: Text(databaseText: L("The database lists “\(state.object.name)” and gives no text for its definition."))
        )
    }

    /// What stands in place of a section that was not read.
    @ViewBuilder
    private var missing: some View {
        switch state.obstacle {
        case .gone:
            ContentUnavailableView {
                Label {
                    Text(databaseText: ObjectText.gone(state.object))
                } icon: {
                    Image(systemName: "questionmark.square.dashed")
                }
            } description: {
                Text(verbatim: ObjectText.goneReason(keepsContent: false))
            } actions: {
                tryAgain
            }
        case .failed(let failure) where !state.isReadingContent:
            failed(failure)
        case .waiting(let waiting) where !state.isReadingContent:
            ContentUnavailableView {
                Label(L("Not read yet"), systemImage: "hourglass")
            } description: {
                Text(verbatim: ObjectText.reason(for: waiting, keepsContent: false))
            } actions: {
                readNow
            }
        default:
            LateProgress(text: ObjectText.reading(state.section, hasRows: state.hasRows))
        }
    }

    /// The button stands right below the message, which scrolls only when it
    /// is longer than the pane.
    private func failed(_ failure: QueryFailure) -> some View {
        let error = QueryErrorView(failure: failure, title: ObjectText.notRead(state.section, hasRows: state.hasRows))
        return VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .vertical) {
                error.fixedSize(horizontal: false, vertical: true)
                error
            }
            .layoutPriority(1)
            readAfterFailure
                .controlSize(.small)
                .padding(.horizontal, BerryTheme.Space.md)
                .padding(.bottom, BerryTheme.Space.md)
            Spacer(minLength: 0)
        }
    }

    /// The text view of the query editor, which cannot be changed here: with
    /// its colors, line numbers, Find and size of the letters.
    private func definition(_ text: String) -> some View {
        SQLEditorTextView(
            text: .constant(text), documentID: state.documentID, onCursorMove: { _ in },
            // The text view takes ⌘R before the button does.
            onRunCurrent: { _ in state.read() }, onRunAll: {},
            driver: state.driver,
            pendingFocus: state.wantsFocus, onDidFocus: { state.wantsFocus = false },
            isEditable: false
        )
        .accessibilityLabel(L("Definition"))
    }

    // MARK: Status

    private var statusBar: some View {
        HStack(spacing: BerryTheme.Space.md) {
            WindowEnvironmentBadge()
            if let message = state.message {
                Text(verbatim: message)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            } else if state.section == .definition {
                // The overview has it at the top.
                let path = ObjectText.path(of: state.object, in: state.database)
                Text(verbatim: path)
                    .truncationMode(.middle)
                    .help(path)
                if state.canCopy {
                    Text(verbatim: ObjectText.lines(state.lineCount))
                        .monospacedDigit()
                        .layoutPriority(1)
                }
            }
            if state.isReading, state.hasContent {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel(L("Reading…"))
            }
            Spacer(minLength: 0)
            if state.hasContent, let isIncluded = state.includesOpenChanges {
                // On more lines where it does not fit beside the time.
                Text(verbatim: ObjectText.openTransaction(isIncluded: isIncluded))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let readAt = state.readAt {
                Text(verbatim: DiagramText.readAt(readAt, isConnectionLost: isConnectionLost))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .layoutPriority(1)
            }
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.vertical, 4)
        .background(.bar)
    }
}
