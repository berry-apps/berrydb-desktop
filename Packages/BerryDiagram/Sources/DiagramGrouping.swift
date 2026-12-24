import BerryDriverKit

/// The tables of a schema that is too large for one diagram, in groups that a
/// person can recognise: tables that keys join, and tables whose names begin
/// alike. The same schema gives the same groups each time.
public struct DiagramGrouping: Sendable, Equatable {
    public struct Group: Sendable, Equatable {
        /// `billing_*` when nearly all names begin so, and `orders_000 – 127`
        /// for a part of too many of those. `billing_*, …` when others are
        /// among them, and `users, …` after the table that most keys refer to.
        /// Nil for the tables that are left over.
        public let name: String?
        public let tables: [TableRef]
        /// The three that most keys within the group refer to.
        public let mostReferenced: [String]
    }

    /// The keys between two groups, most of which refer to a table in `parent`.
    public struct Link: Sendable, Equatable {
        public let child: Int
        public let parent: Int
        public let keys: DiagramRelationship.KeyCount
    }

    /// The largest first, and the tables that are left over last.
    public let groups: [Group]
    public let links: [Link]

    /// Throws only when the task is cancelled.
    /// - Parameters:
    ///   - largest: A group with more tables is divided again.
    ///   - count: The smallest groups beyond it go to the tables left over.
    public init(tables: [TableRef], keys: [ForeignKeyConstraint], largest: Int, count: Int) throws {
        let known = Dictionary(tables.map { (DiagramNodeID($0), $0) }, uniquingKeysWith: { first, _ in first })
            .map { (order: ($0.value.name.naturalOrder, $0.key.rawValue), id: $0.key, table: $0.value) }.sorted { $0.order < $1.order }
        let places = Dictionary(uniqueKeysWithValues: known.enumerated().map { ($0.element.id, $0.offset) })
        var seen: Set<String> = []
        let pairs = keys.compactMap { key -> Pair? in
            guard seen.insert(DiagramRelationship.id(of: key)).inserted, key.isTargetKnown,
                let child = places[DiagramNodeID(key.source)], let parent = places[DiagramNodeID(key.target)], child != parent
            else { return nil }
            return Pair(child: child, parent: parent)
        }.sorted()
        // A key counts less the more keys refer to the same table. Otherwise a
        // table such as `users` would draw every other one into its group.
        let uses = pairs.reduce(into: [Int: Double]()) { $0[$1.parent, default: 0] += 1 }
        let schema = Names(known.map(\.table.name), largest: largest)

        var found: [[Int]] = []
        var open = [(tables: Array(known.indices), links: pairs.map { WeightedLink($0.child, $0.parent, 1 / uses[$0.parent, default: 1]) }, resolution: 1.0)]
        while let (tables, links, resolution) = open.popLast() {
            let parts = try Self.parts(of: tables, links, schema, resolution: resolution)
            let owners = parts.enumerated().reduce(into: [Int: Int]()) { owners, part in for table in part.element { owners[table] = part.offset } }
            let inside = Dictionary(grouping: links.filter { owners[$0.from] == owners[$0.to] }) { owners[$0.from] }
            for (index, part) in parts.enumerated() {
                // A higher resolution ends with each table on its own.
                if part.count > largest { open.append((part, inside[index] ?? [], resolution * 2)) } else { found.append(part) }
            }
        }
        // Keys that all lead to one table do not say how to divide the others.
        // Their names can.
        let single = Set(found.filter { $0.count == 1 }.joined())
        let alike = schema.families.map { $0.filter(single.contains) }.filter { $0.count > 2 }
        var rest = [single.subtracting(alike.joined()).sorted()].filter { !$0.isEmpty }
        found = (found.filter { $0.count > 1 } + alike).sorted { ($1.count, $0[0]) < ($0.count, $1[0]) }
        if found.count + rest.count > count {
            rest = [(rest + found[(count - 1)...]).joined().sorted()]
            found.removeSubrange((count - 1)...)
        }

        let owners = (found + rest).enumerated().reduce(into: [Int: Int]()) { owners, group in
            for table in group.element { owners[table] = group.offset }
        }
        var inside: [Int: Int] = [:]
        var between: [Pair: Int] = [:]
        for pair in pairs {
            guard let child = owners[pair.child], let parent = owners[pair.parent] else { continue }
            if child == parent { inside[pair.parent, default: 0] += 1 } else { between[Pair(child: child, parent: parent), default: 0] += 1 }
        }
        var names: Set<String> = []
        groups = (found + rest).enumerated().map { index, group in
            let tables = group.map { known[$0].table }
            let byUse = group.filter { inside[$0] != nil }.sorted { (inside[$1, default: 0], $0) < (inside[$0, default: 0], $1) }
            let mostReferenced = byUse.prefix(3).map { known[$0].table.name }
            guard index < found.count else { return Group(name: nil, tables: tables, mostReferenced: mostReferenced) }
            let beginning = schema.beginning(of: group, share: 0.9)
            var name = beginning.flatMap(schema.part) ?? beginning.flatMap(schema.telling)
            if name.map(names.contains) ?? true {
                name = schema.beginning(of: group, share: 0.6).flatMap(schema.telling).map { $0 + ", …" }
            }
            if name.map(names.contains) ?? true, let most = byUse.first ?? group.first {
                name = known[most].table.name + ", …"
                if names.contains(name ?? ""), let database = known[most].table.database { name = database + "." + (name ?? "") }
                // Two spellings of one letter are different tables, but equal.
                if names.contains(name ?? "") { name = "\(name ?? "") \(index + 1)" }
            }
            names.formUnion(name.map { [$0] } ?? [])
            return Group(name: name, tables: tables, mostReferenced: mostReferenced)
        }
        links = between.sorted { $0.key < $1.key }.compactMap { pair, keys in
            let back = between[Pair(child: pair.parent, parent: pair.child), default: 0]
            guard (keys, pair.parent) > (back, pair.child) else { return nil }
            return Link(child: pair.child, parent: pair.parent, keys: .init(there: keys, back: back))
        }
    }

