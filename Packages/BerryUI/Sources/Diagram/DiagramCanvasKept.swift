import AppKit
import BerryDiagram

/// What a person does on the canvas of a kept diagram, where tables, areas
/// and notes can be moved and changed.
extension DiagramCanvasView {
    /// What a drag from this point moves: with a table all that are chosen
    /// with it. Empty where a drag moves the canvas.
    func grab(at place: CGPoint) -> Set<DiagramTarget> {
        guard editor != nil, let target = drawing?.target(at: place, zoom: zoom) else { return [] }
        switch target {
        case .table(let id): return together(with: id).reduce(into: []) { $0.insert(.table($1)) }
        case .note, .area: return [target]
        case .keys: return []
        }
    }

    private func together(with table: DiagramNodeID) -> Set<DiagramNodeID> {
        aids.chosen.contains(table) ? aids.chosen : [table]
    }

    /// Where the grabbed parts are now.
    func frames(of targets: Set<DiagramTarget>) -> [CGRect] {
        guard let drawing else { return [] }
        let tables = drawing.board.map { DiagramTabState.tables(in: targets, on: $0) } ?? []
        return drawing.cards.filter { tables.contains($0.id) }.map(\.frame) + targets.compactMap { target in
            switch target {
            case .note(let id): drawing.scene.frame(ofNote: id)
            case .area(let id): drawing.scene.frame(ofArea: id)
            case .table, .keys: nil
            }
        }
    }

    func drawMoved(in context: CGContext) {
        guard moved != .zero else { return }
        context.setStrokeColor(palette.accent.nsColor.cgColor)
        context.setLineWidth(2 / zoom)
        for frame in frames(of: grabbed) {
            context.stroke(frame.offsetBy(dx: moved.dx, dy: moved.dy))
        }
    }

    /// Chooses a table together with others, or no longer.
    func toggleChosen(_ table: DiagramNodeID) {
        guard editor != nil, table != DiagramDrawing.omittedCard else { return }
        choose(aids.chosen.symmetricDifference([table]))
        NSAccessibility.announce(DiagramText.chosen(aids.chosen.count))
    }

    /// Moves what is selected by an arrow key.
    func nudge(by distance: CGVector) {
        guard let editor, let selected = aids.selected else { return }
        let targets: Set<DiagramTarget>
        switch selected {
        case .table(let id): targets = together(with: id).reduce(into: []) { $0.insert(.table($1)) }
        case .note, .area: targets = [selected]
        case .keys: return
        }
        editor.move(targets, by: distance)
    }

    /// Opens the words of a note or the name of an area.
    func write(_ target: DiagramTarget) {
        guard let board = editor?.board else { return }
        switch target {
        case .note(let id): board.notes.first { $0.id == id }.map { onDraft(.note($0)) }
        case .area(let id): board.areas.first { $0.id == id }.map { onDraft(.area($0)) }
        case .table, .keys: break
        }
    }

    /// The commands of a kept diagram for a part of it, or for all.
    func addKeptItems(to menu: NSMenu, for target: DiagramTarget?) {
        guard let editor, let board = editor.board else { return }
        func add(_ title: String, _ action: @escaping () -> Void) {
            menu.addItem(ActionMenuItem(title, key: "", isEnabled: true, action))
        }
        func addArrange(_ tables: Set<DiagramNodeID>, _ title: String) {
            if tables.count > 1 { add(title) { editor.edit(arranging: .some(tables)) } }
        }
        let place = menuPoint
        switch target {
        case .table(let id):
            addColumns(of: id, to: menu, editor)
            for note in board.notes where note.table == id { add(L("Edit Note “\(Self.beginning(of: note.text))”…")) { [onDraft] in onDraft(.note(note)) } }
            add(L("Add Note…")) { [onDraft] in onDraft(.note(editor.newNote(at: place, about: id))) }
            let tables = together(with: id)
            let area = board.areas.first { $0.tables.contains(id) }
            add(tables.count == 1 ? L("New Group…") : L("New Group of \(tables.count) Tables…")) { [onDraft] in
                onDraft(.area(.init(title: "", color: board.areas.count % DiagramPalette.light.groups.count, tables: tables)))
            }
            let others = board.areas.filter { $0.id != area?.id }
            if !others.isEmpty {
                let groups = NSMenu()
                groups.autoenablesItems = false
                for var other in others {
                    let title = other.title.isEmpty ? L("Group") : other.title
                    other.tables.formUnion(tables)
                    groups.addItem(ActionMenuItem(title, key: "", isEnabled: true) { [other] in editor.edit { $0.add(other) } })
                }
                add(L("Add to Group")) {}
                menu.items.last?.submenu = groups
            }
            if area != nil {
                add(L("Remove from Group")) {
                    editor.edit { board in
                        for index in board.areas.indices { board.areas[index].tables.subtract(tables) }
                        board.areas.removeAll(where: \.tables.isEmpty)
                    }
                }
            }
            addArrange(tables, L("Arrange Selected Tables"))
        case .note(let id):
            for link in drawing?.scene.links(ofNote: id) ?? [] { add(L("Open \(link.absoluteString)")) { [openLink] in openLink(link) } }
            add(L("Edit Note…")) { [weak self] in self?.write(.note(id)) }
            add(L("Delete Note")) { editor.delete(.note(id)) }
        case .area(let id):
            add(L("Edit Group…")) { [weak self] in self?.write(.area(id)) }
            addArrange(board.areas.first { $0.id == id }?.tables ?? [], L("Arrange Tables of Group"))
            add(L("Remove Group, Keep Tables")) { editor.delete(.area(id)) }
        case .keys: break
        case nil:
            add(L("Add Note…")) { [onDraft] in onDraft(.note(editor.newNote(at: place))) }
            addArrange(aids.chosen, L("Arrange Selected Tables"))
            add(L("Arrange All Tables")) { editor.edit(arranging: .all) }
        }
        menu.addItem(.separator())
    }

    private func addColumns(of table: DiagramNodeID, to menu: NSMenu, _ editor: DiagramTabState) {
        guard let columns = drawing?.model.tables.first(where: { $0.id == table })?.columns, !columns.isEmpty else { return }
        let shown = Set(drawing?.scene.lines(of: table).columns.map(\.name) ?? [])
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for column in columns {
            let item = ActionMenuItem(column.name, key: "", isEnabled: true) { editor.toggleColumn(column.name, of: table) }
            item.state = shown.contains(column.name) ? .on : .off
            submenu.addItem(item)
        }
        menu.addItem(ActionMenuItem(L("Columns"), key: "", isEnabled: true) {})
        menu.items.last?.submenu = submenu
    }

    private static func beginning(of text: String) -> String {
        let line = text.split(separator: "\n").first.map(String.init) ?? ""
        return line.count > 24 ? line.prefix(24) + "…" : line
    }
}

extension DiagramText {
    static func chosen(_ count: Int) -> String {
        count == 1 ? localized("1 table selected", berryModuleBundle) : localized("\(count) tables selected", berryModuleBundle)
    }
}
