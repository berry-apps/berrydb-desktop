import BerryDriverKit

/// Identifies a table on a diagram. The value has no meaning of its own, so
/// a table being designed can carry an id that survives a rename.
public struct DiagramNodeID: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// The id of a table read from a server. `catalog` is left out: a foreign
    /// key names its tables without one. The parts are joined by U+001F and
    /// not by a dot, which would give the table `c` of the schema `a.b` and
    /// the table `b.c` of the schema `a` one id.
    public init(_ table: TableRef) {
        rawValue = table.spelledOut
    }

    static let separator = TableRef.separator
}

/// What a diagram shows, without any position.
public struct DiagramModel: Sendable, Equatable {
    public var tables: [DiagramTable]
    public var relationships: [DiagramRelationship]
    /// Relationships that are likely, or that a person confirmed, and that no
    /// foreign key declares. They stand apart, so that nothing that asks for
    /// the keys of the database takes one of them for a key.
    public var guesses: [DiagramRelationship] = []
    /// The tables that have, or can have, a foreign key that is not drawn
    /// because the account sees not all of its columns, see
    /// `ForeignKeyConstraint.isWhole`. A line would claim a shorter key.
    public var tablesWithHiddenKeys: Set<DiagramNodeID> = []

    /// All that has a line.
    public var lines: [DiagramRelationship] { relationships + guesses }

    public init(tables: [DiagramTable], relationships: [DiagramRelationship]) {
        self.tables = tables
        self.relationships = relationships
    }

    /// The diagram of tables that were read. A key counts once however many
    /// reads returned it. One whose own table is not among `details` is left
    /// out, since there is no card it could start from; one that refers to a
    /// table that is not stays, for the mark on its column. One that is not
    /// whole gives its table a place in `tablesWithHiddenKeys` instead.
    public init(details: [TableDetail], constraints: [ForeignKeyConstraint]) {
        var children: [DiagramNodeID: TableDetail] = [:]
        for detail in details where children[DiagramNodeID(detail.ref)] == nil {
            children[DiagramNodeID(detail.ref)] = detail
        }

        var keyColumns: [DiagramNodeID: Set<String>] = [:]
        var known: Set<String> = []
        tablesWithHiddenKeys = Set(constraints.filter { !$0.isWhole }.map { DiagramNodeID($0.source) }.filter { children[$0] != nil })
        relationships = constraints.filter(\.isWhole).compactMap { key in
            let child = DiagramNodeID(key.source)
            let id = DiagramRelationship.id(of: key)
            guard let detail = children[child], known.insert(id).inserted else { return nil }
            keyColumns[child, default: []].formUnion(key.pairs.map(\.column.spelledOut))
            return DiagramRelationship(
                id: id, child: child, parent: DiagramNodeID(key.target), constraint: key,
                cardinality: DiagramCardinality(of: key, columns: detail.columns, uniqueKeys: detail.uniqueKeys)
            )
        }

        var placed: Set<DiagramNodeID> = []
        tables = details.compactMap { detail in
            let id = DiagramNodeID(detail.ref)
            guard placed.insert(id).inserted else { return nil }
            return DiagramTable(
                id: id, ref: detail.ref,
                columns: detail.columns.map {
                    DiagramColumn($0, isForeignKey: keyColumns[id]?.contains($0.name.spelledOut) ?? false)
                },
                uniqueKeys: detail.uniqueKeys, state: .loaded
            )
        }
    }

    /// Takes a table off, with the keys that it has. A key that refers to it
    /// stays with its own table, as one to a table that is not shown.
    public mutating func remove(_ table: DiagramNodeID) {
        tables.removeAll { $0.id == table }
        relationships.removeAll { $0.child == table }
        guesses.removeAll { $0.child == table || $0.parent == table }
        tablesWithHiddenKeys.remove(table)
    }

    /// The tables that these keys refer to and that are not on the diagram,
    /// each once. Without those that the server does not name.
    public func absentParents(of keys: some Sequence<DiagramRelationship>) -> [TableRef] {
        var known = Set(tables.map(\.id))
        return keys.filter { $0.constraint.isTargetKnown && known.insert($0.parent).inserted }.map(\.constraint.target)
    }
}

public struct DiagramTable: Sendable, Equatable {
    public let id: DiagramNodeID
    public var ref: TableRef
    public var columns: [DiagramColumn]
    /// Nil when not known, as in `TableDetail`.
    public var uniqueKeys: [UniqueKey]?
    /// Of a group, the tables that most of its keys refer to.
    public var mostReferenced: [String]
    public var state: DiagramTableState
    /// Set for a table that is only planned, or that a plan changes.
    public var mark: DiagramMark?

    public init(
        id: DiagramNodeID, ref: TableRef, columns: [DiagramColumn] = [], uniqueKeys: [UniqueKey]? = nil, mostReferenced: [String] = [],
        state: DiagramTableState
    ) {
        self.id = id
        self.ref = ref
        self.columns = columns
        self.uniqueKeys = uniqueKeys
        self.mostReferenced = mostReferenced
        self.state = state
    }
}

public struct DiagramColumn: Sendable, Equatable {
    public var name: String
    public var type: String
    public var isNullable: Bool
    public var isPrimaryKey: Bool
    public var isForeignKey: Bool
    /// As the one of its table.
    public var mark: DiagramMark?

