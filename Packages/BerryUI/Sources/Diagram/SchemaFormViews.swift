import BerryCore
import BerryDriverKit
import SwiftUI

/// Asks for a table, a column or a foreign key. Its button plans the change
/// and sends nothing.
struct SchemaFormSheet: View {
    let form: SchemaForm

    var body: some View {
        switch form {
        case .table(let form): SchemaTableFormView(form: form)
        case .column(let form): SchemaColumnFormView(form: form)
        case .key(let form): SchemaKeyFormView(form: form)
        }
    }
}

/// The frame that the three forms have in common.
private struct SchemaFormFrame<Fields: View>: View {
    let title: String
    let action: String
    let canSave: Bool
    let onSave: () -> Void
    @ViewBuilder let fields: Fields
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).font(.headline)
            fields
            Text(L("Nothing is sent to the database before the changes are reviewed."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) {
                    onSave()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

private struct SchemaFormProblem: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SchemaTableFormView: View {
    @Bindable var form: SchemaTableForm

    var body: some View {
        SchemaFormFrame(
            title: form.isNew ? L("New Table") : L("Rename Table"), action: form.isNew ? L("Add Table") : L("Rename"),
            canSave: form.problem == nil, onSave: { form.save() }
        ) {
            if form.isNew, form.schemas.count > 1 {
                Picker(L("Schema"), selection: Binding { form.design.database ?? "" } set: { form.design.database = $0 }) {
                    ForEach(form.schemas, id: \.self) { Text(verbatim: $0).tag($0) }
                }
            }
            TextField(L("Name"), text: $form.design.name).textFieldStyle(.roundedBorder)
            if form.isNew {
                Text(L("The table starts with a primary key column “id”. Columns are added on its card or in Edit Table."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !form.design.name.isEmpty, let problem = form.problem { SchemaFormProblem(text: problem) }
        }
    }
}

private struct SchemaColumnFormView: View {
    @Bindable var form: SchemaColumnForm

    var body: some View {
        SchemaFormFrame(
            title: form.isNew ? L("New Column in \(form.draft.design.name)") : L("Column of \(form.draft.design.name)"),
            action: form.isNew ? L("Add Column") : L("Change Column"), canSave: form.problem == nil, onSave: { form.save() }
        ) {
            TextField(L("Name"), text: $form.column.name).textFieldStyle(.roundedBorder)
            HStack(spacing: 4) {
                TextField(L("Type"), text: $form.column.type)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                Menu {
                    ForEach(SQLTypes.types(for: form.edits.driver), id: \.self) { type in Button(type) { form.column.type = type } }
                } label: {
                    Image(systemName: "chevron.down")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .iconName(L("Choose a type"))
            }
            TextField(L("Default"), text: Binding { form.column.defaultValue ?? "" } set: { form.column.defaultValue = $0.isEmpty ? nil : $0 })
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
            Toggle(L("Allow NULL"), isOn: $form.column.isNullable)
            Toggle(L("Primary key"), isOn: $form.column.isPrimaryKey)
            if !form.column.name.isEmpty, let problem = form.problem { SchemaFormProblem(text: problem) }
        }
    }
}

private struct SchemaKeyFormView: View {
    @Bindable var form: SchemaKeyForm

    var body: some View {
        SchemaFormFrame(
            title: form.isNew ? L("New Foreign Key of \(form.draft.design.name)") : L("Foreign Key of \(form.draft.design.name)"),
            action: form.isNew ? L("Add Foreign Key") : L("Change Foreign Key"), canSave: form.canSave, onSave: { form.save() }
        ) {
            Picker(L("Refers to table"), selection: $form.target) {
                Text(L("Choose a table")).tag(TableRef?.none)
                ForEach(choices, id: \.self) { table in
                    Text(verbatim: table.database.map { $0 + "." + table.name } ?? table.name).tag(TableRef?.some(table))
                }
            }
            ForEach(form.key.pairs.indices, id: \.self) { place in pair(place) }
            Button(L("Add a column pair to this key")) { form.key.pairs.append(.init()) }
                .buttonStyle(.link)
                .font(.caption)
            HStack {
                action("ON DELETE", $form.key.onDelete)
                action("ON UPDATE", $form.key.onUpdate)
            }
            if form.isReading {
                ProgressView().controlSize(.small).accessibilityLabel(L("Reading columns…"))
            } else if form.parent == nil, form.target != nil {
                SchemaFormProblem(text: L("The columns of this table could not be read, so nothing about the key was checked."))
            }
            // An empty field says by itself that it is to be filled in.
            ForEach(form.problems.filter { $0 != .incomplete }, id: \.self) { SchemaFormProblem(text: foreignKeyProblemText($0)) }
        }
        .task(id: form.target) { await form.loadParent() }
    }

    /// With the table that a key was read with, which need not be listed.
    private var choices: [TableRef] {
        guard let target = form.target, !form.tables.contains(target) else { return form.tables }
        return [target] + form.tables
    }

    private func pair(_ place: Int) -> some View {
        HStack(spacing: 6) {
            columnPicker(L("Column"), ownColumn(place), among: form.draft.design.columns.map(\.name))
            Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
            columnPicker(L("Referenced column"), referencedColumn(place), among: form.parent?.columns.map(\.name) ?? [])
            if form.key.pairs.count > 1 {
                Button {
                    if form.key.pairs.indices.contains(place) { form.key.pairs.remove(at: place) }
                } label: {
                    Image(systemName: "minus.square")
                }
                .buttonStyle(.borderless)
                .iconName(L("Remove this column pair"))
            }
        }
    }

    /// The position comes from the row that was drawn, so it is checked.
    private func ownColumn(_ place: Int) -> Binding<String> {
        let form = form
        return Binding(
            get: { form.key.pairs.indices.contains(place) ? form.key.pairs[place].column : "" },
            set: { if form.key.pairs.indices.contains(place) { form.key.pairs[place].column = $0 } }
        )
    }

    private func referencedColumn(_ place: Int) -> Binding<String> {
        let form = form
        return Binding(
            get: { form.key.pairs.indices.contains(place) ? form.key.pairs[place].referencedColumn : "" },
            set: { if form.key.pairs.indices.contains(place) { form.key.pairs[place].referencedColumn = $0 } }
        )
    }

    private func columnPicker(_ title: String, _ chosen: Binding<String>, among names: [String]) -> some View {
        let current = chosen.wrappedValue
        let offered = names.filter { !$0.isEmpty }
        return Picker(title, selection: chosen) {
            Text(L("Choose a column")).tag("")
            if !current.isEmpty, !offered.contains(current) { Text(verbatim: current).tag(current) }
            ForEach(offered, id: \.self) { Text(verbatim: $0).tag($0) }
        }
        .labelsHidden()
        .accessibilityLabel(title)
    }

    private func action(_ title: String, _ action: Binding<ForeignKeyAction?>) -> some View {
        Picker(selection: action) {
            ForEach(ForeignKeyActionMatrix.choices(for: form.edits.driver, current: action.wrappedValue), id: \.self) { candidate in
                Text(verbatim: candidate?.rawValue ?? L("Unknown")).tag(candidate)
            }
        } label: {
            Text(verbatim: title).font(.caption)
        }
    }
}

func foreignKeyProblemText(_ problem: ForeignKeyProblem, bundle: Bundle = berryModuleBundle) -> String {
    func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
    switch problem {
    case .incomplete: return text("A foreign key needs a column, a referenced table and a referenced column. Fill them in or remove the row.")
    case .columnMissing(let column), .referencedColumnMissing(let column): return text("There is no column \"\(column)\".")
    case .typesDiffer(let column, let type, let referenced, let referencedType):
        return text("The types do not match: \"\(column)\" is \(type) and \"\(referenced)\" is \(referencedType).")
    case .targetNotUnique(let columns):
        let list = columns.joined(separator: ", ")
        return text("A foreign key has to refer to a primary key or a unique index, and there is none on exactly \(list).")
    case .emptiesRequiredColumn(let column):
        return text("SET NULL is not possible, because column \"\(column)\" does not allow NULL.")
    }
}
