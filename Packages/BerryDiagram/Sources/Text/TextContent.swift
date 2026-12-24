import BerryDriverKit

/// The tables and keys of a diagram in the order that a text has them, which
/// depends on nothing but the schema: a file in a repository then changes only
/// where the schema did.
struct TextContent {
    struct Table {
        let table: DiagramTable
        /// The name for a reader, with the schema where the diagram has
        /// several.
        let name: String
        /// Those that the text lists.
        let columns: [DiagramColumn]
        /// In the key's own order where a unique key gives it.
        let primaryKey: [String]
        /// In the order of `columns`, which can be another one.
        let listedPrimaryKey: [String]
        /// Without the primary key. Another key over the same columns is one
        /// of them.
        let uniqueKeys: [UniqueKey]
    }

    struct Key {
        let constraint: ForeignKeyConstraint
        let child: Int
        /// Nil when the parent is not on the diagram.
        let parent: Int?
        let cardinality: DiagramCardinality
        /// `orders.customer_id`
        let name: String

        /// SQL Server lists a key without its parent when the account may not
        /// see that table. The key then has a parent without a name.
        var hasNamedParent: Bool { !constraint.target.name.isEmpty }

        /// A row may have no parent also where the key is not checked, or was
        /// not when the row was written.
        var needsParent: Bool {
            if constraint.isEnforced == false || constraint.isValidated == false { return false }
            return cardinality.parent == .exactlyOne
        }

        /// Enforced for new rows, and not checked for those that were there.
        var hasUncheckedRows: Bool {
            if constraint.isEnforced == false { return false }
            return constraint.isValidated == false
        }

        var hasUnknownEnforcement: Bool {
            switch constraint.isEnforced {
            case nil: true
            case false?: false
            case true?: constraint.isValidated == nil
            }
        }
    }

    let tables: [Table]
    let keys: [Key]
    let hasSeveralSchemas: Bool