    /// Names that begin alike count as a weak key to a table that they share.
    private static func parts(of tables: [Int], _ links: [WeightedLink], _ schema: Names, resolution: Double) throws -> [[Int]] {
        let places = Dictionary(uniqueKeysWithValues: tables.enumerated().map { ($0.element, $0.offset) })
        var links = links.map { WeightedLink(places[$0.from, default: 0], places[$0.to, default: 0], $0.weight) }
        var count = tables.count
        for family in schema.families {
            let members = family.compactMap { places[$0] }
            guard members.count > 2 else { continue }
            links += members.map { WeightedLink($0, count, 0.3) }
            count += 1
        }
        let communities = try communities(count: count, links, resolution: resolution)
        return Dictionary(grouping: tables.indices) { communities[$0] }.sorted { $0.key < $1.key }.map { $0.value.map { tables[$0] } }
    }
}

extension String {
    /// Sorts as the Finder does, with 2 before 10 and `_` before both, and the
    /// same in every language.
    public var naturalOrder: String {
        var (result, digits) = ("", "")
        for character in lowercased() + "\0" {
            if character.isASCII, character.isNumber { digits.append(character); continue }
            result += String(repeating: "0", count: digits.isEmpty ? 0 : max(0, 20 - digits.count)) + digits
            digits = ""
            if !character.isLetter { result.append(" ") }
            result.append(character)
        }
        return result
    }
}

