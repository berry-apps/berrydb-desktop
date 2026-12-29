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
        let leftOutColumns: [String]
        /// In the key's own order where a unique key gives it.
        let primaryKey: [String]
        /// In the order of `columns`, which can be another one.
        let listedPrimaryKey: [String]
        /// Without the primary key. Another key over the same columns is one
        /// of them.
        let uniqueKeys: [UniqueKey]

        /// Beside the listed columns, as on a card.
        var note: String? { leftOutColumns.isEmpty ? nil : TextContent.count(leftOutColumns.count, "more column") }
    }

    struct Key {
        let constraint: ForeignKeyConstraint
        let child: Int
        /// Nil when the parent is not on the diagram.
        let parent: Int?
        let cardinality: DiagramCardinality
        /// `orders.customer_id`
        let name: String
        let isConfirmed: Bool

        /// What one is that no foreign key declares. A file that said less
        /// would pass it on as a rule of the database.
        var standing: String { isConfirmed ? "confirmed by a person" : "likely" }

        /// A row may have no parent also where the key is not checked, or was
        /// not when the row was written.
        var needsParent: Bool {
            if constraint.isEnforced == false || constraint.isValidated == false { return false }
            return cardinality.parent == .exactlyOne
        }

        /// Enforced for new rows, and not checked for those that were there.
        var hasUncheckedRows: Bool { constraint.isEnforced != false && constraint.isValidated == false }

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
    /// Relationships that no key declares.
    let guesses: [Key]
    let hasSeveralSchemas: Bool
    /// What a reader of the text has to know is not there. It has no name
    /// from the database, so there is nothing to escape. Nil when it is all.
    let omissions: String?

    init(_ model: DiagramModel, detail: DiagramDetail, expanded: Set<DiagramNodeID>, omittedTableCount: Int) {
        let sorted = model.tables.sorted { $0.id.rawValue < $1.id.rawValue }
        let hasSeveralSchemas = sorted.haveSeveralSchemas
        self.hasSeveralSchemas = hasSeveralSchemas
        let referenced = model.referencedColumns
        tables = sorted.map { table in
            Table(
                table, name: Self.name(of: table.ref, withSchema: hasSeveralSchemas), detail: expanded.contains(table.id) ? .all : detail,
                referenced: referenced[table.id] ?? []
            )
        }
        let unread = tables.count { $0.table.state != .loaded }
        let leftOut = tables.reduce(0) { $0 + $1.leftOutColumns.count }
        var missing: [String] = []
        if omittedTableCount > 0 { missing.append(Self.count(omittedTableCount, "table")) }
        if unread > 0 { missing.append("the columns of " + Self.count(unread, "table")) }
        if leftOut > 0 { missing.append(Self.count(leftOut, "column") + (detail == .names ? "" : " in no primary or foreign key")) }
        omissions = missing.isEmpty ? nil : "Not shown: " + missing.joined(separator: ", ")

        let indexes = Dictionary(sorted.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let names = tables.map(\.name)
        func inOrder(_ keys: [DiagramRelationship]) -> [Key] {
            keys.compactMap { key in indexes[key.child].map { (key: key, child: $0, order: Self.order(of: key)) } }
            .sorted { ($0.child, $0.order) < ($1.child, $1.order) }
            .map { key, child, _ in
                Key(
                    constraint: key.constraint, child: child,
                    // SQLite can have a table without a name, which is not
                    // the parent of a key whose parent is not known.
                    parent: key.constraint.isTargetKnown ? indexes[key.parent] : nil, cardinality: key.cardinality,
                    name: names[child] + "." + Self.list(key.constraint.pairs.map(\.column)), isConfirmed: key.isConfirmed
                )
            }
        }
        (keys, guesses) = (inOrder(model.relationships), inOrder(model.guesses))
    }

    private static func count(_ number: Int, _ word: String) -> String { "\(number) \(word)" + (number == 1 ? "" : "s") }

    /// The name of a table that may not be on the diagram.
    func name(of table: TableRef) -> String {
        Self.name(of: table, withSchema: hasSeveralSchemas)
    }

    /// A part with a dot in it is quoted: the table `c` of the schema `a.b`
    /// and the table `b.c` of the schema `a` are two.
    private static func name(of table: TableRef, withSchema: Bool) -> String {
        guard withSchema, let schema = table.database else { return table.name }
        return [schema, table.name].map { part in
            part.contains { ".\"".contains($0) } ? SQLQuoting.quoted(part, open: "\"", close: "\"") : part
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

    /// What a comment at the top says. It has no name from the database, so
    /// there is nothing to escape.
    var remark: String? {
        guard keys.contains(where: { $0.parent != nil && $0.hasUnknownEnforcement }) else { return nil }
        return "Keys as declared. Whether every row follows them is not known."
    }

    /// What was not read, or is not in a text of this detail, in any format.
    func addLosses(to losses: inout TextLosses) {
        for table in tables {
            if table.table.state != .loaded { losses.add(.columnsNotRead, table.name) }
            if table.table.state == .loaded, table.table.uniqueKeys == nil { losses.add(.uniqueKeysNotRead, table.name) }
            for column in table.leftOutColumns { losses.add(.columnsLeftOut, table.name + "." + column) }
        }
        for key in keys {
            if key.parent == nil { losses.add(key.constraint.isTargetKnown ? .parentNotOnDiagram : .parentNotKnown, key.name) }
            if key.constraint.isEnforced == false { losses.add(.notEnforced, key.name) }
            if key.hasUncheckedRows { losses.add(.notValidated, key.name) }
            if key.hasUnknownEnforcement { losses.add(.enforcementNotKnown, key.name) }
            if key.constraint.matchesPeriod { losses.add(.periods, key.name) }
        }
        // A person said so, which a guess of the app is not worth.
        for guess in guesses where guess.isConfirmed && guess.parent == nil { losses.add(.parentNotOnDiagram, guess.name) }
    }
}

extension TextContent.Table {
    init(_ table: DiagramTable, name: String, detail: DiagramDetail, referenced: Set<String>) {
        self.table = table
        self.name = name
        let marked = table.columns.filter(\.isPrimaryKey).map(\.name)
        listedPrimaryKey = marked
        // The columns that take part in a key are those of a card.
        func isListed(_ column: DiagramColumn) -> Bool {
            switch detail {
            case .names: false
            case .keys: column.isInKey(referenced: referenced)
            case .all: true
            }
        }
        columns = table.columns.filter(isListed)
        leftOutColumns = table.columns.filter { !isListed($0) }.map(\.name)
        let markedNames = marked.map(\.spelledOut)
        func order(_ key: UniqueKey) -> String {
            (key.columns.map(\.spelledOut) + ["", key.name?.spelledOut ?? ""]).joined(separator: "\u{1}")
        }
        // SQLite takes an empty name for an index, which says no more than none.
        let unique = (table.uniqueKeys ?? []).filter { !$0.columns.isEmpty }
            .map { key in key.name == "" ? UniqueKey(name: nil, columns: key.columns) : key }
            .map { (key: $0, order: order($0)) }
            .sorted { $0.order < $1.order }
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
    /// Something to read for an empty name, which neither format can write.
    var orNoName: String { isEmpty ? "(no name)" : self }
}

extension Unicode.Scalar {
    var isASCIILetterOrDigit: Bool {
        switch self {
        case "a"..."z", "A"..."Z", "0"..."9": true
        default: false
        }
    }
}

/// Gives each table, or column of a table, a name of its own in the text. Two
/// can get the same one where a character has to be replaced.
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
