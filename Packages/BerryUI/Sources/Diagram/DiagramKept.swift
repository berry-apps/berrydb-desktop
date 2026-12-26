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

/// How the tab of a kept diagram writes it.
struct DiagramKeeper {
    let id: UUID
    var name: String
    let save: @MainActor (KeptDiagram) throws -> Void
    /// The database that the connection is in, when the diagram is of another
    /// one. Nothing is read then: tables of the same names are others there.
    var otherDatabase: String?
    /// The tables that came to the schemas of the diagram since a person last
    /// looked.
    var newTables: [TableRef] = []
}

/// What undo goes back to.
struct DiagramStepBack {
    let reading: DiagramReading
    let board: DiagramBoard
    let expanded: Set<DiagramNodeID>
    /// What was still being laid out then.
    let arrangement: DiagramArrangement?
}

/// What the tabs of one kept diagram have in common. Each window has one of
/// its own, with its own connection and the part that it looks at.
struct DiagramShared {
    let step: DiagramStepBack
    var database: String
    let known: [String: Set<String>]
    let done: [DiagramStepBack]
    let undone: [DiagramStepBack]
}

/// Which tables are laid out again.
enum DiagramArrangement: Equatable {
    case all
    case some(Set<DiagramNodeID>)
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
        return reading
    }
}

extension DiagramTabState {
    static let undoLimit = 100

    var isKept: Bool { keeper != nil }
    var name: String { keeper?.name ?? subject.name }
    /// Also before the last change is on the screen: a person moves one table
    /// after the other.
    var canEdit: Bool { board != nil && isComplete && !isReading }
    /// Whether the diagram can be given a name.
    var canKeep: Bool { !isKept && canChange && drawing?.cards.isEmpty == false }

    private var newest: DiagramReading? { unshown?.reading ?? reading }

    /// All that the store keeps. Nil for a diagram that is not complete.
    func kept() -> KeptDiagram? {
        guard isComplete, let newest, let drawing else { return nil }
        let board = board ?? drawing.madeBoard
        return KeptDiagram(
            database: database, catalog: subject.catalog, tables: newest.model.tables.map { .init(schema: $0.ref.database, name: $0.ref.name) },
            known: known, board: board, expanded: expanded, showsLikely: newest.choice.likely.isShown,
            hiddenLikely: newest.choice.likely.hidden, viewport: viewport?.moved(by: CGVector(dx: -drawing.offset.dx, dy: -drawing.offset.dy))
        )
    }

    /// What was chosen on a kept diagram that has not been read yet. Nothing
    /// can be chosen before that.
    var choiceLeft: DiagramChoice? {
        guard let written, !isComplete else { return nil }
        var choice = DiagramChoice()
        choice.likely = DiagramLikelyChoice(isShown: written.showsLikely, hidden: written.hiddenLikely)
        return choice
    }

    // MARK: Writing

    static func tabs(of id: UUID) -> [DiagramTabState] { openTabs.allObjects.filter { $0.keeper?.id == id } }

    private var twins: [DiagramTabState] { keeper.map { Self.tabs(of: $0.id).filter { $0 !== self } } ?? [] }

    private var hasChange: Bool { kept().map { !$0.isArranged(like: written) } ?? false }

    /// Soon, and not with every step of a change. Not for a scroll.
    func writeSoon() {
        guard isKept, isComplete else { return }
        writing?.cancel()
        writing = Task {
            try? await Task.sleep(nanoseconds: Duration.milliseconds(500).nanoseconds)
            if !Task.isCancelled, hasChange { save() }
        }
    }

    /// Now, for a tab or a window that closes.
    func write() {
        writing?.cancel()
        // The part that this window looks at goes with what another one
        // changed a moment ago.
        if !hasChange { for twin in twins where twin.hasChange { twin.save() } }
        save()
    }

    private func save() {
        guard let keeper, missed == nil, let kept = self.kept(), kept != written, let step = stepBack else { return }
        do {
            try keeper.save(kept)
            let hadChange = !kept.isArranged(like: written)
            written = kept
            guard hadChange else { return }
            let shared = DiagramShared(step: step, database: database, known: known, done: done, undone: undone)
            for twin in twins { twin.adopt(shared) }
        } catch {
            announce(DiagramText.notWritten(error.localizedDescription), for: Self.errorDuration)
        }
    }

    /// Shows what another window changed.
    private func adopt(_ other: DiagramShared) {
        guard isComplete, !isReading, drawing != nil, let newest else { return missed = other }
        guard other.database == database else {
            keeper?.otherDatabase = database
            database = other.database
            return
        }
        (board, expanded, known, done, undone) = (other.step.board, other.step.expanded, other.known, other.done, other.undone)
        showChange(other.step.reading.updated(from: newest), arranging: other.step.arrangement, keepsPending: false)
        isAdopting = true
    }

