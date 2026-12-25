import BerryCore
import SwiftUI

/// The columns of the new table beside those of the file.
struct ImportCSVNewTableColumns: View {
    let model: ImportCSVModel
    @Bindable var table: ImportCSVNewTable

    var body: some View {
        let names = model.sourceColumns
        let hasEmptyFields = table.columns.indices.contains { !model.emptyFieldChoices(for: $0).isEmpty }
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow {
                Text(L("In the file"))
                Text(L("Name"))
                Text(L("Type"))
                Text(verbatim: "NULL").help(L("The column takes NULL"))
                Text(L("Key")).help(L("Primary key"))
                if hasEmptyFields { Text(L("Empty fields")) }
            }
            .font(.caption).foregroundStyle(.secondary)
            ForEach(table.columns.indices, id: \.self) { index in
                if names.indices.contains(index) { row(index, name: names[index]) }
            }
        }
        .labelsHidden()
        .padding(.trailing, 6)
    }

    private func row(_ index: Int, name: String) -> some View {
        let column = Binding(
            get: { table.columns.indices.contains(index) ? table.columns[index] : .init(name: "") },
            set: { if table.columns.indices.contains(index) { table.columns[index] = $0 } }
        )
        let isIncluded = column.wrappedValue.isIncluded
        return GridRow {
            HStack(spacing: 6) {
                Toggle(name, isOn: column.isIncluded)
                Text(name).font(.system(.callout, design: .monospaced)).lineLimit(1)
            }
            .frame(maxWidth: 160, alignment: .leading)
            .help(name)
            TextField(L("Name"), text: column.name)
                .font(.system(.callout, design: .monospaced))
                .frame(minWidth: 90)
                .disabled(!isIncluded)
            Picker(L("Type"), selection: Binding(get: { table.kind(of: index) }, set: { column.wrappedValue.chosenKind = $0 })) {
                ForEach(table.kinds(of: index), id: \.self) { kind in
                    Text(verbatim: "\(Self.label(of: kind)) (\(table.type(of: index, as: kind) ?? ""))").tag(kind)
                }
            }
            .frame(width: 210)
            .disabled(!isIncluded || table.profiles.isEmpty)
            Toggle(L("The column takes NULL"), isOn: Binding(
                get: { column.wrappedValue.isNullable && !column.wrappedValue.isKey }, set: { column.wrappedValue.isNullable = $0 }
            ))
            .disabled(!isIncluded || column.wrappedValue.isKey)
            Toggle(L("Primary key"), isOn: column.isKey).disabled(!isIncluded)
            ImportCSVEmptyFields(model: model, index: index)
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
