import CoreGraphics

/// What a person can point at and select on a diagram.
public enum DiagramTarget: Sendable, Hashable {
    case table(DiagramNodeID)
    /// Foreign keys by their ids, in order. There are several where their
    /// lines run as one.
    case keys([String])
}

/// What a person does with a diagram on the screen. A picture has none of it.
public struct DiagramAids: Sendable, Equatable {
    public var pointed: DiagramTarget?
    public var selected: DiagramTarget?

    public init(pointed: DiagramTarget? = nil, selected: DiagramTarget? = nil) {
        self.pointed = pointed
        self.selected = selected
    }
}

extension DiagramScene {
    /// The card at a point, or the lines that are nearest to it and at most
    /// five points of the screen away.
    public func target(at point: CGPoint, zoom: CGFloat) -> DiagramTarget? {
        if let card = card(at: point) { return .table(card.id) }
        let reach = 5 / zoom
        var nearest = (distance: reach, keys: [String]())
        for (id, link) in links {
            guard let line = link.line, line.bounds.insetBy(dx: -reach, dy: -reach).contains(point) else { continue }
            let distance = line.distance(to: point)
            if distance < nearest.distance { nearest = (distance, [id]) } else if distance == nearest.distance { nearest.keys.append(id) }
        }
        return nearest.keys.isEmpty ? nil : .keys(nearest.keys.sorted())
    }

    /// The same, but over a column that is in a key the keys and not the
    /// card, where the names of the columns are drawn.
    public func detailedTarget(at point: CGPoint, zoom: CGFloat) -> DiagramTarget? {
        if DiagramCloseness(zoom: zoom) != .names, let card = card(at: point),
           let row = card.rows.firstIndex(where: { abs($0.name.middle - point.y) <= CGFloat(CardShape.rowHeight) / 2 }) {
            let keys = links.filter { $0.value.rows[card.id]?.contains(row) == true }.keys.sorted()
            if !keys.isEmpty { return .keys(keys) }
        }
        return target(at: point, zoom: zoom)
    }

    /// The table whose line about its other columns is at the point and can
    /// be read.
    public func columnsToggle(at point: CGPoint, zoom: CGFloat) -> DiagramNodeID? {
        guard DiagramCloseness(zoom: zoom) == .everything, let card = card(at: point), card.columnsToggle != nil,
              let footnote = card.footnote, point.y >= footnote.middle - CGFloat(CardShape.rowHeight) / 2 else { return nil }
        return card.id
    }

    /// Whether the card lists all of its columns, for one that can be opened
    /// and folded. Nil for any other one.
    public func isExpanded(_ table: DiagramNodeID) -> Bool? {
        cards.first { $0.id == table }?.columnsToggle.map { $0 == .fewer }
    }

    /// The place of a key: where its line starts at the child, and all of the
    /// line. For one without a line these are the rows of its columns.
    public func place(ofKey key: String) -> (start: CGPoint, area: CGRect)? {
        guard let link = links[key] else { return nil }
        if let line = link.line {
            let mark = line.marks.first { if case .child = $0.kind { true } else { false } }
            return mark.map { (CGPoint(x: $0.point.x + $0.direction * $0.extent, y: $0.point.y), line.bounds) }
        }
        for (id, rows) in link.rows {
            guard let card = cards.first(where: { $0.id == id }), let first = rows.min(), let last = rows.max() else { continue }
            let area = card.frame(ofRow: first).union(card.frame(ofRow: last))
            return (CGPoint(x: area.minX, y: area.midY), area)
        }
        return nil
    }

    /// The columns that a card lists, and what stands below them.
    public func lines(of table: DiagramNodeID) -> (columns: [(name: String, area: CGRect)], footnote: (text: String, area: CGRect)?) {
        guard let card = cards.first(where: { $0.id == table }) else { return ([], nil) }
        let columns: [(name: String, area: CGRect)] = card.rows.indices.map { (card.rows[$0].name.string, card.frame(ofRow: $0)) }
        let footnote: (text: String, area: CGRect)? = card.footnote.map { ($0.string, card.frame(ofLineAt: $0.middle)) }
        return (columns, footnote)
    }

    /// All that changes its look with the target.
    public func area(of target: DiagramTarget) -> CGRect {
        let lit = keys(of: target).compactMap { links[$0] }
        var tables = lit.reduce(into: Set<DiagramNodeID>()) { $0.formUnion($1.ends) }
        if case .table(let id) = target { tables.insert(id) }
        let frames = cards.filter { tables.contains($0.id) }.map(\.frame)
        return (frames + lit.compactMap(\.line?.bounds)).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -12, dy: -12)
    }

    /// The keys of a table are those that leave it and those that refer to it.
    func keys(of target: DiagramTarget) -> [String] {
        switch target {
        case .keys(let ids): ids
        case .table(let id): links.filter { $0.value.ends.contains(id) }.keys.sorted()
        }
    }

    private func card(at point: CGPoint) -> Card? { cards.first { $0.frame.contains(point) } }
}

extension DiagramScene.Card {
    fileprivate func frame(ofRow row: Int) -> CGRect { frame(ofLineAt: rows[row].name.middle) }

    fileprivate func frame(ofLineAt middle: CGFloat) -> CGRect {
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
