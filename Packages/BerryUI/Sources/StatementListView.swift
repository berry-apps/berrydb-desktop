import BerryCore
import BerryDriverKit
import SwiftUI

/// The statements that cost the server the most, from its own record. Nothing
/// here changes the server or runs one of them.
///
/// The model belongs to the workspace, since this view is on screen only
/// while its tab is in front.
struct StatementListView: View {
    @Bindable private var model: StatementListModel
    @State private var showsKinds = false
    private let driver: DriverID
    private let onOpen: (String) -> Void
    private let onClose: () -> Void

    init(
        model: StatementListModel, driver: DriverID, onOpen: @escaping (String) -> Void, onClose: @escaping () -> Void
    ) {
        self.model = model
        self.driver = driver
        self.onOpen = onOpen
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 0) {
            if let plan = model.plan {
                planBar(plan)
                Divider()
                PlanResultView(plan: plan.result, buffer: plan.buffer, showsOriginal: plan.showsOriginal, onStop: model.stopPlan)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                header
                Divider()
                notices
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                if let remainder = model.listing?.remainder {
                    Divider()
                    self.remainder(remainder)
                }
                if let statement = model.selected {
                    Divider()
                    detail(statement)
                }
                Divider()
                footer
            }
        }
        .onAppear { model.loadIfNeeded() }
        .alert(
            StatementListText.question().title, isPresented: Binding { model.unanswered != nil } set: { if !$0 { model.unanswered = nil } },
            presenting: model.unanswered
        ) { statement in
            Button(L("Show Estimated Plan")) { model.showPlan(of: statement, isConfirmed: true) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(StatementListText.question().detail)
        }
    }

    // MARK: Around the list

