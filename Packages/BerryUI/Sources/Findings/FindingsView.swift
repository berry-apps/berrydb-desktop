import BerryGraph
import BerryStore
import SwiftUI

/// What was found in the database, by what it means for the work. Each finding
/// says how it is known and what to ask, and nothing is run from here: a
/// statement opens in a new editor tab.
struct FindingsView<Key: Equatable & Sendable>: View {
    @Bindable var model: FindingsModel
    let schema: StoredSchemaPanel
    /// On a production database, which is read only when a person asks.
    var production: ProductionOffer?
    /// Moves when `load` would give another report.
    let key: Key
    /// See `FindingsModel.load`.
    let load: (_ isWhole: Bool) async throws -> FindingsReport?
    let loadQueries: () async -> InsightsReport
    let onReveal: (SchemaObjectKey) -> Void
    /// See `FindingTableButtons`.
    var onRevealColumn: ((SchemaObjectKey, String) -> Void)?
    /// Hears of what the assistant is given, so that it can be read while the
    /// tab is not in sight.
    var onShow: (ToolScreens.Insights) -> Void = { _ in }
    let onOpenSQL: (String) -> Void
    var relationships = RelationshipRowsModel()
    var readRows: @MainActor (RelationshipPlace) async -> RelationshipRows? = { _ in nil }
    /// The insight of a recent query that is not to come again, and one that
    /// may all the same.
    let onDismissQuery: (String) -> Void
    let onBringBackQuery: (String) -> Void
    /// What a link of an answer leads to, and whom to tell whether it is there.
    var target: ScreenTarget?
    var onArrive: (Bool) -> Void = { _ in }
    let onClose: () -> Void

    /// What is read, and how often a person asked for it. A reading ends when
    /// this changes and when the screen goes, and with the connection.
    private struct Reading<Value: Equatable>: Equatable {
        let value: Value
        let tries: Int
    }

    /// A text of a person that goes once the question is answered.
    private enum Removal {
        case finding(FindingsReport.Item)
        case lost(SchemaAnnotation)
    }

