import AppKit
import BerryDiagram
import BerryDriverKit

/// A diagram with a name, as the store keeps it: names, places and the
/// person's own texts.
struct KeptDiagram: Codable, Equatable, Sendable {
    struct Table: Codable, Equatable, Sendable {
        let schema: String?
        let name: String
    }

    /// Counts up when an older app could not write back all that is here.
    static let format = 1

    /// Nil in what was written before it was counted.
    var format: Int? = KeptDiagram.format
    var database: String
    /// Nil where a connection has one database, and where `Table.schema` says
    /// which one it is.
    var catalog: String?
    var tables: [Table]
    /// The tables that a person has seen in the list of each schema, for
    /// telling which ones are new.
    var known: [String: Set<String>] = [:]
    var board = DiagramBoard()
    /// The cards that list every column.
    var expanded: Set<DiagramNodeID> = []
    var showsLikely = false
    var hiddenLikely: Set<String> = []
    /// Counted from the same corner as the places on the board.
    var viewport: DiagramViewport?

    /// Whether nothing differs but the part that is looked at.
    func isArranged(like other: KeptDiagram?) -> Bool {
        var seen = self
        seen.viewport = other?.viewport
        return seen == other
    }

    var refs: [TableRef] { tables.map { TableRef(database: $0.schema, name: $0.name) } }
}

extension DiagramViewport {
    func moved(by offset: CGVector) -> DiagramViewport {
        DiagramViewport(zoom: zoom, center: CGPoint(x: center.x + offset.dx, y: center.y + offset.dy))
    }
}

extension DiagramReading {
    /// These tables and choices, with what is known of the tables now. What
    /// is on this one alone comes as it was read then.
    func updated(from now: DiagramReading) -> DiagramReading {
        var reading = now
        let current = Dictionary(uniqueKeysWithValues: now.model.tables.map { ($0.id, $0) })
        let tables = Set(model.tables.map(\.id))
        reading.choice = choice
        reading.model.tables = model.tables.map { current[$0.id] ?? $0 }
        reading.model.relationships = now.model.relationships.filter { tables.contains($0.child) }
            + model.relationships.filter { current[$0.child] == nil }
        reading.model.tablesWithHiddenKeys = now.model.tablesWithHiddenKeys.intersection(tables)
            .union(model.tablesWithHiddenKeys.filter { current[$0] == nil })
        return reading
    }
}

extension DiagramTabState {
    var isKept: Bool { document.id != nil }
    var name: String { isKept ? document.name : subject.name }
    var database: String { document.database }
    var board: DiagramBoard? { document.board }
    var expanded: Set<DiagramNodeID> { document.expanded }
    var done: [DiagramStepBack] { document.done }
    var undone: [DiagramStepBack] { document.undone }
    /// The database that the connection is in, when the diagram is of another
    /// one. Nothing is read then: tables of the same names are others there.
    var otherDatabase: String? { connected == document.database ? nil : connected }
    /// Also before the last change is on the screen: a person moves one table
    /// after the other.
    var canEdit: Bool { board != nil && isComplete && !isReading }
    /// Whether this window knows the tables, also when they are not on the
    /// screen yet. One that is reading lays out what is there when that ends.
    var canLayOut: Bool {
        guard !isReading, otherDatabase == nil, let own = unshown?.reading ?? reading else { return false }
        return own.interruption == nil
    }
    /// Whether the diagram can be given a name.
    var canKeep: Bool { document.isDeleted || !isKept && canChange && drawing?.cards.isEmpty == false }

    /// The tables with the last change of any window, and what this one knows
    /// of them.
    var newest: DiagramReading? {
        guard let own = unshown?.reading ?? reading else { return nil }
        return document.reading?.updated(from: own) ?? own
    }

    /// All that the store keeps. Nil for a diagram that is not complete. One
    /// that no window has read is as it was.
    func kept() -> KeptDiagram? {
        guard let reading = document.reading ?? (isComplete ? newest : nil), var board = board ?? drawing?.madeBoard else { return document.written }
        // What is planned is not kept, and neither is where it stands.
        for table in board.places.keys where DiagramPlan.isNew(table) { board.remove(table) }
        board.routes.removeAll { DiagramPlan.isNew(DiagramNodeID(rawValue: $0.id)) }
        let expanded = expanded.filter { !DiagramPlan.isNew($0) }
        let place = drawing.flatMap { drawing in viewport?.moved(by: CGVector(dx: -drawing.offset.dx, dy: -drawing.offset.dy)) }
        return KeptDiagram(
            database: database, catalog: subject.catalog, tables: reading.model.tables.map { .init(schema: $0.ref.database, name: $0.ref.name) },
            known: document.known, board: board, expanded: expanded, showsLikely: reading.choice.likely.isShown,
            hiddenLikely: reading.choice.likely.hidden, viewport: place ?? document.written?.viewport
        )
    }

    /// For a tab or a window that closes.
    func write() { document.write(from: self) }

    // MARK: Undo

    /// Has to come before each change that can be undone.
    func remember() {
        if let stepBack { document.remember(stepBack) }
    }

