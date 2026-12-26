import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI
import UniformTypeIdentifiers

/// The Import CSV tab: a file, a table, where each column of the file goes,
/// and a look at the first rows as they are stored.
struct ImportCSVSheet: View {
    @Bindable var model: ImportCSVModel
    let tables: [SchemaObject]
    let loadTarget: (SchemaObject) async -> ImportTarget
    /// The schemas that a new table can go into.
    var schemas: [String] = []
    /// The statement of a new table, nil on an engine where none can be made.
    var creation: ((TableDesign) -> String)?
    let onImport: () -> Void
    /// Removes a table that a failed import left behind.
    var onRemove: (SchemaObject) -> Void = { _ in }
    /// Close this tool tab.
    let onClose: () -> Void

    @State private var showsMoreOptions = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "square.and.arrow.down").accessibilityHidden(true)
                Text(L("Import CSV")).font(.headline)
                Spacer()
            }
            .padding(10)
            Divider()

            HStack(alignment: .top, spacing: 0) {
                ScrollView { optionsColumn }
                    .frame(width: 320)
                Divider()
                mappingColumn
            }
            .scrollsSideways(under: neededWidth)
            // The result is about the file and the table it was started with.
            .disabled(model.isRunning)
            Divider()
            notes
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            // There is nothing else to choose.
            if tables.isEmpty, creation != nil, model.newTable == nil { model.chooseNewTable(schemas: schemas) }
        }
        // What the file sets there must not stay hidden.
        .onChange(of: model.nullMarker.isEmpty, initial: true) { if !model.nullMarker.isEmpty { showsMoreOptions = true } }
    }

    /// The width from which the names and the menus of the columns fit.
    private var neededWidth: CGFloat {
        if model.newTable != nil { return ImportCSVNewTableColumns.tabWidth }
        return model.table == nil ? 700 : 780
    }

    // MARK: - Options

    private var optionsColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                pickFile()
            } label: {
                Label(model.url?.lastPathComponent ?? L("Choose File…"), systemImage: "doc")
                    .lineLimit(1)
            }

            if let file = model.file, file.namesItsEncoding {
                LabeledContent(L("Encoding")) { Text(Self.label(of: file.encoding)) }
            } else {
                Picker(L("Encoding"), selection: Binding(
                    get: { model.encoding }, set: { model.choose(encoding: $0) }
                )) {
                    ForEach(CSVFile.Encoding.allCases, id: \.self) { encoding in
                        Text(Self.label(of: encoding)).tag(encoding)
                    }
                }
                .disabled(model.url == nil)
            }

            Picker(L("Delimiter"), selection: Binding(
                get: { model.delimiter }, set: { model.choose(delimiter: $0) }
            )) {
                ForEach(CSVFile.delimiters, id: \.self) { delimiter in
                    Text(Self.label(of: delimiter)).tag(delimiter)
                }
            }

            Toggle(L("First row is header"), isOn: $model.hasHeader)

            if let count = model.file?.protectedValueCount, count > 0 {
                VStack(alignment: .leading, spacing: 2) {
                    Toggle(L("Remove the apostrophe before =, +, - and @"), isOn: $model.removesFormulaProtection)
                    Text(L("Values that start like '=, '+, '- or '@: \(count). An export adds the apostrophe so that a spreadsheet does not run the value as a formula."))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Picker(L("Target table"), selection: Binding(
                get: { model.newTable == nil ? model.table?.id : Self.newTable },
                set: { id in
                    if id == Self.newTable { return model.chooseNewTable(schemas: schemas) }
                    Task { await model.choose(tables.first { $0.id == id }, target: loadTarget) }
                }
            )) {
                Text(L("Select…")).tag(String?.none)
                if creation != nil {
                    Text(L("New table")).tag(Optional(Self.newTable))
                    Divider()
                }
                ForEach(tables) { table in
                    Text(table.name).tag(Optional(table.id))
                }
            }

            if let table = model.newTable { newTableOptions(table) }
            if !model.ways.isEmpty { wayPicker }

            DisclosureGroup(L("More options"), isExpanded: $showsMoreOptions) {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent(L("Text for NULL")) {
                        TextField(L("Text for NULL"), text: $model.nullMarker, prompt: Text(L("None"))).labelsHidden()
                    }
                    .help(L("A field with exactly this text is imported as NULL."))
                    // DynamoDB takes one item per statement.
                    if CSVImporter.batchSize(on: model.driver) > 1 {
                        let size = Binding { model.batchSize ?? CSVImporter.batchSize(on: model.driver) } set: { model.batchSize = $0 }
                        Stepper(value: size, in: 1...1000, step: 10) {
                            LabeledContent(L("Rows per INSERT")) { Text(verbatim: "\(size.wrappedValue)").monospacedDigit() }
                        }
                    }
                }
                .padding(.top, 6)
            }

            if model.isReading {
                ProgressView().controlSize(.small)
            } else if let rows = model.rows {
                Text(L("\(rows.count) data rows")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// No object has an empty identifier.
    private nonisolated static let newTable = ""

    @ViewBuilder
    private func newTableOptions(_ table: ImportCSVNewTable) -> some View {
        @Bindable var table = table
        LabeledContent(L("Table name")) { TextField(L("Table name"), text: $table.name).labelsHidden() }
        if schemas.count > 1 {
            Picker(L("Schema"), selection: $table.schema) {
                ForEach(schemas, id: \.self) { Text($0).tag(Optional($0)) }
            }
        }
        if model.isReadingTypes {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(L("Reading every row to find the types…")).font(.caption).foregroundStyle(.secondary)
            }
        } else if !table.profiles.isEmpty {
            caption(L("The suggested types fit every value: all \(model.rows?.count ?? 0) rows were read. Numbers that start with 0 stay text."))
        }
    }

    @ViewBuilder
    private var wayPicker: some View {
        if model.ways.count > 1 {
            Picker(L("Import mode"), selection: Binding(get: { model.way }, set: { model.choose(way: $0) })) {
                ForEach(model.ways, id: \.self) { Text(Self.label(of: $0)).tag($0) }
            }
        }
        if let key = model.key {
            Picker(L("Key columns"), selection: Binding(get: { key }, set: { model.choose(way: model.way, key: $0) })) {
                ForEach(model.keys, id: \.self) { key in
                    let columns = key.columns.joined(separator: ", ")
                    Text(verbatim: "\(model.isPrimary(key) ? L("Primary key") : key.name ?? L("Unique")) (\(columns))").tag(key)
                }
            }
        }
        if model.way == .replace {
            caption(L("Every row of the table is deleted, then the rows of the file are added. Triggers run for both, and foreign keys can delete or change rows in other tables. If the import fails or is stopped, the earlier rows are still there."), systemImage: "trash", tint: .red)
        } else if model.way == .update {
            caption(L("Rows with the same key get the values of the file, and columns that are not imported stay as they are. An empty field that is imported as NULL clears the value in the table. The other rows are added."))
        } else if model.way == .skip {
            caption(L("Rows of the file whose key is in the table are left out. The others are added."))
        }
        if let reason = model.missingWaysReason() { caption(reason) }
    }

    private func caption(_ text: String, systemImage: String = "info.circle", tint: Color = .secondary) -> some View {
        Label { Text(text) } icon: { Image(systemName: systemImage).foregroundStyle(tint) }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func label(of way: ImportCSVModel.Way) -> String {
        switch way {
        case .add: L("Add rows only")
        case .update: L("Update rows by key")
        case .skip: L("Skip rows by key")
        case .replace: L("Replace the content")
        }
    }

    private static func label(of delimiter: Character) -> String {
        switch delimiter {
        case ",": L("Comma ( , )")
        case ";": L("Semicolon ( ; )")
        default: L("Tab")
        }
    }

    private static func label(of encoding: CSVFile.Encoding) -> String {
        switch encoding {
        case .utf8: "UTF-8"
        case .utf16LittleEndian: "UTF-16"
        case .utf16BigEndian: "UTF-16 BE"
        case .windows1252: L("Western (Windows Latin 1)")
        case .macRoman: L("Western (Mac OS Roman)")
        }
    }

    // MARK: - Mapping + preview

    private var mappingColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Column mapping")).font(.subheadline).fontWeight(.semibold)
            if (model.table == nil && model.newTable == nil) || model.file == nil {
                Text(L("Choose a file and a target table to map their columns")).font(.caption).foregroundStyle(.secondary)
            } else if model.isLoadingColumns {
                ProgressView().controlSize(.small)
            } else if let table = model.newTable {
                ScrollView { ImportCSVNewTableColumns(model: model, table: table) }
                    .frame(maxHeight: 260)
                if let creation { ImportCSVNewTableStatement(sql: creation(table.design)) }
            } else if model.tableColumns.isEmpty {
                Text(L("The columns of the table could not be read. Choose the table again.")).font(.caption)
            } else {
                ScrollView {
                    let hasEmptyFields = model.targets.indices.contains { !model.emptyFieldChoices(for: $0).isEmpty }
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                        GridRow {
                            Text(L("In the file")).frame(maxWidth: .infinity, alignment: .leading)
                            Text(L("In the table"))
                            if hasEmptyFields { Text(L("Empty fields")) }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        let names = model.sourceColumns, tableColumns = model.tableColumns.map(\.name)
                        ForEach(model.targets.indices, id: \.self) { index in
                            ColumnRow(
                                model: model, index: index, name: names[index], tableColumns: tableColumns,
                                target: model.targets[index], emptyFields: model.emptyFieldValue(for: index),
                                emptyFieldChoices: model.emptyFieldChoices(for: index)
                            )
                        }
                    }
                    .padding(.trailing, 6)
                }
                .frame(maxHeight: 260)
            }
            // Shown before a table is picked: it tells whether the delimiter
            // and the encoding are right.
            if !model.previewRows.isEmpty {
                Divider()
                previewTable
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var previewTable: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Preview")).font(.caption).foregroundStyle(.secondary)
            ScrollView([.horizontal, .vertical]) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                    previewRow(model.sourceColumns).fontWeight(.semibold)
                    ForEach(Array(model.previewRows.enumerated()), id: \.offset) { _, fields in
                        previewRow(fields)
                    }
                }
                .font(.system(.caption, design: .monospaced))
                .padding(6)
            }
            .frame(maxHeight: 140)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func previewRow(_ fields: [String?]) -> some View {
        GridRow {
            ForEach(fields.indices, id: \.self) { index in
                // A field can hold a whole file.
                Text((fields[index] ?? "NULL").prefix(200))
                    .lineLimit(1)
                    .foregroundStyle(fields[index] == nil ? .tertiary : .primary)
                    .opacity(isLeftOut(index) ? 0.4 : 1)
            }
        }
    }

    private func isLeftOut(_ index: Int) -> Bool {
        !model.tableColumns.isEmpty && (!model.targets.indices.contains(index) || model.targets[index] == nil)
    }

    @ViewBuilder
    private var notes: some View {
        let notes = model.notes()
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(notes, id: \.self) { note in
                    Label {
                        Text(note.text).textSelection(.enabled)
                    } icon: {
                        Image(systemName: note.isBlocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(note.isBlocking ? .red : .orange)
                    }
                }
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.horizontal, .top], 10)
        }
    }

    private var footer: some View {
        HStack {
            if model.isRunning {
                ImportProgress(model: model)
            } else if let result = model.outcome {
                Label {
                    Text(result.text).textSelection(.enabled)
                } icon: {
                    switch result.kind {
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                    case .cancelled: Image(systemName: "minus.circle").foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                if let table = result.leftTable { Button(L("Remove Table…")) { onRemove(table) }.startsWrite() }
            }
            Spacer()
            if model.isRunning {
                Button(L("Stop")) { model.stop() }
            } else {
                Button(model.outcome?.kind == .done ? L("Close") : L("Cancel")) { onClose() }
                    .keyboardShortcut(.cancelAction)
            }
            Button(L("Import"), action: onImport)
                // No default button: this is a tab, and Return in the sidebar or
                // in another pane must not write the rows.
                .buttonStyle(.borderedProminent)
                .disabled(!model.canImport)
                .startsWrite()
        }
        .padding(10)
    }

    // MARK: - Actions

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.commaSeparatedText, .tabSeparatedText, .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.open(url)
    }
}

