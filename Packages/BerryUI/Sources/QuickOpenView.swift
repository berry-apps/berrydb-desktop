import BerryDataSourceKit
import BerryDriverKit
import SwiftUI

/// Global quick-open palette (⌘P): fuzzy-search tables/views/
/// collections and jump straight to one, reachable from anywhere in the
/// window instead of requiring the sidebar's own filter field to have focus.
/// Uses plain Buttons (not `List(selection:)`) for the rows — a competing
/// custom tap handler on a `List` row is exactly the click-to-select bug
/// fixed in WorkspaceView's sidebar (#1); Buttons avoid
/// that class of bug entirely.
struct QuickOpenView: View {
    let objects: [SchemaObject]
    let collections: [CollectionRef]
    /// Prepared for `objects`, with the names that were given to them. Without
    /// it, the view prepares its own.
    var search: ObjectSearch?
    var prompt = L("Go to table or collection…")
    var listHeight: CGFloat = 320
    /// Lists nothing before something is typed, and leaves the keyboard where
    /// it is.
    var isCompact = false
    /// Two tables of one name are told apart by it, also in the search.
    var showsSchema = false
    let onSelect: (QuickOpenItem) -> Void
    let onCancel: () -> Void

    @State private var query = ""
    @State private var selectedID: String?
    @FocusState private var searchFocused: Bool
    @State private var ownSearch = ObjectSearch()
    @State private var collectionNames: [CollectionRef: SearchText] = [:]

    private var names: ObjectSearch { search ?? ownSearch }

    private var items: [QuickOpenItem] {
        if isCompact, query.isEmpty { return [] }
        return QuickOpenItem.filter(
            objects: objects, collections: collections, query: query, matchesSchema: showsSchema, search: names,
            collectionNames: collectionNames
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true).foregroundStyle(.secondary)
                TextField(prompt, text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit(selectHighlightedOrFirst)
            }
            .padding(10)
            Divider()
            if isCompact {
                if !query.isEmpty {
                    results
                        .frame(maxWidth: .infinity)
                        .background(.background, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator, lineWidth: 1))
                }
            } else {
                results
            }
        }
        .onAppear {
            searchFocused = !isCompact
            selectedID = items.first?.id
        }
        .onChange(of: objects, initial: true) {
            if search == nil { ownSearch = ObjectSearch(objects) }
        }
        .onChange(of: collections, initial: true) {
            collectionNames = Dictionary(collections.map { ($0, SearchText($0.name)) }, uniquingKeysWith: { first, _ in first })
        }
        .onChange(of: query) { _, _ in selectedID = items.first?.id }
        .onKeyPress(.escape) {
            query = ""
            onCancel()
            return .handled
        }
        .onKeyPress(.downArrow) { moveSelection(by: 1); return .handled }
        .onKeyPress(.upArrow) { moveSelection(by: -1); return .handled }
        .onKeyPress(.return, action: { selectHighlightedOrFirst(); return .handled })
    }

    @ViewBuilder
    private var results: some View {
        let items = self.items
        if items.isEmpty {
            Text(L("No matches")).foregroundStyle(.secondary).padding(24)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        Button { onSelect(item) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: item.iconName).accessibilityHidden(true).frame(width: 16)
                                ObjectNameText(name: item.name, given: givenName(of: item))
                                if showsSchema, case .object(let object) = item, let schema = object.database {
                                    Text(schema).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                            .background(
                                item.id == selectedID ? Color.accentColor.opacity(0.15) : .clear,
                                in: RoundedRectangle(cornerRadius: 4)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(tooltip(of: item))
                        .accessibilityLabel(spokenName(of: item))
                    }
                }
                .padding(4)
            }
            .frame(maxHeight: listHeight)
        }
    }

    private func givenName(of item: QuickOpenItem) -> String? {
        guard case .object(let object) = item else { return nil }
        return names.givenName(of: object)
    }

    private func tooltip(of item: QuickOpenItem) -> String {
        guard case .object(let object) = item else { return "" }
        return names.tooltip(of: object)
    }

    private func spokenName(of item: QuickOpenItem) -> String {
        guard case .object(let object) = item else { return item.name }
        return [names.spokenName(of: object), showsSchema ? object.database : nil].compactMap { $0 }.joined(separator: ", ")
    }

    private func moveSelection(by delta: Int) {
        guard !items.isEmpty else { return }
        let currentIndex = items.firstIndex { $0.id == selectedID } ?? (delta > 0 ? -1 : 0)
        let next = max(0, min(items.count - 1, currentIndex + delta))
        selectedID = items[next].id
    }

    private func selectHighlightedOrFirst() {
        guard let item = items.first(where: { $0.id == selectedID }) ?? items.first else { return }
        onSelect(item)
    }
}

/// The name of a table and, behind it, the one that a person gave it. That one
/// makes room first where both do not fit, but keeps a few letters: it can be
/// the reason why the row was found. A row without room for a few letters of
/// both has the name of the table alone, and the tooltip has both.
struct ObjectNameText: View {
    let name: String
    let given: String?

    /// About four letters and the dots behind them.
    private static let fewLetters: CGFloat = 48
    private static let spacing: CGFloat = 6

    var body: some View {
        if let given {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Self.spacing) {
                    Text(name).lineLimit(1).layoutPriority(1)
                    Text(given).lineLimit(1).foregroundStyle(.secondary).frame(minWidth: Self.fewLetters, alignment: .leading)
                }
                // Not the width of both names, but the least that will do.
                .frame(idealWidth: 2 * Self.fewLetters + Self.spacing)
                Text(name).lineLimit(1)
            }
        } else {
            Text(name)
        }
    }
}
