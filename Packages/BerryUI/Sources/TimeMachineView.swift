import BerryDriverKit
import BerryGraph
import BerryStore
import SwiftUI

/// Time Machine, the schema history: the recorded changes of the stored schema on the left,
/// and what the selected one did on the right, grouped by table or view, with
/// the old and the new value of everything that changed. Presentation only:
/// `SchemaHistoryModel` reads through the view model, in tasks, a page at a
/// time, never in `body`.
struct TimeMachineView: View {
    /// The stored schema; the marks load again when its revision moves.
    let schema: StoredSchemaPanel
    /// The change to open at, when the history was opened for one.
    let start: WorkspaceViewModel.TimelineStart?
    /// The one table or view whose changes are shown, or nil for all.
    @Binding var object: SchemaObjectKey?
    /// The action that opens an object in the sidebar, or nil when the
    /// object list of the connection does not hold it.
    let reveal: (SchemaObjectKey) -> (() -> Void)?
    /// The tables and views to choose from.
    let recorded: SchemaHistoryModel.ReadRecorded
    /// Moves when the query history is cleared.
    let historyClears: Int
    let showStatement: (UUID) -> Void
    /// The change of one table a link of an answer leads to, and whom to tell
    /// whether it is there.
    let target: ScreenTarget?
    let onArrive: (Bool) -> Void
    /// When the schema differed from its baseline.
    let drifts: [SchemaDriftRecord]
    let unchecked: SchemaBaseline.Unchecked?
    let openBaseline: (() -> Void)?
    let onClose: () -> Void

    /// Nil where no version can be named.
    @State private var points: SchemaPointsModel?
    @State private var model: SchemaHistoryModel
    @State private var isChoosing = false