    @State private var tries = 0
    @State private var refreshes = 0
    @State private var removal: Removal?
    @State private var isRemoving = false
    @FocusState private var isListFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            bar.padding()
            Divider()
            // Without a list there is no other place for what is typed.
            if model.report == nil { StrayAnswers(model: model).padding(.horizontal).padding(.vertical, BerryTheme.Space.sm) }
            if let production {
                ProductionCheckFrame(offer: production, schema: schema, checkedAt: model.report?.schemaReadAt) { content }
            } else {
                StoredSchemaFrame(panel: schema, isEmpty: model.hasLoaded && model.failure == nil && model.report?.isWithoutTables != false) { content }
            }
        }
        .task(id: Reading(value: key, tries: tries)) { await model.load(load) }
        .task(id: Reading(value: schema.status.revision, tries: refreshes)) { await model.loadQueries(loadQueries) }
        .onChange(of: model.forAssistant, initial: true) { _, shown in onShow(shown) }
        .onChange(of: target, initial: true) { goToTarget() }
        .onChange(of: model.isLoadingQueries) { goToTarget() }
        .onChange(of: model.isLoading) { goToTarget() }
    }

    /// In a narrow pane “Refresh” and “Ask…” are their symbols alone, or
    /// “Close” would take a line of its own.
    private var bar: some View {
        ViewThatFits(in: .horizontal) {
            controls(isNarrow: false)
            controls(isNarrow: true)
        }
    }

    private var refreshButton: some View {
        Button(L("Refresh"), systemImage: "arrow.clockwise", action: refresh)
            .fixedSize()
            .disabled(!canRefresh)
            .help(L("Read the schema and its statistics again"))
    }

    private func controls(isNarrow: Bool) -> some View {
        WrappingBar(spacing: BerryTheme.Space.sm) {
            HStack(spacing: BerryTheme.Space.sm) {
                Text(L("Database Insights")).font(.headline).accessibilityAddTraits(.isHeader)
                // It keeps its room: a bar that gets wider can change into the
                // narrow one, which closes Ask.
                ZStack { if model.isLoading || model.isLoadingQueries { ProgressView().controlSize(.small) } }.frame(width: 16, height: 16)
            }
            .fixedSize()
            Picker(L("Show"), selection: $model.filter) {
                ForEach(FindingsModel.Filter.allCases, id: \.self) { filter in
                    Text(FindingsText.title(filter, count: model.report == nil ? nil : model.counts[filter, default: 0])).tag(filter)
                }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(model.report == nil)
            if production == nil {
                if isNarrow { refreshButton.labelStyle(.iconOnly) } else { refreshButton }
            }
            // About what is open, whatever the filter shows: the first line of
            // Ask says so, and its shortcut works with each filter too.
            AskButton(screen: .insights, isEmpty: model.forAssistant.isEmpty, showsTitle: !isNarrow)
            Button(L("Close"), action: onClose).fixedSize()
        }
    }

    // MARK: Reading

    /// Not where the schema cannot be read, or is being read.
    private var canRefresh: Bool {
        guard schema.status.hasCopy, !model.isLoading else { return false }
        return switch schema.status.situation {
        case .current, .stopped, .tooManyTables: true
        case .neverRead, .reading, .production, .unsaved, .otherDatabase, .notCovered, .notConnected: false
        }
    }

    private func refresh() {
        schema.perform(.read)
        refreshes += 1
    }

    /// Selects what a link leads to once the list is there.
    private func goToTarget() {
        switch target?.item {
        case .finding(let id)?:
            guard model.hasLoaded, !model.isLoading else { return }
            onArrive(model.show(finding: id))
        case .query(let place)?:
            guard model.queries != nil, !model.isLoadingQueries else { return }
            onArrive(model.show(query: place))
        case .table?, .change?, .step?, .session?, nil: return
        }
    }

    // MARK: The list

    @ViewBuilder private var content: some View {
        if let report = model.report {
            VStack(spacing: 0) {
                if let failure = model.failure {
                    TabNotice(L("The findings could not be read again. \(failure)"), symbol: "exclamationmark.triangle") { tryAgain }
                }
                AnswerNotices(editor: model.answers)
                HiddenQueryNotice(model: model, onBringBack: onBringBackQuery)
                if model.canSearch {
                    FilterField(prompt: L("Filter by schema or table"), text: $model.search)
                        .padding(.horizontal)
                        .padding(.vertical, BerryTheme.Space.sm)
                    Divider()
                }
                list(report)
            }
        } else if let failure = model.failure {
            ContentUnavailableView {
                Label(L("The findings could not be read"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(databaseText: failure)
            } actions: {
                tryAgain
            }
            .scrollsWhereLow()
        } else if model.hasLoaded, production?.check.hasResult != true {
            let status = schema.status
            ContentUnavailableView(
                L("Nothing was checked"), systemImage: status.symbol,
                description: Text(status.situation == .current ? L("BerryDB has no checks for this kind of database.") : status.explanation)
            )
            .scrollsWhereLow()
        } else {
            LateProgress(text: L("Checking…"))
        }
    }

    private var tryAgain: some View { Button(L("Try Again")) { tries += 1 } }

    private func list(_ report: FindingsReport) -> some View {
        ScrollViewReader { proxy in
            List(selection: $model.selection) {
                overview(report)
                if let failure = report.statisticsFailure { AnnotationCaption(FindingsText.failure(failure)).selectionDisabled() }
                StrayAnswers(model: model).selectionDisabled()
                if model.filter == .noLongerFound {
                    if !model.lost.isEmpty { AnnotationCaption(L("Answers to what the checks no longer find")).selectionDisabled() }
                    ForEach(model.lost) { lost in
                        LostAnswerRow(entry: lost.entry, candidate: lost.candidate, editor: model.answers) { ask(.lost(lost.entry)) }
                    }
                } else {
                    if model.filter == .open { decided(in: report) }
                    findings(report)
                    if model.filter != .open { decided(in: report) }
                }
                if isEmpty { nothing(in: report) }
                if model.filter == .open { rowsToCheck(report) }
                if model.filter == .open, !model.isSearching {
                    waiting(report)
                    queries
                    TableSizesSection(report: report, model: model, onReveal: onReveal)
                }
            }
            .listStyle(.inset)
            .accessibilityLabel(L("Findings"))
            .focused($isListFocused)
            // The keys of the list do not go on to the buttons in a row, so
            // the menu of the selected row has them all.
            .contextMenu(forSelectionType: FindingsModel.RowID.self) { rows in
                if let row = rows.first { menu(of: row) }
            }
            .confirmsDeletingTexts(removalQuestion, isPresented: $isRemoving) { remove() }
            // The field takes the keyboard with it when it goes.
            .onChange(of: model.answers.timesDone) { isListFocused = true }
            .onKeyPress(.return) {
                guard !isTyping, let row = model.selection, !hasPanel(row) else { return .ignored }
                guard let table = model.table(of: row) else { return model.activate(row) ? .handled : .ignored }
                onReveal(table)
                return .handled
            }
            .onKeyPress(.rightArrow) { open(true) }
            .onKeyPress(.leftArrow) { open(false) }
            .onChange(of: inSight, initial: true) { old, inSight in
                // The heading of an open row can be above what is on the screen.
                // Scrolling back to it would take the panel out of sight.
                guard let row = inSight.row, !hasPanel(row) || inSight.hasField else { return }
                // A field that went leaves the list where it is.
                if old.row == row, old.hasField, !inSight.hasField { return }
                // A line that opened just now is not in the list yet. The field
                // in it is made, and gets the keyboard, once it is in sight.
                Task {
                    // The panel can have opened by now.
                    if hasPanel(row) {
                        if inSight.hasField { proxy.scrollTo(FindingsLine.ID(row: row, isDetail: true)) }
                        return
                    }
                    if isLine(row) { proxy.scrollTo(FindingsLine.ID(row: row, isDetail: false)) } else { proxy.scrollTo(row) }
                    if inSight.isOpen { proxy.scrollTo(FindingsLine.ID(row: row, isDetail: true)) }
                }
            }
            .background(ListScrollObserver { model.hasScrolled = true })
            // A click in the text of a row does not select it. With another row
            // selected, a key that is pressed in the panel would act on that.
            .onChange(of: relationships.open?.place) { selectPanelRow() }
            // The panel can move to another row about the same relationship.
            .onChange(of: relationships.open?.row) { selectPanelRow() }
        }
    }

    /// What the list scrolls to when it changes.
    private struct InSight: Equatable {
        let row: FindingsModel.RowID?
        /// Whether the line below the row is to be seen too.
        let isOpen: Bool
        /// The field makes the line higher.
        let hasField: Bool
        let timesAskedFor: Int
        /// A row that is in sight already stays where it is.
        let timesPushed: Int
    }

    private var inSight: InSight {
        let row = model.selection
        return InSight(
            row: row, isOpen: row.map { model.isOpen($0) || model.answers.draftRow == $0 } ?? false,
            hasField: row != nil && model.answers.draftRow == row, timesAskedFor: model.answers.timesAskedFor, timesPushed: model.timesPushed
        )
    }

    /// Whether the row is one of `FindingsLine`.
    private func isLine(_ row: FindingsModel.RowID) -> Bool {
        switch row {
        case .check, .finding, .rest, .toCheck, .allToCheck: true
        case .unchecked, .notForEngine, .lost, .queries, .query, .sized, .unreadTables, .unread, .allUnread: false
        }
    }

    @ViewBuilder private func menu(of row: FindingsModel.RowID) -> some View {
        switch row {
        case .check(let check):
            if let heading = model.heading(for: check) { SetAllAsideButton(heading: heading, model: model) }
        case .finding(let id):
            if let item = model.item(id) {
                if let subject = RelationshipSubject(item.finding) {
                    RelationshipDecisionButtons(
                        subject: subject, known: model.report?.relationships?.decisions, editor: model.answers,
                        showReplaced: model.isOpen(row) ? nil : { model.click(row) }
                    )
                }
                FindingActions(item: item, model: model, onRemove: { ask(.finding(item)) }, isMenu: true)
                Divider()
                FindingTableButtons(item: item, onReveal: onReveal, onRevealColumn: onRevealColumn, onOpenSQL: onOpenSQL)
            }
        case .lost:
            if let lost = model.lost.first(where: { $0.id == row }) {
                LostAnswerButtons(entry: lost.entry, candidate: lost.candidate, editor: model.answers) { ask(.lost(lost.entry)) }
            } else if let decided = model.decided.first(where: { $0.id == row }) {
                DecidedRelationshipMenu(decided: decided, known: model.report?.relationships?.decisions, editor: model.answers)
            }
        case .query(let place):
            if let insight = model.queries?.insights.first(where: { $0.place == place }) {
                RecentQueryButtons(insight: insight, onReveal: onReveal) { hide(insight) }
            }
        case .sized, .unread:
            if let table = model.table(of: row) { Button(L("Open Table")) { onReveal(table) } }
        case .toCheck:
            if case .toCheck(let item)? = model.toCheck.first(where: { $0.id == row }) {
                RelationshipTableButton(subject: item.subject, onReveal: onReveal, onRevealColumn: onRevealColumn)
            }
        case .unchecked, .notForEngine, .rest, .queries, .unreadTables, .allUnread, .allToCheck:
            EmptyView()
        }
    }

    private func hide(_ insight: Insight) {
        onDismissQuery(insight.id)
        model.dismissQuery(insight.id)
    }

    private func ask(_ removal: Removal) {
        self.removal = removal
        isRemoving = true
    }

    private var removalQuestion: String {
        switch removal {
        case .finding(let item)?: FindingsText.removal(item)
        case .lost(let entry)?: L("Delete the answer about “\(AnnotationScreenText.place(entry.place))”?")
        case nil: ""
        }
    }

    private func remove() {
        switch removal {
        case .finding(let item)?: model.answers.reopen(item)
        case .lost(let entry)?: model.answers.delete(entry)
        case nil: break
        }
    }

    private func open(_ isOpen: Bool) -> KeyPress.Result {
        guard !isTyping, let row = model.selection, !hasPanel(row) else { return .ignored }
        if !isOpen, !model.isOpen(row), let heading = model.heading(of: row) {
            model.selection = heading
            return .handled
        }
        guard model.isOpen(row) != isOpen else { return .ignored }
        switch row {
        case .unchecked, .notForEngine, .check, .finding, .queries, .unreadTables, .toCheck: model.setOpen(row, isOpen)
        case .rest, .lost, .query, .sized, .unread, .allUnread, .allToCheck: return .ignored
        }
        return .handled
    }

    /// The keys of the list are those of a text field too.
    private var isTyping: Bool { NSApp.keyWindow?.firstResponder is NSText }

    /// They are those of a panel in the row too, where they would close the
    /// row and end the check with it.
    private func hasPanel(_ row: FindingsModel.RowID) -> Bool { panelRow == row }

    /// The row in which a check of the rows is open.
    private var panelRow: FindingsModel.RowID? { relationships.open.flatMap { model.openRow(of: $0.place, in: $0.row) } }

    private func selectPanelRow() {
        if let panelRow { model.selection = panelRow }
    }

    private var isEmpty: Bool {
        switch model.filter {
        case .noLongerFound: model.lost.isEmpty
        // What does not count is no finding, so that there is none is still
        // said.
        case .open: model.sections.isEmpty && !(model.isSearching && !model.toCheck.isEmpty)
        case .answered, .setAside: model.sections.isEmpty && model.decided.isEmpty
        }
    }

    /// What does not count any more comes before the findings, since nothing
    /// else says that it has lost its effect.
    @ViewBuilder private func decided(in report: FindingsReport) -> some View {
        if !model.decided.isEmpty {
            Section {
                ForEach(model.decided) { DecidedRelationshipRow(decided: $0, known: report.relationships?.decisions, editor: model.answers) }
            } header: {
                Text(model.filter == .open ? L("Decisions about relationships that do not count now") : L("Decisions about relationships"))
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }

    @ViewBuilder private func nothing(in report: FindingsReport) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(model.isSearching ? L("Nothing to show with this search and filter.") : FindingsText.nothing(model.filter, in: report))
                .fixedSize(horizontal: false, vertical: true)
            if report.decided > 0, model.filter == .open, !model.isSearching { AnnotationCaption(RelationshipText.decided(report.decided)) }
            if report.items.isEmpty, model.filter == .open {
                ForEach(report.ran, id: \.self) { AnnotationCaption(FindingWords.name($0)) }
            }
        }
        .selectionDisabled()
    }

    // MARK: What was looked at

    @ViewBuilder private func overview(_ report: FindingsReport) -> some View {
        let coverage = report.coverage
        let lines = [FindingsText.statistics(report)].compactMap(\.self) + FindingWords.coverage(coverage, saysWhole: false)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 1) { ForEach(lines, id: \.self) { AnnotationCaption($0) } }.selectionDisabled()
        }
        if !coverage.unchecked.isEmpty {
            checks(.unchecked, title: FindingWords.unchecked(coverage)) { ForEach(coverage.unchecked) { gaps(of: $0) } }
        }
        if !coverage.notForEngine.isEmpty {
            checks(.notForEngine, title: FindingWords.notForEngine(coverage.notForEngine.count)) {
                ForEach(coverage.notForEngine, id: \.self) { AnnotationCaption(FindingWords.name($0)) }
            }
        }
    }

    private func checks(_ row: FindingsModel.RowID, title: String, @ViewBuilder _ names: () -> some View) -> some View {
        let isOpen = model.isOpen(row)
        return Group {
            FindingDisclosure(title: title, isOpen: isOpen) { model.click(row) }
                .listRowSeparator(isOpen ? .hidden : .automatic, edges: .bottom)
                .id(row)
                .tag(row)
            if isOpen {
                VStack(alignment: .leading, spacing: BerryTheme.Space.sm) { names() }
                    .padding(.leading, BerryTheme.Space.lg)
                    .id(FindingsLine.ID(row: row, isDetail: true))
                    .selectionDisabled()
            }
        }
        .font(.callout)
    }

    private func gaps(of unchecked: FindingsReport.Unchecked) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: FindingWords.name(unchecked.check)).fixedSize(horizontal: false, vertical: true)
            ForEach(unchecked.gaps, id: \.reason) { AnnotationCaption(FindingWords.notChecked($0)) }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Findings

    @ViewBuilder private func findings(_ report: FindingsReport) -> some View {
        // That nothing can stop work, or that nobody looked, is an answer too.
        let isAll = model.filter == .open && !model.isSearching, isUrgent = model.sections.first?.group == .stopsWork
        let urgent = isAll ? FindingsText.urgent(report, isFound: isUrgent) : nil
        if !isUrgent, let urgent {
            Section {
                note(urgent, in: report, isFound: false)
            } header: {
                Text(verbatim: FindingsText.title(.stopsWork)).accessibilityAddTraits(.isHeader)
            }
        }
        ForEach(model.sections) { section in
            Section {
                ForEach(lines(of: section.rows)) { line($0) }
                if section.group == .stopsWork, let urgent { note(urgent, in: report, isFound: true) }
            } header: {
                HStack(spacing: BerryTheme.Space.xs) {
                    if section.group == .stopsWork { Image(systemName: "exclamationmark.triangle").accessibilityHidden(true) }
                    Text(verbatim: FindingsText.title(section.group))
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
        }
    }

    private func note(_ text: String, in report: FindingsReport, isFound: Bool) -> some View {
        AnnotationLine(text, font: .callout) {
            if !isFound {
                if FindingsText.urgentCount(report, .setAside) > 0 { Button(L("Show Set Aside")) { model.filter = .setAside } }
                if FindingsText.urgentCount(report, .answered) > 0 { Button(L("Show Answered")) { model.filter = .answered } }
            }
            if FindingsText.isPartOfUrgentLeft(report), !model.isOpen(.unchecked) { Button(L("Show What Was Not Checked")) { model.showUnchecked() } }
        }
        .selectionDisabled()
    }

    private func lines(of rows: [FindingsModel.Row]) -> [FindingsLine] {
        rows.flatMap { row in
            let hasDetail = switch row {
            case .heading(let heading): model.answers.draftRow == row.id || heading.withoutText.count > 1
            case .finding, .toCheck: model.isOpen(row.id)
            case .rest, .allToCheck: false
            }
            return [FindingsLine(row: row, hasDetail: hasDetail)] + (hasDetail ? [FindingsLine(row: row, isDetail: true)] : [])
        }
    }

    @ViewBuilder private func line(_ line: FindingsLine) -> some View {
        if line.isDetail {
            // It belongs to the row above it, for a click and for the menu.
            detail(of: line.row)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { model.selection = line.row.id })
                .contextMenu { menu(of: line.row.id) }
                .selectionDisabled()
        } else {
            row(line.row)
                .listRowSeparator(line.hasDetail ? .hidden : .automatic, edges: .bottom)
                .tag(line.row.id)
        }
    }

    @ViewBuilder private func row(_ row: FindingsModel.Row) -> some View {
        switch row {
        case .heading(let heading):
            FindingDisclosure(title: FindingsText.heading(heading), isOpen: model.isOpen(row.id)) { model.click(row.id) }
        case .finding(let item, let isAlone):
            FindingRow(
                item: item, schema: model.hasSeveralSchemas ? item.finding.table.database : nil, isOpen: model.isOpen(row.id),
                toggle: { model.click(row.id) }
            )
            .padding(.leading, isAlone ? 0 : BerryTheme.Space.lg)
        case .rest(_, let count):
            Button(L("Show All \(count)")) { model.click(row.id) }.buttonStyle(.link).padding(.leading, BerryTheme.Space.lg)
        case .toCheck(let item):
            RelationshipToCheckRow(item: item, checks: relationships.known, isOpen: model.isOpen(row.id)) { model.click(row.id) }
        case .allToCheck(let count):
            Button(L("Show All \(count)")) { model.click(row.id) }.buttonStyle(.link)
        }
    }

    @ViewBuilder private func detail(of row: FindingsModel.Row) -> some View {
        switch row {
        case .heading(let heading):
            VStack(alignment: .leading, spacing: BerryTheme.Space.sm) { SetAllAsideView(heading: heading, model: model) }
                .font(.callout)
                .padding(.leading, BerryTheme.Space.lg)
        case .finding(let item, let isAlone):
            FindingDetail(
                item: item, model: model, relationships: relationships, readRows: readRows, onReveal: onReveal,
                onRevealColumn: onRevealColumn, onOpenSQL: onOpenSQL, onRemove: { ask(.finding(item)) }
            )
                .padding(.leading, isAlone ? 0 : BerryTheme.Space.lg)
        case .toCheck(let item):
            RelationshipToCheckDetail(
                item: item, model: model, relationships: relationships, readRows: readRows, onReveal: onReveal, onRevealColumn: onRevealColumn
            )
        case .rest, .allToCheck: EmptyView()
        }
    }

    /// Nothing is read for it: each row has the way to a reading of its own.
    @ViewBuilder private func rowsToCheck(_ report: FindingsReport) -> some View {
        if !model.toCheck.isEmpty {
            Section {
                VStack(alignment: .leading, spacing: 1) {
                    // It is of all of them, and not of what a search found.
                    if !model.isSearching, let count = FindingsText.neverCounted(report.rowsToCheck) { AnnotationCaption(count) }
                    AnnotationCaption(FindingsText.aboutRowsToCheck)
                }
                .selectionDisabled()
                ForEach(lines(of: model.toCheck)) { line($0) }
            } header: {
                Text(L("Relationships to check")).accessibilityAddTraits(.isHeader)
            }
        }
    }

    @ViewBuilder private func waiting(_ report: FindingsReport) -> some View {
        if let waiting = report.waiting {
            Section {
                Text(verbatim: FindingsText.waiting(waiting, isOneReading: report.isOneReading)).fixedSize(horizontal: false, vertical: true).selectionDisabled()
            } header: {
                Text(L("Not known yet")).accessibilityAddTraits(.isHeader)
            }
        }
    }

    // MARK: Recent queries

    private var queries: some View {
        Section {
            let row = FindingsModel.RowID.queries, title = FindingsText.queries(model.queries), insights = model.queries?.insights ?? []
            if insights.isEmpty {
                Text(verbatim: title).fixedSize(horizontal: false, vertical: true).selectionDisabled()
            } else {
                FindingDisclosure(title: title, isOpen: model.isOpen(row)) { model.click(row) }.id(row).tag(row)
            }
            if let left = FindingsText.queriesLeft(model.queries) { AnnotationCaption(left).selectionDisabled() }
            if model.isOpen(row) {
                ForEach(insights, id: \.queryRow) { insight in
                    RecentQueryRow(insight: insight, onReveal: onReveal) { hide(insight) }
                        .padding(.leading, BerryTheme.Space.lg)
                }
            }
        } header: {
            Text(L("Recent queries")).accessibilityAddTraits(.isHeader)
        }
    }
}