    private var stepBack: DiagramStepBack? {
        guard let board, let newest else { return nil }
        return DiagramStepBack(reading: newest, board: board, expanded: expanded, arrangement: document.arrangement, stamp: DiagramSteps.next())
    }

    func undo() { go(back: \.done, keeping: \.undone) }
    func redo() { go(back: \.undone, keeping: \.done) }

    private func go(
        back steps: ReferenceWritableKeyPath<DiagramDocument, [DiagramStepBack]>, keeping others: ReferenceWritableKeyPath<DiagramDocument, [DiagramStepBack]>
    ) {
        guard canEdit, var now = stepBack, let step = document[keyPath: steps].popLast() else { return }
        now.stamp = step.stamp
        document[keyPath: others].append(now)
        (document.board, document.expanded, document.arrangement) = (step.board, step.expanded, step.arrangement)
        showChange(step.reading.updated(from: now.reading))
    }

    // MARK: Changing

    /// - Parameter arrangement: what is laid out again after the change.
    func edit(arranging arrangement: DiagramArrangement? = nil, focus: DiagramTarget? = nil, _ change: (inout DiagramBoard) -> Void = { _ in }) {
        guard canEdit, var changed = board, let newest else { return }
        change(&changed)
        guard changed != board || arrangement != nil else { return }
        remember()
        document.board = changed
        if let arrangement { document.arrangement = arrangement }
        showChange(newest, focus: focus)
    }

    private func showChange(_ reading: DiagramReading, focus: DiagramTarget? = nil, isOwn: Bool = true) {
        // Nil in a window that is still opening.
        let (earlier, finish) = (drawing, unshown?.finish)
        show(reading, after: earlier, focus: focus, isOwn: isOwn) { [self] drawing in
            if let finish { return finish(drawing) }
            if let earlier { viewport = viewport.map { drawing.viewport($0, after: earlier) } }
        }
    }

    /// Shows what another window changed. One that is reading does it when
    /// that ends.
    func follow() {
        if canLayOut, let newest { showChange(newest, isOwn: false) }
    }

    /// As a change of this window.
    func layOutAgain() {
        if let newest { showChange(newest) }
    }

    /// Moves tables, areas with their tables, and notes. A note goes with its
    /// table without being named.
    func move(_ targets: Set<DiagramTarget>, by distance: CGVector) {
        let drawing = drawing
        edit { board in
            let tables = Self.tables(in: targets, on: board)
            func moved(_ place: CGPoint, _ target: DiagramTarget) -> CGPoint {
                let shift = drawing?.shift(of: target, from: place) ?? .zero
                return CGPoint(x: place.x + shift.dx + distance.dx, y: place.y + shift.dy + distance.dy)
            }
            for table in tables { board.places[table] = board.places[table].map { moved($0, .table(table)) } }
            for index in board.notes.indices where targets.contains(.note(board.notes[index].id)) {
                if let table = board.notes[index].table, tables.contains(table) { continue }
                board.notes[index].place = moved(board.notes[index].place, .note(board.notes[index].id))
            }
        }
    }

    static func tables(in targets: Set<DiagramTarget>, on board: DiagramBoard) -> Set<DiagramNodeID> {
        targets.reduce(into: []) { tables, target in
            switch target {
            case .table(let id): tables.insert(id)
            case .area(let id): tables.formUnion(board.areas.first { $0.id == id }?.tables ?? [])
            case .keys, .note: break
            }
        }
    }

    /// Puts a note where it was, or a new one. One without a word goes.
    func put(_ note: DiagramBoard.Note) {
        let isEmpty = note.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        edit(focus: isEmpty ? nil : .note(note.id)) { board in
            if let index = board.notes.firstIndex(where: { $0.id == note.id }) {
                if isEmpty { board.notes.remove(at: index) } else { board.notes[index].text = note.text }
            } else if !isEmpty {
                board.notes.append(note)
            }
        }
    }

    /// Takes a note or an area off. The tables of an area stay.
    func delete(_ target: DiagramTarget) {
        edit { board in
            board.notes.removeAll { target == .note($0.id) }
            board.areas.removeAll { target == .area($0.id) }
        }
    }

    /// A note without words, to be written: beside its table, or at a point
    /// of the scene.
    func newNote(at place: CGPoint, about table: DiagramNodeID? = nil) -> DiagramBoard.Note {
        guard let table, let frame = drawing?.frame(of: table) else {
            let offset = drawing?.offset ?? .zero
            return .init(text: "", table: nil, place: CGPoint(x: place.x - offset.dx, y: place.y - offset.dy))
        }
        // Where a short one covers no table and no name of a group, if there
        // is such a place.
        let (gap, size) = (DiagramBoard.noteGap, CGSize(width: 180, height: 54))
        let places = [
            CGPoint(x: 0, y: frame.height + gap), CGPoint(x: 0, y: -size.height - gap), CGPoint(x: frame.width + gap, y: 0),
            CGPoint(x: -size.width - gap, y: 0),
        ]
        let areas = board?.areas.compactMap { drawing?.scene.frame(ofArea: $0.id) } ?? []
        let titles = areas.map { CGRect(origin: $0.origin, size: CGSize(width: $0.width, height: DiagramBoard.Area.titleHeight)) }
        let others = (drawing?.cards.map(\.frame) ?? []) + titles
        let free = places.first { place in
            let note = CGRect(origin: CGPoint(x: frame.minX + place.x, y: frame.minY + place.y), size: size)
            return !others.contains { $0.intersects(note) }
        }
        return .init(text: "", table: table, place: free ?? places[0])
    }

