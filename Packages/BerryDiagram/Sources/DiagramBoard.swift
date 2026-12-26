import CoreGraphics
import Foundation

/// What a person made of a diagram: where the tables stand, which columns
/// they show, areas around some of them, and notes. It has names, places and
/// the person's own words, and nothing from the rows of a table.
public struct DiagramBoard: Sendable, Equatable, Codable {
    /// A coloured ground with a title behind some tables. It has no place of
    /// its own: it is as large as its tables need.
    public struct Area: Sendable, Equatable, Codable, Identifiable {
        public let id: UUID
        public var title: String
        /// An index into the colours of `DiagramPalette.groups`.
        public var color: Int
        public var tables: Set<DiagramNodeID>

        public init(id: UUID = UUID(), title: String, color: Int, tables: Set<DiagramNodeID>) {
            (self.id, self.title, self.color, self.tables) = (id, title, color, tables)
        }
    }

    public struct Note: Sendable, Equatable, Codable, Identifiable {
        public let id: UUID
        /// Markdown, of which emphasis, code, links and lists are drawn.
        public var text: String
        /// The table it is about. Nil for a free one.
        public var table: DiagramNodeID?
        /// Its upper left corner, counted from that of its table.
        public var place: CGPoint

        public init(id: UUID = UUID(), text: String, table: DiagramNodeID?, place: CGPoint) {
            (self.id, self.text, self.table, self.place) = (id, text, table, place)
        }
    }

    /// The upper left corners of the cards.
    public var places: [DiagramNodeID: CGPoint] = [:]
    /// The lines as they were drawn last. One is drawn anew when a card at
    /// one of its ends has moved or changed.
    public var routes: [DiagramRoute] = []
    public var areas: [Area] = []
    public var notes: [Note] = []
    /// The columns of the cards for which a person chose them one by one.
    public var columns: [DiagramNodeID: Set<String>] = [:]

    public init() {}

    /// Puts the tables into an area. A table is in one area at most.
    public mutating func add(_ area: Area) {
        for index in areas.indices { areas[index].tables.subtract(area.tables) }
        areas.removeAll { $0.tables.isEmpty || $0.id == area.id }
        areas.append(area)
    }

    /// Forgets all that belongs to a table that is taken off.
    public mutating func remove(_ table: DiagramNodeID) {
        places[table] = nil
        columns[table] = nil
        for index in areas.indices { areas[index].tables.remove(table) }
        areas.removeAll(where: \.tables.isEmpty)
        notes.removeAll { $0.table == table }
    }

