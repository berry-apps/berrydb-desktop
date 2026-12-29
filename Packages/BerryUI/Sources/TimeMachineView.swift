import BerryDriverKit
import BerryGraph
import BerryStore
import SwiftUI

/// Time Machine, the schema history: the recorded changes of the stored schema on the left,
/// and what the selected one did on the right, grouped by table or view, with
/// the old and the new value of everything that changed. Functions, procedures
/// and triggers follow, each with its text line by line. Presentation only:
/// `SchemaHistoryModel` reads through the view model, in tasks, a page at a
/// time, never in `body`.
struct TimeMachineView: View {
    /// The stored schema; the marks load again when its revision moves.
    let schema: StoredSchemaPanel
    /// The change to open at, when the history was opened for one.
    let start: WorkspaceViewModel.TimelineStart?
    /// The one table or view whose changes are shown, or nil for all.
    @Binding var object: SchemaObjectKey?
    /// The one function, procedure or trigger, where `object` is nil.
    @Binding var routine: RoutineID?
    /// The action that opens an object in the sidebar, or nil when the
    /// object list of the connection does not hold it.
    let reveal: (SchemaObjectKey) -> (() -> Void)?
    /// The tables and views to choose from.
    let recorded: SchemaHistoryModel.ReadRecorded
    let routines: RoutineHistory
    let openRoutine: (RoutineID) -> (() -> Void)?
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
        routine: Binding<RoutineID?> = .constant(nil), routines: RoutineHistory = RoutineHistory(),
        openRoutine: @escaping (RoutineID) -> (() -> Void)? = { _ in nil },
        onClose: @escaping () -> Void
    ) {
        self.schema = schema
        self.start = start
        _object = object
        _routine = routine
        self.routines = routines
        self.openRoutine = openRoutine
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
            origins: origins, routine: routine.wrappedValue, routines: routines, onShow: onShow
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
        .schemaPointsSheet(points)
        .onChange(of: start) { _, start in model.open(at: start?.changeID) }
        .onChange(of: routines.setting) { model.setting = routines.setting }
        .onChange(of: historyClears) { Task { await model.loadOrigins() } }
        .onChange(of: object) { model.show(only: object, routine: routine) }
        .onChange(of: routine) { model.show(only: object, routine: routine) }
        .onChange(of: target, initial: true) { goToTarget() }
        .onChange(of: model.isLoaded) { goToTarget() }
        .onChange(of: model.shown.object) { goToTarget() }
        .onChange(of: model.shown.routine) { goToTarget() }
    }

    /// Shows the changes of the table and selects the one the answer is
    /// about, once they are read.
    private func goToTarget() {
        guard case .change(let mark, let table)? = target?.item else { return }
        // The screen itself says when it could not read them.
        if case .failed = model.marks { return onArrive(true) }
        guard object == table, routine == nil else { return show(only: table) }
        guard model.isLoaded == true, model.shown.object == table, model.shown.routine == nil else { return }
        let isThere = model.shown.marks.contains { $0.id == mark }
        if isThere { model.selectedID = mark }
        onArrive(isThere)
    }

    private var isFiltered: Bool { object != nil || routine != nil }

    /// The changes of one of the two, or of all.
    private func show(only object: SchemaObjectKey?, routine: RoutineID? = nil) {
        self.object = object
        self.routine = routine
    }

    private static func name(_ object: SchemaObjectKey?, _ routine: RoutineID?) -> String? {
        object?.qualifiedName ?? routine.map { RoutineHistoryText.name($0) }
    }

    /// Says which changes are shown, and chooses others.
    private var filter: some View {
        HStack(spacing: BerryTheme.Space.xs) {
            Button { isChoosing = true } label: {
                Label(
                    Self.name(object, routine) ?? L("All Changes"),
                    systemImage: isFiltered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
                )
                .lineLimit(1)
                .truncationMode(.middle)
            }
            .help(L("Show the changes of one table, view, function, procedure or trigger"))
            .popover(isPresented: $isChoosing, arrowEdge: .bottom) {
                SchemaObjectPicker(load: recorded, routines: routines.recorded) { chosen in
                    switch chosen {
                    case .object(let object)?: show(only: object)
                    case .routine(let routine)?: show(only: nil, routine: routine)
                    case nil: break
                    }
                    isChoosing = false
                }
            }
            if isFiltered {
                Button { show(only: nil) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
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
            let name = Self.name(model.shown.object, model.shown.routine) ?? ""
            ContentUnavailableView {
                Label(
                    model.shown.isRecorded ? L("No recorded changes of \(name)") : L("\(name) is not recorded"),
                    systemImage: "line.3.horizontal.decrease.circle"
                )
            } description: {
                if !model.shown.isRecorded {
                    Text(L("The history of this connection does not hold it. “Schemas to Index…” in the context menu of the connection sets which schemas are recorded."))
                } else if model.shown.routine != nil {
                    Text([routinesOfOne, Self.oldChanges].joined(separator: " "))
                } else if let oldest = marks.last {
                    let start = oldest.at.formatted(date: .long, time: .shortened)
                    Text(L("The history of this connection starts on \(start).") + " " + Self.oldChanges)
                }
            } actions: {
                Button(L("Show All Changes")) { show(only: nil) }
            }
            .scrollsWhereLow()
        case let .loaded(marks):
            HStack(spacing: 0) {
                markPicker(marks)
                Divider()
                ScrollViewReader { detail(marks, $0) }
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

    private var routinesFrom: String? { schema.status.routinesFrom.map(RoutineHistoryText.recorded) }

    /// Below the history of one routine, and in its place when it is empty.
    private var routinesOfOne: String {
        [routinesFrom, RoutineHistoryText.limits(routines.setting, gap: model.unrecordedText)].compactMap { $0 }.joined(separator: " ")
    }

    /// For changes that are older than the first reading of the routines, which
    /// comes after the first check of the tables.
    private func routinesNote(_ marks: [SchemaChangeRecord]) -> String? {
        if model.shown.routine != nil { return routinesOfOne }
        guard model.shown.object == nil, let from = schema.status.routinesFrom else { return nil }
        let first = SchemaHistoryModel.firstRecord(in: marks)
        return marks.contains { $0.at < from && $0.id != first } ? routinesFrom : nil
    }

    private func summary(of mark: SchemaChangeRecord, among marks: [SchemaChangeRecord]) -> String {
        if model.shown.routine != nil { return RoutineHistoryText.summary(of: mark) }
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
            if mark.isAfterMove {
                Text(L("After a change to another database")).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
            let isWhole = model.shown.object == nil && model.shown.routine == nil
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
            let isWhole = model.shown.object == nil && model.shown.routine == nil
            let notes = [
                isWhole ? nil : Self.oldChanges, model.shown.routine == nil ? rulesNote(marks) : nil, routinesNote(marks),
            ].compactMap { $0 }
            if !notes.isEmpty {
                SchemaHistoryNote(notes.joined(separator: "\n\n")).padding(BerryTheme.Space.md).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.bar)
            }
        }
        .frame(minWidth: 200, idealWidth: 240, maxWidth: 280)
    }

    @ViewBuilder private func detail(_ marks: [SchemaChangeRecord], _ proxy: ScrollViewProxy) -> some View {
        if let detail = model.detail, let mark = marks.first(where: { $0.id == detail.markID }) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: BerryTheme.Space.lg) {
                    if let points {
                        Button(L("Name This Version…")) { points.show(.new(.change(at: mark.at))) }
                            .help(L("Keeps the tables and views as they were after this change, to compare with them later"))
                    }
                    if isSample(mark, among: marks) {
                        SchemaHistoryNote(L("Sample data: this change came with the sample database, to show what Time Machine records. Its details age out like those of any change; Reset Sample… records them again."))
                    }
                    if detail.isFirstRecord {
                        // What the first check found was there before it,
                        // so it is not listed as added.
                        SchemaHistoryNote(SchemaChangeText.summary(of: mark, isFirstRecord: true))
                        SchemaHistoryNote(L("Nothing earlier to compare against."))
                        if let routinesFrom { SchemaHistoryNote(routinesFrom) }
                    }
                    if mark.isAfterMove { SchemaHistoryNote(RoutineHistoryText.fromAnotherPlace) }
                    if detail.origins == .notLogged {
                        SchemaHistoryNote(L("Query logging is off for this connection, so it cannot be said which statement made a change."))
                    }
                    if detail.leadsToRoutines(of: mark) {
                        Button(SchemaChangeText.routines(of: mark)) { proxy.scrollTo(RoutinesPlace(), anchor: .top) }
                            .buttonStyle(.link)
                            .fixedSize(horizontal: false, vertical: true)
                            .disabled(!detail.hasRoutines(of: mark))
                    }
                    ForEach(detail.groups.groups) { group in
                        changeGroup(group, in: isSample(mark, among: marks) ? nil : detail)
                    }
                    if detail.hasRoutines(of: mark) { routineChanges(of: mark, detail) }
                    if detail.isLoading {
                        HStack(spacing: BerryTheme.Space.sm) {
                            ProgressView().controlSize(.small)
                            SchemaHistoryNote(detail.groups.isEmpty && detail.routines.isEmpty ? L("Reading the changes…") : L("Reading more changes…"))
                        }
                        .accessibilityElement(children: .combine)
                    } else if let failure = detail.failure {
                        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                            SchemaHistoryNote(L("The changes could not be read: \(failure)"))
                            Button(L("Try Again")) { model.loadDetail() }
                        }
                    } else if detail.groups.isEmpty, detail.routines.isEmpty, !detail.isFirstRecord {
                        // The mark counted something, so it never reads as a
                        // change of nothing: its versions are gone.
                        SchemaHistoryNote(L("The details of this change are no longer kept."))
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

    /// Each card is an item of the stack that holds this, so only those on the
    /// screen are made, also of thousands.
    @ViewBuilder private func routineChanges(of mark: SchemaChangeRecord, _ detail: SchemaHistoryModel.Detail) -> some View {
        if detail.routine == nil, !detail.groups.isEmpty || detail.isFirstRecord {
            Text(SchemaChangeText.routines(of: mark)).font(.headline).accessibilityAddTraits(.isHeader).id(RoutinesPlace())
        }
        ForEach(detail.routineNotes, id: \.self) { SchemaHistoryNote($0) }
        ForEach(detail.routines) { row in
            RoutineChangeCard(
                row: row, model: model, filter: isFiltered ? nil : { show(only: nil, routine: row.routine) }, reveal: openRoutine(row.routine)
            )
        }
        if detail.lacksRoutines(of: mark) { SchemaHistoryNote(Self.oldChanges) }
    }

    private func changeGroup(_ group: SchemaChangeGroup, in detail: SchemaHistoryModel.Detail?) -> some View {
        SchemaChangeCard(
            name: group.id.qualifiedName, caption: SchemaChangeText.caption(of: group), symbol: SchemaChangeText.icon(of: group),
            change: group.change, filter: isFiltered ? nil : { show(only: group.id) }, reveal: reveal(group.id)
        ) {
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
    }

    private func changeRow(_ row: SchemaChangeRow) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                if let name = SchemaChangeText.name(of: row) {
                    HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                        Text(databaseText: name).font(.callout.monospaced()).textSelection(.enabled)
                        Text(SchemaChangeText.caption(of: row)).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text(SchemaChangeText.caption(of: row)).font(.callout)
                }
                if row.subject == .viewQuery, let query = row.attributes.first {
                    TextComparisonView(before: SchemaChangeText.value(query.before), after: SchemaChangeText.value(query.after)).equatable()
                        .padding(.top, 2)
                } else if !row.attributes.isEmpty {
                    SchemaChangeAttributes(kind: row.kind, attributes: row.attributes).padding(.top, 2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: SchemaChangeText.symbol(row.kind)).foregroundStyle(SchemaChangeText.tint(row.kind))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SchemaChangeText.spoken(row))
    }
}

// MARK: - Parts

/// Where the functions, procedures and triggers of a change begin.
private struct RoutinesPlace: Hashable {}

struct SchemaHistoryNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension SchemaChangeText {
    static func tint(_ kind: SchemaChangeKind?) -> Color {
        switch kind {
        case .added: .green
        case .removed: .red
        case .changed: .orange
        case nil: .secondary
        }
    }
}

/// What a change did to one thing, below its name.
struct SchemaChangeCard<Content: View>: View {
    let name: String
    let caption: String
    let symbol: String
    let change: SchemaChangeKind?
    /// Shows only its changes. Nil when that is so already.
    let filter: (() -> Void)?
    /// Nil when the object list of the connection does not hold it.
    let reveal: (() -> Void)?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            HStack(alignment: .firstTextBaseline) {
                Label {
                    Text(databaseText: name).font(.subheadline.weight(.semibold)).textSelection(.enabled)
                    Text(caption).font(.caption).foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: symbol).foregroundStyle(SchemaChangeText.tint(change))
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                Spacer()
                if let filter {
                    Button(action: filter) { Image(systemName: "line.3.horizontal.decrease.circle") }
                        .buttonStyle(.borderless)
                        .help(L("Show only the changes of \(name)"))
                        .accessibilityLabel(L("Show only the changes of \(name)"))
                }
                Button {
                    reveal?()
                } label: {
                    Label(L("Reveal"), systemImage: "arrow.right.circle")
                }
                .buttonStyle(.borderless)
                .font(.callout)
                .disabled(reveal == nil)
                .help(reveal == nil ? L("Not in the object list of this connection.") : L("Show in the sidebar"))
                .accessibilityLabel(L("Reveal \(name)"))
            }
            content
        }
        .bentoCard()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The old and the new value of each attribute.
struct SchemaChangeAttributes: View {
    let kind: SchemaChangeKind
    let attributes: [SchemaChangeRow.Attribute]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: BerryTheme.Space.sm, verticalSpacing: 2) {
            ForEach(Array(attributes.enumerated()), id: \.offset) { _, attribute in
                GridRow {
                    Text(SchemaChangeText.name(of: attribute.name)).foregroundStyle(.secondary)
                    if kind == .changed || attribute.before != .none {
                        Text(databaseText: SchemaChangeText.before(attribute)).strikethrough().monospaced().textSelection(.enabled)
                    }
                    if kind == .changed {
                        Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityLabel(L("changed to"))
                    }
                    if kind != .removed {
                        Text(databaseText: SchemaChangeText.after(attribute)).monospaced().textSelection(.enabled)
                    }
                }
            }
        }
        .font(.callout)
    }
}

/// Finds one table, view, function, procedure or trigger by name among those
/// of the history. The tables and views come first.
struct SchemaObjectPicker: View {
    enum Choice: Equatable, Sendable {
        case object(SchemaObjectKey)
        case routine(RoutineID)
    }

    /// What the search lists, and what each of its rows stands for.
    struct Choices: Sendable {
        private(set) var objects: [SchemaObject] = []
        private var choices: [String: Choice] = [:]

        init(_ keys: [SchemaObjectKey], _ routines: [RoutineID]) {
            for key in keys {
                add(SchemaObject(kind: SchemaObjectKind(rawValue: key.kind) ?? .table, name: key.name, database: key.database), .object(key))
            }
            for id in routines {
                // Two tables can each have a trigger of one name.
                let name = id.table.map { "\(id.name) (\($0.name))" } ?? id.name
                let kind: SchemaObjectKind = switch id.kind {
                case .function, .aggregate: .function
                case .procedure: .procedure
                case .trigger: .trigger
                }
                add(SchemaObject(kind: kind, name: name, database: id.database), .routine(id))
            }
        }

        /// A row whose words another one has already says its kind as well,
        /// and then a number.
        private mutating func add(_ object: SchemaObject, _ choice: Choice) {
            var object = object
            if case .routine(let id) = choice {
                let name = "\(object.name) · \(RoutineWording.kind(id))"
                var number = 1
                while choices[object.id] != nil {
                    object = SchemaObject(kind: object.kind, name: number == 1 ? name : "\(name) \(number)", database: object.database)
                    number += 1
                }
            }
            guard choices[object.id] == nil else { return }
            choices[object.id] = choice
            objects.append(object)
        }

        subscript(_ object: SchemaObject) -> Choice? { choices[object.id] }
    }

    let load: @MainActor () async throws -> [SchemaObjectKey]
    var routines: RoutineHistory.ReadRecorded = { [] }
    /// With nil when nothing was chosen.
    let onChoose: (Choice?) -> Void
    @State private var choices: Result<Choices, any Error>?

    var body: some View {
        Group {
            switch choices {
            case let .success(choices):
                QuickOpenView(
                    objects: choices.objects, collections: [], prompt: L("Search by name"), showsSchema: true,
                    onSelect: { if case let .object(object) = $0 { onChoose(choices[object]) } }, onCancel: { onChoose(nil) }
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
                let objects = try await load(), routines = try await self.routines()
                choices = .success(try await offMainActor { Choices(objects, routines) })
            } catch {
                choices = .failure(error)
            }
        }
    }
}
