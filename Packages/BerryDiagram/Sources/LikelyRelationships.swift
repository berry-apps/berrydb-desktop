import BerryDriverKit

/// Why a relationship is likely that no foreign key declares.
public struct DiagramEvidence: Sendable, Equatable {
    /// Whether the name and the type of the column match a key of the table
    /// that it seems to refer to.
    public var matchesName: Bool
    /// How many statements of the history join the two columns.
    public var queryCount: Int

    public init(matchesName: Bool, queryCount: Int = 0) {
        self.matchesName = matchesName
        self.queryCount = queryCount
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
/// was written before. It reads nothing from a server, and it proves nothing.
public struct LikelyRelationships {
    /// A column that identifies one row of its table by itself.
    private struct Key {
        let table: Int
        let column: DiagramColumn
        let isPrimary: Bool
    }

    private struct Guess {
        let child: Int
        let column: DiagramColumn
        let key: Key
        var evidence: DiagramEvidence
    }

    private let tables: [DiagramTable]
    /// The words of the name of each table.
    private var names: [[String]]
    /// The keys by the names a column can have that refers to them.
    private var keysByName: [String: [Key]] = [:]
    private var keysByColumn: [DiagramJoin.Side: Key] = [:]

    /// - Parameter joins: how many statements have each of them.
    /// - Throws: `CancellationError`.
    public static func find(in model: DiagramModel, joins: [DiagramJoin: Int] = [:]) throws -> [DiagramRelationship] {
        try find(in: model.tables.filter { $0.state == .loaded }, besides: model.relationships.map(\.constraint), joins: joins)
    }

    public static func find(
        in tables: [DiagramTable], besides declared: [ForeignKeyConstraint], joins: [DiagramJoin: Int] = [:]
    ) throws -> [DiagramRelationship] {
        try LikelyRelationships(tables).find(besides: declared, joins)
    }

    private init(_ tables: [DiagramTable]) {
        self.tables = tables
        names = tables.map { Self.words(of: $0.ref.name) }
        // `app_customers` is a table of customers where every name starts so.
        if tables.count > 2, let prefix = names[0].first, names.allSatisfy({ $0.count > 1 && $0[0] == prefix }) {
            names = names.map { Array($0.dropFirst()) }
        }
        for (index, table) in tables.enumerated() {
            for key in Self.keys(of: table, at: index) {
                keysByColumn[.init(table: table.ref, column: key.column.name)] = key
                let column = Self.words(of: key.column.name)
                var names = Set(Self.forms(of: self.names[index]).flatMap { [($0 + column).joined(separator: "_"), ($0 + column).joined()] })
                // A primary key that says itself what it is the key of.
                if key.isPrimary, !Self.isGeneric(column) { names.insert(column.joined(separator: "_")) }
                for name in names { keysByName[name, default: []].append(key) }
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

    private func find(besides declared: [ForeignKeyConstraint], _ joins: [DiagramJoin: Int]) throws -> [DiagramRelationship] {
        var pairs: Set<DiagramJoin> = [], referring: Set<DiagramJoin.Side> = []
        for key in declared {
            for pair in key.pairs {
                let child = DiagramJoin.Side(table: key.source, column: pair.column)
                // A declared key says what its only column refers to.
                if key.pairs.count == 1 { referring.insert(child) }
                if let column = pair.referencedColumn { pairs.insert(DiagramJoin(child, .init(table: key.target, column: column))) }
            }
        }
        var guesses: [String: Guess] = [:]
        func add(_ child: Int, _ column: DiagramColumn, _ key: Key, _ evidence: DiagramEvidence) {
            let side = DiagramJoin.Side(table: tables[child].ref, column: column.name)
            let pair = DiagramJoin(side, .init(table: tables[key.table].ref, column: key.column.name))
            guard !referring.contains(side), !pairs.contains(pair), Self.canCompare(column.type, key.column.type) else { return }
            let id = "likely" + DiagramNodeID.separator + side.order + DiagramNodeID.separator + pair.order(besides: side)
            var guess = guesses[id] ?? Guess(child: child, column: column, key: key, evidence: evidence)
            guess.evidence.matchesName = guess.evidence.matchesName || evidence.matchesName
            guess.evidence.queryCount = max(guess.evidence.queryCount, evidence.queryCount)
            guesses[id] = guess
        }

        for (index, table) in tables.enumerated() {
            try Task.checkCancellation()
            for column in table.columns {
                if let key = parent(of: column, in: index) { add(index, column, key, DiagramEvidence(matchesName: true)) }
            }
        }
        let places = Dictionary(tables.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        for (join, count) in joins {
            guard let (child, column, key) = direction(of: join, places) else { continue }
            add(child, column, key, DiagramEvidence(matchesName: false, queryCount: count))
        }
        return guesses.sorted { $0.key < $1.key }.map { id, guess in
            let (child, parent) = (tables[guess.child], tables[guess.key.table])
            return DiagramRelationship(
                id: id, child: child.id, parent: parent.id,
                constraint: ForeignKeyConstraint(
                    source: child.ref, target: parent.ref, ordinal: 0,
                    pairs: [.init(column: guess.column.name, referencedColumn: guess.key.column.name)], isEnforced: nil, isValidated: nil
                ),
                cardinality: DiagramCardinality(parent: .zeroOrOne, child: .zeroOrMany), evidence: guess.evidence
            )
        }
    }

    // MARK: Names

    /// The key that the name of a column leads to. The longest name of a
    /// table decides: `order_item_id` belongs to `order_items` and not to
    /// `items`. What comes before it is a role, as in `billing_address_id`.
    /// Nil where two tables fit equally well.
    private func parent(of column: DiagramColumn, in table: Int) -> Key? {
        let words = Self.words(of: column.name)
        let isOwnKey = keysByColumn[.init(table: tables[table].ref, column: column.name)]?.isPrimary == true
        for start in words.indices {
            guard let named = keysByName[words[start...].joined(separator: "_")] else { continue }
            let fitting = named.filter { key in
                // `customer_id` of `customers` is its key and refers to none.
                if key.table == table { return start > 0 && !isOwnKey && key.column.name != column.name }
                // Two tables with one key of a name of its own do not say
                // which is the first.
                return !(isOwnKey && key.column.name == column.name && !isNamed(key))
            }
            guard !fitting.isEmpty else { continue }
            var candidates = fitting
            for isBetter in [{ tables[$0.table].ref.database == tables[table].ref.database }, isNamed] as [(Key) -> Bool] {
                let better = candidates.filter(isBetter)
                if !better.isEmpty { candidates = better }
            }
            return candidates.count == 1 ? candidates[0] : nil
        }
        return nil
    }

    /// Whether the name that a column has for a key has that of its table in
    /// it.
    private func isNamed(_ key: Key) -> Bool {
        let column = Self.words(of: key.column.name)
        return Self.isGeneric(column) || Self.forms(of: names[key.table]).contains { column.starts(with: $0) }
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

    /// Words that say nothing about which table a column belongs to.
    private static let genericWords: Set<String> = [
        "id", "ids", "uid", "uuid", "guid", "pk", "key", "code", "name", "title", "label", "type", "kind", "status", "state", "value",
        "number", "num", "no", "nr", "date", "time", "day", "year", "month", "description", "note", "email", "phone", "address", "url",
        "created", "updated", "at", "by", "on", "position", "sort", "rank", "version", "slug", "hash", "token", "data", "text",
    ]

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
        let (first, second) = (TypeFamily(one), TypeFamily(other))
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

extension DiagramJoin {
    fileprivate func order(besides side: Side) -> String { side == first ? second.order : first.order }
}