    public init(name: String, type: String, isNullable: Bool, isPrimaryKey: Bool, isForeignKey: Bool) {
        self.name = name
        self.type = type
        self.isNullable = isNullable
        self.isPrimaryKey = isPrimaryKey
        self.isForeignKey = isForeignKey
    }

    init(_ column: ColumnInfo, isForeignKey: Bool) {
        self.init(
            name: column.name, type: column.declaredType, isNullable: column.isNullable,
            isPrimaryKey: column.isPrimaryKey, isForeignKey: isForeignKey
        )
    }
}

public enum DiagramTableState: Sendable, Equatable {
    case loading
    case loaded
    case failed(String)
    case noAccess
    /// The table was gone when its columns were read.
    case missing
    /// Not a table but several, on the diagram of a large schema.
    case group
}

/// One foreign key, however many columns it has.
public struct DiagramRelationship: Sendable, Equatable {
    public let id: String
    public let child: DiagramNodeID
    /// May be a table that is not on the diagram.
    public let parent: DiagramNodeID
    public var constraint: ForeignKeyConstraint
    public var cardinality: DiagramCardinality
    /// How many keys the line between two groups stands for. Its ends then say
    /// nothing about rows. Nil for the key of a table.
    public var keyCount: KeyCount?
    /// Why it is likely, or that a person confirmed it. Nil for a foreign key.
    public var evidence: DiagramEvidence?
    /// As the one of a table.
    public var mark: DiagramMark?

    /// Whether no foreign key declares it. True also for one that a person
    /// confirmed.
    public var isLikely: Bool { evidence != nil }
    /// By a person. No foreign key declares it all the same.
    public var isConfirmed: Bool { evidence?.isConfirmed == true }

    /// From `child` to `parent`, and the other way.
    public struct KeyCount: Sendable, Equatable {
        public var there: Int
        public var back = 0

        public init(there: Int, back: Int = 0) { (self.there, self.back) = (there, back) }
    }

    public init(
        id: String, child: DiagramNodeID, parent: DiagramNodeID, constraint: ForeignKeyConstraint,
        cardinality: DiagramCardinality, keyCount: KeyCount? = nil, evidence: DiagramEvidence? = nil
    ) {
        self.id = id
        self.child = child
        self.parent = parent
        self.constraint = constraint
        self.cardinality = cardinality
        self.keyCount = keyCount
        self.evidence = evidence
    }

    /// One that no foreign key declares. Any number of rows can refer to one,
    /// or to none, since nothing keeps the rows to it.
    /// - Parameters:
    ///   - child: nil for the id of its table, as `parent`.
    public init(
        undeclared key: ForeignKeyConstraint, child: DiagramNodeID? = nil, parent: DiagramNodeID? = nil, evidence: DiagramEvidence
    ) {
        self.init(
            id: Self.undeclaredID(of: key), child: child ?? DiagramNodeID(key.source), parent: parent ?? DiagramNodeID(key.target),
            constraint: key, cardinality: DiagramCardinality(parent: .zeroOrOne, child: .zeroOrMany), evidence: evidence
        )
    }

    /// By the columns alone, so a line stays the same one whatever speaks for
    /// it and when a person confirms it. Kept diagrams have the ids of those
    /// that are hidden.
    static func undeclaredID(of key: ForeignKeyConstraint) -> String {
        let child = [DiagramNodeID(key.source).rawValue] + key.pairs.map(\.column.spelledOut)
        let parent = [DiagramNodeID(key.target).rawValue] + key.pairs.map { ($0.referencedColumn ?? "").spelledOut }
        return (["likely"] + child + parent).joined(separator: DiagramNodeID.separator)
    }

    /// The same for one key whichever read returned it. A key's name is
    /// unique within its table on every engine that reports one.
    public static func id(of key: ForeignKeyConstraint) -> String {
        DiagramNodeID(key.source).rawValue + DiagramNodeID.separator + (key.name?.spelledOut ?? "#\(key.ordinal)")
    }
}

/// What the drawing and the text formats both need to know of a model.
extension [DiagramTable] {
    /// The schema is part of a name only then.
    var haveSeveralSchemas: Bool { Set(map { $0.ref.database?.spelledOut }).count > 1 }
}

extension DiagramModel {
    /// The columns, spelled out, that lines meet and that are not marked as
    /// foreign keys, by their table.
    var referencedColumns: [DiagramNodeID: Set<String>] {
        var columns: [DiagramNodeID: Set<String>] = [:]
        for key in lines {
            columns[key.parent, default: []].formUnion(key.constraint.pairs.compactMap { $0.referencedColumn?.spelledOut })
        }
        for key in guesses { columns[key.child, default: []].formUnion(key.constraint.pairs.map(\.column.spelledOut)) }
        return columns
    }
}

extension DiagramColumn {
    /// - Parameter referenced: From `referencedColumns`.
    func isInKey(referenced: Set<String>) -> Bool {
        isPrimaryKey || isForeignKey || referenced.contains(name.spelledOut)
    }
}

/// How many columns a card lists.
public enum DiagramDetail: String, Sendable, Codable {
    /// The table's name only.
    case names
    /// The columns that take part in a key.
    case keys
    case all
}
