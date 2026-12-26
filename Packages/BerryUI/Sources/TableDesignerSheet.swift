import BerryCore
import BerryDriverKit
import BerryGraph
import SwiftUI

/// Table designer — a form that edits the `TableDesign` of a draft its tab
/// keeps. Its statements are shown and run in `ReviewChangesSheet`. Creates a
/// new table, or changes the existing one the draft was made from.
struct TableDesignerSheet: View {
    /// The review of a design's statements, or nil when there is nothing to
    /// run or no connection. The closure is called once they have run.
    let review: (TableDesign, @escaping @MainActor () -> Void) -> ReviewChangesSheetModel?
    /// Whether the design has statements to run (ALTER mode).
    let hasStatements: (TableDesign) -> Bool

    /// Closes the tab, once the statements have run.
    let onClose: () -> Void
    /// Closes the tab for Cancel, which may ask about the edits first.
    let onCancel: () -> Void
    /// Non-nil when editing an existing table (ALTER mode): the caller's
    /// closures diff against it.
    private var editingExisting: TableDesign? { draft.createsTable ? nil : draft.original }
    /// Edits that cannot be applied and, in ALTER mode, columns that would be
    /// dropped. Both hold back the review, so the parameter has no default: a
    /// caller that left it out would offer it without either check.
    let alterReview: (TableDesign) -> AlterationReview
 /// AI Schema Review findings for the edit-in-progress (ALTER mode).
    let migrationPreview: (TableDesign) async -> [Insight]
    /// The connection's tables, to pick the one a foreign key references.
    let referenceableTables: [TableRef]
    /// Columns of a referenced table, for FK "referenced column" suggestions.
    let columnsProvider: (TableRef) async -> [String]
 /// Connected engine — picks the dialect-aware type list; the field
    /// stays free-text so any DBMS-specific type still works.
    let driver: DriverID
    let availableSchemas: [String]
    /// The tables of other designers that can be reviewed together with this
    /// one.
    let others: [String]
    /// Opens a designer for one more new table.
    let onAnother: (() -> Void)?

    @Bindable var draft: TableDesignDraft
    private var design: TableDesign {
        get { draft.design }
        nonmutating set { draft.design = newValue }
    }
    @Environment(\.isReadOnlyConnection) private var isReadOnly
    @State private var reviewing: ReviewChangesSheetModel?
    @State private var reviewError: String?
 /// Fetched columns per referenced table, for FK column suggestions.
    @State private var refColumnCache: [TableRef: [String]] = [:]
    /// Debounced AI Schema Review results (see `schedulePreviewRefresh`) — the
    /// analyzer runs over the whole harvested schema graph, so it must not
    /// re-run synchronously in the view body on every keystroke.
    @State private var previewInsights: [Insight] = []
    @State private var previewTask: Task<Void, Never>?

    init(
        draft: TableDesignDraft,
        review: @escaping (TableDesign, @escaping @MainActor () -> Void) -> ReviewChangesSheetModel?,
        hasStatements: @escaping (TableDesign) -> Bool = { _ in true },
        onClose: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        alterReview: @escaping (TableDesign) -> AlterationReview,
        migrationPreview: @escaping (TableDesign) async -> [Insight] = { _ in [] },
        referenceableTables: [TableRef],
        columnsProvider: @escaping (TableRef) async -> [String] = { _ in [] },
        driver: DriverID = .sqlite,
        availableSchemas: [String] = [],
        others: [String] = [],
        onAnother: (() -> Void)? = nil
    ) {
        self.draft = draft
        self.review = review
        self.hasStatements = hasStatements
        self.onClose = onClose
        self.onCancel = onCancel
        self.alterReview = alterReview
        self.migrationPreview = migrationPreview
        self.referenceableTables = referenceableTables
        self.columnsProvider = columnsProvider
        self.driver = driver
        self.availableSchemas = availableSchemas
        self.others = others
        self.onAnother = onAnother
    }