    /// Shows a column on a card that lists only some, or hides it.
    func toggleColumn(_ column: String, of table: DiagramNodeID) {
        guard canEdit, let drawing, let newest else { return }
        let shown = Set(drawing.scene.lines(of: table).columns.map(\.name))
        remember()
        document.expanded.remove(table)
        document.board?.columns[table] = shown.symmetricDifference([column])
        showChange(newest)
    }

    // MARK: Tables that are new

    /// Compares with what the sidebar lists. A schema that is looked at for
    /// the first time has nothing new.
    func compare(with objects: [SchemaObject]) {
        guard isKept, isComplete, let newest else { return }
        var listed: [String: Set<String>] = [:]
        for table in objects where table.kind == .table && table.catalog == subject.catalog {
            listed[table.database ?? "", default: []].insert(table.name)
        }
        var (new, known): ([TableRef], [String: Set<String>]) = ([], document.known)
        for (schema, tables) in Dictionary(grouping: newest.model.tables.map(\.ref), by: { $0.database ?? "" }) {
            guard let names = listed[schema] else { continue }
            let seen = known[schema]?.union(tables.map(\.name))
            known[schema] = seen ?? names
            new += names.subtracting(seen ?? names).map { TableRef(database: schema.isEmpty ? nil : schema, name: $0) }
        }
        let sorted = DiagramModelBuilder.tables(new, besides: [])
        if unseen != sorted { unseen = sorted }
        if document.known != known { document.known = known }
        document.writeSoon(from: self)
    }

    /// The tables that came to the schemas of the diagram since a person last
    /// looked, in any window.
    var newTables: [TableRef] { unseen.filter { document.known[$0.database ?? ""]?.contains($0.name) != true } }

    func addNewTables() {
        if !newTables.isEmpty { add(.tables(newTables, nextTo: nil)) }
    }

    /// Does not offer them again.
    func dismissNewTables() {
        for table in newTables { document.known[table.database ?? "", default: []].insert(table.name) }
        document.writeSoon(from: self)
    }
}

extension DiagramDrawing {
    /// A board that looks like this diagram.
    var madeBoard: DiagramBoard {
        var board = DiagramBoard(layout)
        board.places[Self.omittedCard] = nil
        // It lists more columns than the others, and is one of them then.
        if let root, scene.isExpanded(root) != true { board.columns[root] = Set(scene.lines(of: root).columns.map(\.name)) }
        return board
    }

    /// How far a card or a note is from its place, because an open card needs
    /// the room. Zero when it was given another place since.
    func shift(of target: DiagramTarget, from place: CGPoint) -> CGVector {
        let (corner, before): (CGPoint?, CGPoint?)
        switch target {
        case .table(let id): (corner, before) = (frames[id]?.origin, board?.places[id])
        case .note(let id):
            let note = board?.notes.first { $0.id == id }
            let start = note?.table.flatMap { frame(of: $0)?.origin } ?? CGPoint(x: offset.dx, y: offset.dy)
            corner = scene.frame(ofNote: id).map { CGPoint(x: $0.minX - start.x, y: $0.minY - start.y) }
            before = note?.place
        case .area, .keys: return .zero
        }
        guard let corner, before == place else { return .zero }
        return CGVector(dx: corner.x - place.x, dy: corner.y - place.y)
    }

    /// Where the cards are on the board.
    var frames: [DiagramNodeID: CGRect] {
        Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.frame.offsetBy(dx: -offset.dx, dy: -offset.dy)) })
    }
}

extension DiagramText {
    static func notWritten(_ reason: String) -> String { localized("The last change to the diagram was not saved. \(reason)", berryModuleBundle) }

    static var deleted: String {
        localized("This diagram was deleted. Changes to it are not kept until it is saved again.", berryModuleBundle)
    }

    static var connectionDeleted: String {
        localized("The connection of this diagram was deleted, so the diagram cannot be saved. It can still be copied and exported.", berryModuleBundle)
    }

    static func otherDatabase(_ database: String, now other: String, bundle: Bundle = berryModuleBundle) -> String {
        localized("This diagram is of the database “\(database)”, and the connection is in “\(other)”. Nothing was read, because tables of the same names are others there.", bundle)
    }

    static func newTables(_ tables: [TableRef], bundle: Bundle = berryModuleBundle) -> String {
        let named = tables.prefix(3).map(\.name).joined(separator: ", ")
        let count = tables.count == 1 ? localized("1 table is new in the database:", bundle) : localized("\(tables.count) tables are new in the database:", bundle)
        return count + " " + named + (tables.count > 3 ? "…" : "")
    }
}
