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

    init(_ key: ForeignKeyConstraint, in snapshot: SchemaSnapshot) {
        tables = snapshot.only([key.source, key.target])
        self.key = key
        reading = RelationshipCheck.reading(of: key, in: tables)
        hasIndex = tables.hasIndex(for: key)
        marks = RelationshipCheck.marks(of: key, in: tables)
    }

    /// Of one that no foreign key declares.
    public init(_ subject: RelationshipSubject, in snapshot: SchemaSnapshot) { self.init(subject.key, in: snapshot) }

    /// Of the foreign key at `place`, as after a finding about a key that is
    /// off. Nil for any other constraint, and for one that is not there.
    public init?(ofKeyAt place: SchemaAnnotation.Place, in snapshot: SchemaSnapshot) {
        let owner = place.owner, own = snapshot.only([TableRef(database: owner.database, name: owner.name)])
        let keys = GraphReader.StoredDiagram(of: own).model.relationships.map(\.constraint)
        guard let key = keys.first(where: { .constraint($0.name, columns: $0.pairs.map(\.column), of: owner) == place }), key.isTargetKnown else {
            return nil
        }
        self.init(key, in: snapshot)
    }

    /// - Parameter result: of `reading`, so far or in the end.
    public func check(_ result: ReadingResult) -> RelationshipCheck { RelationshipCheck(key, result, in: tables) }

    /// The key whose values are looked for, as the catalog spells it.
    var parentKey: ParentKey? { reading?.measures.lazy.compactMap(\.parentKey).first }

    /// What its numbers are of: the columns and their target, as the catalog
    /// spells them. Nil when the target is not known.
    public var subject: RelationshipSubject? {
        guard let reading, let parentKey else { return RelationshipSubject(key) }
        return RelationshipSubject(parentKey, of: reading.table)
    }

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

extension ReadingMeasure {
    /// Nil for a measure of the table alone.
    var parentKey: ParentKey? { if case .withoutParent(let key) = self { key } else { nil } }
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

extension SchemaSnapshot {
    /// These tables and views alone, by the names that it has for them.
    func only(_ tables: [TableRef]) -> SchemaSnapshot {
        let schema = AnnotatedSchema(self)
        let objects = Set(tables).compactMap(schema.tableOrView)
        return SchemaSnapshot(engine: engine, version: version, readAt: readAt, schemas: schemas, objects: objects, facts: facts)
    }
}
