import BerryDriverKit
import BerryGraph
import SwiftUI

/// Graph Explorer: pick a table or view of the stored schema
/// and see what it depends on, what depends on it, and its full blast radius.
/// Reads the graph through the viewModel — presentation only. What it shows is
/// loaded in tasks into state, never computed in `body`: every read walks the
/// whole graph, and `body` runs on the main actor on every redraw.
struct GraphExplorerView: View {
    /// The stored schema; the view loads again when its revision moves.
    let schema: StoredSchemaPanel
    /// Moves when a pass stored rules, which is after the schema itself.
    let rulesRevision: Int
    let objects: () async -> [GraphObject]
    /// By node id; nil when the stored schema no longer has the object.
    let overview: (String) async -> TableGraphOverview?
 /// Quantified impact against real recent workload
 /// — nil only when the feature itself is unavailable, not for "no
    /// matches" (see `WorkspaceViewModel.simulateImpact`).
    let simulateImpact: (String) async -> ImpactSimulator.Report?
    /// By node id; nil while the rules of the object have not been read.
    let rules: (String) async -> TableRules?
    /// Nil on an engine without functions, procedures and triggers.
    let routines: GraphRoutinesSource?
    /// The ids of those that the object list of the connection has.
    let revealable: ([GraphObject]) -> Set<String>
    let onReveal: (GraphObject) -> Void
    /// Hears of everything the explorer shows, so that it can be read while
    /// the explorer is not in sight.
    let onShow: (ToolScreens.GraphExplorer) -> Void
    /// The table a link of an answer leads to, and whom to tell whether it is
    /// there.
    let target: ScreenTarget?
    let onArrive: (Bool) -> Void
    let onClose: () -> Void

    private struct Detail {
        let id: String
        let overview: TableGraphOverview?
        let impact: ImpactSimulator.Report?
        let rules: TableRulesText?
        let revealable: Set<String>
    }

    private struct DetailKey: Equatable {
        let id: String?
        let revision: Int?
        let rulesRevision: Int
    }

    private struct RoutinesKey: Equatable {
        let id: String?
        let stored: WorkspaceViewModel.ObjectRoutinesKey?
    }

    /// Whether the driver of the connection reads rules at all.
    private let readsRules: Bool

    @State private var listed: [GraphObject] = []
    @State private var isLoaded = false
    @State private var selected: String?
    @State private var detailShown: Detail?
    /// Apart from the rest, which does not wait for them.
    @State private var routinesShown: (id: String, routines: GraphRoutines?)?
    /// The id of the object to scroll to.
    @State private var arrived: String?

    /// What is on the screen. An object that the stored schema has lost is
    /// not selected there.
    private var shown: ToolScreens.GraphExplorer {
        let isGone = selected != nil && detailShown?.id == selected && detailShown?.overview == nil
        return ToolScreens.GraphExplorer(
            objects: isLoaded ? listed : nil, selected: isGone ? nil : selected, overview: detailShown?.overview, impact: detailShown?.impact,
            listsRoutines: routinesShown.map { $0.id == selected && $0.routines?.stored.value != nil } ?? false
        )
    }

