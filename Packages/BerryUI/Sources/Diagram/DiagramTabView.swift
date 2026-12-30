import BerryDiagram
import BerryDriverKit
import BerryGraph
import SwiftUI

/// A diagram with what the workspace does for the tables on it.
struct WorkspaceDiagramTab: View {
    let viewModel: WorkspaceViewModel
    let state: DiagramTabState

    var body: some View {
        let edits = viewModel.plannedSchema(in: state.subject.catalog)
        let shown = ShownPlan(tab: ObjectIdentifier(state), plan: viewModel.plan(for: state))
        DiagramTabView(
            state: state, objects: viewModel.objects, isConnectionLost: viewModel.isConnectionLost,
            onKeep: viewModel.canKeepDiagrams ? { viewModel.keepDiagram(state, named: $0) } : nil,
            schema: DiagramSchemaEditing(
                perform: { viewModel.plan($0, on: state) }, refusal: viewModel.schemaRefusal(on: state),
                steps: DiagramUndo(state: state, edits: edits)
            ),
            changes: SchemaChanges(
                edits: edits, onReview: { Task { await viewModel.reviewPlannedSchema(on: state) } },
                onTakeBack: { viewModel.takeBack($0, in: edits) },
                onSettle: { conflict, keepsPlan in Task { await viewModel.settle(conflict, keepingPlan: keepsPlan, in: edits) } }
            )
        ) { action, id in
            viewModel.open(from: WorkspaceTab.diagram(state).id) { perform(action, on: id) }
        }
        .sheet(item: Binding { state.schemaForm } set: { state.schemaForm = $0 }) { SchemaFormSheet(form: $0) }
        .sheet(item: Binding { state.schemaReview } set: { state.schemaReview = $0 }) { ReviewChangesSheet(model: $0) }
        .task(id: Decisions(tab: shown.tab, revision: viewModel.annotationsRevision)) { state.decideAgain() }
        .task(id: shown) {
            // A designer changes it with every letter.
            try? await Task.sleep(nanoseconds: 150_000_000)
            if !Task.isCancelled { state.show(shown.plan) }
        }
    }

    private func perform(_ action: DiagramTableAction, on id: DiagramNodeID) {
        if let group = state.group(id) { return viewModel.openDiagram(group) }
        guard let table = viewModel.table(id, on: state) else { return }
        switch action {
        case .openData: viewModel.select(table)
        case .openDiagram: viewModel.openDiagram(of: table)
        case .showDDL: viewModel.showObject(table, at: .definition)
        }
    }

    private struct Decisions: Equatable {
        let tab: ObjectIdentifier
        let revision: Int
    }

    /// Two diagrams of one pane are shown by the same view.
    private struct ShownPlan: Equatable {
        let tab: ObjectIdentifier
        let plan: DiagramPlan?
    }
}

