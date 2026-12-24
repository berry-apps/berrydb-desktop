import BerryDriverKit

/// The tables of a schema that is too large for one diagram, in groups that a
/// person can recognise: tables that keys join, and tables whose names begin
/// alike. The same schema gives the same groups each time.
public struct DiagramGrouping: Sendable, Equatable {
    public struct Group: Sendable, Equatable {
        /// `billing_*` when the names begin alike, otherwise the table that
        /// most keys refer to. Nil for the tables that are left over.
        public let name: String?
        public let tables: [TableRef]
    }

    /// The keys between two groups, most of which refer to a table in `parent`.
    public struct Link: Sendable, Equatable {
        public let child: Int
        public let parent: Int
        public let keys: Int
    }

    /// The largest first, and the tables that are left over last.
    public let groups: [Group]
    public let links: [Link]

    /// - Parameters:
    ///   - largest: A group with more tables is divided again.
    ///   - count: The smallest groups beyond it go to the tables left over.
    public init(tables: [TableRef], keys: [ForeignKeyConstraint], largest: Int, count: Int) {
        let known = Dictionary(tables.map { (DiagramNodeID($0), $0) }, uniquingKeysWith: { first, _ in first })
        let ids = known.keys.sorted { $0.rawValue < $1.rawValue }
        let places = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
        var seen: Set<String> = []
        let pairs = keys.compactMap { key -> Pair? in
            guard seen.insert(DiagramRelationship.id(of: key)).inserted, key.isTargetKnown,
                let child = places[DiagramNodeID(key.source)], let parent = places[DiagramNodeID(key.target)], child != parent
            else { return nil }
            return Pair(child: child, parent: parent)
        }.sorted()
        let schema = Names(ids.compactMap { known[$0]?.name })

        var found: [[Int]] = []
        var open = [(tables: Array(ids.indices), resolution: 1.0)]
        while let (tables, resolution) = open.popLast() {
            for part in Self.parts(of: tables, pairs, schema, resolution: resolution) {
                // A higher resolution ends with each table on its own.
                if part.count > largest { open.append((part, resolution * 2)) } else { found.append(part) }
            }
        }
        var rest = found.filter { $0.count == 1 }
        found = found.filter { $0.count > 1 }.sorted { ($1.count, $0[0]) < ($0.count, $1[0]) }
        if found.count + (rest.isEmpty ? 0 : 1) > count {
            rest += found[(count - 1)...]
            found.removeSubrange((count - 1)...)
        }

        var names: Set<String> = []
        groups = (found + (rest.isEmpty ? [] : [rest.joined().sorted()])).enumerated().map { index, group in
            let tables = group.compactMap { known[ids[$0]] }
            guard index < found.count else { return Group(name: nil, tables: tables) }
            var name = schema.beginning(of: group)
            if name.map(names.contains) ?? true {
                let inside = Set(group)
                let uses = pairs.reduce(into: [Int: Int]()) { if inside.contains($1.child) { $0[$1.parent, default: 0] += 1 } }
                name = group.max { (uses[$0, default: 0], $1) < (uses[$1, default: 0], $0) }.map { schema.names[$0] }
            }
            names.formUnion(name.map { [$0] } ?? [])
            return Group(name: name, tables: tables)
        }

        let owners = (found + [rest.flatMap(\.self)]).enumerated().reduce(into: [Int: Int]()) { owners, group in
            for table in group.element { owners[table] = group.offset }
        }
        let between = pairs.reduce(into: [Pair: Int]()) { between, pair in
            guard let child = owners[pair.child], let parent = owners[pair.parent], child != parent else { return }
            between[Pair(child: child, parent: parent), default: 0] += 1
        }
        links = between.sorted { $0.key < $1.key }.compactMap { pair, keys in
            let back = between[Pair(child: pair.parent, parent: pair.child), default: 0]
            guard (keys, pair.parent) > (back, pair.child) else { return nil }
            return Link(child: pair.child, parent: pair.parent, keys: keys + back)
        }
    }

    /// A key counts less the more keys refer to the same table. Otherwise a
    /// table such as `users` would draw every other one into its group. Names
    /// that begin alike count as a weak key to a table that they share.
    private static func parts(of tables: [Int], _ pairs: [Pair], _ schema: Names, resolution: Double) -> [[Int]] {
        let places = Dictionary(uniqueKeysWithValues: tables.enumerated().map { ($0.element, $0.offset) })
        let uses = pairs.reduce(into: [Int: Double]()) { $0[$1.parent, default: 0] += 1 }
        var links = pairs.compactMap { pair -> WeightedLink? in
            guard let child = places[pair.child], let parent = places[pair.parent], let uses = uses[pair.parent] else { return nil }
            return (child, parent, 1 / uses)
        }
        var count = tables.count
        for family in schema.families {
            let members = family.compactMap { places[$0] }
            guard members.count > 2 else { continue }
            links += members.map { ($0, count, 0.3) }
            count += 1
        }
        let communities = communities(count: count, links, resolution: resolution)
        return Dictionary(grouping: tables.indices) { communities[$0] }.values.map { $0.map { tables[$0] } }
    }
}

