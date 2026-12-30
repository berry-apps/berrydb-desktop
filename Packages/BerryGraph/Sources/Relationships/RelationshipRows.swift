import BerryCore
import BerryDriverKit
import BerryStore

/// What the rows of one relationship can be asked, and what they said. It
/// holds the two tables and not the whole schema, so a screen can keep it.
public struct RelationshipRows: Sendable {
    public let key: ForeignKeyConstraint
    /// Nil where rows cannot tell, see `RelationshipCheck.reading`.
    public let reading: TableReading?
    /// As `SchemaSnapshot.hasIndex(for:)`.
    public let hasIndex: Bool?
    /// What the two tables are like. Nil when one of them is not there.
    public let marks: RelationshipCheck.Marks?
    private let tables: SchemaSnapshot

    /// - Parameter schema: made once for many relationships, since that goes
    ///   through all its tables.
    init(_ key: ForeignKeyConstraint, in schema: AnnotatedSchema) {
        tables = schema.only([key.source, key.target])
        self.key = key
        reading = RelationshipCheck.reading(of: key, in: tables)
        hasIndex = tables.hasIndex(for: key)
        marks = RelationshipCheck.marks(of: key, in: tables)
    }

    /// Of one that no foreign key declares.
    public init(_ subject: RelationshipSubject, in snapshot: SchemaSnapshot) { self.init(subject.key, in: AnnotatedSchema(snapshot)) }

    /// Of the foreign key at `place`, as after a finding about a key that is
    /// off. Nil for any other constraint, for one that is not there, and where
    /// several keys without a name stand there that do not refer to the same.
    public init?(ofKeyAt place: SchemaAnnotation.Place, in snapshot: SchemaSnapshot) {
        let schema = AnnotatedSchema(snapshot), owner = place.owner
        let own = schema.only([TableRef(database: owner.database, name: owner.name)])
        let keys = GraphReader.StoredDiagram(of: own).model.relationships.map(\.constraint)
        let here = keys.filter { .constraint($0.name, columns: $0.pairs.map(\.column), of: owner) == place }
        guard let key = here.first, key.isTargetKnown, here.allSatisfy({ $0.target == key.target && $0.pairs == key.pairs }) else { return nil }
        self.init(key, in: schema)
    }

    /// - Parameter result: of `reading`, so far or in the end.
    public func check(_ result: ReadingResult) -> RelationshipCheck { RelationshipCheck(key, result, in: tables) }

    /// The key whose values are looked for, as the catalog spells it.
    var parentKey: ParentKey? { reading?.parentKey }

    /// What its numbers are of: the columns and their target, as the catalog
    /// spells them. Nil when the target is not known.
    public var subject: RelationshipSubject? { reading?.subject ?? RelationshipSubject(key) }

    /// Selects the rows that have a value without a match in the other table.
    /// Nil where they cannot be compared by equality.
    public func rowsWithoutParent(in dialect: any SQLDialect) -> String? {
        guard let reading, let key = parentKey else { return nil }
        let quoted = { (name: String) in dialect.quoteIdentifier(name) }
        let filled = key.columns.map { "c.\(quoted($0)) IS NOT NULL" }
        let same = zip(key.key, key.columns).map { "p.\(quoted($0)) = c.\(quoted($1))" }
        return """
            SELECT c.*
            FROM \(dialect.qualifiedName(of: reading.table)) AS c
            WHERE \(filled.joined(separator: " AND "))
              AND NOT EXISTS (SELECT 1 FROM \(dialect.qualifiedName(of: key.parent)) AS p WHERE \(same.joined(separator: " AND ")));
            """
    }
}

extension SchemaAnnotation.Place {
    /// Whether it is that of a constraint without a name, as SQLite has them
    /// for all its foreign keys. Several can stand there, and only what they
    /// refer to tells them apart.
    package var isOfUnnamedConstraint: Bool { isPart && referringColumns != nil }
}

extension ReadingMeasure {
    /// Nil for a measure of the table alone.
    var parentKey: ParentKey? { if case .withoutParent(let key) = self { key } else { nil } }
}

extension TableReading {
    /// Of the relationship that it checks. Nil where it checks none.
    fileprivate var parentKey: ParentKey? { measures.lazy.compactMap(\.parentKey).first }

    /// In the spelling of the catalog.
    var subject: RelationshipSubject? { parentKey.map { RelationshipSubject($0, of: table) } }
}

extension RelationshipSubject {
    /// Of what a reading of `table` compared.
    init(_ key: ParentKey, of table: TableRef) {
        self.init(
            table: SchemaObjectKey(database: table.database, name: table.name, kind: SchemaObjectKind.table.rawValue), columns: key.columns,
            target: RelationshipTarget(table: key.parent, columns: key.key)
        )
    }
}
