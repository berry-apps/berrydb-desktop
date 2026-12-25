import BerryGraph
import SwiftUI

/// Graph Explorer: pick a table or view of the stored schema
/// and see what it depends on, what depends on it, and its full blast radius.
/// Reads the graph through the viewModel — presentation only. What it shows is
/// loaded in tasks into state, never computed in `body`: every read walks the
/// whole graph, and `body` runs on the main actor on every redraw.
struct GraphExplorerView: View {
    /// When the stored schema last changed; a new value reloads the view.
    let graphChangedAt: Date?
    let objects: () async -> [GraphObject]
    /// By node id; nil when the stored schema no longer has the object.
    let overview: (String) async -> TableGraphOverview?
 /// Quantified impact against real recent workload
 /// — nil only when the feature itself is unavailable, not for "no
    /// matches" (see `WorkspaceViewModel.simulateImpact`).
    let simulateImpact: (String) async -> ImpactSimulator.Report?
    let onReveal: (GraphObject) -> Void
    let onClose: () -> Void

    private struct Detail {
        let id: String
        let overview: TableGraphOverview?
        let impact: ImpactSimulator.Report?
    }

    private struct DetailKey: Equatable {
        let id: String?
        let changedAt: Date?
    }

    @State private var listed: [GraphObject] = []
    @State private var isLoaded = false
    @State private var selected: String?
    @State private var detailShown: Detail?

    init(
        graphChangedAt: Date?, selected: String? = nil, objects: @escaping () async -> [GraphObject],
        overview: @escaping (String) async -> TableGraphOverview?,
        simulateImpact: @escaping (String) async -> ImpactSimulator.Report?,
        onReveal: @escaping (GraphObject) -> Void, onClose: @escaping () -> Void
    ) {
        self.graphChangedAt = graphChangedAt
        self.objects = objects
        self.overview = overview
        self.simulateImpact = simulateImpact
        self.onReveal = onReveal
        self.onClose = onClose
        _selected = State(initialValue: selected)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("Graph Explorer")).font(.headline)
                Spacer()
                Button(L("Close")) { onClose() }
            }
            .padding()
            Divider()
            if !isLoaded {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if listed.isEmpty {
                ContentUnavailableView(
                    L("No graph yet"),
                    systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text(L("Connect and refresh the schema to build the dependency graph."))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    picker
                    Divider()
                    detail
                }
            }
        }
        .task(id: graphChangedAt) {
            let loaded = await objects()
            guard !Task.isCancelled else { return }
            listed = loaded
            isLoaded = true
        }
        .task(id: DetailKey(id: selected, changedAt: graphChangedAt)) {
            guard let selected else {
                detailShown = nil
                return
            }
            let dependencies = await overview(selected)
            let impact = await simulateImpact(selected)
            guard !Task.isCancelled else { return }
            detailShown = Detail(id: selected, overview: dependencies, impact: impact)
        }
    }

    private var picker: some View {
        List(listed, selection: $selected) { label($0) }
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
                          empty: overview.object.isView ? L("Reads no table.") : L("References no other tables."),
                          notKnown: overview.sourcesKnown ? nil : L("It could not be read which tables this view uses."))
                    group(L("Depended on by"), systemImage: "arrow.down.left", overview.dependents,
                          empty: L("No table or view refers to this one."), notKnown: viewsNotKnown(overview))
                    group(L("Blast radius"), systemImage: "burst",
                          overview.blastRadius.map { .init(object: $0, keys: []) },
                          empty: L("Changing it affects nothing downstream."), notKnown: viewsNotKnown(overview))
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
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
                    }
                }
            }
            if let notKnown {
                Text(notKnown).font(.caption).foregroundStyle(.secondary)
            }
        }
        .bentoCard()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A key's columns and the ones they refer to, in key order.
    private static func columns(of key: [ColumnPair]) -> String {
        func side(_ names: [String]) -> String { names.count == 1 ? names[0] : "(\(names.joined(separator: ", ")))" }
        return side(key.map(\.column)) + " → " + side(key.map(\.referencedColumn))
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
