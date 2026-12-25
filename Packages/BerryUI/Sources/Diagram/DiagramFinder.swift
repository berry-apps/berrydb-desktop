import BerryDiagram
import BerryDriverKit
import Observation

/// The list beside a diagram: what is typed there, what that finds and what
/// is chosen. It stays with the tab while another one is in front.
@MainActor
@Observable
final class DiagramFinder {
    var isShown = false
    /// Set to give the keyboard to the search field.
    var wantsFocus = false
    var typed = "" {
        didSet { if typed != oldValue { find() } }
    }
    /// The table from which a path is looked for, while a person chooses the
    /// other end of it.
    private(set) var pathStart: DiagramNodeID?
    private(set) var outline: DiagramOutline?
    /// Nil while nothing is typed, or nothing was found out yet.
    private(set) var found: DiagramOutline.Found?
    /// The place in the matches that Return has come to.
    private(set) var current: Int?
    /// The line that is selected in the list.
    var item: DiagramOutlineItem?
    var expanded: Set<DiagramNodeID> = []
    /// Whether the tables that are not on the diagram are listed without a
    /// search.
    var showsAbsent = false

    @ObservationIgnored private var making: Task<Void, Never>?
    @ObservationIgnored private var finding: Task<Void, Never>?

    /// What the canvas marks: every table that was found, or whose columns
    /// were.
    var marks: [DiagramNodeID: Set<String>] {
        guard isShown, let found else { return [:] }
        return found.matches.reduce(into: [:]) { marks, match in
            marks[match.table, default: []].formUnion([match.column].compactMap { $0 })
        }
    }

    var items: [DiagramOutlineItem] {
        guard let outline else { return [] }
        if let found { return found.matches.map { DiagramOutlineItem($0) } }
        return outline.items(expanded: pathStart == nil ? expanded : [])
    }

    var absentItems: [DiagramOutlineItem] {
        if let found { return found.absent.map { .absent($0) } }
        return showsAbsent ? (outline?.absent ?? []).map { .absent($0) } : []
    }

    func open() {
        isShown = true
        wantsFocus = true
    }

    func close() {
        isShown = false
        pathStart = nil
        typed = ""
    }

    func choosePathEnd(from table: DiagramNodeID) {
        typed = ""
        pathStart = table
        showsAbsent = true
        item = nil
        open()
    }

    func endChoosing() { pathStart = nil }

    // MARK: Finding

    /// Reads the names again, for another diagram or other tables beside it.
    /// Off the main actor: a schema can have thousands.
    func update(_ model: DiagramModel?, besides objects: [SchemaObject], catalog: String?) {
        making?.cancel()
        guard let model else { return }
        making = Task {
            let outline = await Self.outline(of: model, besides: objects, catalog: catalog)
            guard !Task.isCancelled else { return }
            self.outline = outline
            expanded = expanded.filter { outline.table($0) != nil }
            if let item, outline.table(item.table) == nil { self.item = nil }
            find()
        }
    }

    private nonisolated static func outline(
        of model: DiagramModel, besides objects: [SchemaObject], catalog: String?
    ) async -> DiagramOutline {
        DiagramOutline(model, besides: objects, catalog: catalog)
    }

    /// The answer to what was typed before stays until the next one is there,
    /// so the list does not blink with every letter.
    private func find() {
        finding?.cancel()
        guard let outline, !typed.trimmingCharacters(in: .whitespaces).isEmpty else {
            (found, current) = (nil, nil)
            return
        }
        let typed = typed
        finding = Task {
            guard let found = await Self.find(typed, in: outline), !Task.isCancelled else { return }
            if found.matches != self.found?.matches { current = nil }
            self.found = found
        }
    }

    private nonisolated static func find(_ typed: String, in outline: DiagramOutline) async -> DiagramOutline.Found? {
        try? outline.find(typed)
    }

    /// Goes to the next match and from the last one to the first.
    func step(isBack: Bool = false) -> DiagramOutlineItem? {
        guard let matches = found?.matches, !matches.isEmpty else { return nil }
        let next = current.map { $0 + (isBack ? -1 : 1) } ?? (isBack ? -1 : 0)
        let index = (next + matches.count) % matches.count
        current = index
        item = DiagramOutlineItem(matches[index])
        return item
    }

    /// The line that a table or a key has in the list, for what was selected
    /// on the canvas.
    func follow(_ target: DiagramTarget?) {
        switch target {
        case nil, .note?, .area?: item = nil
        case .table(let id):
            // The line of a column stays when its table is selected with it.
            if case .column(_, id)? = item { return }
            item = .table(id)
        case .keys(let ids):
            if case .key(let id, _)? = item, ids.contains(id) { return }
            guard let key = outline?.model.lines.first(where: { ids.contains($0.id) }) else { return }
            if found == nil { expanded.insert(key.child) }
            item = .key(key.id, of: key.child)
        }
    }

    func cancel() {
        making?.cancel()
        finding?.cancel()
    }
}
