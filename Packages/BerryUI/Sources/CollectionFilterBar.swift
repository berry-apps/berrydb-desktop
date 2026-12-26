import BerryDataSourceKit
import SwiftUI

/// The filter and the order of a collection, above its documents.
struct CollectionFilterBar: View {
    @Bindable var state: CollectionTabState
    /// Opens a query tab with a text. Nil where there is none.
    var openQuery: ((String) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: BerryTheme.Space.xs) {
                field
                sortMenu
                if let openQuery {
                    Button {
                        if let text = state.asQuery() { openQuery(text) }
                    } label: {
                        Image(systemName: "terminal")
                    }
                    .buttonStyle(.iconAction)
                    .iconName(L("Open as Query"))
                }
            }
            if let problem = state.filterProblem { reason(problem) }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.bar)
        .onChange(of: state.filterProblem) { _, problem in
            guard let problem else { return }
            AccessibilityNotification.Announcement(Self.text(of: problem)).post()
        }
    }

    // MARK: Filter

    private var field: some View {
        HStack(spacing: BerryTheme.Space.xs) {
            Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(text: $state.filterText, prompt: Text(verbatim: Self.example(for: state.kind))) {
                Text(L("Filter"))
            }
            .textFieldStyle(.plain)
            .font(.system(size: 11, design: .monospaced))
            .textInputSuggestions(suggestions) { suggestion in
                Text(verbatim: suggestion.name).textInputCompletion(suggestion.text)
            }
            .onSubmit { state.run() }
            .help(L("Press Return to show only the records that match"))
            if !state.filterText.isEmpty {
                Button { state.clearFilter() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .iconName(L("Clear Filter"))
            }
        }
        .padding(.horizontal, 6)
        .frame(minWidth: 120, maxWidth: .infinity)
        .frame(height: 20)
        .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(border, lineWidth: 1))
    }

    private var border: Color {
        state.filterProblem == nil ? Color.primary.opacity(0.15) : StatusMark.failed.color
    }

    private var suggestions: [FilterSuggestion] {
        FilterSuggestion.suggestions(for: state.filterText, names: state.fieldNames)
    }

    /// In the format of the store, which is the same in every language.
    static func example(for kind: DataSourceKind) -> String {
        switch kind {
        case .document: #"{ status: "active", age: { $gte: 18 } }"#
        case .search: #"{ "term": { "status": "active" } }"#
        case .vector: #"{ "must": [{ "key": "status", "match": { "value": "active" } }] }"#
        }
    }

    private func reason(_ problem: CollectionTabState.FilterProblem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
            Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
            Text(verbatim: Self.text(of: problem)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .foregroundStyle(StatusMark.failed.color)
    }

    /// The reason, and the place the text cannot be read from.
    static func text(of problem: CollectionTabState.FilterProblem) -> String {
        guard let rest = problem.rest else { return problem.message }
        let place = rest.isEmpty ? L("The text ends too early.") : L("Look at: \(String(rest.prefix(40)))")
        return "\(problem.message) \(place)"
    }

    // MARK: Order

    private var sortMenu: some View {
        Menu {
            Picker(L("Sort By"), selection: sortField) {
                Text(L("Default Order")).tag(String?.none)
                ForEach(state.fieldNames, id: \.self) { Text(verbatim: $0).tag(String?.some($0)) }
            }
            .pickerStyle(.inline)
            Picker(L("Direction"), selection: isAscending) {
                Text(L("Ascending")).tag(true)
                Text(L("Descending")).tag(false)
            }
            .pickerStyle(.inline)
            .disabled(state.shown.sort == nil)
        } label: {
            Label(sortTitle, systemImage: "arrow.up.arrow.down").lineLimit(1)
        }
        .menuStyle(.button)
        .buttonStyle(IconButtonStyle(showsLabel: true))
        .labelStyle(IconOrTitledLabelStyle(showsTitle: true))
        .fixedSize()
        .disabled(state.fixedOrderReason != nil)
        .help(state.fixedOrderReason ?? L("Choose the order of the records"))
        .accessibilityHint(state.fixedOrderReason ?? "")
    }

    private var sortTitle: String {
        guard let sort = state.shown.sort else { return L("Sort") }
        let field: String = sort.field.count > 20 ? String(sort.field.prefix(20)) + "…" : sort.field
        return sort.ascending ? L("\(field), ascending") : L("\(field), descending")
    }

    private var sortField: Binding<String?> {
        Binding {
            state.shown.sort?.field
        } set: { field in
            let ascending = state.shown.sort?.ascending ?? true
            state.sort(by: field.map { DocumentSort(field: $0, ascending: ascending) })
        }
    }

    private var isAscending: Binding<Bool> {
        Binding {
            state.shown.sort?.ascending ?? true
        } set: { ascending in
            guard let field = state.shown.sort?.field else { return }
            state.sort(by: DocumentSort(field: field, ascending: ascending))
        }
    }
}
