import BerryGraph
import BerryStore
import SwiftUI

/// Compares two schemas, of a connection now or earlier or of a file: the
/// choice of the sides on top, the tables and views that differ on the left,
/// and what differs in the selected one on the right. `SchemaCompareModel`
/// does the work.
struct SchemaCompareView: View {
    @Bindable var model: SchemaCompareModel
    let onClose: () -> Void
    /// The baseline whose differences are listed. Its screen chooses the
    /// sides, and its differences can be accepted.
    var baseline: SchemaBaselineModel?

    @State private var showsLimits = false
    @State private var isNaming = false
    @State private var name = ""

    private typealias Side = SchemaComparison.Side

    var body: some View {
        if baseline == nil {
            whole
        } else {
            content.frame(maxWidth: .infinity, maxHeight: .infinity).scrollsSideways(under: 620)
        }
    }

    private var whole: some View {
        VStack(alignment: .leading, spacing: 0) {
            WrappingBar(spacing: BerryTheme.Space.sm) {
                Text(L("Compare Schemas")).font(.headline).fixedSize()
                savedOnes
                SchemaFileMenu(model: model)
                Button(L("Close")) { onClose() }
            }
            .padding()
            if let failure = model.storageFailure {
                Label(failure, systemImage: "exclamationmark.triangle").font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal).padding(.bottom, BerryTheme.Space.sm)
            }
            SchemaFileStatus(saver: model.sources.saver)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                sides.padding(.horizontal).padding(.vertical, BerryTheme.Space.sm)
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .scrollsSideways(under: 620)
        }
        .task { await model.loadSaved() }
        .alert(L("Save Comparison"), isPresented: $isNaming) {
            TextField(L("Name"), text: $name)
            Button(L("Save")) {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { model.save(as: trimmed) }
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("Keeps the two sides, what is ignored and which renames were confirmed. Later answers are added to it."))
        }
    }

    // MARK: Saved

    private var savedOnes: some View {
        Menu(L("Saved Comparisons")) {
            ForEach(model.saved) { comparison in
                Button { model.open(comparison) } label: {
                    if comparison.id == model.openSavedID {
                        Label(comparison.name, systemImage: "checkmark")
                    } else {
                        Text(comparison.name)
                    }
                }
            }
            if !model.saved.isEmpty { Divider() }
            Button(L("Save Comparison…")) {
                name = ""
                isNaming = true
            }
            .disabled(!model.canCompare || model.hasFile || model.hasPoint)
            if model.hasFile { Text(L("A comparison with a file cannot be saved.")) }
            if model.hasPoint { Text(L("A comparison with a named point cannot be saved.")) }
            if !model.saved.isEmpty {
                Menu(L("Delete")) {
                    ForEach(model.saved) { comparison in Button(comparison.name) { model.delete(comparison) } }
                }
            }
        }
        .fixedSize()
        .disabled(model.isRunning)
    }

    // MARK: Sides

    private var sides: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            chooser
            if model.isSameTwice {
                Label(
                    L("Both sides are the same database. Choose another connection or schema for one of them."),
                    systemImage: "exclamationmark.triangle"
                )
                .font(.callout)
            }
        }
        .task(id: model.source.profileID) { await model.loadSchemas(of: model.source.profileID) }
        .task(id: model.target.profileID) { await model.loadSchemas(of: model.target.profileID) }
    }

    private var chooser: some View {
        HStack(alignment: .pickers, spacing: BerryTheme.Space.md) {
            side(.source)
            Button { model.swapSides() } label: { Image(systemName: "arrow.left.arrow.right") }
                .help(L("Swap Source and Target"))
                .accessibilityLabel(L("Swap Source and Target"))
                .disabled(model.isRunning)
            side(.target)
            if model.isRunning {
                Button(L("Cancel")) { model.cancel() }
            } else {
                Button(L("Compare")) { model.compare() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canCompare)
            }
        }
    }

    private func side(_ side: Side) -> some View {
        let choice = model.choice(side)
        let title = side == .source ? L("Source") : L("Target")
        let connections = model.connections(beside: side == .target ? model.source : nil)
        let schemas = model.schemas(on: side)
        return VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                if let file = choice.origin.file {
                    LabeledContent(title) { Text(file.name).lineLimit(1).truncationMode(.middle).help(file.name) }
                } else {
                    Picker(title, selection: Binding(get: { choice.profileID }, set: { model.choose($0, for: side) })) {
                        Text(L("Choose a connection")).tag(UUID?.none)
                        ForEach(connections) { profile in Text(model.label(of: profile)).tag(UUID?.some(profile.id)) }
                    }
                }
                Picker(L("Schema"), selection: schema(of: side)) {
                    Text(L("All schemas")).tag(String?.none)
                    ForEach(schemas, id: \.self) { Text($0).tag(String?.some($0)) }
                }
                .accessibilityLabel(L("Schema of \(title)"))
                .disabled(schemas.isEmpty)
            }
            .alignmentGuide(.pickers) { $0[VerticalAlignment.center] }
            if let database = model.database(of: side) {
                Text(database).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle).help(database)
            }
            SchemaSideOriginView(model: model, side: side)
        }
        .frame(maxWidth: 320)
        .disabled(model.isRunning)
    }

    private func schema(of side: Side) -> Binding<String?> { side == .source ? $model.source.schema : $model.target.schema }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .idle: start
        case .reading: reading
        case let .failed(reason):
            ContentUnavailableView {
                Label(L("The schemas could not be compared"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(reason).textSelection(.enabled)
            } actions: {
                Button(L("Try Again")) { model.compare() }.disabled(!model.canCompare)
            }
            .scrollsWhereLow()
        case .comparing, .done:
            if let outcome = model.outcome {
                result(outcome)
            } else {
                ProgressView(L("Comparing…"))
            }
        }
    }

    private var start: some View {
        ContentUnavailableView {
            Label(L("Compare two databases"), systemImage: "square.split.2x1")
        } description: {
            VStack(spacing: BerryTheme.Space.sm) {
                Text(L("Choose two connections of the same engine. One schema chosen on each side is compared even when the names differ."))
                Text(L("The comparison only reads definitions. It changes nothing and reads no rows."))
            }
        }
        .scrollsWhereLow()
    }

    private var reading: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            progress(.source, L("Source"))
            progress(.target, L("Target"))
        }
        .frame(maxWidth: 360)
        .padding()
    }

    @ViewBuilder private func progress(_ side: Side, _ title: String) -> some View {
        if let step = model.progress[side] {
            ProgressView(value: Double(step.done), total: Double(max(step.total, 1))) {
                Text(title)
            } currentValueLabel: {
                Text(L("Tables and views read: \(step.done) of \(step.total)"))
            }
        } else {
            ProgressView { Text(SchemaCompareText.waiting(title, model.choice(side).origin)) }
                .progressViewStyle(.linear)
        }
    }

    // MARK: Result

    private func result(_ outcome: SchemaCompareModel.Outcome) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            banner(outcome)
            if model.offersScript {
                Picker(L("Show"), selection: $model.showsScript) {
                    Text(L("Differences")).tag(false)
                    Text(L("Script for the Target")).tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .padding(.horizontal).padding(.bottom, BerryTheme.Space.sm)
            }
            Divider()
            if model.showsScript, let script = model.script {
                SchemaScriptView(model: script, compareAgain: { model.compare() }).id(ObjectIdentifier(script))
            } else {
                HStack(spacing: 0) {
                    list(outcome).frame(minWidth: 220, idealWidth: 280, maxWidth: 340)
                    Divider()
                    detail(outcome).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func banner(_ outcome: SchemaCompareModel.Outcome) -> some View {
        let comparison = outcome.comparison
        let doubts = SchemaCompareText.doubts(of: comparison, outcome.name(.source), outcome.name(.target))
        let summary = SchemaCompareText.summary(of: comparison, countsDifferences: baseline == nil)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: BerryTheme.Space.sm) {
                Label(summary, systemImage: SchemaCompareText.symbol(of: comparison))
                    .fixedSize(horizontal: false, vertical: true)
                if model.phase == .comparing { ProgressView().controlSize(.small) }
                Spacer()
                Button { showsLimits = true } label: { Image(systemName: "info.circle") }
                    .buttonStyle(.borderless)
                    .help(L("What is not compared"))
                    .accessibilityLabel(L("What is not compared"))
                    .popover(isPresented: $showsLimits, arrowEdge: .bottom) { limits(outcome) }
                ignoring
            }
            ForEach(doubts + SchemaCompareText.unrecorded(in: comparison, outcome.name(.source), outcome.name(.target)), id: \.self) { doubt in
                Text(doubt).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if comparison.isWithoutTableRenames {
                Text(L("Too many tables are on one side only to look for renamed ones."))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Text(L("Source: \(outcome.datedName(.source)). Target: \(outcome.datedName(.target))."))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if !outcome.settings.ignored.isEmpty {
                let ignored = SchemaComparison.Ignorable.allCases.filter(outcome.settings.ignored.contains).map { SchemaCompareText.title($0) }
                Text(L("Ignored: \(ignored.joined(separator: ", "))"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let versions = SchemaCompareText.versions(outcome.snapshots.source, outcome.snapshots.target) {
                Text(versions).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, BerryTheme.Space.sm)
    }

    private func limits(_ outcome: SchemaCompareModel.Outcome) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            let recorded = SchemaCompareText.recordedLimits(of: outcome.comparison, outcome.snapshots.source.engine)
            ForEach(recorded + SchemaCompareText.limits(of: outcome.snapshots.source.engine), id: \.self) { limit in
                Text(limit).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .frame(width: 340)
        .padding()
    }

    private var ignoring: some View {
        Menu(L("Ignore")) {
            ForEach(SchemaComparison.Ignorable.allCases, id: \.self) { difference in
                Toggle(SchemaCompareText.title(difference), isOn: Binding(
                    get: { model.ignored.contains(difference) }, set: { model.setIgnored(difference, $0) }
                ))
            }
        }
        .fixedSize()
        .help(L("Differences to leave out"))
    }

    private func list(_ outcome: SchemaCompareModel.Outcome) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: BerryTheme.Space.xs) {
                TextField(L("Search"), text: $model.search).textFieldStyle(.roundedBorder)
                HStack(spacing: BerryTheme.Space.xs) {
                    Picker(L("Show"), selection: $model.filter) {
                        ForEach(SchemaCompareModel.Filter.allCases, id: \.self) { Text(SchemaCompareText.title($0)).tag($0) }
                    }
                    Picker(L("Kind"), selection: $model.kinds) {
                        ForEach(SchemaCompareModel.Kinds.allCases, id: \.self) { Text(SchemaCompareText.title($0)).tag($0) }
                    }
                }
                .labelsHidden()
            }
            .padding(BerryTheme.Space.sm)
            if model.sections.isEmpty {
                let isWithoutAny = model.filter == .differences && outcome.comparison.differences == 0
                Text(isWithoutAny ? L("There are no differences to list.") : L("Nothing to show with this search and filter."))
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $model.selectedID) {
                    ForEach(model.sections) { section in
                        Section(SchemaCompareText.title(section.outcome, outcome.name(.source), outcome.name(.target)) + " (\(section.rows.count))") {
                            ForEach(section.rows) { row in listed(row, outcome) }
                        }
                    }
                }
                .accessibilityLabel(L("Compared tables and views"))
            }
        }
    }

    private func listed(_ row: SchemaCompareModel.Row, _ outcome: SchemaCompareModel.Outcome) -> some View {
        let isView = row.id.kind == "view"
        let title = SchemaCompareText.title(row.outcome, outcome.name(.source), outcome.name(.target))
        return HStack(spacing: BerryTheme.Space.xs) {
            Image(systemName: isView ? "rectangle.on.rectangle" : "tablecells").foregroundStyle(.secondary)
                .accessibilityLabel(isView ? L("View") : L("Table"))
            Text(row.targetName.map { "\(row.id.qualifiedName) → \($0)" } ?? row.id.qualifiedName)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if baseline?.isAccepted(row.id) == true {
                Image(systemName: "checkmark.seal").foregroundStyle(.secondary)
                    .help(L("Accepted as intended")).accessibilityLabel(L("Accepted as intended"))
            }
            if row.hasGaps, row.outcome != .notCompared {
                Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
                    .help(L("Not compared completely")).accessibilityLabel(L("Not compared completely"))
            }
            Image(systemName: SchemaCompareText.symbol(row.outcome)).foregroundStyle(.secondary).accessibilityLabel(title)
        }
        .accessibilityElement(children: .combine)
        .help(row.id.qualifiedName)
    }

    // MARK: One object

    @ViewBuilder private func detail(_ outcome: SchemaCompareModel.Outcome) -> some View {
        if let entry = model.selected {
            SchemaCompareDetail(
                entry: entry, outcome: outcome, showsNames: !outcome.settings.ignored.contains(.names), model: model, baseline: baseline
            )
            .id(entry.id)
        } else if outcome.comparison.isClean {
            ContentUnavailableView(
                L("The schemas are the same"), systemImage: "checkmark.circle",
                description: Text(L("Every table and view on one side has an equal one on the other."))
            )
            .scrollsWhereLow()
        } else {
            ContentUnavailableView(
                L("Select a table or view"), systemImage: "sidebar.left", description: Text(L("Its properties are shown side by side."))
            )
            .scrollsWhereLow()
        }
    }
}

/// The middle of the two pickers of a side. The line below them can be there on
/// one side only, and must not move the others.
private extension VerticalAlignment {
    enum Pickers: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[VerticalAlignment.center] }
    }

    static var pickers: VerticalAlignment { VerticalAlignment(Pickers.self) }
}