    init(_ model: DiagramModel, detail: DiagramDetail) {
        let sorted = model.tables.sorted { $0.id.rawValue.isOrderedBefore($1.id.rawValue) }
        let hasSeveralSchemas = Set(sorted.map { $0.ref.database?.spelledOut }).count > 1
        self.hasSeveralSchemas = hasSeveralSchemas

        var referenced: [DiagramNodeID: Set<String>] = [:]
        for key in model.relationships {
            referenced[key.parent, default: []].formUnion(key.constraint.pairs.compactMap { $0.referencedColumn?.spelledOut })
        }
        tables = sorted.map { table in
            Table(table, name: Self.name(of: table.ref, withSchema: hasSeveralSchemas), detail: detail, referenced: referenced[table.id] ?? [])
        }

        let indexes = Dictionary(sorted.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let names = tables.map(\.name)
        keys = model.relationships
            .compactMap { key in indexes[key.child].map { (key: key, child: $0, order: Self.order(of: key)) } }
            .sorted { ($0.child, $0.order) < ($1.child, $1.order) }
            .map { key, child, _ in
                Key(
                    constraint: key.constraint, child: child,
                    // SQLite can have a table without a name, which is not
                    // the parent of a key whose parent is not known.
                    parent: key.constraint.target.name.isEmpty ? nil : indexes[key.parent], cardinality: key.cardinality,
                    name: names[child] + "." + Self.list(key.constraint.pairs.map(\.column))
                )
            }
    }

    /// The name of a table that may not be on the diagram.
    func name(of table: TableRef) -> String {
        Self.name(of: table, withSchema: hasSeveralSchemas)
    }

    /// A part with a dot in it is quoted: the table `c` of the schema `a.b`
    /// and the table `b.c` of the schema `a` are two.
    private static func name(of table: TableRef, withSchema: Bool) -> String {
        guard withSchema, let schema = table.database else { return table.name }
        return [schema, table.name].map { part in
            part.contains { ".\"".contains($0) } ? "\"" + part.replacing("\"", with: "\"\"") + "\"" : part
        }.joined(separator: ".")
    }

    /// `a`, or `(a, b)`.
    static func list(_ columns: [String]) -> String {
        columns.count == 1 ? columns[0] : "(" + columns.joined(separator: ", ") + ")"
    }

    /// By what a key says and not by its ordinal: SQLite numbers the keys of
    /// a table from the last one, so that a new key renumbers all others. In
    /// one string, whose separator is in no spelled-out name.
    private static func order(of key: DiagramRelationship) -> String {
        let pairs = key.constraint.pairs
        let parts = pairs.map(\.column.spelledOut) + ["", key.parent.rawValue]
            + pairs.map { $0.referencedColumn?.spelledOut ?? "" } + ["", key.constraint.name?.spelledOut ?? "", key.id]
        return parts.joined(separator: "\u{1}")
    }

    /// What was not read, or is not in a text of this detail, in any format.
    func addLosses(to losses: inout TextLosses) {
        for table in tables {
            if table.table.state != .loaded { losses.add(.columnsNotRead, table.name) }
            if table.table.state == .loaded, table.table.uniqueKeys == nil { losses.add(.uniqueKeysNotRead, table.name) }
            if table.columns.count < table.table.columns.count { losses.add(.columnsLeftOut, table.name) }
        }
        for key in keys {
            if key.constraint.isEnforced == false { losses.add(.notEnforced, key.name) }
            if key.hasUncheckedRows { losses.add(.notValidated, key.name) }
            if key.hasUnknownEnforcement { losses.add(.enforcementNotKnown, key.name) }
            if key.constraint.matchesPeriod { losses.add(.periods, key.name) }
        }
    }
}

extension TextContent.Table {
    init(_ table: DiagramTable, name: String, detail: DiagramDetail, referenced: Set<String>) {
        self.table = table
        self.name = name
        let marked = table.columns.filter(\.isPrimaryKey).map(\.name)
        listedPrimaryKey = marked
        // The columns that take part in a key are those of a card.
        columns = table.columns.map { column in
            // SQLite reports this column as one that may be null, and never
            // stores a null in it, as in `DiagramCardinality`.
            guard column.isPrimaryKey, marked.count == 1, column.type.uppercased() == "INTEGER" else { return column }
            var column = column
            column.isNullable = false
            return column
        }.filter { column in
            switch detail {
            case .names: false
            case .keys: column.isPrimaryKey || column.isForeignKey || referenced.contains(column.name.spelledOut)
            case .all: true
            }
        }
        let markedNames = marked.map(\.spelledOut)
        func order(_ key: UniqueKey) -> String {
            (key.columns.map(\.spelledOut) + ["", key.name?.spelledOut ?? ""]).joined(separator: "\u{1}")
        }
        // SQLite takes an empty name for an index, which says no more than none.
        let unique = (table.uniqueKeys ?? []).filter { !$0.columns.isEmpty }
            .map { key in key.name == "" ? UniqueKey(name: nil, columns: key.columns) : key }
            .map { (key: $0, order: order($0)) }
            .sorted { $0.order.isOrderedBefore($1.order) }
        // Nothing says which of the keys is the primary one, and a server can
        // list them by name. Of several over its columns, the one in the
        // order of the table is the likeliest.
        let candidates = unique.filter { $0.key.columns.map(\.spelledOut).sorted() == markedNames.sorted() }
        let primary = candidates.first { $0.key.columns.map(\.spelledOut) == markedNames } ?? candidates.first
        primaryKey = primary?.key.columns ?? marked

        // One that has a column the text does not list cannot be written.
        let listed = Set(columns.map(\.name.spelledOut))
        var written: Set<String> = primary.map { [$0.order] } ?? []
        uniqueKeys = unique
            .filter { listed.isSuperset(of: $0.key.columns.map(\.spelledOut)) && written.insert($0.order).inserted }
            .map(\.key)
    }
}

extension String {
    /// By Unicode scalars. `<` finds neither of two normalization forms of a
    /// word to be first, which leaves their order to chance.
    func isOrderedBefore(_ other: String) -> Bool {
        unicodeScalars.lexicographicallyPrecedes(other.unicodeScalars)
    }
}

extension Unicode.Scalar {
    var isASCIILetterOrDigit: Bool {
        switch self {
        case "a"..."z", "A"..."Z", "0"..."9": true
        default: false
        }
    }
}

/// Gives each table a name of its own in the text. Two can get the same one
/// where a character has to be replaced.
struct DistinctNames {
    private var taken: Set<String> = []

    mutating func distinct(_ name: String) -> String {
        var result = name
        var number = 2
        while !taken.insert(result.spelledOut).inserted {
            result = "\(name) (\(number))"
            number += 1
        }
        return result
    }
}
