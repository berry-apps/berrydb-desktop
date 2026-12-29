import AppKit
import BerryDiagram

/// What the canvas can do for the tables themselves. A canvas without it only
/// shows them.
@MainActor
struct DiagramSchemaEditing {
    /// Plans something, or asks for what is missing in a form.
    let perform: (DiagramSchemaCommand) -> Void
    /// Why nothing can be planned now. Nil when it can.
    let refusal: String?
    let steps: DiagramUndo
}

/// Undo for everything on a diagram: where the tables stand, what is planned
/// for them, and the last decision about a relationship for as long as its
/// notice offers that. They are kept apart, since the plan is one for all
/// diagrams of a database, and they are taken back in the order in which they
/// were made.
@MainActor
struct DiagramUndo {
    let state: DiagramTabState
    let edits: SchemaEdits?

    private enum List { case places, schema, decision }

    var canUndo: Bool { last != nil }
    var canRedo: Bool { next != nil }

    private var last: List? {
        var steps: [(stamp: Int, list: List)] = []
        if state.canEdit, let place = state.done.last { steps.append((place.stamp, .places)) }
        if let schema = edits?.done.last { steps.append((schema.stamp, .schema)) }
        if let decision = state.decisionToUndo { steps.append((decision, .decision)) }
        return steps.max { $0.stamp < $1.stamp }?.list
    }

    /// What was undone last was made first of all that was undone.
    private var next: List? {
        let place = state.canEdit ? state.undone.last?.stamp : nil
        guard let schema = edits?.undone.last?.stamp else { return place == nil ? nil : .places }
        return place.map { $0 < schema } == true ? .places : .schema
    }

    func undo() {
        switch last {
        case .places?: state.undo()
        case .schema?: edits?.undo()
        case .decision?: state.relationships?.editor.undo()
        case nil: break
        }
    }

    func redo() {
        switch next {
        case .places?: state.redo()
        case .schema?: edits?.redo()
        case .decision?, nil: break
        }
    }
}

/// A line from a column to where the pointer is.
struct DiagramKeyDrag: Equatable {
    let table: DiagramNodeID
    let column: String
    /// Where the row ends on the side it was taken by.
    let start: CGPoint
    var end: CGPoint
    /// The column under the pointer.
    var target: Row?

    struct Row: Equatable {
        let table: DiagramNodeID
        let column: String
        let area: CGRect
    }
}

extension DiagramCanvasView {
    /// How much of a row, from each end, draws a foreign key when it is
    /// dragged. The rest of the card moves the table.
    static let keyHandle: CGFloat = 16

    // MARK: Menu

    /// The commands that change the tables. All are listed when nothing can
    /// be changed, below the reason.
    func addSchemaItems(to menu: NSMenu, for target: DiagramTarget?) {
        guard let schema, let drawing else { return }
        let isPossible = schema.refusal == nil
        let before = menu.items.count
        func add(_ title: String, _ command: DiagramSchemaCommand) {
            menu.addItem(ActionMenuItem(title, key: "", isEnabled: isPossible) { schema.perform(command) })
        }
        switch target {
        case .table(let id)?:
            guard let table = drawing.model.tables.first(where: { $0.id == id }), table.state == .loaded, id != DiagramDrawing.omittedCard else { break }
            if table.mark == .removed {
                add(L("Keep Table"), .takeBack(.table(id)))
                break
            }
            add(L("Edit Table…"), .editTable(id))
            add(L("Rename Table…"), .renameTable(id))
            add(L("Add Column…"), .addColumn(id))
            let columns = table.columns.filter { $0.mark != .removed }
            addColumnItems(L("Edit Column"), columns, to: menu, isEnabled: isPossible) { schema.perform(.editColumn($0, of: id)) }
            addColumnItems(L("Remove Column"), columns, to: menu, isEnabled: isPossible) { schema.perform(.removeColumn($0, of: id)) }
            add(L("New Foreign Key…"), .addKey(from: id, column: nil, to: nil, referencedColumn: nil))
            add(L("Remove Table from Database"), .removeTable(id))
            if table.mark != nil { add(L("Take Back Changes of This Table"), .takeBack(.table(id))) }
        case .keys(let ids)?:
            let lines = drawing.model.lines.filter { ids.contains($0.id) }
            // One command for several lines would not say which it is about.
            guard lines.count == 1, let line = lines.first, line.keyCount == nil else { break }
            if line.isLikely {
                add(L("Make Foreign Key…"), .declareKey(line.id))
            } else if line.mark == .removed {
                add(L("Keep Foreign Key"), .takeBack(.keys([line.id])))
            } else {
                add(L("Edit Foreign Key…"), .editKey(line.id))
                add(L("Remove Foreign Key"), .removeKey(line.id))
                if line.mark == .changed { add(L("Take Back Changes of This Key"), .takeBack(.keys([line.id]))) }
            }
        case nil: add(L("New Table…"), .newTable)
        case .note?, .area?: return
        }
        guard menu.items.count > before else { return }
        if let refusal = schema.refusal { menu.insertItem(ActionMenuItem(refusal, key: "", isEnabled: false) {}, at: before) }
        // The commands for a line are the last of its menu.
        if case .keys? = target { menu.insertItem(.separator(), at: before) } else { menu.addItem(.separator()) }
    }