    /// Goes on with tables that have another name, or were drawn before they
    /// were made. The id of a line can hold the names of its tables, so the
    /// lines are drawn anew.
    public mutating func follow(_ tables: [DiagramNodeID: DiagramNodeID]) {
        func id(_ table: DiagramNodeID) -> DiagramNodeID { tables[table] ?? table }
        places = Dictionary(places.map { (id($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        columns = Dictionary(columns.map { (id($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        for index in areas.indices { areas[index].tables = Set(areas[index].tables.map(id)) }
        for index in notes.indices { notes[index].table = notes[index].table.map(id) }
        routes = []
    }
}

extension DiagramNodeID: CodingKeyRepresentable {}

/// A board with a place for every table and a route for every line.
public struct PlacedBoard: Sendable {
    /// From the upper left corner at zero, like every layout.
    public let layout: DiagramLayoutResult
    /// What the places on the board are moved by for that.
    public let offset: CGVector
    public let board: DiagramBoard
    let areas: [(area: DiagramBoard.Area, frame: CGRect)]
    let notes: [(note: DiagramBoard.Note, frame: CGRect, text: NoteText)]
}

extension DiagramBoard {
    static let gap: CGFloat = 24
    public static let noteGap: CGFloat = 12

    /// The board that looks like a diagram that was laid out.
    public init(_ layout: DiagramLayoutResult) {
        places = Dictionary(uniqueKeysWithValues: layout.cards.map { ($0.id, $0.frame.origin) })
        routes = layout.routes
    }

    /// Places the cards where the board has them, and those that it does not
    /// have beside `anchor`. No card moves that a person has placed, but one
    /// below or beside a card that was opened gives way while it is open.
    /// - Throws: `CancellationError`.
    public func placed(
        _ model: DiagramModel, content: CardContent, beside anchor: DiagramNodeID? = nil, measuring: some DiagramTextMeasuring
    ) throws -> PlacedBoard {
        let graph = LayoutGraph(model, content: content, measuring: measuring)
        var board = self
        var frames = zip(graph.ids, graph.cards).map { id, card in
            CGRect(origin: places[id] ?? .zero, size: CGSize(width: card.width, height: card.height))
        }
        var taken = graph.ids.indices.filter { places[graph.ids[$0]] != nil }
        for index in graph.ids.indices where places[graph.ids[index]] == nil {
            try Task.checkCancellation()
            let others = taken.map { frames[$0] }
            let near = anchor.flatMap { id in taken.first { graph.ids[$0] == id } }.map { frames[$0] }
            frames[index].origin = Self.freePlace(for: frames[index].size, among: others, beside: near)
            board.places[graph.ids[index]] = frames[index].origin
            taken.append(index)
        }
        for index in frames.indices.sorted(by: { frames[$0].minY < frames[$1].minY }) where graph.cards[index].isExpanded {
            Self.makeRoom(below: index, in: &frames)
            Self.makeRoom(beside: index, in: &frames)
        }
        try Task.checkCancellation()

        let known = Dictionary(routes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let nextTrunk = (routes.map(\.trunk).max() ?? -1) + 1
        var trunks: [TrunkStart: Int] = [:]
        board.routes = (graph.edges + graph.selfReferences).map { edge in
            let (parent, child) = (frames[edge.parent], frames[edge.child])
            if let route = known[edge.id], route.fits(edge, parent: parent, child: child) { return route }
            // The new lines of one column of the parent run as one, like those
            // of a layout.
            let start = TrunkStart(edge, side: .init(from: parent, to: child))
            let trunk = trunks[start] ?? nextTrunk + trunks.count
            trunks[start] = trunk
            return DiagramRoute(edge, trunk: trunk, side: start.side, parent: parent, child: child)
        }.sorted { $0.id < $1.id }

        let shown = Dictionary(uniqueKeysWithValues: zip(graph.ids, frames))
        var areaFrames: [(area: Area, frame: CGRect)] = areas.compactMap { area in
            let inside = area.tables.compactMap { shown[$0] }.reduce(CGRect.null) { $0.union($1) }
            return inside.isNull ? nil : (area: area, frame: area.frame(around: inside))
        }
        var noteFrames: [(note: Note, frame: CGRect, text: NoteText)] = notes.compactMap { note in
            let text = NoteText(note.text, measuring: measuring)
            guard let table = note.table else { return (note, CGRect(origin: note.place, size: text.size), text) }
            return shown[table].map { card in
                var frame = CGRect(origin: card.origin, size: text.size).offsetBy(dx: note.place.x, dy: note.place.y)
                // A card that was opened reaches farther down.
                if frame.intersects(card) { frame.origin.y = card.maxY + Self.noteGap }
                return (note, frame, text)
            }
        }

        let all = frames + areaFrames.map(\.frame) + noteFrames.map(\.frame)
            + board.routes.flatMap(\.points).map { CGRect(origin: $0, size: .zero) }
        let bounds = all.reduce(CGRect.null) { $0.union($1) }
        let offset = bounds.isNull ? CGVector.zero : CGVector(dx: -bounds.minX, dy: -bounds.minY)
        func moved(_ frame: CGRect) -> CGRect { frame.offsetBy(dx: offset.dx, dy: offset.dy) }
        for index in areaFrames.indices { areaFrames[index].frame = moved(areaFrames[index].frame) }
        for index in noteFrames.indices { noteFrames[index].frame = moved(noteFrames[index].frame) }
        let cards = graph.ids.indices.map { index in
            let shape = graph.cards[index]
            return DiagramLayoutResult.Card(
                id: graph.ids[index], frame: moved(frames[index]), headerHeight: CGFloat(shape.headerHeight), columns: shape.columns,
                hiddenColumnCount: shape.hiddenColumnCount, isExpanded: shape.isExpanded
            )
        }
        let routes = board.routes.map { route in
            var route = route
            route.move(by: offset)
            return route
        }
        let layout = DiagramLayoutResult(
            cards: cards, routes: routes, size: bounds.isNull ? .zero : bounds.size, unrelatedFrame: nil, order: DiagramOrder(), stoppedEarly: false
        )
        return PlacedBoard(layout: layout, offset: offset, board: board, areas: areaFrames, notes: noteFrames)
    }

    /// Lays the tables out again, all or some of them. Some keep the corner
    /// that they have together, or go below it when they need more room than
    /// is there.
    /// - Parameter frames: where all cards are now, on the board.
    /// - Throws: `CancellationError`.
    public mutating func arrange(
        _ tables: Set<DiagramNodeID>? = nil, of model: DiagramModel, content: CardContent, among frames: [DiagramNodeID: CGRect],
        timeLimit: Duration?, measuring: some DiagramTextMeasuring
    ) throws {
        var part = model
        for table in model.tables where tables?.contains(table.id) == false { part.remove(table.id) }
        let layout = try DiagramLayout.arrange(part, options: .init(content: content, timeLimit: timeLimit), measuring: measuring)
        guard let tables else {
            places = Dictionary(uniqueKeysWithValues: layout.cards.map { ($0.id, $0.frame.origin) })
            routes = layout.routes
            return
        }
        let corner = tables.compactMap { frames[$0] }.reduce(CGRect.null) { $0.union($1) }
        guard !corner.isNull else { return }
        let others = frames.filter { !tables.contains($0.key) }.map(\.value)
        let place = Self.place(for: layout.size, at: corner.origin, among: others)
        for card in layout.cards { places[card.id] = CGPoint(x: card.frame.minX + place.x, y: card.frame.minY + place.y) }
        let ids = Set(layout.routes.map(\.id)), trunks = (routes.map(\.trunk).max() ?? -1) + 1
        routes = routes.filter { !ids.contains($0.id) } + layout.routes.map { route in
            var route = route
            route.move(by: CGVector(dx: place.x, dy: place.y))
            route.trunk += trunks
            return route
        }
    }

    // MARK: Places

    /// The first free place from `start` down.
    private static func place(for size: CGSize, at start: CGPoint, among others: [CGRect]) -> CGPoint {
        var place = CGRect(origin: start, size: size)
        while let other = others.first(where: { $0.insetBy(dx: -gap / 2, dy: -gap / 2).intersects(place) }) { place.origin.y = other.maxY + gap }
        return place.origin
    }

    /// Right or left of a card, whichever is nearer to its height, and
    /// without one below all others.
    private static func freePlace(for size: CGSize, among others: [CGRect], beside card: CGRect?) -> CGPoint {
        guard let card else {
            let all = others.reduce(CGRect.null) { $0.union($1) }
            guard !all.isNull else { return .zero }
            let places = (0..<4).map { place(for: size, at: CGPoint(x: all.minX + CGFloat($0) * 360, y: all.minY), among: others) }
            return places.min { ($0.y, $0.x) < ($1.y, $1.x) } ?? .zero
        }
        let sides = [card.maxX + 80, card.minX - 80 - size.width].map { place(for: size, at: CGPoint(x: $0, y: card.minY), among: others) }
        return sides[1].y < sides[0].y ? sides[1] : sides[0]
    }

    /// An open card is wider too. Moves those at its height or above to its
    /// right, or down from there to the first free place.
    private static func makeRoom(beside index: Int, in frames: inout [CGRect]) {
        for other in frames.indices where frames[other].minX > frames[index].minX && frames[other].intersects(frames[index]) {
            let others = frames.indices.filter { $0 != other }.map { frames[$0] }
            let start = CGPoint(x: frames[index].maxX + gap, y: frames[other].minY)
            frames[other].origin = place(for: frames[other].size, at: start, among: others)
        }
    }

    /// Moves the cards down that the one at `index` covers. The upper ones
    /// go first, each to the first place that is free then, and those below
    /// give way to them in turn.
    private static func makeRoom(below index: Int, in frames: inout [CGRect]) {
        let order = frames.indices.sorted { (frames[$0].minY, $0) < (frames[$1].minY, $1) }
        let lower = order.filter { frames[$0].minY > frames[index].minY }
        var settled = order.filter { frames[$0].minY <= frames[index].minY }.map { frames[$0] }
        var grown = [frames[index]]
        for card in lower {
            if grown.contains(where: { $0.intersects(frames[card]) }) {
                frames[card].origin = place(for: frames[card].size, at: frames[card].origin, among: settled)
                grown.append(frames[card])
            }
            settled.append(frames[card])
        }
    }
}

extension DiagramBoard.Area {
    static let margin: CGFloat = 16
    public static let titleHeight: CGFloat = 28

    fileprivate func frame(around tables: CGRect) -> CGRect {
        let frame = tables.insetBy(dx: -Self.margin, dy: -Self.margin)
        return CGRect(x: frame.minX, y: frame.minY - Self.titleHeight, width: frame.width, height: frame.height + Self.titleHeight)
    }
}

/// What new lines have in common that leave the parent as one.
private struct TrunkStart: Hashable {
    /// Where the child is. Around the right sides of both cards goes a line
    /// that has no room between them.
    enum Side {
        case left, right, around

        init(from parent: CGRect, to child: CGRect) {
            self = child.minX - parent.maxX >= 2 * DiagramRoute.reach ? .right
                : parent.minX - child.maxX >= 2 * DiagramRoute.reach ? .left : .around
        }
    }

    let side: Side
    private let parent: Int
    private let rows: [Int]
    private let end: DiagramCardinality.ParentEnd
    private let isLikely: Bool

    init(_ edge: LayoutGraph.Edge, side: Side) {
        self.side = side
        (parent, rows, end, isLikely) = (edge.parent, edge.parentRows, edge.parentEnd, edge.isLikely)
    }
}

extension DiagramRoute {
    /// How far a line that goes around the cards stays away from them.
    fileprivate static let reach: CGFloat = 38

    /// Whether the line still ends at the rows of its key.
    fileprivate func fits(_ edge: LayoutGraph.Edge, parent: CGRect, child: CGRect) -> Bool {
        func meets(_ point: CGPoint?, _ card: CGRect, port: Int) -> Bool {
            guard let point else { return false }
            let isAtSide = abs(point.x - card.minX) < 0.5 || abs(point.x - card.maxX) < 0.5
            return isAtSide && abs(point.y - card.minY - CGFloat(port)) <= CGFloat(LineEnds.shiftLimit)
        }
        return meets(points.first, parent, port: edge.parentPort) && meets(points.last, child, port: edge.childPort)
            && parentBranches.count == edge.parentRows.count - 1 && childBranches.count == edge.childRows.count - 1
    }

    /// Leaves the parent as every line of its trunk does, and goes to the
    /// child from there. It can pass below other cards: a person who moves
    /// the cards sees where it goes.
    fileprivate init(_ edge: LayoutGraph.Edge, trunk: Int, side: TrunkStart.Side, parent: CGRect, child: CGRect) {
        // Trunks beside each other do not run as one.
        let away = Self.reach + CGFloat(trunk % 4) * 6
        let isParentRight = side != .left, isChildRight = side != .right
        let across = switch side {
        case .right: parent.maxX + away
        case .left: parent.minX - away
        case .around: max(parent.maxX, child.maxX) + away
        }

        func end(_ card: CGRect, _ isRight: Bool, _ rows: [Int], _ main: Int) -> (point: CGPoint, branches: [[CGPoint]]) {
            let side = isRight ? card.maxX : card.minX
            let meeting = side + CGFloat(isRight ? LineEnds.branchLength : -LineEnds.branchLength)
            let height = card.minY + CGFloat(rows[main])
            let branches = rows.indices.filter { $0 != main }.map { row in
                let start = card.minY + CGFloat(rows[row])
                return [CGPoint(x: side, y: start), CGPoint(x: meeting, y: start), CGPoint(x: meeting, y: height)]
            }
            return (CGPoint(x: side, y: height), branches)
        }
        let (from, to) = (end(parent, isParentRight, edge.parentRows, edge.parentMain), end(child, isChildRight, edge.childRows, edge.childMain))
        let isLevel = from.point.y == to.point.y && side != .around
        let corners = isLevel ? [] : [CGPoint(x: across, y: from.point.y), CGPoint(x: across, y: to.point.y)]
        self.init(
            id: edge.id, trunk: trunk, points: [from.point] + corners + [to.point], parentBranches: from.branches, childBranches: to.branches
        )
    }
}
