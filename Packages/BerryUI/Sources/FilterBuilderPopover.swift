import BerryCore
import BerryDriverKit
import SwiftUI

/// Visual WHERE builder: a few column/operator/value rows joined by AND.
/// It writes a fragment into the tab's raw filter field, which remains the
/// source of truth so power users can still hand-edit it.
struct FilterBuilderPopover: View {
    let columns: [String]
    let inputs: [String: ColumnInput]
    let dialect: any SQLDialect
    let onApply: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var conditions: [FilterBuilder.Condition]
    /// The condition whose value is being typed.
    @FocusState private var typing: FilterBuilder.Condition.ID?

    init(
        columns: [String], inputs: [String: ColumnInput], dialect: any SQLDialect, onApply: @escaping (String) -> Void
    ) {
        self.columns = columns
        self.inputs = inputs
        self.dialect = dialect
        self.onApply = onApply
        _conditions = State(initialValue: [
            FilterBuilder.Condition(column: columns.first ?? "")
        ])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Filter rows")).font(.headline)

            ForEach($conditions) { $condition in
                conditionRow($condition)
                remarks(on: condition)
            }

            Button {
                conditions.append(FilterBuilder.Condition(column: columns.first ?? ""))
            } label: {
                Label(L("Add condition"), systemImage: "plus")
            }
            .buttonStyle(.borderless)

            Divider()

            HStack {
                Button(L("Clear")) {
                    onApply("")
                    dismiss()
                }
                Spacer()
                Button(L("Apply Filter")) {
                    onApply(FilterBuilder.whereClause(conditions, dialect: dialect, inputs: inputs))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(conditions.contains { refusal(of: $0) != nil })
            }
        }
        .padding(14)
        .frame(width: 440)
    }

    private func refusal(of condition: FilterBuilder.Condition) -> CellInput.Refusal? {
        FilterBuilder.refusal(of: condition, input: inputs[condition.column])
    }

    /// The zone a time is read in, and why the typed one cannot be used. Each
    /// time starts as a text that cannot, so that waits for the end of it.
    @ViewBuilder
    private func remarks(on condition: FilterBuilder.Condition) -> some View {
        if condition.op.needsValue, case .temporal(let column)? = inputs[condition.column]?.input {
            Text(verbatim: column.note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if typing != condition.id, let problem = refusal(of: condition) {
            Label { Text(verbatim: message(for: problem, of: condition)) } icon: { StatusSymbol(mark: .failed) }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func message(for problem: CellInput.Refusal, of condition: FilterBuilder.Condition) -> String {
        let message = problem.message(for: condition.value)
        guard FilterBuilder.isWordForDay(condition, input: inputs[condition.column]) else { return message }
        return message + " " + L("The WHERE field takes this word, which the server reads in the time zone of the connection.")
    }

    @ViewBuilder
    private func conditionRow(_ condition: Binding<FilterBuilder.Condition>) -> some View {
        HStack(spacing: 6) {
            Picker("", selection: condition.column) {
                ForEach(columns, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(width: 140)
            .onChange(of: condition.wrappedValue.column) { _, column in
                let operators = FilterBuilder.Operator.offered(for: inputs[column])
                if !operators.contains(condition.wrappedValue.op) { condition.wrappedValue.op = .equals }
            }

            Picker("", selection: condition.op) {
                ForEach(FilterBuilder.Operator.offered(for: inputs[condition.wrappedValue.column]), id: \.self) { op in
                    Text(label(for: op)).tag(op)
                }
            }
            .labelsHidden()
            .frame(width: 96)

            if condition.wrappedValue.op.needsValue {
                TextField(L("value"), text: condition.value)
                    .textFieldStyle(.roundedBorder)
                    .focused($typing, equals: condition.wrappedValue.id)
                    .onSubmit { typing = nil }
            } else {
                Spacer(minLength: 0)
            }

            Button {
                let id = condition.wrappedValue.id
                conditions.removeAll { $0.id == id }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .iconName(L("Remove"), spoken: L("Remove condition on \(condition.wrappedValue.column)"))
            .disabled(conditions.count <= 1)
        }
    }

    /// Symbolic operators show as-is; word operators are localized.
    private func label(for op: FilterBuilder.Operator) -> String {
        switch op {
        case .equals: "="
        case .notEquals: "≠"
        case .greater: ">"
        case .greaterOrEqual: "≥"
        case .less: "<"
        case .lessOrEqual: "≤"
        case .contains: L("contains")
        case .startsWith: L("starts with")
        case .isNull: L("is null")
        case .isNotNull: L("is not null")
        }
    }
}
