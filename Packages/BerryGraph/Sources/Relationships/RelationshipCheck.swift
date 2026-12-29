import BerryCore
import BerryDriverKit
import BerryStore

/// What the rows of a table say about columns that refer, or seem to refer, to
/// a key of another one.
///
/// It counts and concludes nothing: values can have a match by chance, most of
/// all when they are few or small. Whether the columns belong together is for a
/// person to say. No value of a row is in it.
public struct RelationshipCheck: Sendable, Equatable {
    /// The length of a text that the key has no room for.
    public struct LongText: Sendable, Equatable {
        /// The number of characters of the longest one.
        public let longest: Int64
        public let limit: Int

        public init(longest: Int64, limit: Int) {
            self.longest = longest
            self.limit = limit
        }
    }

    /// What the database keeps to such a relationship.
    public enum Declaration: Sendable, Equatable {
        case notDeclared
        case enforced
        case notEnforced
        /// Enforced for what is written now, and rows can be there that nobody
        /// checked.
        case notChecked
        /// Declared, and the catalog does not say more, as on SQLite.
        case declared
    }

    /// What the two tables were like: the names and types of their columns, and
    /// their primary keys. It tells later whether one of them has changed.
    public struct Marks: Sendable, Equatable {
        /// Nil where the schema does not have all of that.
        let own: String?, target: String?

        /// As the store has them. The marks have no blank.
        var text: String { [own ?? "", target ?? ""].joined(separator: " ") }

        init(own: String?, target: String?) { (self.own, self.target) = (own, target) }

        /// Nil for a text in another form.
        init?(_ text: String) {
            let parts = text.split(separator: " ", omittingEmptySubsequences: false).map { $0.isEmpty ? nil : String($0) }
            guard parts.count == 2 else { return nil }
            self.init(own: parts[0], target: parts[1])
        }

        /// Nil without a change, and where nobody can tell.
        public func change(since earlier: Marks?) -> Change? {
            func isOther(_ mark: String?, _ before: String?) -> Bool { mark != nil && before != nil && mark != before }
            guard let earlier else { return nil }
            if isOther(own, earlier.own) { return .table }
            return isOther(target, earlier.target) ? .target : nil
        }
    }

    public enum Change: Sendable, Equatable {
        /// The table whose rows were read, whether or not the other one too.
        case table
        /// Only the one that it refers to.
        case target
    }

    /// More different values than this are not counted.
    static let fewValues = 20

    public let key: ForeignKeyConstraint
    /// Those that were read.
    public let rows: Int64?
    /// Of these, the ones without a value in the columns. They refer to
    /// nothing. Of several columns one is enough, as for a foreign key unless
    /// it says otherwise (`MATCH SIMPLE`,
    /// https://www.postgresql.org/docs/18/sql-createtable.html). One with
    /// `MATCH FULL` refuses a row that lacks only some of them. The rules of a
    /// table do not have that, so such a row is counted here for it too.
    public let empty: Int64?
    /// What `empty` is between where several columns lack a value: the same
    /// rows can lack them, or others. Nil where `empty` says it, and where
    /// nothing is known.
    public let emptyRange: ClosedRange<Int64>?
    /// Of these, the ones with a value that no row of the other table has.
    public let withoutParent: Int64?
    /// Of one column of whole numbers, where the rows that were read have few.
    public let differentValues: Int?
    public let longText: LongText?
    /// Nil when it was not read which keys there are, or where one of them
    /// leads.
    public let declaration: Declaration?
    /// Of `withoutParent`. The other numbers come from the same rows.
    public let evidence: Evidence
    /// Of the time when the rows were read. Nil when it is not known.
    public internal(set) var marks: Marks?

    public init(
        key: ForeignKeyConstraint, rows: Int64? = nil, empty: Int64? = nil, emptyRange: ClosedRange<Int64>? = nil,
        withoutParent: Int64? = nil, differentValues: Int? = nil, longText: LongText? = nil, declaration: Declaration? = nil, evidence: Evidence,
        marks: Marks? = nil
    ) {
        self.key = key
        self.rows = rows
        self.empty = empty
        self.emptyRange = emptyRange
        self.withoutParent = withoutParent
        self.differentValues = differentValues
        self.longText = longText
        self.declaration = declaration
        self.evidence = evidence
        self.marks = marks
    }

    /// What to read of the rows. Nil when the other side is a view, or no key
    /// that finds one row at most: a row could then have several matches.
    public static func reading(of key: ForeignKeyConstraint, in snapshot: SchemaSnapshot) -> TableReading? {
        reading(of: key, in: AnnotatedSchema(snapshot))
    }

