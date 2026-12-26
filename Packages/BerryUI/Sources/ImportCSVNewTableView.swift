import BerryCore
import SwiftUI

/// The columns of the new table beside those of the file.
struct ImportCSVNewTableColumns: View {
    /// The width of the tab from which every column has room for its content.
    nonisolated static let tabWidth: CGFloat = 880

    let model: ImportCSVModel
    @Bindable var table: ImportCSVNewTable

    var body: some View {
        let names = model.sourceColumns
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow {
                Text(L("In the file"))
                Text(L("Name"))
                Text(L("Type"))
                Text(verbatim: "NULL").help(L("The column takes NULL"))
                Text(L("Primary key"))
            }
            .font(.caption).foregroundStyle(.secondary)
            ForEach(table.columns.indices, id: \.self) { index in
                if names.indices.contains(index), table.columns.indices.contains(index) {
                    row(index, name: names[index])
                    emptyFields(of: index)
                }
            }
        }
        .labelsHidden()
        .padding(.trailing, 6)
    }

    /// A menu can ask for its selection once more after a file with fewer
    /// columns was read, so it gets values that were taken before.
    private func row(_ index: Int, name: String) -> some View {
        let kind = table.kind(of: index)
        let kinds = table.kinds(of: index).map { (kind: $0, type: table.type(of: index, as: $0) ?? "") }
        let column = Binding(
            get: { table.columns.indices.contains(index) ? table.columns[index] : .init(name: "") },
            set: { if table.columns.indices.contains(index) { table.columns[index] = $0 } }
        )
        let isIncluded = column.wrappedValue.isIncluded
        // Only spoken, where nothing else says which column it is.
        func label(_ text: String) -> String { "\(name): \(text)" }
        return GridRow {
            HStack(spacing: 6) {
                Toggle(name, isOn: column.isIncluded)
                Text(name).font(.system(.callout, design: .monospaced)).lineLimit(1)
            }
            .frame(minWidth: 90, maxWidth: 160, alignment: .leading)
            .help(name)
            TextField(L("Name"), text: column.name)
                .font(.system(.callout, design: .monospaced))
                .frame(minWidth: 90)
                .disabled(!isIncluded)
            Picker(label(L("Type")), selection: Binding(get: { kind }, set: { column.wrappedValue.chosenKind = $0 })) {
                ForEach(kinds, id: \.kind) { choice in
                    Text(verbatim: "\(Self.label(of: choice.kind)) (\(choice.type))").tag(choice.kind)
                }
            }
            .frame(width: 210)
            .help(table.type(of: index, as: kind) ?? "")
            .disabled(!isIncluded || table.profiles.isEmpty)
            Toggle(label(L("The column takes NULL")), isOn: Binding(
                get: { column.wrappedValue.isNullable && !column.wrappedValue.isKey }, set: { column.wrappedValue.isNullable = $0 }
            ))
            .disabled(!isIncluded || column.wrappedValue.isKey)
            Toggle(label(L("Primary key")), isOn: column.isKey).disabled(!isIncluded)
        }
    }

    /// Below the column that it is about: beside it, the menu would leave the
    /// type too little room.
    @ViewBuilder
    private func emptyFields(of index: Int) -> some View {
        let choices = model.emptyFieldChoices(for: index)
        if choices.count > 1 {
            GridRow {
                Color.clear.frame(width: 0, height: 0)
                HStack(spacing: 6) {
                    Text(L("Empty fields")).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                    ImportCSVEmptyFields(value: model.emptyFieldValue(for: index), choices: choices) {
                        model.choose(emptyFields: $0, for: index)
                    }
                    .controlSize(.small)
                }
                .gridCellColumns(4)
            }
        }
    }

    private static func label(of kind: CSVValueKind) -> String {
        switch kind {
        case .wholeNumber: L("Whole number")
        case .decimal: L("Decimal number")
        case .floating: L("Floating point number")
        case .trueOrFalse: L("True or false")
        case .date: L("Date")
        case .time: L("Time")
        case .dateTime: L("Date and time")
        case .instant: L("Date and time with offset")
        case .text: L("Text")
        }
    }
}

/// The statement as it will run, to be read before it does.
struct ImportCSVNewTableStatement: View {
    let sql: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("This statement creates the table before the rows are added:")).font(.caption).foregroundStyle(.secondary)
            ScrollView([.horizontal, .vertical]) {
                Text(verbatim: sql)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            }
            .frame(maxHeight: 120)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}