/// One column of the file. It gets what it shows as values: a menu can ask for
/// its selection once more after a file with fewer columns was read, and only
/// the rows that a choice changes are drawn again.
private struct ColumnRow: View {
    let model: ImportCSVModel
    let index: Int
    let name: String
    let tableColumns: [String]
    let target: String?
    let emptyFields: CSVImporter.EmptyFieldValue
    let emptyFieldChoices: [CSVImporter.EmptyFieldValue]

    var body: some View {
        GridRow {
            Text(name)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(1)
                .help(name)
            Picker(name, selection: Binding(get: { target }, set: { model.choose(target: $0, for: index) })) {
                Text(L("(do not import)")).tag(String?.none)
                ForEach(tableColumns, id: \.self) { Text($0).tag(Optional($0)) }
            }
            .frame(width: 170, alignment: .leading)
            ImportCSVEmptyFields(value: emptyFields, choices: emptyFieldChoices) { model.choose(emptyFields: $0, for: index) }
        }
        .labelsHidden()
    }
}

/// What the empty fields of a column are stored as, nothing for one without.
struct ImportCSVEmptyFields: View {
    let value: CSVImporter.EmptyFieldValue
    let choices: [CSVImporter.EmptyFieldValue]
    let onChoose: (CSVImporter.EmptyFieldValue) -> Void

