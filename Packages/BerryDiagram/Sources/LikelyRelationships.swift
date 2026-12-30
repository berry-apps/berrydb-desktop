import BerryDriverKit

/// Why a relationship is on a diagram that no foreign key declares. None of it
/// comes from the rows of a table, and none of it makes a foreign key.
public struct DiagramEvidence: Sendable, Equatable {
    /// Whether the name and the type of the column match a key of the table
    /// that it seems to refer to.
    public var matchesName: Bool
    /// How many statements of the history join the two columns.
    public var queryCount: Int
    /// The views that join the two columns, by name.
    public var views: [String]
    /// Whether an index of the table begins with the column. Nil when that is
    /// not known.
    public var hasIndex: Bool?
    /// Whether a person said that the one refers to the other.
    public var isConfirmed: Bool

    public init(matchesName: Bool, queryCount: Int = 0, views: [String] = [], hasIndex: Bool? = nil, isConfirmed: Bool = false) {
        self.matchesName = matchesName
        self.queryCount = queryCount
        self.views = views
        self.hasIndex = hasIndex
        self.isConfirmed = isConfirmed
    }
}

/// Two columns that a statement compares, in no order that means anything.
public struct DiagramJoin: Sendable, Hashable {
    public struct Side: Sendable, Hashable {
        public let table: DiagramNodeID
        public let column: String

        public init(table: TableRef, column: String) {
            (self.table, self.column) = (DiagramNodeID(table), column)
        }

        var order: String { table.rawValue + DiagramNodeID.separator + column.spelledOut }
    }

    public let first: Side
    public let second: Side

    public init(_ one: Side, _ other: Side) {
        (first, second) = one.order <= other.order ? (one, other) : (other, one)
    }
}

/// Finds columns that seem to refer to another table of a diagram, by fixed
/// rules: a name made of the other table's name and its key, or a join that
/// was written before or that a view has. It reads nothing from a server, and
/// it proves nothing. `LikelyJointRelationships` has the rules for a key of
/// several columns.
public struct LikelyRelationships {
    /// A column that identifies one row of its table by itself.
    struct Key {
        let table: Int
        let column: DiagramColumn
        let isPrimary: Bool
    }

    /// The keys that one name can stand for. Many databases call the key of
    /// every table alike, so what does not depend on the table that refers to
    /// them is sorted out once and not for each such table.
    struct Candidates {
        /// Those whose column has the name of its table in it.
        var named: [Key] = []
        /// The others, by the name of their column.
        var others: [String: [Key]] = [:]

        mutating func add(_ key: Key, isNamed: Bool) {
            if isNamed { named.append(key) } else { others[key.column.name, default: []].append(key) }
        }

        func contains(besides table: Int) -> Bool {
            named.contains { $0.table != table } || others.values.contains { $0.contains { $0.table != table } }
        }
    }

    private struct Guess {
        let child: Int
        let parent: Int
        let constraint: ForeignKeyConstraint
        var evidence: DiagramEvidence
    }

    /// What was made of a text. A schema with many columns has few different
    /// names and types.
    final class Memory {
        private var names: [String: [String]] = [:]
        private var families: [String: TypeFamily] = [:]

        /// The name of a column from each of its words on, the whole one
        /// first: `billing_address_id`, `address_id` and `id`.
        func names(in column: String) -> [String] {
            if let known = names[column] { return known }
            let words = LikelyRelationships.words(of: column)
            let made = words.indices.map { words[$0...].joined(separator: "_") }
            names[column] = made
            return made
        }

        /// The words of the whole name, which `customerId` and `customer_id`
        /// share.
        func name(of column: String) -> String { names(in: column).first ?? column }

        func canCompare(_ one: String, _ other: String) -> Bool {
            LikelyRelationships.canCompare(one, family(of: one), other, family(of: other))
        }

        private func family(of type: String) -> TypeFamily {
            if let known = families[type] { return known }
            let made = TypeFamily(type)
            families[type] = made
            return made
        }
    }

    private let memory = Memory()
    private let tables: [DiagramTable]
    /// The words of the name of each table.
    private var names: [[String]]
    /// The keys by the names a column can have that refers to them.
    private var keysByName: [String: Candidates] = [:]
    /// The same for the keys of each database.
    private var keysByNameWithin: [String?: [String: Candidates]] = [:]
    private var keysByColumn: [DiagramJoin.Side: Key] = [:]