    /// What the form and the notices beside it need.
    private nonisolated static let fullWidth: CGFloat = 640
    /// The notices have no room beside the form and are below it.
    @State private var isNarrow = false
    /// From this width of the form on, one line holds a type such as
    /// `character varying(80)` and a default beside the other fields.
    private nonisolated static let oneLineWidth: CGFloat = 640
    @State private var isFormWide = false
    /// What the widest line of a foreign key needs beside a scroll bar that
    /// always shows: the referenced schema, table and column. A pane beside
    /// another one can be 320 points wide.
    private nonisolated static let leastFormWidth: CGFloat = 310

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let editingExisting {
                if isNarrow {
                    form.scrollsSideways(under: Self.leastFormWidth)
                    noticesBelow(original: editingExisting)
                } else {
                    // The notices are short, and the width they leave lets a
                    // column take one line.
                    HSplitView {
                        form
                            .frame(minWidth: 380, idealWidth: 660)
                            .layoutPriority(1)
                        noticesPane(original: editingExisting)
                            .frame(minWidth: 240, idealWidth: 320, maxWidth: 340)
                    }
                    .scrollsSideways(under: Self.fullWidth)
                }
            } else {
                form.scrollsSideways(under: Self.leastFormWidth)
                if isNarrow { noticesBelow(original: nil) }
            }
            Divider()
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: Bool.self) { $0.size.width < Self.fullWidth } action: { isNarrow = $0 }
        .sheet(item: $reviewing) { ReviewChangesSheet(model: $0) }
        .onAppear { schedulePreviewRefresh() }
        .onChange(of: design) {
            schedulePreviewRefresh()
            // A column put back and removed again is asked for again.
            draft.acknowledgedDrops.formIntersection(alteration.droppedColumns)
            draft.acknowledgedConversions.formIntersection(alteration.convertedColumns)
        }
        .onDisappear { previewTask?.cancel() }
    }

 /// Debounces the AI Schema Review re-run to once per typing pause
    /// instead of once per keystroke — `migrationPreview` runs `InsightEngine`
    /// over the whole harvested schema graph, the same cost class this
    /// codebase already debounces elsewhere for streaming markdown (100ms)
    /// and referenced-column prefetch (400ms); 400ms matches the latter since
    /// both are triggered by discrete keystrokes, not a token stream.
    private func schedulePreviewRefresh() {
        previewTask?.cancel()
        let current = design
        previewTask = Task {
            // nanoseconds, not Task.sleep(for:) — confirmed Swift runtime
            // crash risk in release builds (swiftlang/swift#86204, #84793;
 // not a style choice.
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            let insights = await migrationPreview(current)
            guard !Task.isCancelled else { return }
            previewInsights = insights
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "tablecells.badge.ellipsis").accessibilityHidden(true)
            Text(editingExisting == nil ? L("New Table") : L("Edit Table")).font(.headline)
            Spacer()
            if availableSchemas.count > 1 {
                Picker(L("Schema"), selection: Binding(
                    get: { design.database ?? availableSchemas.first ?? "public" },
                    set: { design.database = $0 }
                )) {
                    ForEach(availableSchemas, id: \.self) { schema in
                        Text(schema).tag(schema)
                    }
                }
                .frame(minWidth: 80, maxWidth: 140)
                // Moving an existing table to another schema is not a change
                // the designer makes.
                .disabled(editingExisting != nil)
            }
            HStack(spacing: 4) {
                Text(verbatim: editingExisting == nil ? "CREATE TABLE" : "ALTER TABLE")
                    .font(.caption).foregroundStyle(.secondary)
                TextField(L("table_name"), text: $draft.design.name)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(minWidth: 80, maxWidth: 220)
            }
            if editingExisting == nil, let onAnother {
                Button(action: onAnother) {
                    Image(systemName: "plus.rectangle.on.rectangle")
                }
                .buttonStyle(.borderless)
                .help(L("Design another new table, to create both together"))
                .accessibilityLabel(L("Design another new table, to create both together"))
            }
        }
        .lineLimit(1)
        .padding(10)
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                columnsSection
                Divider()
                indexesSection
                Divider()
                foreignKeysSection
                if editingExisting != nil, driver.changesConstraints {
                    Divider()
                    TableChecksSection(checks: $draft.design.checks, driver: driver)
                }
            }
            .padding(12)
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= Self.oneLineWidth } action: { isFormWide = $0 }
    }

 // MARK: - Columns

    private var columnsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(L("Columns"), systemImage: "list.bullet") {
                design.columns.append(ColumnDesign())
            }
            ForEach($draft.design.columns) { $column in
                columnRow($column)
            }
        }
    }

    /// The same fields in one line or two, so a field keeps the keyboard when
    /// the pane is resized.
    private func columnRow(_ column: Binding<ColumnDesign>) -> some View {
        let lines = isFormWide ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: 4))
        return HStack(spacing: 6) {
            lines {
                nameAndType(of: column)
                nullKeyAndDefault(of: column)
            }
            Button {
                design.columns.removeAll { $0.id == column.wrappedValue.id }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.red)
            .iconName(L("Remove"), spoken: L("Remove column \(column.wrappedValue.name)"))
        }
        .padding(.bottom, isFormWide ? 0 : 6)
    }

    private func nameAndType(of column: Binding<ColumnDesign>) -> some View {
        HStack(spacing: 6) {
            TextField(L("name"), text: column.name)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 80, maxWidth: 120)
            typeField(column.type)
        }
    }

    private func nullKeyAndDefault(of column: Binding<ColumnDesign>) -> some View {
        HStack(spacing: 6) {
            Toggle(L("Null"), isOn: allowsNull(column))
                .toggleStyle(.checkbox)
                .help(L("Allow NULL"))
                .disabled(refusesNull(column.wrappedValue))
            Toggle(L("PK"), isOn: column.isPrimaryKey)
                .toggleStyle(.checkbox)
                .help(L("Primary key"))
            TextField(L("default"), text: Binding(
                get: { column.wrappedValue.defaultValue ?? "" },
                set: { column.wrappedValue.defaultValue = $0.isEmpty ? nil : $0 }
            ))
            .textFieldStyle(.roundedBorder)
            .font(.system(.caption, design: .monospaced))
            .frame(minWidth: 50, maxWidth: .infinity)
            .help(column.wrappedValue.defaultValue ?? "")
        }
    }

    /// The change of a primary key also has its columns refuse NULL.
    private func refusesNull(_ column: ColumnDesign) -> Bool {
        editingExisting != nil && driver.changesConstraints && column.isPrimaryKey
    }

    private func allowsNull(_ column: Binding<ColumnDesign>) -> Binding<Bool> {
        guard refusesNull(column.wrappedValue) else { return column.isNullable }
        return .constant(false)
    }

    private func typeField(_ type: Binding<String>) -> some View {
        HStack(spacing: 2) {
            TextField(L("type"), text: type)
                .textFieldStyle(.roundedBorder)
                .font(.system(.caption, design: .monospaced))
                .frame(minWidth: 70, maxWidth: .infinity)
                .help(type.wrappedValue)
            // Fixed-size, indicator-less menu — the default borderless menu adds
 // its own arrow and stretches, breaking the row.
            Menu {
                ForEach(SQLTypes.types(for: driver), id: \.self) { candidate in
                    Button(candidate) { type.wrappedValue = candidate }
                }
            } label: {
                Image(systemName: "chevron.down").font(.caption2)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .iconName(L("Choose a type"))
            .frame(width: 18)
        }
    }

 // MARK: - Indexes

    private var indexesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(L("Indexes"), systemImage: "key") {
                design.indexes.append(IndexDesign())
            }
            if design.indexes.isEmpty {
                Text(L("No indexes")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach($draft.design.indexes) { $index in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        TextField(L("index_name"), text: $index.name)
                            .textFieldStyle(.roundedBorder)
                            .frame(minWidth: 80, maxWidth: 130)
                        TextField(L("columns (comma-separated)"), text: Binding(
                            get: { index.columns.joined(separator: ", ") },
                            set: { $index.columns.wrappedValue = splitList($0) }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        Toggle(L("Unique"), isOn: $index.isUnique)
                            .toggleStyle(.checkbox)
                        if isFormWide { constraintControl(of: $index) }
                        Button {
                            design.indexes.removeAll { $0.id == index.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .iconName(L("Remove"), spoken: L("Remove index \(index.name)"))
                        .foregroundStyle(.red)
                    }
                    // Beside the others it would leave the columns no room.
                    if !isFormWide { constraintControl(of: $index) }
                    // The one that is still to be made can have its name.
                    if index.isIncomplete {
                        Label(L("Incomplete, not used by any query"), systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(isFixed(index))
            }
        }
    }

    /// The index of a primary key follows the PK boxes, and an exclusion
    /// constraint is not changed here.
    private func isFixed(_ index: IndexDesign) -> Bool {
        index.constraint?.kind == .primaryKey || index.constraint?.kind == .exclusion
    }

    /// Which constraint an index belongs to. For a unique one that is a
    /// choice.
    @ViewBuilder
    private func constraintControl(of index: Binding<IndexDesign>) -> some View {
        switch index.wrappedValue.constraint?.kind {
        case .primaryKey: Text(L("Primary key")).font(.caption).foregroundStyle(.secondary)
        case .exclusion: Text(L("Exclusion constraint")).font(.caption).foregroundStyle(.secondary)
        case .unique, nil:
            if let original = editingExisting, driver.hasUniqueConstraints, index.wrappedValue.isUnique {
                let before = original.indexes.first { $0.id == index.wrappedValue.id }?.constraint
                Toggle(L("Constraint"), isOn: Binding(
                    get: { index.wrappedValue.constraint != nil },
                    set: { index.wrappedValue.constraint = $0 ? (before ?? IndexConstraint(kind: .unique)) : nil }
                ))
                .toggleStyle(.checkbox)
                .help(L("A unique constraint and not only a unique index"))
            }
        }
    }

 // MARK: - Foreign keys

    private var foreignKeysSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(L("Foreign Keys"), systemImage: "link") {
                design.foreignKeys.append(ForeignKeyDesign())
            }
            if design.foreignKeys.isEmpty {
                Text(L("No foreign keys")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach($draft.design.foreignKeys) { $fk in
                VStack(alignment: .leading, spacing: 4) {
                    if let name = fk.constraintName {
                        Text(name)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(name)
                    }
                    HStack(spacing: 6) {
                        // FK column is one of THIS table's columns.
                        suggestField(L("column"), text: $fk.column, width: 100,
                                     options: design.columns.map(\.name).filter { !$0.isEmpty })
                        Spacer()
                        Button {
                            design.foreignKeys.removeAll { $0.id == fk.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .iconName(L("Remove"), spoken: L("Remove foreign key on \(fk.column)"))
                        .foregroundStyle(.red)
                    }
                    // A line of its own: with the schema it would not fit
                    // beside the column in the pane of an existing table.
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.right").accessibilityHidden(true).foregroundStyle(.secondary)
                        referencedTableFields($fk)
                        // Referenced column from that table's columns (fetched).
                        suggestField(L("ref column"), text: $fk.referencedColumn, width: 110,
                                     options: refColumnCache[referencedTable(of: fk)] ?? [])
                            .task(id: referencedTable(of: fk)) {
                                let table = referencedTable(of: fk)
                                guard !table.name.isEmpty, refColumnCache[table] == nil else { return }
                                refColumnCache[table] = await columnsProvider(table)
                            }
                    }
                    ForEach(Array(fk.pairs.indices.dropFirst()), id: \.self) { place in
                        furtherPair(place, of: $fk)
                    }
                    WrappingBar(spacing: 6, startsAtLeading: true) {
                        HStack(spacing: 6) {
                            Text(L("ON DELETE")).font(.caption2).foregroundStyle(.secondary)
                            actionPicker($fk.onDelete)
                        }
                        HStack(spacing: 6) {
                            Text(L("ON UPDATE")).font(.caption2).foregroundStyle(.secondary)
                            actionPicker($fk.onUpdate)
                        }
                        Button {
                            fk.pairs.append(.init())
                        } label: {
                            Image(systemName: "plus.square.on.square")
                        }
                        .buttonStyle(.borderless)
                        .help(L("Add a column pair to this key"))
                        .accessibilityLabel(L("Add a column pair to this key"))
                    }
                }
                .padding(6)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    /// A key of several columns has one row more for each. The position comes
    /// from the row that was drawn, so it is checked against the key.
    private func furtherPair(_ place: Int, of key: Binding<ForeignKeyDesign>) -> some View {
        func field(_ part: WritableKeyPath<ForeignKeyDesign.Pair, String>) -> Binding<String> {
            Binding(
                get: { key.wrappedValue.pairs.indices.contains(place) ? key.wrappedValue.pairs[place][keyPath: part] : "" },
                set: { if key.wrappedValue.pairs.indices.contains(place) { key.wrappedValue.pairs[place][keyPath: part] = $0 } }
            )
        }
        return HStack(spacing: 6) {
            suggestField(L("column"), text: field(\.column), width: 100, options: design.columns.map(\.name).filter { !$0.isEmpty })
            Image(systemName: "arrow.right").accessibilityHidden(true).foregroundStyle(.secondary)
            suggestField(L("ref column"), text: field(\.referencedColumn), width: 110,
                         options: refColumnCache[referencedTable(of: key.wrappedValue)] ?? [])
            Button {
                if key.wrappedValue.pairs.indices.contains(place) { key.wrappedValue.pairs.remove(at: place) }
            } label: {
                Image(systemName: "minus.square")
            }
            .buttonStyle(.borderless)
            .help(L("Remove this column pair"))
            .accessibilityLabel(L("Remove this column pair"))
        }
    }

    /// The referenced table and its schema, each in a field of its own: a dot
    /// can be part of a name, so one field could not tell them apart. The
    /// menu lists the tables with their schemas and fills in both.
    @ViewBuilder
    private func referencedTableFields(_ key: Binding<ForeignKeyDesign>) -> some View {
        if driver != .sqlite, driver != .libsql {
            TextField(design.database ?? (driver == .mysql ? L("ref database") : L("ref schema")), text: Binding(
                get: { key.wrappedValue.referencedSchema ?? "" },
                set: { key.wrappedValue.referencedSchema = $0.isEmpty ? nil : $0 }
            ))
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 50, maxWidth: 90)
            .help(driver == .mysql ? L("ref database") : L("ref schema"))
        }
        HStack(spacing: 2) {
            TextField(L("ref table"), text: key.referencedTable)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 70, maxWidth: 120)
            suggestions(design.referenceChoices(among: referenceableTables), title: referenceTitle) { table in
                key.wrappedValue.referencedSchema = design.referencedSchema(for: table, driver: driver)
                key.wrappedValue.referencedTable = table.name
            }
        }
    }

    private func referenceTitle(_ table: TableRef) -> String {
        design.referencedSchema(for: table, driver: driver).map { "\($0).\(table.name)" } ?? table.name
    }

    private func referencedTable(of key: ForeignKeyDesign) -> TableRef {
        TableRef(database: key.referencedSchema ?? design.database, name: key.referencedTable)
    }

    /// A text field with a chevron menu of suggestions — type freely (for
    /// not-yet-created names) or pick a known one.
    private func suggestField(_ placeholder: String, text: Binding<String>, width: CGFloat, options: [String]) -> some View {
        HStack(spacing: 2) {
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 70, maxWidth: width)
            suggestions(options, title: { $0 }) { text.wrappedValue = $0 }
        }
    }

    @ViewBuilder
    private func suggestions<Option: Hashable>(
        _ options: [Option], title: @escaping (Option) -> String, choose: @escaping (Option) -> Void
    ) -> some View {
        if !options.isEmpty {
            Menu {
                ForEach(options, id: \.self) { option in
                    Button(title(option)) { choose(option) }
                }
            } label: {
                Image(systemName: "chevron.down").font(.caption2)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .iconName(L("Choose from a list"))
            .frame(width: 16)
        }
    }

    private func actionPicker(_ action: Binding<ForeignKeyAction?>) -> some View {
        Picker("", selection: action) {
            ForEach(ForeignKeyActionMatrix.choices(for: driver, current: action.wrappedValue), id: \.self) { candidate in
                Text(candidate?.rawValue ?? L("Unknown")).tag(candidate)
            }
        }
        .labelsHidden()
        .frame(minWidth: 80, maxWidth: 150)
    }

    // MARK: - Notices + footer

    /// What has to be settled or considered before the edits can be reviewed.
    private func noticesPane(original: TableDesign) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "checklist").accessibilityHidden(true)
                Text(L("Notices")).font(.headline)
            }
            .padding(10)
            Divider()
            // An edit can drop more columns than fit here, and each has its
            // own checkbox.
            ScrollView {
                if hasNotices {
                    noticesList(original: original)
                } else {
                    Text(L("No notices for these edits."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(.quaternary.opacity(0.15))
    }

    /// The same notices across the whole width, with a scroll bar once they
    /// would take more than their share of a small window. The reason is with
    /// them: a pane can be as low as 190 points, and two lines more in the
    /// footer, which does not scroll, would push its buttons out of the pane.
    /// - Parameter original: nil for a new table, which has only the reason.
    @ViewBuilder
    private func noticesBelow(original: TableDesign?) -> some View {
        let reason = self.reason
        let listed = hasNotices ? original : nil
        if reason != nil || listed != nil {
            Divider()
            CappedScrollView(limit: 160, least: 44) {
                VStack(alignment: .leading, spacing: 0) {
                    if let reason { reason.padding(.horizontal, 10).padding(.top, 6) }
                    if let listed { noticesList(original: listed) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
            }
            .background(.quaternary.opacity(0.15))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L("Notices"))
        }
    }

    private var hasNotices: Bool {
        let alteration = self.alteration
        return !alteration.blocked.isEmpty || !alteration.droppedColumns.isEmpty || !alteration.convertedColumns.isEmpty
            || alteration.unsavedGrid != nil || !previewInsights.isEmpty
    }

    private func noticesList(original: TableDesign) -> some View {
        let alteration = self.alteration
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(alteration.blocked) { edit in
                blockedEditRow(edit, original: original)
            }
            if let table = alteration.unsavedGrid {
                AccessNote(text: unsavedGridMessage(table), symbol: "tablecells", color: .orange)
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
            }
            ForEach(alteration.droppedColumns, id: \.self) { column in
                dropToggle(column)
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
                ForEach(alteration.notes(ofRemoving: column), id: \.self) { note in
                    AccessNote(text: note, symbol: "exclamationmark.triangle", color: .orange)
                        .padding(.leading, 28)
                        .padding(.trailing, 10)
                        .padding(.top, 4)
                }
            }
            ForEach(alteration.convertedColumns, id: \.self) { column in
                conversionToggle(column)
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
            }
            // AI Schema Review — findings this edit would introduce,
            // compared against the currently harvested schema. Debounced via
            // `schedulePreviewRefresh`, not called live here.
            ForEach(previewInsights) { insight in
                VStack(alignment: .leading, spacing: 2) {
                    AccessNote(
                        text: insight.title, symbol: insightIcon(insight.severity), color: insightColor(insight.severity),
                        font: .caption.weight(.semibold)
                    )
                    Text(insight.detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func blockedEditRow(_ edit: BlockedEdit, original: TableDesign) -> some View {
        BlockedEditRow(message: blockedEditMessage(edit)) {
            design = edit.reverted(in: design, original: original)
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
    }

    private func dropToggle(_ column: String) -> some View {
        tick(column, in: $draft.acknowledgedDrops) {
            let question = L("Delete column \"\(column)\" and its data")
            AccessNote(text: question, symbol: "trash", color: .red).accessibilityLabel(question)
        }
    }

    private func conversionToggle(_ column: String) -> some View {
        tick(column, in: $draft.acknowledgedConversions) {
            Text(L("Convert the values of column \"\(column)\""))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func tick(_ column: String, in ticked: Binding<Set<String>>, @ViewBuilder label: () -> some View) -> some View {
        Toggle(isOn: Binding(
            get: { ticked.wrappedValue.contains(column) },
            set: { isOn in
                if isOn { ticked.wrappedValue.insert(column) } else { ticked.wrappedValue.remove(column) }
            }
        ), label: label)
        .toggleStyle(.checkbox)
        .font(.caption)
    }

    /// Why Review Changes is not to be had, or was refused. Which edits of an
    /// existing table cannot be applied is in its notices. On a read-only
    /// connection no tick and no other name helps.
    private var reason: AccessNote? {
        if isReadOnly { return AccessNote(text: ReadOnlyText.reason, symbol: "lock.fill", color: .secondary) }
        if let first = design.validationErrors.first {
            return AccessNote(text: designErrorMessage(first), symbol: "exclamationmark.triangle", color: .orange)
        }
        if editingExisting == nil, let edit = alteration.blocked.first {
            return AccessNote(text: blockedEditMessage(edit), symbol: "exclamationmark.triangle", color: .orange)
        }
        let ticks = alteration.missingTicks(acknowledging: draft.acknowledgedDrops, conversions: draft.acknowledgedConversions)
        if let ticks { return AccessNote(text: ticks, symbol: "checklist", color: .secondary) }
        guard let reviewError else { return nil }
        return AccessNote(text: reviewError, symbol: "xmark.octagon.fill", color: .red)
    }

    private var footer: some View {
        WrappingBar(spacing: 10) {
            HStack(spacing: 0) {
                if !isNarrow { reason }
            }
            if !others.isEmpty {
                Toggle(L("Together with: \(others.joined(separator: ", "))"), isOn: $draft.isReviewedTogether)
                    .toggleStyle(.checkbox)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(L("One review for the edits of these tables too, in the order in which they can run"))
            }
            Button(L("Cancel")) { onCancel() }
                .keyboardShortcut(.cancelAction)
            Button(L("Review Changes…")) {
                let opened = review(design) {
                    reviewing = nil
                    onClose()
                }
                reviewing = opened
                reviewError = opened == nil ? L("No connection") : nil
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .accessibilityHint(L("Shows the SQL before anything is saved."))
            .disabled(!canReview)
            .startsWrite()
        }
        .padding(10)
    }

    private func sectionHeader(_ title: String, systemImage: String, add: @escaping () -> Void) -> some View {
        HStack {
            Label(title, systemImage: systemImage).font(.subheadline).fontWeight(.semibold)
            Spacer()
            Button(action: add) {
                Image(systemName: "plus.circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L("Add"))
        }
    }

    private var alteration: AlterationReview { alterReview(design) }

    private var canReview: Bool {
        guard design.isValid else { return false }
        if editingExisting != nil, !hasStatements(design), !(draft.isReviewedTogether && !others.isEmpty) { return false }
        return alteration.allowsApply(
            acknowledging: draft.acknowledgedDrops, conversions: draft.acknowledgedConversions
        )
    }

    private func splitList(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // Same severity → icon/color mapping as InsightPanelView, for visual consistency.
    private func insightIcon(_ severity: Insight.Severity) -> String {
        switch severity {
        case .critical: "exclamationmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "lightbulb"
        }
    }

    private func insightColor(_ severity: Insight.Severity) -> Color {
        switch severity {
        case .critical: .red
        case .warning: .orange
        case .info: .blue
        }
    }
}