/// What differs in one table or view, and its whole definition on both sides.
private struct SchemaCompareDetail: View {
    let entry: SchemaComparison.Entry
    let outcome: SchemaCompareModel.Outcome
    let showsNames: Bool
    let model: SchemaCompareModel
    let baseline: SchemaBaselineModel?

    private var source: String { outcome.name(.source) }
    private var target: String { outcome.name(.target) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: BerryTheme.Space.lg) {
                heading
                if let baseline { SchemaBaselineDecision(model: baseline, entry: entry) }
                gaps
                SchemaUnrecordedFacts(entry: entry, outcome: outcome)
                // A baseline is of one connection: what was renamed there
                // since is a change to accept or not.
                if baseline == nil { renames }
                differences
                definition
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var heading: some View {
        Label {
            Text(entry.id.qualifiedName).font(.subheadline.weight(.semibold)).textSelection(.enabled)
            Text(SchemaCompareText.title(entry.outcome, source, target)).font(.caption).foregroundStyle(.secondary)
        } icon: {
            Image(systemName: SchemaCompareText.symbol(entry.outcome)).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var gaps: some View {
        if !entry.gaps.isEmpty {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                Label(L("Not compared completely"), systemImage: "exclamationmark.triangle").font(.callout.weight(.semibold))
                ForEach(entry.gaps, id: \.self) { gap in
                    let side = gap.side == .source ? source : target
                    Text(SchemaCompareText.gap(gap, of: entry.object(gap.side), in: side))
                        .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder private var renames: some View {
        ForEach(entry.suggestions, id: \.self) { rename in
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                Text(SchemaCompareText.rename(rename)).font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(L("It Was Renamed")) { model.answer(rename, isRename: true) }
                    Button(L("Not a Rename")) { model.answer(rename, isRename: false) }
                }
            }
        }
        ForEach(model.confirmedRenames(of: entry), id: \.self) { rename in
            HStack {
                Text(SchemaCompareText.confirmed(rename)).font(.callout).fixedSize(horizontal: false, vertical: true)
                Button(L("Undo")) { model.undo(rename) }
                    .accessibilityLabel(L("Undo the rename of \(rename.column ?? rename.table)"))
            }
        }
    }

    @ViewBuilder private var differences: some View {
        let rows = Self.rows(of: entry)
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                ForEach(rows) { row in difference(row) }
            }
        }
    }

    private static func rows(of entry: SchemaComparison.Entry) -> [SchemaChangeRow] {
        var groups = SchemaChangeGroups()
        groups.append(entry.changes)
        return groups.groups.flatMap(\.rows)
    }

    private func difference(_ row: SchemaChangeRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                if let name = SchemaChangeText.name(of: row) { Text(name).font(.callout.monospaced()).textSelection(.enabled) }
                Text(SchemaCompareText.caption(of: row, source, target)).font(.caption).foregroundStyle(.secondary)
            }
            // The two queries are below, with the definition.
            if row.subject != .viewQuery, !row.attributes.isEmpty { values(of: row) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SchemaCompareText.spoken(row, source, target))
    }

    private func values(of row: SchemaChangeRow) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: BerryTheme.Space.md, verticalSpacing: 2) {
            GridRow {
                Text("")
                if row.kind != .added { Text(source).font(.caption).foregroundStyle(.secondary) }
                if row.kind != .removed { Text(target).font(.caption).foregroundStyle(.secondary) }
            }
            ForEach(Array(row.attributes.enumerated()), id: \.offset) { _, attribute in
                GridRow {
                    Text(SchemaChangeText.name(of: attribute.name)).foregroundStyle(.secondary)
                    if row.kind != .added { Text(SchemaChangeText.before(attribute)).monospaced().textSelection(.enabled) }
                    if row.kind != .removed { Text(SchemaChangeText.after(attribute)).monospaced().textSelection(.enabled) }
                }
            }
        }
        .font(.callout)
    }

    @ViewBuilder private var definition: some View {
        let one = text(.source)
        let other = text(.target)
        if one != nil || other != nil {
            Divider()
            Text(L("Definition")).font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let one, let other {
                TextComparisonView(before: one, after: other, beforeTitle: source, afterTitle: target, marksAlike: true).equatable()
            } else {
                Text(one ?? other ?? "").font(.callout.monospaced()).textSelection(.enabled)
            }
        }
    }

    private func text(_ side: SchemaComparison.Side) -> String? {
        guard let object = outcome.comparison.compared(entry, on: side), object.definition != nil else { return nil }
        return SchemaCompareText.definition(of: object, showsNames: showsNames)
    }
}