/// A line of the list. What a row says when it is open is a line of its own,
/// so that the colour of the selection stays behind the heading and does not
/// lie under the text that is being read.
private struct FindingsLine: Identifiable {
    struct ID: Hashable {
        let row: FindingsModel.RowID
        let isDetail: Bool
    }

    let row: FindingsModel.Row
    var hasDetail = false
    var isDetail = false

    var id: ID { ID(row: row.id, isDetail: isDetail) }
}

/// Hears when a person scrolls the list that it is behind. AppKit posts the
/// notification for that, and not for a scroll that `scrollTo` makes
/// (NSScrollView.h).
private struct ListScrollObserver: NSViewRepresentable {
    let onScroll: @MainActor () -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView(onScroll: onScroll) }

    func updateNSView(_ view: ObserverView, context: Context) { view.onScroll = onScroll }

    final class ObserverView: NSView {
        var onScroll: @MainActor () -> Void

        init(onScroll: @escaping @MainActor () -> Void) {
            self.onScroll = onScroll
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not decoded from a nib") }

        /// The notification center drops the observer itself when the view goes
        /// away, see `WindowCloseObserver`.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard window != nil else { return }
            center.addObserver(self, selector: #selector(didScroll), name: NSScrollView.didLiveScrollNotification, object: nil)
        }

        /// SwiftUI does not give the scroll view of a list, so it is known by
        /// its place in front of this view. Other lists, in this window and in
        /// others, post the same.
        @objc private func didScroll(_ notification: Notification) {
            guard let scroll = notification.object as? NSScrollView, scroll.window === window, scroll.documentView is NSTableView,
                  scroll.convert(scroll.bounds, to: nil).intersects(convert(bounds, to: nil)) else { return }
            onScroll()
        }
    }
}

private extension Insight {
    var queryRow: FindingsModel.RowID { .query(place) }
}
