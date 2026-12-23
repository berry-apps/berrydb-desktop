import Combine
import Foundation

/// The list, the search and the selected texts of the Acknowledgements
/// window.
@MainActor
final class AcknowledgementsViewModel: ObservableObject {
    enum State: Equatable {
        case loading
        case available
        /// The app carries no readable index. The window then links to the
        /// notices on GitHub.
        case unavailable
    }

    struct Item: Equatable, Identifiable, Sendable {
        let component: AcknowledgementsIndex.Component
        /// The name of the component that contains this one.
        let parentName: String?

        var id: String { component.id }
    }

    struct LoadedText: Equatable, Sendable {
        let role: String
        /// nil when the file could not be read.
        let content: String?
    }

    @Published private(set) var state = State.loading
    @Published private(set) var items: [Item] = []
    /// The texts of the selected component; nil until they are read.
    @Published private(set) var texts: [LoadedText]?
    @Published var search = ""
    @Published var selection: Item.ID? {
        didSet {
            if selection != oldValue { texts = nil }
        }
    }

    private let folder: AcknowledgementsFolder?

    init(folder: AcknowledgementsFolder? = .inMainBundle()) {
        self.folder = folder
    }

    /// The components whose name or license contains the search text.
    var matches: [Item] {
        let term = search.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { return items }
        return items.filter {
            $0.component.name.localizedStandardContains(term) || $0.component.spdx.localizedStandardContains(term)
        }
    }

    /// Stays while a search hides its row, so that searching does not close
    /// the text being read.
    var selectedItem: Item? { items.first { $0.id == selection } }

    func load() async {
        guard state == .loading else { return }
        let folder = folder
        let loaded = await Task.detached(priority: .userInitiated) { () -> [Item]? in
            guard let index = try? folder?.index() else { return nil }
            return Self.items(of: index)
        }.value
        guard let loaded else {
            state = .unavailable
            return
        }
        items = loaded
        selection = loaded.first?.id
        state = .available
    }

    /// Reads the texts of the selected component. A result that arrives after
    /// the selection has changed is dropped.
    func loadTexts() async {
        guard let folder, let item = selectedItem else { return }
        let loaded = await Task.detached(priority: .userInitiated) {
            item.component.texts.map { LoadedText(role: $0.role, content: try? folder.text(at: $0.path)) }
        }.value
        guard selection == item.id else { return }
        texts = loaded
    }

    /// Sorted by name, with `@scope/name` and `_Name` under their first
    /// letter. An `id` that is there twice is listed once, since the list
    /// needs unique ones.
    private nonisolated static func items(of index: AcknowledgementsIndex) -> [Item] {
        var names: [String: String] = [:]
        var components: [AcknowledgementsIndex.Component] = []
        for component in index.components where names[component.id] == nil {
            names[component.id] = component.name
            components.append(component)
        }
        return components
            .map { Item(component: $0, parentName: $0.parent.flatMap { names[$0] }) }
            .sorted {
                let order = sortKey($0).localizedStandardCompare(sortKey($1))
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
    }

    private nonisolated static func sortKey(_ item: Item) -> Substring {
        item.component.name.drop { !$0.isLetter && !$0.isNumber }
    }
}
