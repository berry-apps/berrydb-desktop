import CoreGraphics
import Foundation

/// What a person can point at and select on a diagram.
public enum DiagramTarget: Sendable, Hashable {
    case table(DiagramNodeID)
    /// Foreign keys by their ids, in order. There are several where their
    /// lines run as one.
    case keys([String])
    /// By their ids on the board.
    case note(UUID)
    case area(UUID)
}

/// What a person does with a diagram on the screen. A picture has none of it.
public struct DiagramAids: Sendable, Equatable {
    public var pointed: DiagramTarget?
    public var selected: DiagramTarget?
    /// The tables that a person chose together, to do something with them.
    public var chosen: Set<DiagramNodeID> = []
    /// What a search found: tables, with those of their columns that it found.
    public var found: [DiagramNodeID: Set<String>]

    public init(pointed: DiagramTarget? = nil, selected: DiagramTarget? = nil, found: [DiagramNodeID: Set<String>] = [:]) {
        self.pointed = pointed
        self.selected = selected
        self.found = found
    }
}

extension DiagramScene {
    /// The card at a point, the keys whose mark is there, or the lines that
    /// are nearest to it and at most five points of the screen away.
    public func target(at point: CGPoint, zoom: CGFloat) -> DiagramTarget? {
        if let note = self.note(at: point) { return .note(note) }
        if let card = self.card(at: point) { return .table(card.id) }
        if let keys = openEnd(at: point, zoom: zoom) { return .keys(keys) }
        let reach = 5 / zoom
        var nearest = (distance: reach, keys: [String]())
        for (id, link) in links {
            guard let line = link.line, line.bounds.insetBy(dx: -reach, dy: -reach).contains(point) else { continue }
            let distance = line.distance(to: point)
            if distance < nearest.distance { nearest = (distance, [id]) } else if distance == nearest.distance { nearest.keys.append(id) }
        }
        return nearest.keys.isEmpty ? area(titledAt: point).map { .area($0) } : .keys(nearest.keys.sorted())
    }

    /// The same, but over a column that is in a key the keys and not the
    /// card, where the names of the columns are drawn.
    public func detailedTarget(at point: CGPoint, zoom: CGFloat) -> DiagramTarget? {
        if DiagramCloseness(zoom: zoom) != .names, note(at: point) == nil, let card = self.card(at: point),
           let row = card.rows.firstIndex(where: { abs($0.name.middle - point.y) <= CGFloat(CardShape.rowHeight) / 2 }) {
            let keys = links.filter { $0.value.rows[card.id]?.contains(row) == true }.keys.sorted()
            if !keys.isEmpty { return .keys(keys) }
        }
        return target(at: point, zoom: zoom)
    }

    /// The keys to a table that is not on the diagram whose mark is at the
    /// point.
    public func openEnd(at point: CGPoint, zoom: CGFloat) -> [String]? {
        guard DiagramCloseness(zoom: zoom) != .names else { return nil }
        for card in cards where card.frame.minY...card.frame.maxY ~= point.y {
            if let end = card.openEnds.first(where: { card.frame(of: $0).contains(point) }) { return end.keys }
        }
        return nil
    }

    /// Whether one of the keys has such a mark.
    public func isOpen(_ target: DiagramTarget, zoom: CGFloat) -> Bool {
        guard case .keys(let ids) = target, DiagramCloseness(zoom: zoom) != .names else { return false }
        return cards.contains { $0.openEnds.contains { !Set($0.keys).isDisjoint(with: ids) } }
    }

    /// The marks at a card, for a command each.
    public func openEnds(of table: DiagramNodeID) -> [(keys: [String], area: CGRect)] {
        guard let card = cards.first(where: { $0.id == table }) else { return [] }
        return card.openEnds.map { (keys: $0.keys, area: card.frame(of: $0)) }
    }

    /// The table whose line about its other columns is at the point and can
    /// be read.
    public func columnsToggle(at point: CGPoint, zoom: CGFloat) -> DiagramNodeID? {
        guard DiagramCloseness(zoom: zoom) == .everything, let card = self.card(at: point), card.columnsToggle != nil,
              let footnote = card.footnote, point.y >= footnote.middle - CGFloat(CardShape.rowHeight) / 2 else { return nil }
        return card.id
    }

    /// Whether the card lists all of its columns, for one that can be opened
    /// and folded. Nil for any other one.
    public func isExpanded(_ table: DiagramNodeID) -> Bool? {
        cards.first { $0.id == table }?.columnsToggle.map { $0 == .fewer }
    }

