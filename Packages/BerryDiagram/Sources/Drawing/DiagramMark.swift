import CoreGraphics

/// What somebody plans for a part of a diagram and has not carried out. The
/// signs differ in shape, so nobody needs their colours to tell them apart.
public enum DiagramMark: Sendable, Hashable, CaseIterable {
    case added
    /// Itself or something in it.
    case changed
    case removed
}

extension DiagramScene {
    /// The sign of a plan, beside what it is about.
    struct Badge: Sendable, Equatable {
        static let diameter: CGFloat = 10
        /// How far from the child a line has it: past the mark for the number
        /// of rows, and before the line meets others on the way to one parent.
        static let distanceOnLine: CGFloat = 27

        let mark: DiagramMark
        /// Its middle: on the edge of a card for the table, in the margin
        /// for a column, or on a line.
        let place: CGPoint
        /// The corner of the card, where it is when only names are drawn. A
        /// line has none then.
        let corner: CGPoint?
    }

    /// Whether anything on the diagram is only planned.
    public var hasPlans: Bool { !badges.isEmpty }

    static func badges(of model: DiagramModel, cards: [Card], links: [String: Link]) -> [Badge] {
        var badges: [Badge] = []
        var rows: [DiagramNodeID: Set<Int>] = [:]
        let tables = Dictionary(model.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let places = Dictionary(cards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func middle(of row: Int, on card: Card) -> CGPoint {
            CGPoint(x: card.frame.minX + CGFloat(CardShape.margin) / 2, y: card.rows[row].name.middle)
        }
        for card in cards {
            guard let table = tables[card.id], let mark = table.mark else { continue }
            // No line ends beside the name, which begins where the margin does.
            let place = CGPoint(x: card.frame.minX, y: card.name.middle)
            badges.append(Badge(mark: mark, place: place, corner: card.frame.origin))
            for row in card.rows.indices {
                let name = card.rows[row].name.string
                guard let mark = table.columns.first(where: { $0.name == name })?.mark else { continue }
                badges.append(Badge(mark: mark, place: middle(of: row, on: card), corner: nil))
                rows[card.id, default: []].insert(row)
            }
        }
        for key in model.relationships {
            guard let mark = key.mark, let link = links[key.id] else { continue }
            if let place = link.line?.place(fromChild: Badge.distanceOnLine) {
                badges.append(Badge(mark: mark, place: place, corner: nil))
                continue
            }
            // A key to a table that is not on the diagram has no line, so its
            // columns say it.
            guard let card = places[key.child] else { continue }
            for row in (link.rows[key.child] ?? []).sorted() where rows[key.child, default: []].insert(row).inserted {
                badges.append(Badge(mark: mark, place: middle(of: row, on: card), corner: nil))
            }
        }
        return badges
    }
}

extension DiagramScene.Trunk {
    /// The point this far along the line of one key, from its child. The end
    /// of a shorter line.
    func place(fromChild distance: CGFloat) -> CGPoint? {
        let mark = marks.first { mark in
            if case .child = mark.kind { true } else { false }
        }
        guard let start = mark?.point ?? strokes.last?.points.last else { return nil }
        guard let stroke = strokes.first(where: { $0.points.first == start || $0.points.last == start }) else { return start }
        let points: [CGPoint] = stroke.points.first == start ? stroke.points : Array(stroke.points.reversed())
        var left = distance
        for (from, to) in zip(points, points.dropFirst()) {
            let length = abs(to.x - from.x) + abs(to.y - from.y)
            if left <= length, length > 0 {
                let share = left / length
                return CGPoint(x: from.x + (to.x - from.x) * share, y: from.y + (to.y - from.y) * share)
            }
            left -= length
        }
        return points.last
    }
}

enum MarkSymbols {
    /// A disc with a plus, a dot or a minus. The edge in the colour of a card
    /// keeps it apart from a dark header and from a line.
    static func draw(_ mark: DiagramMark, on context: some DrawingSurface, at place: CGPoint, radius: CGFloat, palette: DiagramPalette) {
        let disc = CGRect(x: place.x - radius, y: place.y - radius, width: 2 * radius, height: 2 * radius)
        let sign = palette.card.cgColor
        context.beginPath()
        context.addEllipse(in: disc.insetBy(dx: -radius / 5, dy: -radius / 5))
        context.setFillColor(sign)
        context.fillPath()
        context.addEllipse(in: disc)
        context.setFillColor(palette.color(of: mark).cgColor)
        context.fillPath()
        let reach = radius * 0.6
        switch mark {
        case .changed:
            context.addEllipse(in: CGRect(x: place.x - reach * 0.7, y: place.y - reach * 0.7, width: 1.4 * reach, height: 1.4 * reach))
            context.setFillColor(sign)
            context.fillPath()
        case .added, .removed:
            context.move(to: CGPoint(x: place.x - reach, y: place.y))
            context.addLine(to: CGPoint(x: place.x + reach, y: place.y))
            if mark == .added {
                context.move(to: CGPoint(x: place.x, y: place.y - reach))
                context.addLine(to: CGPoint(x: place.x, y: place.y + reach))
            }
            context.setStrokeColor(sign)
            context.setLineWidth(radius * 0.34)
            context.strokePath()
        }
    }
}

extension DiagramPalette {
    /// Three of the colours of the schemas, which stand out from a card.
    func color(of mark: DiagramMark) -> DiagramColor {
        switch mark {
        case .added: groups[2]
        case .changed: groups[4]
        case .removed: groups[5]
        }
    }
}
