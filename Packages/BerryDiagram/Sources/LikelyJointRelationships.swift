import BerryDriverKit

/// Finds several columns of a table that together seem to refer to a key of as
/// many columns, by fixed rules: all of them have the names of the key, all
/// but one have and that one is named after the other table, or one condition
/// of a statement joins them all. It proves as little as `LikelyRelationships`,
/// which it is a part of.
struct LikelyJointRelationships {
    /// A longer key is left out.
    static let mostColumns = 4
    /// With more tables that only have the same names, a key says little about
    /// each: its columns are then some that most tables have. A column that is
    /// named after the table of the key is a reason however many have it.
    static let mostChildren = 20

    private struct Key {
        let table: Int
        /// In the order of the table, which each reading of it has. The ID of
        /// a line depends on the order.
        let columns: [DiagramColumn]
        /// As one word each, whatever their style.
        let names: [String]
        /// Whether one has the name of the table in it, as `customer_id` of
        /// `customers`.
        let isNamed: Bool
    }

    /// The column of a key that is named after its table where it is referred
    /// to, as `customer_id` stands for `id` of `customers`.
    private struct Pivot {
        let key: Int
        let place: Int
    }

    /// What the pivots of one name differ in, besides their tables. A table
    /// without the other columns is asked about once, and not for each key.
    private struct Rest: Hashable {
        /// Of the pivot.
        let isGeneric: Bool
        /// The names of the other columns of the key, sorted.
        let others: [String]
    }

    /// Keys whose columns have the same names.
    private struct Alike {
        struct Keys {
            var named: [Int] = []
            var others: [Int] = []

            mutating func add(_ key: Int, isNamed: Bool) { if isNamed { named.append(key) } else { others.append(key) } }
        }

        var all = Keys()
        var within: [String?: Keys] = [:]

        mutating func add(_ key: Int, isNamed: Bool, of database: String?) {
            all.add(key, isNamed: isNamed)
            within[database, default: Keys()].add(key, isNamed: isNamed)
        }
    }

    private struct Guess {
        let child: Int
        let key: Int
        let constraint: ForeignKeyConstraint
        let reason: Reason
    }

    private enum Reason {
        /// All columns have the names of the key.
        case names
        /// One of them is named after the table of the key.
        case nameOfTable
        case join
    }

    /// The columns of a table by their names, as `Memory.name(of:)` has them.
    private typealias Columns = [String: [DiagramColumn]]

    private let tables: [DiagramTable]
    private let places: [DiagramNodeID: Int]
    private let memory: LikelyRelationships.Memory
    /// The keys of one column by the names of the columns that refer to them.
    private let keysOfOne: [String: LikelyRelationships.Candidates]
    private var keys: [Key] = []
    private var keysOfTable: [Int: [Int]] = [:]
    private var alike: [Set<String>: Alike] = [:]
    private var pivots: [String: [Rest: [Pivot]]] = [:]
    private var pivotsWithin: [String?: [String: [Rest: [Pivot]]]] = [:]