    /// The place of a key: where its line starts at the child, all of the
    /// line, and the rows of its columns at both ends. For a key without a
    /// line the rows take its place.
    public func place(ofKey key: String) -> (start: CGPoint, area: CGRect, rows: [CGRect])? {
        guard let link = links[key] else { return nil }
        let rows = cards.flatMap { card in (link.rows[card.id] ?? []).map(card.frame(ofRow:)) }
        if let line = link.line {
            let mark = line.marks.first { if case .child = $0.kind { true } else { false } }
            // The line between two groups has no mark.
            let start = mark.map { CGPoint(x: $0.point.x + $0.direction * $0.extent, y: $0.point.y) } ?? line.strokes.last?.points.last
            return start.map { (start: $0, area: line.bounds, rows: rows) }
        }
        guard let first = rows.first else { return nil }
        let area = rows.reduce(first) { $0.union($1) }
        return (start: CGPoint(x: area.minX, y: area.midY), area: area, rows: rows)
    }

    /// The columns that a card lists, and what stands below them.
    public func lines(of table: DiagramNodeID) -> (columns: [(name: String, area: CGRect)], footnote: (text: String, area: CGRect)?) {
        guard let card = cards.first(where: { $0.id == table }) else { return ([], nil) }
        return (
            columns: card.rows.indices.map { (name: card.rows[$0].name.string, area: card.frame(ofRow: $0)) },
            footnote: card.footnote.map { (text: $0.string, area: card.frame(ofLineAt: $0.middle)) }
        )
    }

    /// The tables that belong to the target, which stay as bright as they are
    /// while it is selected: a table with those that a key connects it to,
    /// or both ends of a key. Also those that are not on the diagram.
    public func tables(of target: DiagramTarget) -> Set<DiagramNodeID> {
        var tables: Set<DiagramNodeID> = []
        if case .table(let id) = target { tables = [id] }
        return keys(of: target).compactMap { links[$0] }.reduce(into: tables) { $0.formUnion($1.ends) }
    }

    /// All that changes its look with the target.
    public func area(of target: DiagramTarget) -> CGRect {
        if case .note(let id) = target { return (frame(ofNote: id) ?? .null).insetBy(dx: -12, dy: -12) }
        if case .area(let id) = target { return (frame(ofArea: id) ?? .null).insetBy(dx: -12, dy: -12) }
        let lit = keys(of: target).compactMap { links[$0] }
        let tables = self.tables(of: target)
        let frames = cards.filter { tables.contains($0.id) }.map(\.frame)
        return (frames + lit.compactMap(\.line?.bounds)).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -12, dy: -12)
    }

    /// The keys of a table are those that leave it and those that refer to it.
    func keys(of target: DiagramTarget) -> [String] {
        switch target {
        case .keys(let ids): ids
        case .table(let id): links.filter { $0.value.ends.contains(id) }.keys.sorted()
        case .note, .area: []
        }
    }

    private func card(at point: CGPoint) -> Card? { cards.first { $0.frame.contains(point) } }
}

extension DiagramScene.Card {
    fileprivate func frame(ofRow row: Int) -> CGRect { frame(ofLineAt: rows[row].name.middle) }

    func frame(of end: DiagramScene.OpenEnd) -> CGRect {
        let line = frame(ofLineAt: end.middle)
        return CGRect(x: line.minX - DiagramScene.OpenEnd.width, y: line.minY, width: DiagramScene.OpenEnd.width, height: line.height)
    }

    func frame(ofLineAt middle: CGFloat) -> CGRect {
        let height = CGFloat(CardShape.rowHeight)
        return CGRect(x: frame.minX, y: middle - height / 2, width: frame.width, height: height)
    }
}

extension DiagramScene.Trunk {
    /// Its pieces are level or upright.
    fileprivate func distance(to point: CGPoint) -> CGFloat {
        strokes.reduce(.infinity) { least, stroke in
            zip(stroke.points, stroke.points.dropFirst()).reduce(least) { least, piece in
                let (from, to) = piece
                let across = max(min(from.x, to.x) - point.x, 0, point.x - max(from.x, to.x))
                let down = max(min(from.y, to.y) - point.y, 0, point.y - max(from.y, to.y))
                return min(least, hypot(across, down))
            }
        }
    }
}