extension DiagramModel {
    /// A card for each group, and one line for the keys between two.
    /// - Parameter title: What the card of a group says.
    public init(_ grouping: DiagramGrouping, title: (DiagramGrouping.Group) -> String) {
        let refs = grouping.groups.map { TableRef(database: nil, name: title($0)) }
        // Its name can also be that of a table. No two groups have one table.
        let ids = grouping.groups.map { group in
            DiagramNodeID(rawValue: "\u{1F}group" + (group.tables.first.map { DiagramNodeID($0).rawValue } ?? ""))
        }
        self.init(
            tables: zip(ids, refs).map { DiagramTable(id: $0, ref: $1, state: .group) },
            relationships: grouping.links.map { link in
                DiagramRelationship(
                    id: ids[link.child].rawValue + ids[link.parent].rawValue, child: ids[link.child], parent: ids[link.parent],
                    constraint: ForeignKeyConstraint(
                        source: refs[link.child], target: refs[link.parent], ordinal: 0, pairs: [], isEnforced: nil, isValidated: nil
                    ),
                    cardinality: DiagramCardinality(parent: .zeroOrOne, child: .zeroOrMany), keyCount: link.keys
                )
            }
        )
    }
}

private struct Pair: Hashable, Comparable {
    let child: Int
    let parent: Int

    static func < (a: Pair, b: Pair) -> Bool { (a.child, a.parent) < (b.child, b.parent) }
}

/// What the names of the tables of a schema have in common.
private struct Names {
    let names: [String]
    /// `order_items` and `OrderItems` have two words.
    private let words: [[Substring]]
    /// One when nearly all tables of the schema begin with the same word,
    /// which then says nothing about any of them.
    private let shared: Int
    /// The tables that begin with the same word, in the singular or plural.
    let families: [[Int]]

    init(_ names: [String]) {
        self.names = names
        let words = names.map { name in
            name.split(separator: "_").flatMap { part -> [Substring] in
                var starts = [part.startIndex]
                for (before, index) in zip(part, part.indices.dropFirst()) where before.isLowercase && part[index].isUppercase {
                    starts.append(index)
                }
                return zip(starts, starts.dropFirst() + [part.endIndex]).map { part[$0..<$1] }
            }
        }
        let first = Dictionary(grouping: words.compactMap(\.first), by: \.self).values.map(\.count).max() ?? 0
        let shared = Double(first) > 0.8 * Double(names.count) ? 1 : 0
        let families = Dictionary(grouping: names.indices.filter { words[$0].count > shared }) { index -> String in
            let word = words[index][shared].lowercased()
            return word.hasSuffix("s") ? String(word.dropLast()) : word
        }
        self.words = words
        self.shared = shared
        self.families = families.sorted { $0.key < $1.key }.map(\.value)
    }

    /// The words that most of these tables begin with, as `billing_*`. A
    /// further word has to fit nearly all of those that the shorter one fits.
    func beginning(of tables: [Int]) -> String? {
        var (members, length) = (tables, 0)
        while true {
            let next = Dictionary(grouping: members.filter { words[$0].count > length }) { words[$0][length] }
                .max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }?.value ?? []
            let needed = length > shared ? 0.9 * Double(members.count) : 0.6 * Double(tables.count)
            guard !next.isEmpty, Double(next.count) >= needed else { break }
            (members, length) = (next, length + 1)
        }
        guard length > shared, let longer = members.first(where: { words[$0].count > length }) else { return nil }
        return names[longer][..<words[longer][length].startIndex] + "*"
    }
}

private typealias WeightedLink = (from: Int, to: Int, weight: Double)

/// The community of each node by the method of Louvain: a node moves to the
/// neighbouring community that it is joined to most beyond what its links
/// would give by chance, then each community becomes a node.
private func communities(count: Int, _ links: [WeightedLink], resolution: Double) -> [Int] {
    var result = Array(0..<count)
    var rows = [[Int: Double]](repeating: [:], count: count)
    for link in links {
        rows[link.from][link.to, default: 0] += link.weight
        rows[link.to][link.from, default: 0] += link.weight
    }
    var inner = [Double](repeating: 0, count: count)
    while true {
        // In a fixed order, or two runs would add up and compare differently.
        let nodes = rows.map { $0.sorted { $0.key < $1.key } }
        let degrees = zip(nodes, inner).map { $0.reduce($1) { $0 + $1.value } }
        let total = degrees.reduce(0, +)
        var owners = Array(nodes.indices)
        var sums = degrees
        var (hasMoved, isMoving, passes) = (false, total > 0, 0)
        while isMoving, passes < 50 {
            (isMoving, passes) = (false, passes + 1)
            for node in nodes.indices {
                let near = nodes[node].reduce(into: [owners[node]: 0.0]) { $0[owners[$1.key], default: 0] += $1.value }
                sums[owners[node]] -= degrees[node]
                func gain(_ owner: Int) -> Double { near[owner, default: 0] - resolution * sums[owner] * degrees[node] / total }
                var best = (owner: owners[node], gain: gain(owners[node]))
                for owner in near.keys.sorted() where gain(owner) > best.gain + 1e-9 { best = (owner, gain(owner)) }
                sums[best.owner] += degrees[node]
                if best.owner != owners[node] { (owners[node], isMoving, hasMoved) = (best.owner, true, true) }
            }
        }
        guard hasMoved else { return result }
        let places = Dictionary(uniqueKeysWithValues: Set(owners).sorted().enumerated().map { ($0.element, $0.offset) })
        let merged = owners.map { places[$0, default: 0] }
        result = result.map { merged[$0] }
        var (next, nextInner) = ([[Int: Double]](repeating: [:], count: places.count), [Double](repeating: 0, count: places.count))
        for node in nodes.indices {
            nextInner[merged[node]] += inner[node]
            for (other, weight) in nodes[node] {
                if merged[node] == merged[other] { nextInner[merged[node]] += weight } else { next[merged[node]][merged[other], default: 0] += weight }
            }
        }
        (rows, inner) = (next, nextInner)
    }
}