    /// - Parameter names: the words of the name of each table.
    init(_ tables: [DiagramTable], names: [[String]], memory: LikelyRelationships.Memory, keysOfOne: [String: LikelyRelationships.Candidates]) {
        (self.tables, self.memory, self.keysOfOne) = (tables, memory, keysOfOne)
        places = Dictionary(tables.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        for (index, table) in tables.enumerated() {
            let wanted = Self.keys(of: table)
            guard !wanted.isEmpty else { continue }
            let forms = LikelyRelationships.forms(of: names[index]), database = table.ref.database
            for columns in wanted {
                let words = columns.map { LikelyRelationships.words(of: $0.name) }
                let isGeneric = columns.map { LikelyRelationships.isGeneric($0.name) }
                let isNamed = zip(words, isGeneric).map { word, isGeneric in !isGeneric && forms.contains { word.starts(with: $0) } }
                let key = Key(
                    table: index, columns: columns, names: columns.map { memory.name(of: $0.name) }, isNamed: isNamed.contains(true)
                )
                let number = keys.count, own = Set(key.names)
                let canStand = zip(key.names, isGeneric).map { name, isGeneric in !isGeneric || Self.dateParts.contains(name) }
                keys.append(key)
                keysOfTable[index, default: []].append(number)
                if own.count == columns.count, isGeneric.contains(false), !canStand.contains(false) {
                    alike[own, default: Alike()].add(number, isNamed: key.isNamed, of: database)
                }
                // Another column that any table can have, as a version of its
                // own, is no part of what the pivot says.
                for place in columns.indices where isGeneric.indices.allSatisfy({ $0 == place || !isGeneric[$0] }) {
                    let others = columns.indices.filter { $0 != place }.map { columns[$0].name }.sorted()
                    let rest = Rest(isGeneric: isGeneric[place], others: others), pivot = Pivot(key: number, place: place)
                    var names = LikelyRelationships.names(of: words[place], after: forms)
                    // A column that says itself what it is the key of.
                    if isNamed[place] { names.insert(key.names[place]) }
                    for name in names {
                        pivots[name, default: [:]][rest, default: []].append(pivot)
                        pivotsWithin[database, default: [:]][name, default: [:]][rest, default: []].append(pivot)
                    }
                }
            }
        }
    }

    /// Generic names that can mean the same in two tables beside another
    /// column: the year of a plan of a region. `id` or `created_at` tells
    /// something about the row that it stands in, and so does `version`, which
    /// is often a counter of its changes.
    private static let dateParts: Set<String> = ["year", "month", "day"]

    /// The keys of several columns. Not one with a column that finds the row
    /// alone, or with a shorter key in it: that one says as much.
    private static func keys(of table: DiagramTable) -> [[DiagramColumn]] {
        let listed = [table.columns.filter(\.isPrimaryKey).map(\.name)] + (table.uniqueKeys ?? []).map(\.columns)
        var kept: [Set<String>] = [], keys: [[DiagramColumn]] = []
        for wanted in listed.map({ Set($0.map(\.spelledOut)) }).sorted(by: { $0.count < $1.count }) {
            guard !wanted.isEmpty, !kept.contains(where: { $0.isSubset(of: wanted) }) else { continue }
            kept.append(wanted)
            guard wanted.count > 1, wanted.count <= mostColumns else { continue }
            let columns = table.columns.filter { wanted.contains($0.name.spelledOut) }
            // An index can be on something that is no column.
            if columns.count == wanted.count { keys.append(columns) }
        }
        return keys
    }

    /// - Parameters:
    ///   - pairs: those that a known key has.
    ///   - referring: the columns that a known key of one column has.
    /// - Throws: `CancellationError`.
    func find(
        besides known: [ForeignKeyConstraint], pairs: Set<DiagramJoin>, referring: Set<DiagramJoin.Side>,
        joins: [Set<DiagramJoin>: [Int]], views: [Set<DiagramJoin>: [String]]
    ) throws -> [DiagramRelationship] {
        guard !keys.isEmpty else { return [] }
        // Such a key says what its columns refer to together.
        var together: [DiagramNodeID: Set<Set<String>>] = [:]
        for key in known where key.pairs.count > 1 {
            together[DiagramNodeID(key.source), default: []].insert(Set(key.pairs.map(\.column.spelledOut)))
        }
        var guesses: [String: Guess] = [:]
        /// The ID of the line. Nil where there is none.
        func add(_ child: Int, _ own: [DiagramColumn], _ number: Int, _ reason: Reason) -> String? {
            let key = keys[number], (source, target) = (tables[child].ref, tables[key.table].ref)
            guard zip(own, key.columns).allSatisfy({ memory.canCompare($0.type, $1.type) }),
                  together[DiagramNodeID(source)]?.contains(Set(own.map(\.name.spelledOut))) != true,
                  !zip(own, key.columns).allSatisfy({
                      pairs.contains(DiagramJoin(.init(table: source, column: $0.name), .init(table: target, column: $1.name)))
                  }) else { return nil }
            let constraint = ForeignKeyConstraint(
                source: source, target: target, ordinal: 0,
                pairs: zip(own, key.columns).map { .init(column: $0.name, referencedColumn: $1.name) }, isEnforced: nil, isValidated: nil
            )
            let id = DiagramRelationship.undeclaredID(of: constraint)
            if guesses[id] == nil { guesses[id] = Guess(child: child, key: number, constraint: constraint, reason: reason) }
            return id
        }

        /// How many tables only have the names of each key.
        var children: [Int: Int] = [:]
        let groups = groupsByName
        for index in tables.indices {
            try Task.checkCancellation()
            let columns = Dictionary(grouping: tables[index].columns) { memory.name(of: $0.name) }
            // Columns that a name leads somewhere are not asked again for a
            // key that only has the same names.
            var decided: Set<Set<String>> = []
            for column in tables[index].columns where !referring.contains(.init(table: tables[index].ref, column: column.name)) {
                guard let (number, own) = parent(namedBy: column, in: index, columns), add(index, own, number, .nameOfTable) != nil else { continue }
                decided.insert(Set(own.map(\.name)))
            }
            for (number, own) in parentsAlike(for: index, columns, groups) where !decided.contains(Set(own.map(\.name))) {
                guard !isOfOtherTables(keys[number], referring) else { continue }
                let isNamed = keys[number].isNamed
                if add(index, own, number, isNamed ? .nameOfTable : .names) != nil, !isNamed { children[number, default: 0] += 1 }
            }
        }

        /// Where the columns of each line are joined. Two conditions of one
        /// statement can lead to the same line.
        func lines<Source: Hashable>(of written: [Set<DiagramJoin>: [Source]]) throws -> [String: Set<Source>] {
            var found: [String: Set<Source>] = [:]
            for (together, sources) in written where together.count > 1 {
                try Task.checkCancellation()
                for id in ends(of: together, isNamed: { guesses[$0].map { $0.reason != .join } ?? false }, add) {
                    found[id, default: []].formUnion(sources)
                }
            }
            return found
        }
        let statements = try lines(of: joins), namesOfViews = try lines(of: views)
        return guesses.compactMap { id, guess -> DiagramRelationship? in
            let queryCount = statements[id]?.count ?? 0, views = (namesOfViews[id] ?? []).sorted()
            let isShown: Bool = switch guess.reason {
            case .nameOfTable: true
            case .names: (children[guess.key] ?? 0) <= Self.mostChildren
            case .join: false
            }
            guard isShown || queryCount > 0 || !views.isEmpty else { return nil }
            return DiagramRelationship(
                undeclared: guess.constraint, child: tables[guess.child].id, parent: tables[keys[guess.key].table].id,
                evidence: DiagramEvidence(matchesName: guess.reason != .join, queryCount: queryCount, views: views)
            )
        }
    }

    // MARK: Names

    /// The column of a table with the name that `wanted` is in another one: of
    /// the same spelling, or the only one with the same words.
    private func column(like wanted: String, in columns: Columns) -> DiagramColumn? {
        let found = columns[memory.name(of: wanted)] ?? []
        return found.count == 1 ? found[0] : found.first { $0.name == wanted }
    }

    /// The key that the name of `column` leads to, when the table has the other
    /// columns of that key under their own names. As with a key of one column,
    /// the longest name of a table decides: `order_item_id` is about
    /// `order_items`, also when that has no such key or a column is missing.
    private func parent(namedBy column: DiagramColumn, in table: Int, _ columns: Columns) -> (key: Int, own: [DiagramColumn])? {
        for (start, name) in memory.names(in: column.name).enumerated() {
            guard let all = pivots[name] else {
                if keysOfOne[name] != nil { return nil }
                continue
            }
            // A row can refer to another one of its table, by a name with a role.
            func fits(_ pivot: Pivot) -> Bool {
                let key = keys[pivot.key]
                return key.table != table || start > 0 && !key.columns.contains { $0.name == column.name }
            }
            for candidates in [pivotsWithin[tables[table].ref.database]?[name] ?? [:], all] {
                for isGeneric in [true, false] {
                    var found: [(key: Int, own: [DiagramColumn])] = []
                    for (rest, pivots) in candidates where rest.isGeneric == isGeneric && found.count < 2 {
                        guard let others = self.columns(like: rest.others, besides: column, in: columns) else { continue }
                        for pivot in Array(pivots.lazy.filter(fits).prefix(2)) {
                            let wanted = keys[pivot.key].columns
                            found.append((key: pivot.key, own: wanted.indices.compactMap { $0 == pivot.place ? column : others[wanted[$0].name] }))
                        }
                    }
                    if !found.isEmpty { return found.count == 1 ? found[0] : nil }
                }
            }
            return nil
        }
        return nil
    }

    /// By the names in `wanted`. Nil unless there is one for each, and another
    /// one than `column`.
    private func columns(like wanted: [String], besides column: DiagramColumn, in columns: Columns) -> [String: DiagramColumn]? {
        var found: [String: DiagramColumn] = [:], names: Set<String> = [column.name]
        for name in wanted {
            guard let other = self.column(like: name, in: columns), names.insert(other.name).inserted else { return nil }
            found[name] = other
        }
        return found
    }

    /// Whether each column of a key leads to another table by itself, as those
    /// of `memberships (account_id, user_id)` do. A table that has both columns
    /// has them for these tables, and nothing says that a row needs a
    /// membership.
    private func isOfOtherTables(_ key: Key, _ referring: Set<DiagramJoin.Side>) -> Bool {
        guard !key.isNamed else { return false }
        return key.columns.allSatisfy { column in
            if referring.contains(.init(table: tables[key.table].ref, column: column.name)) { return true }
            return memory.names(in: column.name).contains { leads($0, besides: key.table) }
        }
    }

    /// Whether a column of the name refers to a key of another table.
    private func leads(_ name: String, besides table: Int) -> Bool {
        if keysOfOne[name]?.contains(besides: table) == true { return true }
        return (pivots[name] ?? [:]).values.contains { $0.contains { keys[$0.key].table != table } }
    }

    /// The names of the columns of each group of keys, by the one of them that
    /// the fewest tables have, so that few groups are looked at for a table.
    private var groupsByName: [String: [Set<String>]] {
        guard !alike.isEmpty else { return [:] }
        var count = Dictionary(uniqueKeysWithValues: Set(alike.keys.joined()).map { ($0, 0) })
        for table in tables {
            for column in table.columns { count[memory.name(of: column.name)]? += 1 }
        }
        return Dictionary(grouping: alike.keys) { names in names.min { (count[$0] ?? 0, $0) < (count[$1] ?? 0, $1) } ?? "" }
    }

    /// The keys whose columns the table all has under the same names. None of
    /// two that fit equally well.
    private func parentsAlike(for table: Int, _ columns: Columns, _ groups: [String: [Set<String>]]) -> [(key: Int, own: [DiagramColumn])] {
        guard !groups.isEmpty else { return [] }
        let mine = (keysOfTable[table] ?? []).map { keys[$0] }
        return columns.keys.flatMap { groups[$0] ?? [] }.compactMap { wanted -> (key: Int, own: [DiagramColumn])? in
            guard wanted.allSatisfy({ columns[$0] != nil }), let known = alike[wanted] else { return nil }
            // Of two tables with one key, the one that it is named after is
            // the first. Without such a name nobody can tell.
            let same = mine.filter { Set($0.names) == wanted }
            guard !same.contains(where: \.isNamed) else { return nil }
            for group in [known.within[tables[table].ref.database], known.all] {
                guard let group else { continue }
                for candidates in [group.named, same.isEmpty ? group.others : []] {
                    let fitting = Array(candidates.lazy.filter { keys[$0].table != table }.prefix(2))
                    guard let first = fitting.first else { continue }
                    let key = keys[first], own = key.columns.compactMap { column(like: $0.name, in: columns) }
                    return fitting.count == 1 && own.count == key.columns.count ? (key: first, own: own) : nil
                }
            }
            return nil
        }
    }

    // MARK: Joins

    /// The lines that the joins of one condition make, which are all of the same
    /// two tables. When each side has a key that is joined as a whole, only
    /// names can tell which one refers to the other.
    private func ends(
        of joins: Set<DiagramJoin>, isNamed: (String) -> Bool, _ add: (Int, [DiagramColumn], Int, Reason) -> String?
    ) -> [String] {
        let sides = joins.map { [$0.first, $0.second] }, tables = Set(sides.joined().map(\.table))
        // In a table that is joined with itself, a side does not say which of
        // the two it is.
        guard tables.count == 2 else { return [] }
        let found = tables.map { parent -> [String] in
            guard let index = places[parent], let child = tables.first(where: { $0 != parent }).flatMap({ places[$0] }) else { return [] }
            return (keysOfTable[index] ?? []).compactMap { number -> String? in
                var own: [DiagramColumn] = []
                for wanted in keys[number].columns {
                    let joined = Set(sides.compactMap { pair -> String? in
                        guard let place = pair.firstIndex(where: { $0.table == parent && $0.column == wanted.name }) else { return nil }
                        return pair[1 - place].column
                    })
                    // Which of two goes with the rest is not known.
                    guard joined.count == 1, let name = joined.first, !own.contains(where: { $0.name == name }),
                          let mine = self.tables[child].columns.first(where: { $0.name == name }) else { return nil }
                    own.append(mine)
                }
                return add(child, own, number, .join)
            }
        }
        return found.contains(where: \.isEmpty) ? found.flatMap(\.self) : found.flatMap(\.self).filter(isNamed)
    }
}