    /// Once it is on the screen, nothing is left to write but where this
    /// window looks.
    func adopted() {
        let viewport = written?.viewport
        (isAdopting, written) = (false, kept())
        written?.viewport = viewport
    }

    func adoptMissed() {
        guard let other = missed, isComplete, !isReading else { return }
        missed = nil
        adopt(other)
    }

    // MARK: Undo

    /// Has to come before each change that can be undone.
    func remember() {
        guard let step = stepBack else { return }
        isAdopting = false
        undone = []
        done = (done + [step]).suffix(Self.undoLimit)
    }

    private var stepBack: DiagramStepBack? {
        guard let board, let newest else { return nil }
        return DiagramStepBack(reading: newest, board: board, expanded: expanded, arrangement: unshown?.arrangement)
    }

    func undo() { go(back: \.done, keeping: \.undone) }
    func redo() { go(back: \.undone, keeping: \.done) }

    private func go(
        back steps: ReferenceWritableKeyPath<DiagramTabState, [DiagramStepBack]>, keeping others: ReferenceWritableKeyPath<DiagramTabState, [DiagramStepBack]>
    ) {
        guard canEdit, let now = stepBack, let step = self[keyPath: steps].popLast() else { return }
        self[keyPath: others].append(now)
        (board, expanded, isAdopting) = (step.board, step.expanded, false)
        showChange(step.reading.updated(from: now.reading), arranging: step.arrangement, keepsPending: false)
    }

    // MARK: Changing

    /// - Parameter arrangement: what is laid out again after the change.
    func edit(arranging arrangement: DiagramArrangement? = nil, focus: DiagramTarget? = nil, _ change: (inout DiagramBoard) -> Void = { _ in }) {
        guard canEdit, var changed = board, let newest else { return }
        change(&changed)
        guard changed != board || arrangement != nil else { return }
        remember()
        board = changed
        showChange(newest, arranging: arrangement, focus: focus)
    }

    /// - Parameter keepsPending: whether an arrangement that is not on the
    ///   screen yet still has to be laid out.
    private func showChange(
        _ reading: DiagramReading, arranging arrangement: DiagramArrangement? = nil, focus: DiagramTarget? = nil, keepsPending: Bool = true
    ) {
        guard let earlier = drawing else { return }
        let (pending, finish) = (keepsPending ? unshown?.arrangement : nil, unshown?.finish)
        show(reading, after: earlier, focus: focus, arranging: arrangement ?? pending) { [self] drawing in
            if let finish { finish(drawing) } else { viewport = viewport.map { drawing.viewport($0, after: earlier) } }
        }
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
        expanded.remove(table)
        board?.columns[table] = shown.symmetricDifference([column])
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
        var new: [TableRef] = []
        for (schema, tables) in Dictionary(grouping: newest.model.tables.map(\.ref), by: { $0.database ?? "" }) {
            guard let names = listed[schema] else { continue }
            let seen = known[schema]?.union(tables.map(\.name))
            known[schema] = seen ?? names
            new += names.subtracting(seen ?? names).map { TableRef(database: schema.isEmpty ? nil : schema, name: $0) }
        }
        let sorted = DiagramModelBuilder.tables(new, besides: [])
        if keeper?.newTables != sorted { keeper?.newTables = sorted }
        writeSoon()
    }

    func addNewTables() {
        guard let tables = keeper?.newTables, !tables.isEmpty else { return }
        add(.tables(tables, nextTo: nil))
    }

    /// Does not offer them again.
    func dismissNewTables() {
        for table in keeper?.newTables ?? [] { known[table.database ?? "", default: []].insert(table.name) }
        keeper?.newTables = []
        isAdopting = false
        writeSoon()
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

    static func otherDatabase(_ database: String, now other: String, bundle: Bundle = berryModuleBundle) -> String {
        localized("This diagram is of the database “\(database)”, and the connection is in “\(other)”. Nothing was read, because tables of the same names are others there.", bundle)
    }

    static func newTables(_ tables: [TableRef], bundle: Bundle = berryModuleBundle) -> String {
        let named = tables.prefix(3).map(\.name).joined(separator: ", ")
        let count = tables.count == 1 ? localized("1 table is new in the database:", bundle) : localized("\(tables.count) tables are new in the database:", bundle)
        return count + " " + named + (tables.count > 3 ? "…" : "")
    }
}
