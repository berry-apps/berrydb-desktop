import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI
import UniformTypeIdentifiers

/// CSV import: pick a file, choose the target table, map source columns
/// to table columns, and run. The whole import is transactional; failures are
/// reported by source line. Small enough to fit without internal scrolling
/// except the (bounded) mapping list.
struct ImportCSVSheet: View {
    let tables: [SchemaObject]
    let loadColumns: (SchemaObject) async -> [ColumnInfo]
    let onImport: (_ records: [CSVParser.Record], _ file: URL, _ table: SchemaObject,
                   _ mapping: [CSVImporter.ColumnMapping], _ batchSize: Int) async -> ImportOutcome

 /// Close this tool tab.
    let onClose: () -> Void

    @State private var model: ImportCSVModel
    @State private var batchSize = 100
    @State private var selectedTable: SchemaObject?
    @State private var mappings: [MappingRow] = []
    @State private var result: ImportOutcome?
    @State private var isRunning = false

    struct MappingRow: Identifiable {
        let id = UUID()
        let tableColumn: String
        let catalogType: String
        var sourceIndex: Int?
    }

    init(
        tables: [SchemaObject], loadColumns: @escaping (SchemaObject) async -> [ColumnInfo],
        onImport: @escaping ([CSVParser.Record], URL, SchemaObject, [CSVImporter.ColumnMapping], Int) async -> ImportOutcome,
        onClose: @escaping () -> Void, model: ImportCSVModel? = nil
    ) {
        self.tables = tables
        self.loadColumns = loadColumns
        self.onImport = onImport
        self.onClose = onClose
        _model = State(initialValue: model ?? ImportCSVModel())
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "square.and.arrow.down")
                Text(L("Import CSV")).font(.headline)
                Spacer()
            }
            .padding(10)
            Divider()

            HStack(alignment: .top, spacing: 0) {
                optionsColumn
                    .frame(width: 320, alignment: .leading)
                Divider()
                mappingColumn
            }
            // The result is about the file and the table it was started with.
            .disabled(isRunning)
            Divider()
            notes
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.sourceColumns) { rebuildMappings() }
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

            // Only when it is needed: nearly every file is UTF-8 or says what
            // it is.
            if model.asksForEncoding {
                Picker(L("Encoding"), selection: Binding(
                    get: { model.encoding }, set: { model.choose(encoding: $0) }
                )) {
                    ForEach(CSVFile.Encoding.allCases, id: \.self) { encoding in
                        Text(Self.label(of: encoding)).tag(encoding)
                    }
                }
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

            HStack {
                Text(L("Rows per INSERT"))
                Stepper(value: $batchSize, in: 1...1000, step: 10) {
                    Text(verbatim: "\(batchSize)")
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 46, alignment: .trailing)
                }
            }

            Picker(L("Target table"), selection: Binding(
                get: { selectedTable?.id },
                set: { id in selectedTable = tables.first { $0.id == id }; loadTable() }
            )) {
                Text(L("Select…")).tag(String?.none)
                ForEach(tables) { table in
                    Text(table.name).tag(Optional(table.id))
                }
            }

            if model.isReading {
                ProgressView().controlSize(.small)
            } else if model.file != nil {
                Text(L("\(model.rows.count) data rows")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(12)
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
        case .windows1252: L("Western (Windows Latin 1)")
        case .macRoman: L("Western (Mac OS Roman)")
        }
    }

    // MARK: - Mapping + preview

    private var mappingColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Column mapping")).font(.subheadline).fontWeight(.semibold)
            if selectedTable == nil {
                Text(L("Pick a target table to map columns")).font(.caption).foregroundStyle(.secondary)
            } else if mappings.isEmpty {
                ProgressView().controlSize(.small)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach($mappings) { $row in
                            HStack {
                                Text(row.tableColumn)
                                    .font(.system(.callout, design: .monospaced))
                                    .frame(width: 150, alignment: .leading)
                                Image(systemName: "arrow.left").foregroundStyle(.secondary)
                                Picker("", selection: $row.sourceIndex) {
                                    Text(L("(skip)")).tag(Int?.none)
                                    ForEach(sourceColumns.indices, id: \.self) { index in
                                        Text(sourceColumns[index]).tag(Optional(index))
                                    }
                                }
                                .labelsHidden()
                            }
                        }
                    }
                    .padding(.trailing, 6)
                }
                .frame(maxHeight: 220)
            }
            // Shown before a table is picked: it tells whether the delimiter
            // and the encoding are right.
            if !model.rows.isEmpty {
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
                    previewRow(sourceColumns).fontWeight(.semibold)
                    ForEach(Array(model.previewRows.enumerated()), id: \.offset) { _, record in
                        previewRow(record.fields)
                    }
                }
                .font(.system(.caption, design: .monospaced))
                .padding(6)
            }
            .frame(maxHeight: 140)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func previewRow(_ fields: [String]) -> some View {
        GridRow {
            ForEach(fields.indices, id: \.self) { index in
                // A field can hold a whole file.
                Text(String(fields[index].prefix(200))).lineLimit(1)
            }
        }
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
            if let result {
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
            }
            Spacer()
            Button(result?.kind == .done ? L("Close") : L("Cancel")) { onClose() }
                .keyboardShortcut(.cancelAction)
            Button {
                runImport()
            } label: {
                if isRunning {
                    ProgressView().controlSize(.small)
                } else {
                    Text(L("Import"))
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(!canImport || isRunning)
        }
        .padding(10)
    }

    // MARK: - Derived

    private var sourceColumns: [String] { model.sourceColumns }

    private var canImport: Bool {
        guard selectedTable != nil, model.canImport else { return false }
        // Imported again, the rows would be in the table twice. Another file
        // or table clears the result.
        if let result, result.kind == .done { return false }
        return mappings.contains { $0.sourceIndex != nil }
    }

    // MARK: - Actions

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.commaSeparatedText, .tabSeparatedText, .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        result = nil
        model.open(url)
    }

    private func loadTable() {
        result = nil
        guard let selectedTable else { return }
        mappings = []
        Task {
            let columns = await loadColumns(selectedTable)
            await MainActor.run {
                // Another table was picked while this one's columns were read.
                guard self.selectedTable?.id == selectedTable.id else { return }
                mappings = columns.map {
                    MappingRow(tableColumn: $0.name, catalogType: $0.declaredType, sourceIndex: nil)
                }
                autoMatch()
            }
        }
    }

    private func rebuildMappings() {
        guard selectedTable != nil, !mappings.isEmpty else { return }
        autoMatch()
    }

    /// Auto-maps each table column to a source column with a matching name.
    private func autoMatch() {
        let source = sourceColumns
        mappings = mappings.map { row in
            var updated = row
            updated.sourceIndex = source.firstIndex {
                $0.caseInsensitiveCompare(row.tableColumn) == .orderedSame
            }
            return updated
        }
    }

    private func runImport() {
        guard canImport, let selectedTable, let file = model.url, !isRunning else { return }
        let mapping = mappings.compactMap { row -> CSVImporter.ColumnMapping? in
            guard let index = row.sourceIndex else { return nil }
            return CSVImporter.ColumnMapping(
                csvIndex: index, tableColumn: row.tableColumn, catalogType: row.catalogType
            )
        }
        // Taken now, with the file and the mapping.
        let rows = model.rowsToImport()
        let batchSize = batchSize
        isRunning = true
        result = nil
        Task {
            result = await onImport(await rows.value, file, selectedTable, mapping, batchSize)
            isRunning = false
        }
    }
}