    /// Besides the foreign keys and what a person confirmed.
    /// - Parameters:
    ///   - joins: the statements that have each join, and those that have
    ///     several in one condition, as `DiagramJoin.places` gives them.
    ///   - views: the names of the views, in the same way.
    ///   - ofOneColumn: leaves out those of several columns.
    /// - Returns: none for a table that can have a hidden key, which could be
    ///   the very one.
    /// - Throws: `CancellationError`.
    public static func find(
        in model: DiagramModel, joins: [Set<DiagramJoin>: [Int]] = [:], views: [Set<DiagramJoin>: [String]] = [:], ofOneColumn: Bool = false
    ) throws -> [DiagramRelationship] {
        let known = model.relationships + model.guesses.filter(\.isConfirmed)
        return try find(
            in: model.tables.filter { $0.state == .loaded }, besides: known.map(\.constraint), joins: joins, views: views, ofOneColumn: ofOneColumn
        ).filter { !model.tablesWithHiddenKeys.contains($0.child) }
    }

    /// - Parameter known: a column that is the only one of these refers to
    ///   nothing else, and neither do several together that are all of one.
    public static func find(
        in tables: [DiagramTable], besides known: [ForeignKeyConstraint], joins: [Set<DiagramJoin>: [Int]] = [:],
        views: [Set<DiagramJoin>: [String]] = [:], ofOneColumn: Bool = false
    ) throws -> [DiagramRelationship] {
        try LikelyRelationships(tables).find(besides: known, joins, views, ofOneColumn: ofOneColumn)
    }

    private init(_ tables: [DiagramTable]) {
        self.tables = tables
        names = tables.map { Self.words(of: $0.ref.name) }
        // `app_customers` is a table of customers where every name starts so.
        if tables.count > 2, let prefix = names[0].first, names.allSatisfy({ $0.count > 1 && $0[0] == prefix }) {
            names = names.map { Array($0.dropFirst()) }
        }
        for (index, table) in tables.enumerated() {
            let forms = Self.forms(of: names[index])
            for key in Self.keys(of: table, at: index) {
                keysByColumn[.init(table: table.ref, column: key.column.name)] = key
                let column = Self.words(of: key.column.name)
                let isGeneric = Self.isGeneric(column)
                var names = Self.names(of: column, after: forms)
                // A primary key that says itself what it is the key of.
                if key.isPrimary, !isGeneric { names.insert(column.joined(separator: "_")) }
                let isNamed = isGeneric || forms.contains { column.starts(with: $0) }
                for name in names {
                    keysByName[name, default: Candidates()].add(key, isNamed: isNamed)
                    keysByNameWithin[table.ref.database, default: [:]][name, default: Candidates()].add(key, isNamed: isNamed)
                }
            }
        }
    }

    private static func keys(of table: DiagramTable, at index: Int) -> [Key] {
        let primary = table.columns.filter(\.isPrimaryKey)
        let unique = Set((table.uniqueKeys ?? []).filter { $0.columns.count == 1 }.map { $0.columns[0].spelledOut })
        return table.columns.compactMap { column in
            let isPrimary = primary.count == 1 && column.isPrimaryKey
            return isPrimary || unique.contains(column.name.spelledOut) ? Key(table: index, column: column, isPrimary: isPrimary) : nil
        }
    }