    private func addColumnItems(
        _ title: String, _ columns: [DiagramColumn], to menu: NSMenu, isEnabled: Bool, perform: @escaping (String) -> Void
    ) {
        let item = ActionMenuItem(title, key: "", isEnabled: isEnabled && !columns.isEmpty) {}
        menu.addItem(item)
        guard isEnabled, !columns.isEmpty else { return }
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for column in columns {
            let name = column.name
            submenu.addItem(ActionMenuItem(name, key: "", isEnabled: true) { perform(name) })
        }
        item.submenu = submenu
    }

    // MARK: Drawing a foreign key

    /// The column whose row ends at this point, for a line from it.
    func keyStart(at place: CGPoint) -> DiagramKeyDrag? {
        guard let schema, schema.refusal == nil, let row = columnRow(at: place) else { return nil }
        let (left, right) = (place.x - row.area.minX, row.area.maxX - place.x)
        guard min(left, right) <= Self.keyHandle else { return nil }
        let start = CGPoint(x: left < right ? row.area.minX : row.area.maxX, y: row.area.midY)
        return DiagramKeyDrag(table: row.table, column: row.column, start: start, end: start)
    }

    /// The row of a column that will still be there. None from so far away
    /// that the columns have no names.
    private func columnRow(at place: CGPoint) -> DiagramKeyDrag.Row? {
        guard zoom >= DiagramScene.everythingZoom, let drawing, case .table(let id)? = drawing.target(at: place, zoom: zoom),
              let table = drawing.model.tables.first(where: { $0.id == id }), table.state == .loaded, table.mark != .removed,
              let line = drawing.scene.lines(of: id).columns.first(where: { $0.area.contains(place) }),
              let column = table.columns.first(where: { $0.name == line.name }), column.mark != .removed else { return nil }
        return DiagramKeyDrag.Row(table: id, column: column.name, area: line.area)
    }

    func drawKey(to place: CGPoint) {
        guard var drag = keyDrag else { return }
        drag.end = place
        let row = columnRow(at: place)
        drag.target = row?.table == drag.table && row?.column == drag.column ? nil : row
        keyDrag = drag
        needsDisplay = true
    }

    /// Opens the form of the key with both of its ends filled in.
    func endKeyDrag() {
        guard let drag = keyDrag, let target = drag.target else { return }
        schema?.perform(.addKey(from: drag.table, column: drag.column, to: target.table, referencedColumn: target.column))
    }

    func drawKeyDrag(in context: CGContext) {
        guard let drag = keyDrag, drag.end != drag.start else { return }
        context.saveGState()
        context.setStrokeColor(palette.accent.nsColor.cgColor)
        context.setLineWidth(2 / zoom)
        if let target = drag.target { context.stroke(target.area.insetBy(dx: 1, dy: 1)) }
        context.move(to: drag.start)
        context.addLine(to: drag.end)
        context.strokePath()
        context.restoreGState()
    }
}
