import CoreGraphics

/// The places of all cards and lines of a diagram, in points, from the top
/// left corner at zero. y runs down.
public struct DiagramLayoutResult: Sendable, Equatable {
    /// The room at the top of `unrelatedFrame`.
    public static let gridTitleHeight: CGFloat = 32

    public struct Card: Sendable, Equatable {
        public let id: DiagramNodeID
        public let frame: CGRect
        public let headerHeight: CGFloat
        /// The columns the card lists, as indexes into those of the table.
        public let columns: [Int]
        public let hiddenColumnCount: Int
        /// Whether it lists columns only because it was opened by hand.
        public let isExpanded: Bool
    }

    /// Sorted by id.
    public let cards: [Card]
    /// Sorted by id. A relationship with a table that has no card has none.
    public let routes: [DiagramRoute]
    public let size: CGSize
    /// The grid of the tables without a relationship, with room for a title
    /// above them. Nil when there are none.
    public let unrelatedFrame: CGRect?
    /// For a later layout of the same tables to keep.
    public let order: DiagramOrder
    /// Whether the time ran out before the layout was as good as it gets.
    public let stoppedEarly: Bool
}

public enum DiagramLayout {
    public struct Options: Sendable {
        public var content: CardContent
        /// How long to look for a better layout. Without a limit, the same
        /// model always gives the same result.
        public var timeLimit: Duration?
        /// Keeps the layers and the order of an earlier layout, for the parts
        /// of the diagram that have mostly the same tables. Where nothing is
        /// new, the heights stay too.
        public var order: DiagramOrder?

        public init(content: CardContent = CardContent(), timeLimit: Duration? = nil, order: DiagramOrder? = nil) {
            self.content = content
            self.timeLimit = timeLimit
            self.order = order
        }
    }

    /// Lays out a diagram. This takes up to a few seconds for a thousand
    /// tables, so it does not belong on the main thread. Throws
    /// `CancellationError` when the task is cancelled, and nothing else.
    ///
    /// When the time runs out, the best layout so far is the result. One
    /// round of each step always runs, since there is nothing to show without.
    public static func arrange(
        _ model: DiagramModel, options: Options = Options(), measuring: some DiagramTextMeasuring,
        clock: some Clock<Duration> = ContinuousClock()
    ) throws -> DiagramLayoutResult {
        let deadline = options.timeLimit.map { clock.now.advanced(by: $0) }
        var stoppedEarly = false
        func shouldStop() throws -> Bool {
            try Task.checkCancellation()
            if let deadline, clock.now >= deadline { stoppedEarly = true }
            return stoppedEarly
        }

        let graphs = LayoutGraph(model, content: options.content, measuring: measuring).components()
        let related = graphs.filter { !$0.edges.isEmpty || !$0.selfReferences.isEmpty }
        let unrelated = graphs.filter { $0.edges.isEmpty && $0.selfReferences.isEmpty }
        var order = DiagramOrder()
        var parts: [PartLayout] = []
        for graph in related {
            try Task.checkCancellation()
            let layered: LayeredGraph
            let tops: [Int]
            if let earlier = options.order, let kept = earlier.applied(to: graph) {
                layered = kept
                if let earlierTops = earlier.tops(of: graph, kept) {
                    tops = earlierTops
                    order.add(graph, from: earlier)
                } else {
                    tops = try Coordinates.tops(of: layered, shouldStop: shouldStop)
                    order.add(graph, layered, tops: tops)
                }
            } else {
                let start = LayeredGraph(graph, ranks: try Ranking.ranks(of: graph, shouldStop: shouldStop))
                layered = try CrossingReduction.reduce(start, checkCancellation: Task.checkCancellation, shouldStop: shouldStop).graph
                tops = try Coordinates.tops(of: layered, shouldStop: shouldStop)
                order.add(graph, layered, tops: tops)
            }
            parts.append(try PartLayout(graph, layered, tops: tops, checkCancellation: Task.checkCancellation))
        }

        let bounds = parts.map(\.bounds)
        let loneCards = unrelated.flatMap(\.cards)
        let packing = ComponentPacking(
            parts: bounds.map(\.size), cards: loneCards.map { CGSize(width: $0.width, height: $0.height) }
        )
        var cards: [DiagramLayoutResult.Card] = []
        var routes: [DiagramRoute] = []
        func add(_ id: DiagramNodeID, _ shape: CardShape, at origin: CGPoint) {
            cards.append(DiagramLayoutResult.Card(
                id: id, frame: CGRect(x: origin.x, y: origin.y, width: CGFloat(shape.width), height: CGFloat(shape.height)),
                headerHeight: CGFloat(shape.headerHeight), columns: shape.columns, hiddenColumnCount: shape.hiddenColumnCount,
                isExpanded: shape.isExpanded
            ))
        }
        var trunkCount = 0
        for (index, part) in parts.enumerated() {
            let offset = CGVector(
                dx: packing.parts[index].x - bounds[index].minX, dy: packing.parts[index].y - bounds[index].minY
            )
            for (card, frame) in part.frames.enumerated() {
                add(related[index].ids[card], related[index].cards[card], at: CGPoint(x: frame.minX + offset.dx, y: frame.minY + offset.dy))
            }
            // Trunks are numbered within each part.
            for var route in part.routes {
                route.move(by: offset)
                route.trunk += trunkCount
                routes.append(route)
            }
            trunkCount = (routes.map(\.trunk).max() ?? -1) + 1
        }
        for (index, id) in unrelated.flatMap(\.ids).enumerated() { add(id, loneCards[index], at: packing.cards[index]) }

        var size = CGSize(width: packing.grid?.maxX ?? 0, height: packing.grid?.maxY ?? 0)
        for (origin, part) in zip(packing.parts, bounds) {
            size.width = max(size.width, origin.x + part.width)
            size.height = max(size.height, origin.y + part.height)
        }
        return DiagramLayoutResult(
            cards: cards.sorted { $0.id.rawValue < $1.id.rawValue }, routes: routes.sorted { $0.id < $1.id }, size: size,
            unrelatedFrame: packing.grid, order: order, stoppedEarly: stoppedEarly
        )
    }
}