    /// Looks at the two tables alone, so one `schema` serves many keys.
    static func reading(of key: ForeignKeyConstraint, in schema: AnnotatedSchema) -> TableReading? {
        guard let ends = Ends(of: key, in: schema) else { return nil }
        var measures = [ReadingMeasure.rows] + ends.key.columns.map(ReadingMeasure.filled) + [.withoutParent(ends.key)]
        if let column = ends.wholeNumber { measures.append(.values(column, atMost: fewValues)) }
        measures += ends.limits.map { .longest($0.column) }
        return TableReading(table: ends.table, measures: measures)
    }

    /// Nil when one of the two tables is not there.
    static func marks(of key: ForeignKeyConstraint, in snapshot: SchemaSnapshot) -> Marks? {
        let schema = AnnotatedSchema(snapshot)
        guard key.isTargetKnown, let own = schema.tableOrView(key.source), let target = schema.tableOrView(key.target) else { return nil }
        return Marks(own: Measurements.mark(of: own), target: Measurements.mark(of: target))
    }

    /// - Parameter result: of `reading(of:in:)`, so far or in the end. The
    ///   tables of `snapshot` can be others by now.
    public init(_ key: ForeignKeyConstraint, _ result: ReadingResult, in snapshot: SchemaSnapshot) {
        self.key = key
        let ends = Ends(of: key, in: AnnotatedSchema(snapshot))
        let found = result.numbers.first { $0.measure.parentKey != nil }, compared = found?.measure.parentKey
        let rows = result.number(.rows)?.value
        self.rows = rows
        let range = rows.flatMap { rows in Self.emptyRows(rows, filled: compared?.columns.map { result.number(.filled($0))?.value } ?? []) }
        let isKnown = range.map { $0.lowerBound == $0.upperBound } == true
        empty = isKnown ? range?.lowerBound : nil
        emptyRange = isKnown ? nil : range
        withoutParent = found?.value
        evidence = found?.evidence ?? Evidence(count: .notCounted)
        differentValues = ends?.wholeNumber.flatMap { result.values[$0] }.flatMap { values in
            guard values.isComplete else { return nil }
            let count = values.counts.count(where: { !$0.value.isNull })
            return count <= Self.fewValues ? count : nil
        }
        longText = (ends?.limits ?? []).compactMap { column, limit -> LongText? in
            guard let longest = result.number(.longest(column))?.value, longest > limit else { return nil }
            return LongText(longest: longest, limit: limit)
        }.first
        declaration = ends?.declaration
        marks = Self.marks(of: key, in: snapshot)
    }

    /// How many of `rows` lack a value in one column at least. As many as the
    /// emptiest column has, and at most those of all columns together.
    private static func emptyRows(_ rows: Int64, filled: [Int64?]) -> ClosedRange<Int64>? {
        // A column without any value says it alone.
        if filled.contains(0) { return rows...rows }
        let empty = filled.compactMap { $0.map { max(0, rows - $0) } }
        guard empty.count == filled.count, let most = empty.max() else { return nil }
        return most...max(most, min(rows, empty.reduce(0, +)))
    }

    /// The two sides as the catalog spells them.
    private struct Ends {
        let table: TableRef
        let key: ParentKey
        /// The only column, when it holds whole numbers.
        let wholeNumber: String?
        /// The columns of text and the characters that their side of the key
        /// takes. SQLite takes any number of them
        /// (https://www.sqlite.org/datatype3.html#affinity_name_examples).
        /// SQL Server fills `char` up with blanks, which it leaves out when it
        /// compares, so there the length says nothing
        /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/string-comparison-assignment).
        let limits: [(column: String, limit: Int)]
        let declaration: Declaration?