    private func find(
        besides known: [ForeignKeyConstraint], _ joins: [Set<DiagramJoin>: [Int]], _ views: [Set<DiagramJoin>: [String]], ofOneColumn: Bool
    ) throws -> [DiagramRelationship] {
        var pairs: Set<DiagramJoin> = [], referring: Set<DiagramJoin.Side> = []
        for key in known {
            for pair in key.pairs {
                let child = DiagramJoin.Side(table: key.source, column: pair.column)
                // Such a key says what its only column refers to.
                if key.pairs.count == 1 { referring.insert(child) }
                if let column = pair.referencedColumn { pairs.insert(DiagramJoin(child, .init(table: key.target, column: column))) }
            }
        }
        var guesses: [String: Guess] = [:]
        func add(_ child: Int, _ column: DiagramColumn, _ key: Key, _ evidence: DiagramEvidence) {
            guard memory.canCompare(column.type, key.column.type) else { return }
            let side = DiagramJoin.Side(table: tables[child].ref, column: column.name)
            let pair = DiagramJoin(side, .init(table: tables[key.table].ref, column: key.column.name))
            guard !referring.contains(side), !pairs.contains(pair) else { return }
            let constraint = ForeignKeyConstraint(
                source: tables[child].ref, target: tables[key.table].ref, ordinal: 0,
                pairs: [.init(column: column.name, referencedColumn: key.column.name)], isEnforced: nil, isValidated: nil
            )
            let id = DiagramRelationship.undeclaredID(of: constraint)
            var guess = guesses[id] ?? Guess(child: child, parent: key.table, constraint: constraint, evidence: evidence)
            guess.evidence.matchesName = guess.evidence.matchesName || evidence.matchesName
            guess.evidence.queryCount = max(guess.evidence.queryCount, evidence.queryCount)
            if !evidence.views.isEmpty { guess.evidence.views = evidence.views }
            guesses[id] = guess
        }

        for (index, table) in tables.enumerated() {
            try Task.checkCancellation()
            for column in table.columns {
                if let key = parent(of: column, in: index) { add(index, column, key, DiagramEvidence(matchesName: true)) }
            }
        }
        let places = Dictionary(tables.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        for (joined, statements) in joins where joined.count == 1 {
            guard let join = joined.first, let (child, column, key) = direction(of: join, places) else { continue }
            add(child, column, key, DiagramEvidence(matchesName: false, queryCount: statements.count))
        }
        for (joined, names) in views where joined.count == 1 {
            guard let join = joined.first, let (child, column, key) = direction(of: join, places) else { continue }
            add(child, column, key, DiagramEvidence(matchesName: false, views: names))
        }
        let found = guesses.values.map { guess in
            DiagramRelationship(
                undeclared: guess.constraint, child: tables[guess.child].id, parent: tables[guess.parent].id, evidence: guess.evidence
            )
        }
        let joint = try ofOneColumn ? [] : LikelyJointRelationships(tables, names: names, memory: memory, keysOfOne: keysByName)
            .find(besides: known, pairs: pairs, referring: referring, joins: joins, views: views)
        return (found + joint).sorted { $0.id < $1.id }
    }

    // MARK: Names

    /// The key that the name of a column leads to. The longest name of a
    /// table decides: `order_item_id` belongs to `order_items` and not to
    /// `items`. What comes before it is a role, as in `billing_address_id`.
    /// Nil where two tables fit equally well.
    private func parent(of column: DiagramColumn, in table: Int) -> Key? {
        for (start, name) in memory.names(in: column.name).enumerated() {
            // Of several, one in the database of the table comes first, and
            // then one with the name of its own table in it.
            for candidates in [keysByNameWithin[tables[table].ref.database]?[name], keysByName[name]] {
                guard let candidates else { continue }
                let isOwnKey = keysByColumn[.init(table: tables[table].ref, column: column.name)]?.isPrimary == true
                // `customer_id` of `customers` is its key and refers to none.
                func fits(_ key: Key) -> Bool { key.table != table || start > 0 && !isOwnKey && key.column.name != column.name }
                // Two tables with one key of a name of its own do not say
                // which is the first.
                let others = candidates.others.lazy.filter { !isOwnKey || $0.key != column.name }.flatMap(\.value)
                for fitting in [Array(candidates.named.lazy.filter(fits).prefix(2)), Array(others.filter(fits).prefix(2))] where !fitting.isEmpty {
                    return fitting.count == 1 ? fitting[0] : nil
                }
            }
        }
        return nil
    }

    /// `OrderItems` and `order_items` are two words.
    static func words(of name: String) -> [String] { parts(of: name).map { $0.lowercased() } }

    /// The words as they stand in the name.
    static func parts(of name: String) -> [Substring] {
        name.split { !($0.isLetter || $0.isNumber) }.flatMap { part -> [Substring] in
            var starts = [part.startIndex]
            for (before, index) in zip(part, part.indices.dropFirst()) where part[index].isUppercase && (before.isLowercase || before.isNumber) {
                starts.append(index)
            }
            return zip(starts, starts.dropFirst() + [part.endIndex]).map { part[$0..<$1] }
        }
    }

    /// A table's name as it is and with its last word in the singular. Not a
    /// dictionary: what is no word only finds nothing.
    static func forms(of name: [String]) -> [[String]] {
        guard let last = name.last else { return [] }
        var forms = [last]
        if let one = ["people": "person", "children": "child"][last] { forms.append(one) }
        if last.count > 3, last.hasSuffix("s"), !last.hasSuffix("ss") {
            forms.append(String(last.dropLast()))
            if last.hasSuffix("es") { forms.append(String(last.dropLast(2))) }
            if last.hasSuffix("ies") { forms.append(last.dropLast(3) + "y") }
        }
        return forms.map { name.dropLast() + [$0] }
    }

    /// The names of a column that begin with the name of a table.
    static func names(of column: [String], after forms: [[String]]) -> Set<String> {
        Set(forms.flatMap { [($0 + column).joined(separator: "_"), ($0 + column).joined()] })
    }

    /// Words that say nothing about which table a column belongs to.
    private static let genericWords: Set<String> = [
        "id", "ids", "uid", "uuid", "guid", "pk", "key", "code", "name", "title", "label", "type", "kind", "status", "state", "value",
        "number", "num", "no", "nr", "date", "time", "day", "year", "month", "description", "note", "email", "phone", "address", "url",
        "created", "updated", "at", "by", "on", "position", "sort", "rank", "version", "slug", "hash", "token", "data", "text",
    ]

    /// Whether a column of this name can belong to any table.
    package static func isGeneric(_ name: String) -> Bool { isGeneric(words(of: name)) }

    private static func isGeneric(_ words: [String]) -> Bool { words.allSatisfy(genericWords.contains) }

    // MARK: Joins

    /// Which side of a join refers to the other. Nil when neither is a key,
    /// or when both are and the names do not decide.
    private func direction(of join: DiagramJoin, _ places: [DiagramNodeID: Int]) -> (child: Int, column: DiagramColumn, key: Key)? {
        func child(_ side: DiagramJoin.Side, of other: DiagramJoin.Side) -> (child: Int, column: DiagramColumn, key: Key)? {
            guard let key = keysByColumn[other], let table = places[side.table],
                  let column = tables[table].columns.first(where: { $0.name == side.column }) else { return nil }
            return (table, column, key)
        }
        switch (child(join.first, of: join.second), child(join.second, of: join.first)) {
        case (let one?, nil): return one
        case (nil, let other?): return other
        case (let one?, let other?):
            for side in [one, other] {
                if let named = parent(of: side.column, in: side.child), named.table == side.key.table, named.column == side.key.column { return side }
            }
            return nil
        case (nil, nil): return nil
        }
    }

    // MARK: Types

    /// Whether the engines compare columns of the two types without a cast.
    /// Types that are not known have to be the same one.
    static func canCompare(_ one: String, _ other: String) -> Bool {
        canCompare(one, TypeFamily(one), other, TypeFamily(other))
    }

    private static func canCompare(_ one: String, _ first: TypeFamily, _ other: String, _ second: TypeFamily) -> Bool {
        if first == .incomparable || second == .incomparable { return false }
        if first == .unknown || second == .unknown { return one.lowercased() == other.lowercased() }
        return first == second
    }

    private enum TypeFamily {
        case number, text, uuid, binary, date, time, boolean, incomparable, unknown

        private static let known: [(TypeFamily, Set<String>)] = [
            (.incomparable, ["json", "jsonb", "xml", "geometry", "geography", "point", "polygon", "linestring", "hierarchyid", "tsvector", "image", "array"]),
            (.uuid, ["uuid", "uniqueidentifier"]),
            (.boolean, ["bool", "boolean", "bit"]),
            (.date, ["date"]),
            (.time, ["timestamp", "timestamptz", "datetime", "datetime2", "smalldatetime", "datetimeoffset"]),
            (.number, [
                "int", "integer", "bigint", "smallint", "tinyint", "mediumint", "int2", "int4", "int8", "serial", "bigserial", "smallserial",
                "numeric", "decimal", "number", "real", "double", "float", "float4", "float8", "money",
            ]),
            (.text, [
                "text", "char", "varchar", "character", "bpchar", "nchar", "nvarchar", "ntext", "citext", "clob", "string", "tinytext",
                "mediumtext", "longtext",
            ]),
            (.binary, ["blob", "bytea", "binary", "varbinary", "tinyblob", "mediumblob", "longblob"]),
        ]

        init(_ type: String) {
            guard !type.contains("[") else {
                self = .incomparable
                return
            }
            let name = type.lowercased().prefix { $0 != "(" }
            let words = Set(name.split { !($0.isLetter || $0.isNumber) }.map(String.init))
            self = Self.known.first { !$0.1.isDisjoint(with: words) }?.0 ?? .unknown
        }
    }
}