extension DiagramModel {
    /// A card for each group, and one line for the keys between two.
    /// - Parameter title: What the card of a group says.
    public init(_ grouping: DiagramGrouping, title: (DiagramGrouping.Group) -> String) {
        let refs = grouping.groups.map { TableRef(database: nil, name: title($0)) }
        // No two groups have one name. The cards are laid out in this order.
        let ids = grouping.groups.map { DiagramNodeID(rawValue: "\u{1F}group" + ($0.name.map { $0.naturalOrder + $0 } ?? "\u{7F}")) }
        self.init(
            tables: grouping.groups.indices.map {
                DiagramTable(id: ids[$0], ref: refs[$0], mostReferenced: grouping.groups[$0].mostReferenced, state: .group)
            },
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
    /// The word that nearly all tables of the schema begin with. It says
    /// nothing about any of them.
    private let shared: String?
    /// The tables that begin with the same word, in the singular or plural.
    /// Where that would be too many, those with the same next word.
    private(set) var families: [[Int]] = []
    /// Families that no further word divides, in the order of their names.
    private var parts: [Set<Int>] = []

    init(_ names: [String], largest: Int) {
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
        self.words = words
        shared = Dictionary(grouping: words.compactMap(\.first), by: Self.singular).first { Double($0.value.count) > 0.8 * Double(names.count) }?.key
        divide(Array(names.indices), after: 0, largest: largest)
    }

    private static func singular(_ word: Substring) -> String {
        let word = word.lowercased()
        return word.hasSuffix("s") ? String(word.dropLast()) : word
    }

    private func isTelling(_ table: Int, _ length: Int) -> Bool { length > 1 || words[table].first.map(Self.singular) != shared }

    /// Adds the families of tables that have the first `length` words in common.
    private mutating func divide(_ tables: [Int], after length: Int, largest: Int) {
        let next = Dictionary(grouping: tables.filter { words[$0].count > length }) { Self.singular(words[$0][length]) }
            .filter { $0.value.count > 2 }.sorted { $0.key < $1.key }.map(\.value)
        for family in next {
            if family.count > largest / 2 || !isTelling(family[0], length + 1) {
                divide(family, after: length + 1, largest: largest)
            } else {
                families.append(family)
            }
        }
        let rest = Set(tables).subtracting(next.joined()).sorted()
        guard length > 0, let first = rest.first, isTelling(first, length) || rest.count > largest else { return }
        guard rest.count > largest else { return families.append(rest) }
        let size = rest.count / (rest.count / largest + 1) + 1
        let divided = stride(from: 0, to: rest.count, by: size).map { Array(rest[$0..<min($0 + size, rest.count)]) }
        families += divided
        parts += divided.map(Set.init)
    }

    /// What the names of `tables` begin with, as `billing_*`.
    struct Beginning {
        let text: String
        let length: Int
        let tables: [Int]
    }

    /// The most words that a share of these tables begin with.
    func beginning(of tables: [Int], share: Double) -> Beginning? {
        var (members, length) = (tables, 0)
        while true {
            let next = Dictionary(grouping: members.filter { words[$0].count > length }) { words[$0][length] }
                .max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }?.value ?? []
            guard !next.isEmpty, Double(next.count) >= share * Double(tables.count) else { break }
            (members, length) = (next, length + 1)
        }
        guard length > 0, let longer = members.first(where: { words[$0].count > length }) else { return nil }
        return Beginning(text: names[longer][..<words[longer][length].startIndex] + "*", length: length, tables: members)
    }

    /// Nil for the beginning of nearly all names of the schema.
    func telling(_ beginning: Beginning) -> String? {
        isTelling(beginning.tables[0], beginning.length) ? beginning.text : nil
    }

    /// `orders_000 – 127`, the first and the last of the tables of a part. Nil
    /// when a table between them is in another group.
    func part(_ beginning: Beginning) -> String? {
        guard let first = beginning.tables.first, let last = beginning.tables.last, last - first < beginning.tables.count,
            words[first].count > beginning.length, words[last].count > beginning.length,
            parts.contains(where: { $0.isSuperset(of: beginning.tables) }) else { return nil }
        return names[first] + " – " + names[last][words[last][beginning.length].startIndex...]
    }
}

private struct WeightedLink {
    let (from, to, weight): (Int, Int, Double)

    init(_ from: Int, _ to: Int, _ weight: Double) { (self.from, self.to, self.weight) = (from, to, weight) }
}

/// The community of each node by the method of Louvain: a node moves to the
/// neighbouring community that it is joined to most beyond what its links
/// would give by chance, then each community becomes a node.
private func communities(count: Int, _ links: [WeightedLink], resolution: Double) throws -> [Int] {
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
            try Task.checkCancellation()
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
