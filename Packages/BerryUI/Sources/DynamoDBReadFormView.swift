import BerryDriverKit
import SwiftUI

/// The fields of a Query or a Scan. A Query comes first, since it reads only
/// the items of one key.
struct DynamoDBReadFormView: View {
    @Bindable var state: DynamoDBQueryTabState
    let tables: [String]
    let details: DynamoDBTableDetails?
    let onSubmit: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                source
                if !state.form.isScan { keyFields }
                filterFields
                options
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onSubmit(onSubmit)
    }

    // MARK: Table and index

    private var source: some View {
        rowOrColumn {
            labeled(L("Operation")) {
                Picker(L("Operation"), selection: $state.form.isScan) {
                    Text(L("Query")).tag(false)
                    Text(L("Scan")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            labeled(L("Table")) {
                Picker(L("Table"), selection: Binding { state.form.table } set: { state.chooseTable($0) }) {
                    Text(L("Select a table")).tag("")
                    // A table opened from elsewhere can be missing in the list.
                    if !state.form.table.isEmpty, !tables.contains(state.form.table) {
                        Text(verbatim: state.form.table).tag(state.form.table)
                    }
                    ForEach(tables, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                .labelsHidden()
                .frame(minWidth: 140, maxWidth: 260)
            }
            labeled(L("Key or index")) {
                HStack(spacing: 6) {
                    Picker(L("Key or index"), selection: Binding { state.form.index } set: { state.chooseIndex($0) }) {
                        Text(verbatim: primaryKeyTitle).tag(String?.none)
                        ForEach(details?.keys.indexes ?? [], id: \.name) { index in
                            Text(verbatim: "\(index.name) (\(DynamoDBQueryText.key(index.partitionKey, index.sortKey)))")
                                .tag(String?.some(index.name))
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 140, maxWidth: 300)
                    if state.tableBeingRead == state.form.table { ProgressView().controlSize(.small) }
                }
            }
        }
    }

    private var primaryKeyTitle: String {
        guard let keys = details?.keys else { return L("Primary key") }
        return L("Primary key (\(DynamoDBQueryText.key(keys.partitionKey, keys.sortKey)))")
    }

    // MARK: Key

    @ViewBuilder
    private var keyFields: some View {
        if let details, let queried = DynamoDBReadForm.queryKeys(of: details.keys, index: state.form.index) {
            rowOrColumn {
                labeled(L("Partition key \(title(of: queried.partition))")) {
                    TextField(L("Value of \(queried.partition.name)"), text: $state.form.partitionText)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 140, maxWidth: 260)
                }
                if let sort = queried.sort { sortFields(sort) }
            }
        }
    }

    private func sortFields(_ sort: DynamoDBKeyAttribute) -> some View {
        labeled(L("Sort key \(title(of: sort))")) {
            HStack(spacing: 6) {
                Picker(L("Comparison of \(sort.name)"), selection: $state.form.sortComparison) {
                    Text(L("any value")).tag(DynamoDBRead.Filter.Comparison?.none)
                    ForEach(DynamoDBReadForm.sortComparisons(for: sort.type), id: \.self) { comparison in
                        Text(verbatim: DynamoDBQueryText.name(of: comparison)).tag(DynamoDBRead.Filter.Comparison?.some(comparison))
                    }
                }
                .labelsHidden()
                .fixedSize()
                if state.form.sortComparison != nil {
                    TextField(L("Value of \(sort.name)"), text: $state.form.sortText)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 90, maxWidth: 220)
                }
                if state.form.sortComparison == .between {
                    Text(L("and"))
                    TextField(L("Highest value of \(sort.name)"), text: $state.form.sortUpperText)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 90, maxWidth: 220)
                }
            }
        }
    }

    private func title(of attribute: DynamoDBKeyAttribute) -> String {
        "\(attribute.name) (\(DynamoDBQueryText.typeName(.init(attribute.type))))"
    }

    // MARK: Filters

    private var filterFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach($state.form.filters) { $filter in
                DynamoDBFilterRowView(filter: $filter) {
                    let id = filter.id
                    state.form.filters.removeAll { $0.id == id }
                }
            }
            HStack {
                Button(L("Add Filter"), systemImage: "plus") { state.form.filters.append(.init()) }
                    .buttonStyle(.link)
                if !state.form.filters.isEmpty {
                    Text(L("Filters apply after the items are read, so they do not lower the cost."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: Options

    private var options: some View {
        rowOrColumn {
            labeled(L("Items read per page")) {
                TextField(L("Items read per page"), value: $state.form.limit, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .frame(width: 80)
            }
            if !state.form.isScan {
                labeled(L("Order by sort key")) {
                    Picker(L("Order by sort key"), selection: $state.form.isAscending) {
                        Text(L("Ascending")).tag(true)
                        Text(L("Descending")).tag(false)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            labeled(L("Consistency")) {
                Toggle(L("Strongly consistent read"), isOn: Binding {
                    state.form.isConsistent && takesConsistentRead
                } set: { state.form.isConsistent = $0 })
                .disabled(!takesConsistentRead)
                .help(takesConsistentRead
                    ? L("Reads what was last written, for twice the capacity.")
                    : L("A global index has no strongly consistent read."))
            }
        }
    }

    private var takesConsistentRead: Bool {
        DynamoDBReadForm.takesConsistentRead(index: state.form.index, details: details)
    }

    // MARK: Layout

    /// Side by side where there is room for it.
    private func rowOrColumn(@ViewBuilder _ content: () -> some View) -> some View {
        let fields = content()
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 16) { fields }
            VStack(alignment: .leading, spacing: 10) { fields }
        }
    }

    private func labeled(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            content()
        }
    }
}

private struct DynamoDBFilterRowView: View {
    @Binding var filter: DynamoDBReadForm.FilterRow
    let onRemove: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { what; value; remove }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) { what; remove }
                HStack(spacing: 6) { value }
            }
        }
    }

    private var types: [DynamoDBReadForm.ValueType] { DynamoDBReadForm.FilterRow.types(for: filter.comparison) }

    @ViewBuilder
    private var what: some View {
        TextField(L("Attribute"), text: $filter.attribute)
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 90, maxWidth: 180)
        Picker(L("Comparison of \(filter.attribute)"), selection: $filter.comparison) {
            ForEach(DynamoDBRead.Filter.Comparison.allCases, id: \.self) { comparison in
                Text(verbatim: DynamoDBQueryText.name(of: comparison)).tag(comparison)
            }
        }
        .labelsHidden()
        .fixedSize()
    }

    @ViewBuilder
    private var value: some View {
        if filter.comparison.operandCount > 0 {
            Picker(L("Type of the value"), selection: $filter.type) {
                ForEach(types) { type in Text(verbatim: DynamoDBQueryText.typeName(type)).tag(type) }
            }
            .labelsHidden()
            .fixedSize()
            switch filter.type {
            case .null: EmptyView()
            case .bool:
                Picker(L("Value"), selection: $filter.text) {
                    if Bool(filter.text) == nil { Text(verbatim: "").tag(filter.text) }
                    Text(verbatim: "true").tag("true")
                    Text(verbatim: "false").tag("false")
                }
                .labelsHidden()
                .fixedSize()
            case .string, .number, .binary:
                TextField(L("Value"), text: $filter.text)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 90, maxWidth: 220)
                if filter.comparison == .between {
                    Text(L("and"))
                    TextField(L("Highest value"), text: $filter.upperText)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 90, maxWidth: 220)
                }
            }
        }
    }

    private var remove: some View {
        Button(action: onRemove) { Image(systemName: "minus.circle") }
            .buttonStyle(.borderless)
            .iconName(L("Remove"), spoken: L("Remove condition on \(filter.attribute)"))
    }
}
