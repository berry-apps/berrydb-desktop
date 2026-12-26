import BerryGraph
import BerryStore
import SwiftUI

/// Graph Explorer: pick a harvested table
/// and see what it depends on, what depends on it, and its full blast radius.
/// Reads the DSG through the viewModel — presentation only. What it shows is
/// loaded in tasks into state, never computed in `body`: every read walks the
/// whole graph, and `body` runs on the main actor on every redraw.
struct GraphExplorerView: View {
    /// When the stored schema last changed; a new value reloads the view.
    let graphChangedAt: Date?
    let tables: () async -> [SchemaObjectKey]
    let overview: (SchemaObjectKey) async -> TableGraphOverview
 /// Quantified impact against real recent workload
 /// — nil only when the feature itself is unavailable, not for "no
    /// matches" (see `WorkspaceViewModel.simulateImpact`).
    let simulateImpact: (SchemaObjectKey) async -> ImpactSimulator.Report?
    let onReveal: (SchemaObjectKey) -> Void
    /// Hears of everything the explorer shows, so that it can be read while
    /// the explorer is not in sight.
    var onShow: (ToolScreens.GraphExplorer) -> Void = { _ in }
    /// The table a link of an answer leads to, and whom to tell whether it is
    /// there.
    var target: ScreenTarget?
    var onArrive: (Bool) -> Void = { _ in }
    let onClose: () -> Void

    private struct DetailKey: Equatable {
        let table: SchemaObjectKey?
        let changedAt: Date?
    }

    @State private var shown = ToolScreens.GraphExplorer()
    /// The table to scroll to.
    @State private var arrived: SchemaObjectKey?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("Graph Explorer")).font(.headline)
                Spacer()
                AskButton(screen: .graphExplorer, isEmpty: shown.tables?.isEmpty != false)
                Button(L("Close")) { onClose() }
            }
            .padding()
            Divider()
            if let allTables = shown.tables, !allTables.isEmpty {
                HStack(spacing: 0) {
                    tablePicker(allTables)
                    Divider()
                    detail
                }
            } else if shown.tables != nil {
                ContentUnavailableView(
                    L("No graph yet"),
                    systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text(L("Connect and refresh the schema to build the dependency graph."))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: graphChangedAt) {
            let loaded = await tables()
            guard !Task.isCancelled else { return }
            shown.tables = loaded
        }
        .task(id: DetailKey(table: shown.selected, changedAt: graphChangedAt)) {
            guard let selected = shown.selected else {
                (shown.overview, shown.impact) = (nil, nil)
                return
            }
            let dependencies = await overview(selected)
            let impact = await simulateImpact(selected)
            guard !Task.isCancelled else { return }
            (shown.overview, shown.impact) = (dependencies, impact)
        }
        .onChange(of: shown, initial: true) { _, shown in onShow(shown) }
        .onChange(of: target, initial: true) { goToTarget() }
        .onChange(of: shown.tables) { goToTarget() }
    }

    /// Selects the table once the list is there.
    private func goToTarget() {
        guard case .table(let key)? = target?.item, let tables = shown.tables else { return }
        let isThere = tables.contains(key)
        if isThere {
            shown.selected = key
            arrived = key
        }
        onArrive(isThere)
    }

    private func tablePicker(_ tables: [SchemaObjectKey]) -> some View {
        ScrollViewReader { proxy in
            List(tables, id: \.self, selection: $shown.selected) { table in
                Label(title(of: table), systemImage: "tablecells").tag(table)
            }
            .onChange(of: arrived, initial: true) { _, table in
                guard let table else { return }
                proxy.scrollTo(table)
                arrived = nil
            }
        }
        .frame(width: 220)
    }

    /// The name alone unless another table has it too.
    private func title(of table: SchemaObjectKey) -> String {
        shown.repeated.contains(table.name) ? table.qualifiedName : table.name
    }

    @ViewBuilder private var detail: some View {
        if let o = shown.shown {
            ScrollView {
                VStack(alignment: .leading, spacing: BerryTheme.Space.lg) {
                    Text(title(of: o.table)).font(.title3.weight(.semibold))
                    group(L("Depends on"), systemImage: "arrow.up.right", o.dependsOn,
                          empty: L("References no other tables."))
                    group(L("Depended on by"), systemImage: "arrow.down.left", o.dependents,
                          empty: L("No table references this one."))
                    group(L("Blast radius"), systemImage: "burst", o.blastRadius,
                          empty: L("Changing it affects nothing downstream."))
                    impactGroup(shown.impact)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if shown.selected != nil {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(
                L("Select a table"),
                systemImage: "sidebar.left",
                description: Text(L("Pick a table to see its dependencies."))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func group(_ title: String, systemImage: String, _ tables: [SchemaObjectKey], empty: String) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            Label("\(title) (\(tables.count))", systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
            if tables.isEmpty {
                Text(empty).font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(tables, id: \.self) { table in
                    HStack {
                        Text(self.title(of: table))
                        Spacer()
                        Button {
                            onReveal(table)
                        } label: {
                            Label(L("Reveal"), systemImage: "arrow.right.circle")
                        }
                        .buttonStyle(.borderless)
                        .font(.callout)
                    }
                }
            }
        }
        .bentoCard()
        .frame(maxWidth: .infinity, alignment: .leading)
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
                Text("\(report.affectedQueries.count) \(L("affected queries")) · \(report.totalCallCount) \(L("total calls"))")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(Array(report.affectedQueries.prefix(10).enumerated()), id: \.offset) { _, query in
                    HStack(alignment: .top, spacing: 8) {
                        Text(query.sql)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(2)
                            .truncationMode(.tail)
                        Spacer(minLength: 8)
                        Text("×\(query.frequency)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(L("No recent queries in history touch this table."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .bentoCard()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