    init(
        schema: StoredSchemaPanel, start: WorkspaceViewModel.TimelineStart? = nil, object: Binding<SchemaObjectKey?> = .constant(nil),
        marks: @escaping SchemaHistoryModel.ReadMarks,
        entries: @escaping SchemaHistoryModel.ReadEntries,
        reveal: @escaping (SchemaObjectKey) -> (() -> Void)?,
        recorded: @escaping SchemaHistoryModel.ReadRecorded = { [] },
        origins: @escaping SchemaHistoryModel.ReadOrigins = { _, _ in nil }, historyClears: Int = 0,
        showStatement: @escaping (UUID) -> Void = { _ in },
        onShow: @escaping @MainActor (ToolScreens.SchemaHistory) -> Void = { _ in },
        target: ScreenTarget? = nil, onArrive: @escaping (Bool) -> Void = { _ in },
        drifts: [SchemaDriftRecord] = [], unchecked: SchemaBaseline.Unchecked? = nil, openBaseline: (() -> Void)? = nil,
        points: SchemaPointsModel.Work? = nil,
        onClose: @escaping () -> Void
    ) {
        self.schema = schema
        self.start = start
        _object = object
        self.reveal = reveal
        self.recorded = recorded
        self.historyClears = historyClears
        self.showStatement = showStatement
        self.target = target
        self.onArrive = onArrive
        self.drifts = drifts
        self.unchecked = unchecked
        self.openBaseline = openBaseline
        self.onClose = onClose
        _points = State(initialValue: points.map { SchemaPointsModel(work: $0) })
        _model = State(initialValue: SchemaHistoryModel(
            startID: start?.changeID, object: object.wrappedValue, marks: marks, entries: entries, recorded: recorded,
            origins: origins, onShow: onShow
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WrappingBar(spacing: BerryTheme.Space.sm) {
                HStack {
                    Text(L("Time Machine")).font(.headline).fixedSize()
                    filter.padding(.leading, BerryTheme.Space.sm)
                }
                if let points { SchemaPointsMenu(model: points) }
                if let openBaseline { Button(L("Schema Baseline…")) { openBaseline() } }
                AskButton(screen: .schemaHistory, isEmpty: model.shown.marks.isEmpty)
                Button(L("Close")) { onClose() }
            }
            .padding()
            Divider()
            if case .loaded(let marks) = model.marks {
                StoredSchemaFrame(panel: schema, isEmpty: marks.isEmpty) { content }
            } else {
                content
            }
        }
        .task(id: schema.status.revision) { await model.loadMarks() }
        .task(id: schema.status.revision) { await points?.load() }
        .sheet(item: Binding(get: { points?.screen }, set: { if $0 == nil { points?.close() } })) { screen in
            if let points { SchemaPointsSheet(model: points, screen: screen) }
        }
        .onChange(of: start) { _, start in model.open(at: start?.changeID) }
        .onChange(of: historyClears) { Task { await model.loadOrigins() } }
        .onChange(of: object) { _, object in model.show(only: object) }
        .onChange(of: target, initial: true) { goToTarget() }
        .onChange(of: model.isLoaded) { goToTarget() }
        .onChange(of: model.shown.object) { goToTarget() }
    }

    /// Shows the changes of the table and selects the one the answer is
    /// about, once they are read.
    private func goToTarget() {
        guard case .change(let mark, let table)? = target?.item else { return }
        // The screen itself says when it could not read them.
        if case .failed = model.marks { return onArrive(true) }
        guard object == table else {
            object = table
            return
        }
        guard model.isLoaded == true, model.shown.object == table else { return }
        let isThere = model.shown.marks.contains { $0.id == mark }
        if isThere { model.selectedID = mark }
        onArrive(isThere)
    }

    /// Says which changes are shown, and chooses others.
    private var filter: some View {
        HStack(spacing: BerryTheme.Space.xs) {
            Button { isChoosing = true } label: {
                Label(
                    object?.qualifiedName ?? L("All Tables and Views"),
                    systemImage: object == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill"
                )
                .lineLimit(1)
                .truncationMode(.middle)
            }
            .help(L("Show the changes of one table or view"))
            .popover(isPresented: $isChoosing, arrowEdge: .bottom) {
                SchemaObjectPicker(load: recorded) { chosen in
                    if let chosen { object = chosen }
                    isChoosing = false
                }
            }
            if object != nil {
                Button { object = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.borderless)
                    .help(L("Show All Changes"))
                    .accessibilityLabel(L("Show All Changes"))
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.marks {
        case .loading:
            ProgressView(L("Reading the recorded changes…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .failed(reason):
            ContentUnavailableView {
                Label(L("The recorded changes could not be read"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(reason)
            } actions: {
                Button(L("Try Again")) { Task { await model.loadMarks() } }
            }
            .scrollsWhereLow()
        case let .loaded(marks) where marks.isEmpty:
            ContentUnavailableView(
                L("No recorded changes yet"),
                systemImage: "clock.arrow.circlepath",
                description: Text(SchemaChangeText.emptyHistory)
            )
            .scrollsWhereLow()
        case let .loaded(marks) where model.shown.marks.isEmpty:
            let name = model.shown.object?.qualifiedName ?? ""
            ContentUnavailableView {
                Label(
                    model.shown.isRecorded ? L("No recorded changes of \(name)") : L("\(name) is not recorded"),
                    systemImage: "line.3.horizontal.decrease.circle"
                )
            } description: {
                if !model.shown.isRecorded {
                    Text(L("The history of this connection does not hold it. “Schemas to Index…” in the context menu of the connection sets which schemas are recorded."))
                } else if let oldest = marks.last {
                    let start = oldest.at.formatted(date: .long, time: .shortened)
                    Text(L("The history of this connection starts on \(start).") + " " + Self.oldChanges)
                }
            } actions: {
                Button(L("Show All Changes")) { object = nil }
            }
            .scrollsWhereLow()
        case let .loaded(marks):
            HStack(spacing: 0) {
                markPicker(marks)
                Divider()
                detail(marks)
            }
            .scrollsSideways(under: 560)
        }
    }

    /// Whether `mark` came with the sample database.
    private func isSample(_ mark: SchemaChangeRecord, among marks: [SchemaChangeRecord]) -> Bool {
        SampleDatabase.seededHistoryEnd(of: marks).map { mark.at < $0 } ?? false
    }

    private static var oldChanges: String { L("Details of old changes are not kept, so some can be missing here.") }

    /// For a history that is older than the reading of rules.
    private func rulesNote(_ marks: [SchemaChangeRecord]) -> String? {
        guard let from = schema.status.rulesFrom, let oldest = marks.last, oldest.at < from else { return nil }
        let date = from.formatted(date: .abbreviated, time: .shortened)
        return L("Changes of constraints, foreign key rules, index conditions and view queries are recorded from \(date).")
    }

    private func summary(of mark: SchemaChangeRecord, among marks: [SchemaChangeRecord]) -> String {
        if let object = model.shown.object { return SchemaChangeText.summary(of: mark, only: object) }
        let first = SchemaHistoryModel.firstRecord(in: marks)
        return SchemaChangeText.summary(of: mark, isFirstRecord: mark.id == first)
    }

    private func changeMark(
        _ mark: SchemaChangeRecord, among marks: [SchemaChangeRecord], named: [SchemaPoint]
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: BerryTheme.Space.xs) {
                Text(mark.at, format: .dateTime.year().month().day().hour().minute())
                    .font(.callout)
                if isSample(mark, among: marks) {
                    Text(L("Sample"))
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
            }
            Text(summary(of: mark, among: marks))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SchemaPointNames(points: named)
        }
        .accessibilityElement(children: .combine)
    }

    /// Nothing to select: what differs is on the screen of the baseline.
    private func driftMoment(_ moment: SchemaDriftMoment) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(SchemaBaselineText.moment(moment)).font(.caption).fixedSize(horizontal: false, vertical: true)
                Text(moment.at, format: .dateTime.year().month().day().hour().minute()).font(.caption2).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: SchemaBaselineText.symbol(moment)).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .selectionDisabled()
    }

    private func markPicker(_ marks: [SchemaChangeRecord]) -> some View {
        let named = SchemaPointsModel.points(points?.points ?? [], in: marks, checkedAt: schema.status.checkedAt)
        return List(selection: $model.selectedID) {
            // A drift and a named point are of the whole schema, not of one
            // table.
            let isWhole = model.shown.object == nil
            ForEach(SchemaTimelineRow.all(model.shown.marks, isWhole ? drifts : [], isWhole ? unchecked : nil)) { row in
                switch row {
                case let .mark(mark):
                    changeMark(mark, among: marks, named: isWhole ? named[mark.id ?? 0] ?? [] : []).tag(mark.id ?? 0)
                case let .drift(moment): driftMoment(moment)
                }
            }
        }
        .accessibilityLabel(L("Recorded schema changes"))
        .safeAreaInset(edge: .bottom) {
            let notes = [model.shown.object == nil ? nil : Self.oldChanges, rulesNote(marks)].compactMap { $0 }
            if !notes.isEmpty {
                note(notes.joined(separator: "\n\n")).padding(BerryTheme.Space.md).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.bar)
            }
        }
        .frame(minWidth: 200, idealWidth: 240, maxWidth: 280)
    }

    @ViewBuilder private func detail(_ marks: [SchemaChangeRecord]) -> some View {
        if let detail = model.detail, let mark = marks.first(where: { $0.id == detail.markID }) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: BerryTheme.Space.lg) {
                    if let points {
                        Button(L("Name This Version…")) { points.show(.new(.change(at: mark.at))) }
                            .help(L("Keeps the whole schema as it was after this change, to compare with it later"))
                    }
                    if isSample(mark, among: marks) {
                        note(L("Sample data: this change came with the sample database, to show what Time Machine records. Its details age out like those of any change; Reset Sample… records them again."))
                    }
                    if detail.isFirstRecord {
                        // What the first check found was there before it,
                        // so it is not listed as added.
                        note(SchemaChangeText.summary(of: mark, isFirstRecord: true))
                        note(L("Nothing earlier to compare against."))
                    }
                    if detail.origins == .notLogged {
                        note(L("Query logging is off for this connection, so it cannot be said which statement made a change."))
                    }
                    ForEach(detail.groups.groups) { group in
                        changeGroup(group, in: isSample(mark, among: marks) ? nil : detail)
                    }
                    if detail.isLoading {
                        HStack(spacing: BerryTheme.Space.sm) {
                            ProgressView().controlSize(.small)
                            note(detail.groups.isEmpty ? L("Reading the changes…") : L("Reading more changes…"))
                        }
                        .accessibilityElement(children: .combine)
                    } else if let failure = detail.failure {
                        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                            note(L("The changes could not be read: \(failure)"))
                            Button(L("Try Again")) { model.loadDetail() }
                        }
                    } else if detail.groups.isEmpty, !detail.isFirstRecord {
                        // The mark counted something, so it never reads as a
                        // change of nothing: its versions are gone.
                        note(L("The details of this change are no longer kept."))
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ContentUnavailableView(
                L("Select a change"),
                systemImage: "sidebar.left",
                description: Text(L("Pick a date to see what changed."))
            )
            .scrollsWhereLow()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func tint(_ kind: SchemaChangeKind?) -> Color {
        switch kind {
        case .added: .green
        case .removed: .red
        case .changed: .orange
        case nil: .secondary
        }
    }

    private func changeGroup(_ group: SchemaChangeGroup, in detail: SchemaHistoryModel.Detail?) -> some View {
        let open = reveal(group.id)
        return VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            HStack(alignment: .firstTextBaseline) {
                Label {
                    Text(group.id.qualifiedName).font(.subheadline.weight(.semibold)).textSelection(.enabled)
                    Text(SchemaChangeText.caption(of: group)).font(.caption).foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: SchemaChangeText.icon(of: group)).foregroundStyle(tint(group.change))
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                Spacer()
                if object == nil {
                    Button { object = group.id } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
                        .buttonStyle(.borderless)
                        .help(L("Show only the changes of \(group.id.qualifiedName)"))
                        .accessibilityLabel(L("Show only the changes of \(group.id.qualifiedName)"))
                }
                Button {
                    open?()
                } label: {
                    Label(L("Reveal"), systemImage: "arrow.right.circle")
                }
                .buttonStyle(.borderless)
                .font(.callout)
                .disabled(open == nil)
                .help(open == nil ? L("Not in the object list of this connection.") : L("Show in the sidebar"))
                .accessibilityLabel(L("Reveal \(group.id.qualifiedName)"))
            }
            ForEach(group.rows) { row in
                changeRow(row)
            }
            if let detail, case let .known(origins)? = detail.origins {
                ForEach(Array(detail.parts[group.id, default: []].enumerated()), id: \.offset) { _, part in
                    Divider()
                    SchemaChangeOriginView(part: part, after: origins.after, until: origins.until, show: showStatement)
                }
            }
        }
        .bentoCard()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func changeRow(_ row: SchemaChangeRow) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                if let name = SchemaChangeText.name(of: row) {
                    HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                        Text(name).font(.callout.monospaced()).textSelection(.enabled)
                        Text(SchemaChangeText.caption(of: row)).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text(SchemaChangeText.caption(of: row)).font(.callout)
                }
                if row.subject == .viewQuery, let query = row.attributes.first {
                    TextComparisonView(before: SchemaChangeText.value(query.before), after: SchemaChangeText.value(query.after)).equatable()
                        .padding(.top, 2)
                } else if !row.attributes.isEmpty {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: BerryTheme.Space.sm, verticalSpacing: 2) {
                        ForEach(Array(row.attributes.enumerated()), id: \.offset) { _, attribute in
                            GridRow {
                                Text(SchemaChangeText.name(of: attribute.name)).foregroundStyle(.secondary)
                                if row.kind == .changed || attribute.before != .none {
                                    Text(SchemaChangeText.before(attribute)).strikethrough().monospaced().textSelection(.enabled)
                                }
                                if row.kind == .changed {
                                    Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityLabel(L("changed to"))
                                }
                                if row.kind != .removed {
                                    Text(SchemaChangeText.after(attribute)).monospaced().textSelection(.enabled)
                                }
                            }
                        }
                    }
                    .font(.callout)
                    .padding(.top, 2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: SchemaChangeText.symbol(row.kind)).foregroundStyle(tint(row.kind))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SchemaChangeText.spoken(row))
    }
}

/// Finds one table or view by name among those of the history.
struct SchemaObjectPicker: View {
    let load: @MainActor () async throws -> [SchemaObjectKey]
    /// With nil when nothing was chosen.
    let onChoose: (SchemaObjectKey?) -> Void
    @State private var objects: Result<[SchemaObject], any Error>?

    var body: some View {
        Group {
            switch objects {
            case let .success(objects):
                QuickOpenView(
                    objects: objects, collections: [], prompt: L("Name of a table or view"), showsSchema: true,
                    onSelect: { if case let .object(object) = $0 { onChoose(SchemaObjectKey(object)) } }, onCancel: { onChoose(nil) }
                )
            case let .failure(error):
                Text(L("The recorded changes could not be read") + "\n" + error.localizedDescription).foregroundStyle(.secondary).padding()
            case nil:
                ProgressView().controlSize(.small).padding()
            }
        }
        .frame(width: 320)
        .task {
            do {
                objects = .success(try await load().map {
                    SchemaObject(kind: SchemaObjectKind(rawValue: $0.kind) ?? .table, name: $0.name, database: $0.database)
                })
            } catch {
                objects = .failure(error)
            }
        }
    }
}