    var body: some View {
        Group {
            if choices == [.null] {
                Text(Self.label(of: .null)).foregroundStyle(.secondary)
            } else if !choices.isEmpty {
                Picker(L("Empty fields"), selection: Binding(get: { value }, set: { onChoose($0) })) {
                    ForEach(choices, id: \.self) { Text(Self.label(of: $0)).tag($0) }
                }
                .fixedSize()
            }
        }
        .labelsHidden()
    }

    private static func label(of value: CSVImporter.EmptyFieldValue) -> String {
        switch value {
        case .null: "NULL"
        case .text: L("Empty text")
        case .asWritten: L("NULL, \"\" as empty text")
        }
    }
}

/// A view of its own, so that a finished batch redraws nothing else. Once all
/// rows were sent, how long the server takes with them is not known.
private struct ImportProgress: View {
    let model: ImportCSVModel

    var body: some View {
        if let done = model.rowsDone, let total = model.rows?.count, done < total {
            ProgressView(value: Double(min(done, total)), total: Double(max(total, 1))).frame(width: 160)
            Text(L("\(done) of \(total) rows")).font(.callout).monospacedDigit()
        } else {
            ProgressView().controlSize(.small)
            if model.rowsDone != nil {
                Text(model.way.comparesKeys ? L("Comparing with the table and saving…") : L("Saving…")).font(.callout)
            }
        }
    }
}