    init(
        schema: StoredSchemaPanel, rulesRevision: Int = 0, selected: String? = nil, objects: @escaping () async -> [GraphObject],
        overview: @escaping (String) async -> TableGraphOverview?,
        simulateImpact: @escaping (String) async -> ImpactSimulator.Report?,
        rules: @escaping (String) async -> TableRules? = { _ in nil }, readsRules: Bool = true, routines: GraphRoutinesSource? = nil,
        revealable: @escaping ([GraphObject]) -> Set<String> = { Set($0.map(\.id)) },
        onReveal: @escaping (GraphObject) -> Void, onShow: @escaping (ToolScreens.GraphExplorer) -> Void = { _ in },
        target: ScreenTarget? = nil, onArrive: @escaping (Bool) -> Void = { _ in }, onClose: @escaping () -> Void
    ) {
        self.schema = schema
        self.rulesRevision = rulesRevision
        self.objects = objects
        self.overview = overview
        self.simulateImpact = simulateImpact
        self.rules = rules
        self.readsRules = readsRules
        self.routines = routines
        self.revealable = revealable
        self.onReveal = onReveal
        self.onShow = onShow
        self.target = target
        self.onArrive = onArrive
        self.onClose = onClose
        _selected = State(initialValue: selected)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("Graph Explorer")).font(.headline)
                Spacer()
                AskButton(screen: .graphExplorer, isEmpty: listed.isEmpty)
                Button(L("Close")) { onClose() }
            }
            .padding()
            Divider()
            if !isLoaded {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                StoredSchemaFrame(panel: schema, isEmpty: listed.isEmpty) {
                    HStack(spacing: 0) {
                        picker
                        Divider()
                        detail
                    }
                }
            }
        }
        .task(id: schema.status.revision) {
            let loaded = await objects()
            guard !Task.isCancelled else { return }
            listed = loaded
            isLoaded = true
        }
        .task(id: DetailKey(id: selected, revision: schema.status.revision, rulesRevision: rulesRevision)) {
            guard let selected else {
                detailShown = nil
                return
            }
            let dependencies = await overview(selected)
            let impact = await simulateImpact(selected)
            let text = await rules(selected).map(TableRulesText.init)
            guard !Task.isCancelled else { return }
            var shown = dependencies?.blastRadius ?? []
            shown += (dependencies?.dependsOn ?? []).map(\.object)
            shown += (dependencies?.dependents ?? []).map(\.object)
            detailShown = Detail(
                id: selected, overview: dependencies, impact: impact, rules: text, revealable: revealable(shown)
            )
        }
        .task(id: RoutinesKey(id: selected, stored: routines?.key)) {
            guard let selected, let routines else {
                routinesShown = nil
                return
            }
            let found = await routines.load(selected)
            if !Task.isCancelled { routinesShown = (selected, found) }
        }
        .onChange(of: shown, initial: true) { _, shown in onShow(shown) }
        .onChange(of: target, initial: true) { goToTarget() }
        .onChange(of: isLoaded) { goToTarget() }
    }

    /// Selects the table or view once the list is there.
    private func goToTarget() {
        guard case .table(let key)? = target?.item, isLoaded else { return }
        let found = listed.first { $0.key == key }
        if let found {
            selected = found.id
            arrived = found.id
        }
        onArrive(found != nil)
    }

    private func isListed(_ object: GraphObject) -> Bool { detailShown?.revealable.contains(object.id) ?? false }

    private var picker: some View {
        ScrollViewReader { proxy in
            List(listed, selection: $selected) { label($0) }
                .onChange(of: arrived, initial: true) { _, id in
                    guard let id else { return }
                    proxy.scrollTo(id)
                    arrived = nil
                }
        }
        .frame(width: 220)
    }

    private func label(_ object: GraphObject) -> some View {
        Label(object.title, systemImage: object.isView ? "rectangle.on.rectangle" : "tablecells")
            .help(object.title)
            .accessibilityLabel(object.isView ? L("View \(object.title)") : object.title)
    }

    @ViewBuilder private var detail: some View {
        if let shown = detailShown, shown.id == selected, let overview = shown.overview {
            ScrollView {
                VStack(alignment: .leading, spacing: BerryTheme.Space.lg) {
                    label(overview.object).font(.title3.weight(.semibold))
                    group(L("Depends on"), systemImage: "arrow.up.right", overview.dependsOn,
                          empty: overview.object.isView ? L("Reads none of the listed tables and views.") : L("References no other tables."),
                          notKnown: targetsNotKnown(overview, shown.rules))
                    group(L("Depended on by"), systemImage: "arrow.down.left", overview.dependents,
                          empty: L("No table or view refers to this one."), notKnown: viewsNotKnown(overview))
                    routinesGroup(of: shown.id)
                    group(L("Blast radius"), systemImage: "burst",
                          overview.blastRadius.map { .init(object: $0, keys: []) },
                          empty: L("Changing it affects nothing downstream."), notKnown: viewsNotKnown(overview))
                    rulesGroup(shown.rules)
                    impactGroup(shown.impact)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if let selected, detailShown?.id != selected {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(
                L("Select a table"),
                systemImage: "sidebar.left",
                description: Text(L("Pick a table to see its dependencies."))
            )
            .scrollsWhereLow()
        }
    }

    @ViewBuilder private func routinesGroup(of id: String) -> some View {
        if let routines {
            let found = routinesShown?.id == id ? routinesShown : nil
            if found == nil || found?.routines != nil { GraphRoutinesGroup(routines: found?.routines, source: routines) }
        }
    }

    /// SQL Server lists a foreign key also for an account that may not see the
    /// table it refers to, which then is not among the dependencies.
    private func targetsNotKnown(_ overview: TableGraphOverview, _ rules: TableRulesText?) -> String? {
        if !overview.sourcesKnown { return L("It could not be read which tables this view uses.") }
        guard rules?.hidesTarget == true else { return nil }
        return L("The server does not say which table a foreign key refers to. It may be missing here.")
    }

    private func viewsNotKnown(_ overview: TableGraphOverview) -> String? {
        switch overview.viewsNotKnown {
        case 0: nil
        case 1: L("It could not be read which tables 1 view uses. It may be missing here.")
        default: L("It could not be read which tables \(overview.viewsNotKnown) views use. Some may be missing here.")
        }
    }

    /// `notKnown` says why the list may lack entries. An empty list then
    /// reads as not known, and never as none.
    private func group(
        _ title: String, systemImage: String, _ entries: [TableGraphOverview.Dependency], empty: String, notKnown: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            Label(entries.isEmpty && notKnown != nil ? title : "\(title) (\(entries.count))", systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
            if entries.isEmpty {
                Text(notKnown == nil ? empty : L("Dependencies not known")).font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(entries) { entry in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            label(entry.object)
                            ForEach(Array(entry.keys.enumerated()), id: \.offset) { _, key in
                                Text(Self.columns(of: key))
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        Spacer()
                        Button {
                            onReveal(entry.object)
                        } label: {
                            Label(L("Reveal"), systemImage: "arrow.right.circle")
                        }
                        .buttonStyle(.borderless)
                        .font(.callout)
                        .disabled(!isListed(entry.object))
                        .help(isListed(entry.object) ? L("Show in the sidebar") : L("Not in the object list of this connection."))
                    }
                }
            }
            if let notKnown {
                Text(notKnown).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .bentoCard()
    }

    /// A key's columns and the ones they refer to, in key order.
    private static func columns(of key: [ColumnPair]) -> String {
        func side(_ names: [String]) -> String { names.count == 1 ? names[0] : "(\(names.joined(separator: ", ")))" }
        return side(key.map(\.column)) + " → " + side(key.map(\.referencedColumn))
    }

    /// Nothing is read for a connection that is marked as production, so there
    /// a refresh is no advice.
    private var rulesNotRead: String {
        if schema.status.situation == .production { return schema.status.explanation }
        if !readsRules { return L("Constraints, indexes and column details are not read for this kind of database.") }
        return L("Not read yet. Constraints, indexes and column details are read after the tables. Refresh the schema if they stay missing.")
    }

    @ViewBuilder private func rulesGroup(_ rules: TableRulesText?) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            Label(L("Rules"), systemImage: "checkmark.shield").font(.subheadline.weight(.semibold))
            if let rules {
                ForEach(rules.notes, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) }
                if rules.sections.isEmpty, rules.notes.isEmpty {
                    Text(L("No constraints, indexes or column details.")).font(.callout).foregroundStyle(.secondary)
                }
                ForEach(rules.sections) { section in
                    VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                        Text(section.title).font(.callout.weight(.medium))
                        ForEach(section.lines) { ruleLine($0) }
                    }
                }
            } else {
                Text(rulesNotRead)
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .bentoCard()
    }

    private func ruleLine(_ line: TableRulesText.Line) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if !line.title.isEmpty { Text(line.title).font(.callout) }
            if !line.text.isEmpty {
                Text(line.text).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            }
            ForEach(line.notes, id: \.self) { note in
                Label(note, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

 /// Quantified impact against real recent workload
 /// — complements the pure-topology "Blast radius" group above with
    /// which of the recent history's queries actually touch this table (or
    /// anything in its blast radius), ranked by how often they ran.
    private func impactGroup(_ report: ImpactSimulator.Report?) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            Label(L("Quantified impact (recent workload)"), systemImage: "chart.bar.xaxis")
                .font(.subheadline.weight(.semibold))
            if let report, !report.affectedQueries.isEmpty {
                Text(verbatim: "\(report.affectedQueries.count.formatted()) \(L("affected queries")) · \(report.totalCallCount.formatted()) \(L("total calls"))")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(Array(report.affectedQueries.prefix(10).enumerated()), id: \.offset) { _, query in
                    HStack(alignment: .top, spacing: 8) {
                        Text(query.sql)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(2)
                            .truncationMode(.tail)
                        Spacer(minLength: 8)
                        Text(verbatim: "×\(query.frequency.formatted())").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(L("No recent queries in history touch this table."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .bentoCard()
    }
}