    private var header: some View {
        HStack(spacing: BerryTheme.Space.sm) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(L("Search the statements read"), text: $model.search).textFieldStyle(.plain)
            }
            .padding(.horizontal, 6)
            .frame(minWidth: 90, idealWidth: 240, maxWidth: 320, minHeight: BerryTheme.Metric.control)
            .background(BerryTheme.bento, in: RoundedRectangle(cornerRadius: BerryTheme.Radius.control))
            Toggle(L("Hide System Statements"), isOn: $model.hidesSystem)
                .toggleStyle(.checkbox)
                .help(StatementListText.system())
            Spacer(minLength: 0)
            if model.state == .loading { ProgressView().controlSize(.small) }
            ReloadButton { model.reload() }.fixedSize().disabled(model.state == .loading)
        }
        .padding(10)
    }

    @ViewBuilder
    private var notices: some View {
        if case .failed(let message) = model.state, let listing = model.listing {
            notice(
                L("This list is from \(ProcessListText.time(listing.readAt)). It could not be read again: \(message)"),
                symbol: "wifi.exclamationmark", color: .red
            ) {}
        }
        if let listing = model.listing {
            if let privilege = listing.missingPrivilege {
                notice(
                    L("This list is not complete: your login lacks \(privilege), so the server leaves out the statements of others."),
                    symbol: "eye.slash", color: .secondary
                ) {
                    if let grant = grant(privilege, listing.login, listing.request.database) {
                        CopyTextButton(title: L("Copy Statement for the Administrator"), text: grant)
                    }
                }
            }
            if listing.isPaused {
                notice(
                    StatementListText.paused(source, isFull: listing.isFull),
                    symbol: "pause.circle", color: .orange
                ) {}
            }
            // An empty list says it in its place.
            if model.hiddenCount > 0, !model.shown.isEmpty || !model.search.trimmingCharacters(in: .whitespaces).isEmpty {
                notice(
                    StatementListText.hiddenNote(model.hiddenCount, share: model.hiddenShare),
                    symbol: "line.3.horizontal.decrease.circle", color: .secondary
                ) {
                    Button { showsKinds = true } label: { Image(systemName: "info.circle") }
                        .buttonStyle(.borderless)
                        .help(L("Which statements are hidden"))
                        .accessibilityLabel(L("Which statements are hidden"))
                        .popover(isPresented: $showsKinds, arrowEdge: .bottom) {
                            Text(StatementListText.system())
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: 300)
                                .padding()
                        }
                    Button(L("Show Them")) { model.hidesSystem = false }
                }
            }
        }
    }

    private func notice<Actions: View>(
        _ text: String, symbol: String, color: Color, @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: BerryTheme.Space.sm) {
                Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
                Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                actions().controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            Divider()
        }
        .accessibilityElement(children: .contain)
    }

    private var footer: some View {
        HStack(spacing: BerryTheme.Space.sm) {
            if let listing = model.listing {
                Text(StatementListText.summary(listing)).lineLimit(1).truncationMode(.tail)
                if model.hasMore { Button(L("Read More")) { model.readMore() }.buttonStyle(.link).disabled(model.state == .loading) }
                Spacer()
                // Where the pane is narrow, the time of the read stays.
                Text(origin(of: listing)).lineLimit(1).truncationMode(.head).help(origin(of: listing))
            } else {
                Spacer()
            }
            Button(L("Close"), action: onClose).keyboardShortcut(.cancelAction)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(10)
    }

    private func origin(of listing: StatementListing) -> String {
        [source, listing.since.map(StatementListText.since), L("Read at \(ProcessListText.time(listing.readAt))")]
            .compactMap(\.self).joined(separator: " · ")
    }

    // MARK: The list

    private var source: String { model.statistics?.name ?? "" }

    private func grant(_ privilege: String?, _ login: String?, _ database: String) -> String? {
        guard let privilege, let login else { return nil }
        return model.statistics?.grant(privilege, login, database)
    }

    @ViewBuilder
    private var content: some View {
        if let missing = model.missing {
            self.missing(missing)
        } else if let listing = model.listing {
            if !model.shown.isEmpty {
                table
            } else if !model.search.trimmingCharacters(in: .whitespaces).isEmpty {
                ContentUnavailableView(
                    L("No statement matches"), systemImage: "magnifyingglass",
                    description: Text(L("Only the \(listing.statements.count) statements read so far are searched."))
                )
            } else {
                let words = StatementListText.empty(hidden: model.hiddenCount, source: source)
                ContentUnavailableView {
                    Label(words.title, systemImage: "stopwatch")
                } description: {
                    Text(words.detail)
                } actions: {
                    if model.hiddenCount > 0 { Button(L("Show Them")) { model.hidesSystem = false } }
                }
            }
        } else if case .failed(let message) = model.state {
            ContentUnavailableView {
                Label(L("Could not read the statements"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button(L("Try Again")) { model.reload() }
            }
        } else {
            ProgressView(L("Loading…"))
        }
    }

    private func missing(_ missing: StatementSourceMissing) -> some View {
        let words = StatementListText.missing(missing, source: source, engine: driver)
        let statement = missing.state == .needsPrivilege
            ? grant(missing.privilege, missing.login, missing.database) : model.statistics?.remedy(missing.state, missing.database)
        return ContentUnavailableView {
            Label(words.title, systemImage: missing.state == .needsPrivilege ? "eye.slash" : "stopwatch")
        } description: {
            VStack(spacing: BerryTheme.Space.sm) {
                Text(words.detail)
                if let statement { Text(verbatim: statement).font(.callout.monospaced()).textSelection(.enabled) }
                Text(L("BerryDB changes nothing on the server.")).font(.caption)
            }
        }
        .scrollsWhereLow {
            // Among the actions of the message they would get one width, that
            // of the longest, and make it wider than its pane.
            let actions = Group {
                if let statement { CopyTextButton(title: L("Copy Statement for the Administrator"), text: statement) }
                if let page = model.statistics?.documentation(missing.version) { Link(L("Documentation of \(source)"), destination: page) }
                Button(L("Try Again")) { model.reload() }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: BerryTheme.Space.md) { actions }.padding(.horizontal, BerryTheme.Space.md)
                VStack(spacing: BerryTheme.Space.sm) { actions }
            }
        }
    }

    private var table: some View {
        Table(model.shown, selection: $model.selection, sortOrder: sorting) {
            TableColumn(L("Statement")) { statement in
                Text(verbatim: statement.text.split(whereSeparator: \.isWhitespace).joined(separator: " "))
                    .font(.callout.monospaced()).lineLimit(1).truncationMode(.tail)
            }
            .width(min: 140, ideal: 420)
            number(.total, \.total) { StatementListText.time($0.total) }
            number(.runs, \.runs) { StatementListText.count($0.runs) }
            number(.average, \.average) { StatementListText.time($0.average) }
            number(.rows, \.rowsOrNone) { $0.rows.map(StatementListText.count) ?? "–" }
            TableColumn(L("Database")) { statement in Text(verbatim: statement.database ?? "").lineLimit(1) }.width(min: 60, ideal: 100)
        }
        .contextMenu(forSelectionType: CostlyStatement.ID.self) { ids in
            if let statement = model.shown.first(where: { ids.contains($0.id) }) { actions(statement) }
        } primaryAction: { ids in
            if let statement = model.shown.first(where: { ids.contains($0.id) }) { onOpen(statement.text) }
        }
        .opacity(model.state == .loaded ? 1 : 0.6)
    }

    /// Below the table and not in it, since a row there can be selected, opened
    /// and planned.
    private func remainder(_ remainder: StatementRemainder) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Text(StatementListText.remainder(remainder)).font(.callout)
            Text(StatementListText.remainderReason()).font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// The highest first, as the list opens.
    private func number(
        _ order: StatementOrder, _ value: KeyPath<CostlyStatement, Double> & Sendable, _ text: @escaping (CostlyStatement) -> String
    ) -> some TableColumnContent<CostlyStatement, KeyPathComparator<CostlyStatement>> {
        TableColumn(StatementListText.title(of: order), sortUsing: KeyPathComparator(value, order: .reverse)) { statement in
            Text(verbatim: text(statement)).monospacedDigit().lineLimit(1).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .width(min: 64, ideal: 90, max: 140)
    }

    nonisolated private static func comparator(_ order: StatementOrder, _ direction: SortOrder) -> KeyPathComparator<CostlyStatement> {
        switch order {
        case .total: KeyPathComparator(\.total, order: direction)
        case .runs: KeyPathComparator(\.runs, order: direction)
        case .average: KeyPathComparator(\.average, order: direction)
        case .rows: KeyPathComparator(\.rowsOrNone, order: direction)
        }
    }

    /// The arrow in the header follows the model, whose list the server sorts.
    private var sorting: Binding<[KeyPathComparator<CostlyStatement>]> {
        Binding {
            [Self.comparator(model.order, model.isAscending ? .forward : .reverse)]
        } set: { comparators in
            guard let first = comparators.first,
                  let order = StatementOrder.allCases.first(where: { Self.comparator($0, .forward).keyPath == first.keyPath })
            else { return }
            model.sort(by: order, isAscending: first.order == .forward)
        }
    }

    @ViewBuilder
    private func actions(_ statement: CostlyStatement) -> some View {
        Button(L("Show Estimated Plan")) { model.showPlan(of: statement) }
        Button(L("Open in Query Tab")) { onOpen(statement.text) }
        Button(L("Copy Statement")) { GridCopy.write(statement.text, formulaProtected: false) }
    }

    private func detail(_ statement: CostlyStatement) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: BerryTheme.Space.sm) {
                    facts(statement)
                    Spacer(minLength: BerryTheme.Space.sm)
                    actions(statement)
                }
                VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                    facts(statement)
                    HStack(spacing: BerryTheme.Space.sm) { actions(statement) }
                }
            }
            .controlSize(.small)
            PlanDocumentView(text: statement.text, label: L("Statement")).frame(height: 110)
            Text(L("“?” and “$1” stand for values, which this list leaves out.")).font(.caption).foregroundStyle(.secondary)
        }
        .padding(BerryTheme.Space.md)
        .background(BerryTheme.panel)
    }

    private func facts(_ statement: CostlyStatement) -> some View {
        Text(verbatim: [statement.database, statement.login].compactMap(\.self).joined(separator: " · "))
            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
    }

    // MARK: The plan

    private func planBar(_ plan: StatementListModel.Plan) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            WrappingBar(spacing: BerryTheme.Space.sm) {
                Button(L("Back to the Statements"), systemImage: "chevron.backward") { model.closePlan() }.controlSize(.small)
                HStack(spacing: BerryTheme.Space.xs) {
                    PlanActions(
                        plan: plan.result, buffer: plan.buffer, showsOriginal: $model.showsOriginalPlan, leavesOutValues: true
                    )
                }
            }
            StatementLine(text: plan.statement.text)
            Text(note).font(.caption).foregroundStyle(.secondary)
            if plan.result.reading != nil {
                Text(L("Such a plan can hold values from other people's statements. BerryDB shows “?” for those it finds."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var note: String {
        if case .stored? = model.statistics?.plan {
            return L("The plan of the last run, as the server kept it. Its numbers are estimates.")
        }
        return L("An estimate, made now. The statement did not run for it, and the server may have used another plan.")
    }
}

extension CostlyStatement {
    /// To name the column by; the server sorts.
    fileprivate var rowsOrNone: Double { rows ?? 0 }
}