        init?(of key: ForeignKeyConstraint, in schema: AnnotatedSchema) {
            let snapshot = schema.snapshot, names = NameRule(snapshot)
            func object(_ table: TableRef, _ kind: SchemaObjectKind) -> CatalogChecker.Table? {
                schema.object(SchemaObjectKey(database: table.database, name: table.name, kind: kind.rawValue)).map(CatalogChecker.Table.init)
            }
            func columns(_ wanted: [String], of table: CatalogChecker.Table) -> [ReadingEnd]? {
                let found = wanted.compactMap { name in table.columns.first { names.isSame(.column($0.name), .column(name)) } }
                return found.count == wanted.count ? found.map { ReadingEnd($0, driver: snapshot.engine.driver) } : nil
            }
            // A key with a period is matched by range.
            guard key.isTargetKnown, !key.matchesPeriod, !key.pairs.isEmpty,
                  let child = object(key.source, .table) ?? object(key.source, .view), let parent = object(key.target, .table),
                  let own = columns(key.pairs.map(\.column), of: child),
                  let referenced = columns(key.pairs.map { $0.referencedColumn ?? "" }, of: parent) else { return nil }
            let unique = parent.knows(["indexes"]) ? parent.rules.uniqueKeys(of: parent.columns, on: snapshot.engine).map(\.columns) : []
            let wanted = Set(referenced.map(\.name.spelledOut))
            guard ([parent.columns.filter(\.primaryKey).map(\.name)] + unique).contains(where: { Set($0.map(\.spelledOut)) == wanted }) else {
                return nil
            }
            table = child.ref
            self.key = ParentKey(columns: own.map(\.name), parent: parent.ref, key: referenced.map(\.name))
            wholeNumber = own.count == 1 && own[0].column.isWholeNumber ? own[0].name : nil
            limits = snapshot.engine == .sqlite ? [] : zip(own, referenced).compactMap { own, key -> (column: String, limit: Int)? in
                let isFilledUp = snapshot.engine == .sqlserver && ["char", "nchar"].contains(ReadValueExactness.typeName(own.type))
                guard !isFilledUp, own.column.isText, key.column.isText, let limit = ReadValueExactness.typeNumbers(key.type).first else { return nil }
                // Its own type keeps longer ones out.
                if let longest = ReadValueExactness.typeNumbers(own.type).first, longest <= limit { return nil }
                return (own.name, limit)
            }
            declaration = Self.declaration(of: self.key, in: child, names)
        }

        private static func declaration(of key: ParentKey, in table: CatalogChecker.Table, _ names: NameRule) -> Declaration? {
            func folded(_ columns: [String]) -> [String] { columns.map { names.folded(.column($0)) } }
            let pairs = Set(zip(folded(key.columns), folded(key.key)).map { [$0, $1] })
            let declared = table.rules.foreignKeys.first { rule in
                rule.columns.count == rule.referencedColumns.count
                    && names.isSame(.object(rule.referencedTable), .object(key.parent.name))
                    && names.isSame(.object(rule.referencedSchema), .object(key.parent.database))
                    && Set(zip(folded(rule.columns), folded(rule.referencedColumns)).map { [$0, $1] }) == pairs
            }
            guard let declared else {
                // Such a key can be the one that is looked for.
                let isHidden = table.rules.foreignKeys.contains { rule in
                    rule.referencedTable == nil && Set(folded(rule.columns)) == Set(folded(key.columns))
                }
                return table.knows(["foreign_keys"]) && !isHidden ? .notDeclared : nil
            }
            return declared.declaration
        }
    }

    private struct ReadingEnd {
        let name: String
        let type: String
        let column: ReadingColumn

        init(_ column: SchemaDefinition.Column, driver: DriverID) {
            (name, type) = (column.name, column.type)
            self.column = ReadingColumn(column.asRead, driver: driver)
        }
    }
}

extension TableRules.ForeignKey {
    /// What the server says of it.
    var declaration: RelationshipCheck.Declaration {
        if isEnforced == false { return .notEnforced }
        if isValidated == false { return .notChecked }
        return isEnforced == true && isValidated == true ? .enforced : .declared
    }
}

extension SchemaDefinition.Column {
    /// Without the default, which says nothing about the values.
    var asRead: ColumnInfo {
        ColumnInfo(name: name, declaredType: type, isNullable: nullable, defaultValue: nil, isPrimaryKey: primaryKey)
    }
}

extension SchemaSnapshot {
    /// Whether an index finds the rows with a value of the columns of `key` in
    /// its own table. Nil when it was not read which indexes there are, and for
    /// a view. It goes through the names of all tables, so it is for one line
    /// of a diagram and not for each.
    func hasIndex(for key: ForeignKeyConstraint) -> Bool? {
        let name = SchemaObjectKey(database: key.source.database, name: key.source.name, kind: SchemaObjectKind.table.rawValue)
        guard let table = AnnotatedSchema(self).object(name).map(CatalogChecker.Table.init), table.knows(["indexes", "constraints"]) else {
            return nil
        }
        return IndexAdvisor.isIndexed(key.pairs.map(\.column), by: table.rules)
    }
}