/// The diagram of a table or a schema: a bar with what can be done with it,
/// the canvas, and a line that says what was read and when.
struct DiagramTabView: View {
    let state: DiagramTabState
    /// What the sidebar lists, for the tables that the diagram does not show.
    var objects: [SchemaObject] = []
    /// Nothing tells the app that the tables changed after this.
    let isConnectionLost: Bool
    /// Nil where a diagram cannot be kept.
    var onKeep: ((String) -> Void)?
    /// Nil where the app has no way to change a table.
    var schema: DiagramSchemaEditing?
    /// What is planned for the tables of the database.
    var changes: SchemaChanges?
    let onTable: (DiagramTableAction, DiagramNodeID) -> Void

    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = true
    @State private var controls = DiagramCanvasControls()
    @State private var showsLegend = false
    @State private var showsUnsettled = false
    @State private var isNaming = false
    @State private var newName = ""
    @AppStorage("diagram.showsOverview") private var showsOverview = true
    @AppStorage("diagram.showsChanges") private var showsChanges = true
    /// Whether the list of changes has room beside the canvas.
    @State private var isWide = true

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            if state.document.isDeleted {
                noticeRow(DiagramText.deleted, isWarning: true) {
                    if onKeep != nil { Button(L("Save Diagram…")) { startNaming() } }
                }
            }
            if let other = state.otherDatabase {
                noticeRow(DiagramText.otherDatabase(state.database, now: other), isWarning: true) {
                    Button(L("Read from “\(other)”")) { state.readFromOtherDatabase() }.disabled(state.isReading)
                }
                if let failure = state.reloadFailure {
                    noticeRow(failure, isWarning: true) {}
                }
            } else if let notice = state.reloadFailure {
                noticeRow(notice, interruption: .failed(notice))
            } else if let reading = state.reading,
               let notice = DiagramText.notice(for: reading, of: state.name, isGroup: state.subject.isGroup, on: state.driver) {
                noticeRow(notice, interruption: reading.interruption, hiddenLikely: reading.likely?.hiddenCount ?? 0)
            }
            if let relationships = state.relationships {
                AnswerNotices(editor: relationships.editor)
                if state.reading?.lacksDecisions == true {
                    noticeRow(L("What people decided about relationships could not be read."), isWarning: true) {
                        Button(L("Try Again")) { state.decideAgain() }.disabled(!state.canChange)
                    }
                }
                if let unsettled = state.reading?.unsettled, !unsettled.isEmpty { unsettledNotice(unsettled, relationships) }
            }
            if !state.unknownNames.isEmpty {
                noticeRow(DiagramText.unknownNames(state.unknownNames), interruption: nil)
            }
            if !state.newTables.isEmpty {
                noticeRow(DiagramText.newTables(state.newTables), isWarning: false) {
                    Button(state.newTables.count == 1 ? L("Add Table") : L("Add Tables")) { state.addNewTables() }.disabled(!state.canChange || !canReload)
                    Button(L("Not Now")) { state.dismissNewTables() }
                }
            }
            if state.keepingHint == true, onKeep != nil {
                noticeRow(L("Save the diagram to move its tables."), isWarning: false) {
                    Button(L("Save Diagram…")) { startNaming() }.disabled(!state.canKeep)
                    Button(L("Not Now")) { state.keepingHint = false }
                }
            }
            if let path = state.path {
                DiagramPathBar(state: state, path: path) {
                    state.closePath()
                    controls.view?.canvas.select(nil)
                }
                Divider()
            }
            let planned = changes?.edits.tables ?? []
            if let changes, !planned.isEmpty || changes.edits.failure != nil || changes.edits.isReadingSlow {
                SchemaChangesBar(changes: changes, tables: planned, isListShown: $showsChanges)
                Divider()
            }
            let tables = state.reading?.tablesToChoose ?? []
            if tables.isEmpty || state.hasGroups {
                HStack(spacing: 0) {
                    if showsOutline {
                        DiagramOutlineView(state: state, controls: controls, onAdd: canReload && state.canChange ? { state.add($0) } : nil)
                            .frame(width: 240)
                            .id(ObjectIdentifier(state))
                        Divider()
                    }
                    canvas
                    if isWide, showsChanges, let changes, !planned.isEmpty {
                        Divider()
                        SchemaChangesList(changes: changes, tables: planned, onShow: show)
                            .frame(width: 300)
                    }
                }
                    .padding(.top, tables.isEmpty ? 0 : 37)
                    .overlay(alignment: .top) { if !tables.isEmpty { search(tables) } }
                if !isWide, showsChanges, let changes, !planned.isEmpty {
                    Divider()
                    // In a low pane both give way, or the canvas is left
                    // without a height and is drawn over the bars.
                    SchemaChangesList(changes: changes, tables: planned, onShow: show)
                        .frame(minHeight: 60, maxHeight: 180)
                }
            } else {
                search(tables)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            Divider()
            statusBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: Bool.self) { $0.size.width >= 760 } action: { isWide = $0 }
        .exportNotice(of: state.exporter)
        .onChange(of: state.drawing?.id, initial: true) {
            updateOutline()
            state.compare(with: objects)
        }
        .onChange(of: objects) {
            updateOutline()
            state.compare(with: objects)
        }
        .sheet(item: Binding { controls.draft } set: { controls.draft = $0 }) { DiagramDraftSheet(state: state, draft: $0) }
        .alert(L("Save Diagram"), isPresented: $isNaming) {
            TextField(L("Name"), text: $newName)
            Button(L("Save")) { onKeep?(newName) }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("It is listed with the connection. Tables can be moved, grouped and given notes there, and every change is kept."))
        }
        .onChange(of: state.finder.isShown) { updateOutline() }
    }

    /// Selects the card of a planned table. Not every one is on this diagram.
    private func show(_ table: PlannedTable) {
        guard let node = changes?.edits.plan?.node(of: table.id), state.drawing?.frame(of: node) != nil else { return }
        state.wanted = .table(node)
        state.wantsFocus = true
    }

    /// The cards of groups have a search of their own, over all tables.
    private var showsOutline: Bool { state.finder.isShown && !state.hasGroups }

    private func updateOutline() {
        guard showsOutline else { return }
        state.finder.update(state.drawing?.model, besides: objects, catalog: state.subject.catalog)
    }

    private func search(_ tables: [TableRef]) -> some View {
        QuickOpenView(
            objects: tables.map { SchemaObject(kind: .table, name: $0.name, database: $0.database) }, collections: [],
            prompt: L("Table name"), listHeight: state.hasGroups ? 320 : .infinity, isCompact: state.hasGroups,
            onSelect: { if case .object(let table) = $0 { onTable(.openDiagram, DiagramNodeID(DiagramModelBuilder.ref(of: table))) } },
            onCancel: { state.wantsFocus = state.hasGroups }
        )
        .frame(maxWidth: 420)
        .id(ObjectIdentifier(state))
    }

    private var canvas: some View {
        DiagramCanvas(
            state: state, controls: controls, onReload: canReload ? { state.load() } : nil,
            onAdd: canReload && state.canChange ? { state.add($0) } : nil, canKeep: onKeep != nil && state.canKeep, onTable: onTable,
            schema: schema
        )
        // Two diagrams of one pane are shown in the same place, and the
        // second would get the canvas of the first with its picture and
        // without the keyboard.
        .id(ObjectIdentifier(state))
        .overlay { DiagramNoteView(controls: controls) }
        .overlay(alignment: .bottomLeading) {
            if let relationships = state.relationships, let line = state.lineInPanel {
                DiagramRelationshipPanel(state: state, relationships: relationships, line: line, schema: schema) {
                    // The table can be selected already.
                    relationships.rows.close()
                    // The keyboard goes on from where the line is.
                    controls.view?.canvas.select(.table(line.child))
                    state.wantsFocus = true
                }
                // Each line has a panel of its own, and keeps it when it is
                // confirmed.
                .id(line.id)
            } else if state.relationships != nil, state.selectedTogether > 1 {
                Text(L("\(state.selectedTogether) relationships run together here. The list under Find has each of them."))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(BerryTheme.Space.md)
                    .diagramPanel()
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if showsOverview, !controls.isSmall, let drawing = state.drawing { DiagramOverview(drawing: drawing, controls: controls) }
        }
    }

    private var canReload: Bool { state.reading != nil && !isConnectionLost }

    /// Without the labels where a narrow pane has no room for them.
    private var headerBar: some View {
        ViewThatFits(in: .horizontal) {
            if showButtonLabels { headerButtons(showsLabels: true) }
            headerButtons(showsLabels: false)
        }
    }

    private func headerButtons(showsLabels: Bool) -> some View {
        HStack(spacing: 4) {
            ReloadButton { state.load() }
            .buttonStyle(IconButtonStyle(showsLabel: showsLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showsLabels))
            .disabled(!canReload)
            Menu {
                ForEach(state.copyFormats, id: \.self) { format in
                    Button(format.title) { state.copy(as: format) }
                }
            } label: {
                Label(L("Copy"), systemImage: "doc.on.doc")
            }
            .menuStyle(.button)
            .buttonStyle(IconButtonStyle(showsLabel: showsLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showsLabels))
            .fixedSize()
            .disabled(!state.canCopy)
            .help(Text(L("Copy as Picture")) + Text(verbatim: "  ⌘C"))
            DiagramExportButton(showsLabel: showsLabels, onExport: { state.export() }, promise: { state.promise() })
                .disabled(!state.canExport)
            DiagramPrintButton(showsLabel: showsLabels) { state.print() }
                .disabled(!state.canExport)
            Button { showsOutline ? state.finder.close() : state.finder.open() } label: { Label(L("Find"), systemImage: "list.bullet.indent") }
                .buttonStyle(IconButtonStyle(showsLabel: showsLabels, isActive: showsOutline))
                .labelStyle(IconOrTitledLabelStyle(showsTitle: showsLabels))
                .disabled(state.reading == nil || state.hasGroups)
                .help(Text(L("Find Tables and Columns")) + Text(verbatim: "  ⌘F"))
            Button { state.toggleLikely() } label: { Label(L("Likely Relationships"), systemImage: "point.topleft.down.to.point.bottomright.curvepath") }
                .buttonStyle(IconButtonStyle(showsLabel: showsLabels, isActive: state.showsLikely))
                .labelStyle(IconOrTitledLabelStyle(showsTitle: showsLabels))
                .disabled(!state.canChange)
                .help(L("Show Likely Relationships"))
                .accessibilityLabel(L("Show Likely Relationships"))
                .accessibilityAddTraits(state.showsLikely ? .isSelected : [])
            if let schema {
                headerButton(L("New Table…"), "plus.rectangle", nil, showsLabels: showsLabels) { schema.perform(.newTable) }
                    .disabled(schema.refusal != nil)
                    .help(schema.refusal ?? L("New Table…"))
            }
            if state.isKept || schema != nil {
                let steps = schema?.steps ?? DiagramUndo(state: state, edits: nil)
                headerButton(L("Undo"), "arrow.uturn.backward", "⌘Z", showsLabels: showsLabels) { steps.undo() }.disabled(!steps.canUndo)
                headerButton(L("Redo"), "arrow.uturn.forward", "⇧⌘Z", showsLabels: showsLabels) { steps.redo() }.disabled(!steps.canRedo)
            }
            if !state.isKept, onKeep != nil {
                headerButton(L("Save Diagram…"), "square.and.arrow.down.on.square", nil, showsLabels: showsLabels) { startNaming() }
                    .disabled(!state.canKeep)
            }
            Spacer()
        }
        .padding(.horizontal, 6)
        .frame(height: 24)
        .background(.bar)
    }

    /// Nothing on the canvas says that a decision has lost its effect.
    private func unsettledNotice(_ unsettled: [RelationshipDecisions.Unsettled], _ relationships: DiagramRelationships) -> some View {
        noticeRow(L("Decisions about relationships that do not count now") + ": \(unsettled.count)", isWarning: true) {
            Button(L("Show")) { showsUnsettled = true }
                .popover(isPresented: $showsUnsettled, arrowEdge: .bottom) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
                            ForEach(FindingsModel.Decided.all(unsettled)) {
                                DecidedRelationshipRow(decided: $0, known: state.reading?.decided?.decisions, editor: relationships.editor)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                    }
                    .frame(width: 440)
                    .frame(maxHeight: 360)
                }
        }
    }

    private func startNaming() {
        newName = state.name
        isNaming = true
    }

    private func headerButton(_ title: String, _ image: String, _ keys: String?, showsLabels: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: image) }
            .buttonStyle(IconButtonStyle(showsLabel: showsLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showsLabels))
            .help(Text(verbatim: [title, keys].compactMap(\.self).joined(separator: "  ")))
    }

    private func noticeRow(_ text: String, interruption: DiagramReading.Interruption?, hiddenLikely: Int = 0) -> some View {
        noticeRow(text, isWarning: interruption != nil && interruption != .stopped) {
            if interruption != nil {
                Button(L("Try Again")) { state.tryAgain() }
                    .disabled(state.isReading)
            }
            if hiddenLikely > 0 { Button(L("Show Hidden")) { state.showHiddenLikely() }.disabled(!state.canChange) }
        }
    }

    private func noticeRow(_ text: String, isWarning: Bool, @ViewBuilder buttons: () -> some View) -> some View {
        TabNotice(
            text, symbol: isWarning ? "exclamationmark.triangle.fill" : "info.circle", color: isWarning ? .orange : .secondary, buttons: buttons
        )
    }

    // MARK: Status

    private var statusBar: some View {
        HStack(spacing: 12) {
            WindowEnvironmentBadge()
            if let message = state.message ?? state.exporter.file.map({ L("Saving \($0)…") }) {
                // All of it, in a narrow pane too: nothing else says what a
                // copied text lacks.
                Text(verbatim: message)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                facts
            }
            if schema?.refusal == ReadOnlyText.reason { ReadOnlyBadge().accessibilityHint(ReadOnlyText.reason) }
            Spacer(minLength: 0)
            legendButton
            Button { showsOverview.toggle() } label: { Image(systemName: showsOverview ? "map.fill" : "map") }
                .buttonStyle(.plain)
                .help(showsOverview ? L("Hide Overview") : L("Show Overview"))
                .accessibilityHidden(true)
                .disabled(controls.isSmall)
                .layoutPriority(2)
            zoomButtons
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.bar)
    }

    @ViewBuilder
    private var facts: some View {
        Text(verbatim: state.database)
            .truncationMode(.middle)
            .help(state.database)
        if state.showsProgress, let progress = state.loader.progress {
            ProgressView().controlSize(.small)
            Text(verbatim: DiagramText.progress(progress, of: state.subject.name))
                .monospacedDigit()
            Button { state.loader.stop() } label: { Image(systemName: "stop.fill") }
                .buttonStyle(.plain)
                .help(L("Stop"))
                .accessibilityLabel(L("Stop"))
        } else if let reading = state.reading {
            if reading.interruption == nil || !reading.model.tables.isEmpty {
                Text(verbatim: DiagramText.tableCount(of: reading))
                    .layoutPriority(1)
            }
            Text(verbatim: DiagramText.readAt(reading.readAt, isConnectionLost: isConnectionLost))
                .foregroundStyle(.secondary)
                .layoutPriority(1)
            if let limit = DiagramText.limit(of: reading, on: state.driver) {
                Label(limit.label, systemImage: "info.circle")
                    .foregroundStyle(.secondary)
                    .help(limit.explanation)
                    .accessibilityHint(limit.explanation)
            }
        }
    }

    private var legendButton: some View {
        Button { showsLegend = true } label: { Image(systemName: "questionmark.circle") }
            .buttonStyle(.plain)
            .help(L("Legend"))
            .accessibilityLabel(L("Legend"))
            .popover(isPresented: $showsLegend, arrowEdge: .top) { DiagramLegend() }
            .layoutPriority(2)
    }

    private var zoomButtons: some View {
        HStack(spacing: 6) {
            zoomButton(L("Zoom Out"), "minus.magnifyingglass", "⌘−") { $0.zoomOut() }
            Button { controls.view?.zoomToActualSize() } label: {
                DiagramZoomText(controls: controls)
            }
            .buttonStyle(.plain)
            .help(Text(L("Actual Size")) + Text(verbatim: "  ⌘0"))
            zoomButton(L("Zoom In"), "plus.magnifyingglass", "⌘+") { $0.zoomIn() }
            zoomButton(L("Zoom to Fit"), "arrow.up.left.and.down.right.magnifyingglass", "⌘9") { $0.zoomToFit() }
        }
        .disabled(state.drawing?.cards.isEmpty != false)
        .fixedSize()
        .layoutPriority(2)
    }

    private func zoomButton(
        _ title: String, _ image: String, _ keys: String, action: @escaping (DiagramScrollView) -> Void
    ) -> some View {
        Button {
            if let view = controls.view { action(view) }
        } label: {
            Image(systemName: image)
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: title + "  " + keys))
        .accessibilityLabel(title)
    }
}

/// The only part of the tab that is drawn again with every step of a zoom. The
/// whole of it has the names of all tables to search.
private struct DiagramZoomText: View {
    let controls: DiagramCanvasControls

    var body: some View {
        Text(verbatim: "\(Int((controls.zoom * 100).rounded()))%")
            .monospacedDigit()
            .frame(minWidth: 34)
    }
}
