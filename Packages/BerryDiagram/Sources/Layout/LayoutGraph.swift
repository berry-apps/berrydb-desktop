import BerryDriverKit

/// The diagram as the layout sees it: cards of known size and the rows their
/// lines attach to, in whole points. Cards and edges are sorted by id and
/// addressed by index from here on, so the order the server listed them in
/// has no effect, and every tie can be broken by the lower index.
struct LayoutGraph: Sendable, Equatable {
    /// A relationship between two cards.
    struct Edge: Sendable, Equatable {
        let id: String
        var parent: Int
        var child: Int
        /// The middles of the rows the line attaches to, below the top of
        /// the card, from the top row down.
        let parentRows: [Int]
        let childRows: [Int]
        let parentEnd: DiagramCardinality.ParentEnd
        /// The row that the line goes on from, as an index. The branches of a
        /// key of several columns meet at one of its rows and not between two
        /// of them, so one branch goes straight on.
        let parentMain: Int
        let childMain: Int

        var parentPort: Int { parentRows[parentMain] }
        var childPort: Int { childRows[childMain] }
    }

    /// The rows of a relationship before it is known which are shared.
    private struct Ends {
        let relationship: DiagramRelationship
        let parent: Int
        let child: Int
        let parentRows: [Int]
        let childRows: [Int]
    }

    let ids: [DiagramNodeID]
    let cards: [CardShape]
    let edges: [Edge]
    /// Keys that refer to their own table. They have no part in the order.
    let selfReferences: [Edge]

    init(ids: [DiagramNodeID], cards: [CardShape], edges: [Edge], selfReferences: [Edge]) {
        self.ids = ids
        self.cards = cards
        self.edges = edges
        self.selfReferences = selfReferences
    }

    init(_ model: DiagramModel, content: CardContent = CardContent(), measuring: some DiagramTextMeasuring) {
        // The model is public and may list an id twice. The first one counts.
        var known: Set<String> = []
        let tables = model.tables.filter { known.insert($0.id.rawValue).inserted }.sorted { $0.id.rawValue < $1.id.rawValue }
        known = []
        let relationships = model.relationships.filter { known.insert($0.id).inserted }.sorted { $0.id < $1.id }
        let indexes = Dictionary(uniqueKeysWithValues: tables.enumerated().map { ($0.element.id, $0.offset) })

        var referenced = [Set<String>](repeating: [], count: tables.count)
        for relationship in relationships {
            guard let parent = indexes[relationship.parent] else { continue }
            referenced[parent].formUnion(relationship.constraint.pairs.compactMap { $0.referencedColumn?.spelledOut })
        }

        let showsSchema = Set(tables.map { $0.ref.database?.spelledOut }).count > 1
        let shapes = tables.indices.map { index in
            CardShape(
                table: tables[index], content: content, referenced: referenced[index], showsSchema: showsSchema,
                measuring: measuring
            )
        }
        let rows = tables.indices.map { index in
            Dictionary(
                shapes[index].columns.enumerated().map { position, column in
                    (tables[index].columns[column].name.spelledOut, shapes[index].rowMiddle(position))
                },
                uniquingKeysWith: { first, _ in first }
            )
        }
        /// A line to a column that the card does not list ends at the middle
        /// of its header.
        func attachments(_ columns: [String], at card: Int) -> [Int] {
            let listed = Set(columns.compactMap { rows[card][$0.spelledOut] }).sorted()
            return listed.isEmpty ? [shapes[card].headerMiddle] : listed
        }

        let ends = relationships.compactMap { relationship -> Ends? in
            guard let parent = indexes[relationship.parent], let child = indexes[relationship.child] else { return nil }
            let pairs = relationship.constraint.pairs
            return Ends(
                relationship: relationship, parent: parent, child: child,
                parentRows: attachments(pairs.compactMap(\.referencedColumn), at: parent),
                childRows: attachments(pairs.map(\.column), at: child)
            )
        }
        var uses = [[Int: Int]](repeating: [:], count: tables.count)
        for end in ends {
            for row in end.parentRows { uses[end.parent][row, default: 0] += 1 }
            for row in end.childRows { uses[end.child][row, default: 0] += 1 }
        }
        /// The row that the fewest other keys have: every key of a schema
        /// with tenants has the tenant's column, and lines that all start
        /// there cannot be told apart. Otherwise the middle one.
        func main(of rows: [Int], at card: Int) -> Int {
            let middle = (rows.count - 1) / 2
            return rows.indices.min { one, other in
                (uses[card][rows[one]] ?? 0, abs(one - middle), one) < (uses[card][rows[other]] ?? 0, abs(other - middle), other)
            } ?? 0
        }
        let all = ends.map { end in
            Edge(
                id: end.relationship.id, parent: end.parent, child: end.child, parentRows: end.parentRows,
                childRows: end.childRows, parentEnd: end.relationship.cardinality.parent,
                parentMain: main(of: end.parentRows, at: end.parent), childMain: main(of: end.childRows, at: end.child)
            )
        }
        self.init(
            ids: tables.map(\.id), cards: shapes,
            edges: all.filter { $0.parent != $0.child }, selfReferences: all.filter { $0.parent == $0.child }
        )
    }

    /// The parts that no relationship connects, each with its cards in the
    /// same order as here. They are laid out one by one: ordered together,
    /// the cards of one part would be spread over the gaps of another.
    func components() -> [LayoutGraph] {
        var neighbours = [[Int]](repeating: [], count: cards.count)
        for edge in edges {
            neighbours[edge.parent].append(edge.child)
            neighbours[edge.child].append(edge.parent)
        }
        var component = [Int?](repeating: nil, count: cards.count)
        var count = 0
        for start in cards.indices where component[start] == nil {
            component[start] = count
            var open = [start]
            while let card = open.popLast() {
                for next in neighbours[card] where component[next] == nil {
                    component[next] = count
                    open.append(next)
                }
            }
            count += 1
        }

        var members = [[Int]](repeating: [], count: count)
        var position = [Int](repeating: 0, count: cards.count)
        for card in cards.indices {
            guard let part = component[card] else { continue }
            position[card] = members[part].count
            members[part].append(card)
        }
        func moved(_ edges: [Edge]) -> [[Edge]] {
            var parts = [[Edge]](repeating: [], count: count)
            for var edge in edges {
                guard let part = component[edge.parent] else { continue }
                edge.parent = position[edge.parent]
                edge.child = position[edge.child]
                parts[part].append(edge)
            }
            return parts
        }
        let partEdges = moved(edges), partSelfReferences = moved(selfReferences)
        return members.indices.map { part in
            LayoutGraph(
                ids: members[part].map { ids[$0] }, cards: members[part].map { cards[$0] },
                edges: partEdges[part], selfReferences: partSelfReferences[part]
            )
        }
    }
}
