import CoreGraphics

/// Puts the parts of a diagram that no line connects next to each other, in
/// about the proportions of a window, and the tables without a relationship
/// in a grid below them.
struct ComponentPacking {
    static let gap: CGFloat = 64
    private static let proportions: CGFloat = 1.6

    /// Where the top left corner of each part and of each lone card goes.
    let parts: [CGPoint]
    let cards: [CGPoint]
    /// The grid, with room for its title at the top.
    let grid: CGRect?

    init(parts sizes: [CGSize], cards cardSizes: [CGSize]) {
        // The largest first, each into the first row with room for it.
        let order = sizes.indices.sorted { one, other in
            let (first, second) = (sizes[one].width * sizes[one].height, sizes[other].width * sizes[other].height)
            return first != second ? first > second : one < other
        }
        let limit = max(sizes.map(\.width).max() ?? 0, Self.width(of: sizes, gap: Self.gap))
        var rows: [(width: CGFloat, parts: [Int])] = []
        for part in order {
            let row = rows.firstIndex { $0.width + Self.gap + sizes[part].width <= limit } ?? rows.count
            if row == rows.count { rows.append((-Self.gap, [])) }
            rows[row].width += Self.gap + sizes[part].width
            rows[row].parts.append(part)
        }
        var origins = [CGPoint](repeating: .zero, count: sizes.count)
        var y: CGFloat = 0
        for row in rows {
            var x: CGFloat = 0
            for part in row.parts {
                origins[part] = CGPoint(x: x, y: y)
                x += sizes[part].width + Self.gap
            }
            y += (row.parts.map { sizes[$0].height }.max() ?? 0) + Self.gap
        }
        parts = origins

        guard let cardWidth = cardSizes.map(\.width).max() else {
            (cards, grid) = ([], nil)
            return
        }
        let cardGap = CGFloat(Ranking.cardGap)
        let gridWidth = max(rows.map(\.width).max() ?? 0, Self.width(of: cardSizes, gap: cardGap))
        let columnCount = max(1, Int((gridWidth + cardGap) / (cardWidth + cardGap)))
        let top = y
        var cards: [CGPoint] = []
        y += DiagramLayoutResult.gridTitleHeight
        for start in stride(from: 0, to: cardSizes.count, by: columnCount) {
            let row = start..<min(start + columnCount, cardSizes.count)
            cards += row.map { CGPoint(x: CGFloat($0 - start) * (cardWidth + cardGap), y: y) }
            y += (row.map { cardSizes[$0].height }.max() ?? 0) + cardGap
        }
        self.cards = cards
        let usedColumns = CGFloat(min(columnCount, cardSizes.count))
        grid = CGRect(x: 0, y: top, width: usedColumns * (cardWidth + cardGap) - cardGap, height: y - cardGap - top)
    }

    /// How wide rectangles of these sizes are in the wanted proportions.
    private static func width(of sizes: [CGSize], gap: CGFloat) -> CGFloat {
        (proportions * sizes.reduce(0) { $0 + ($1.width + gap) * ($1.height + gap) }).squareRoot()
    }
}
