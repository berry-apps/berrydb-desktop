import BerryDiagram
import BerryDriverKit
import Testing

@Suite("Diagram cardinality")
struct DiagramCardinalityTests {
    private func column(
        _ name: String, _ type: String = "bigint", nullable: Bool = false, primary: Bool = false
    ) -> ColumnInfo {
        ColumnInfo(name: name, declaredType: type, isNullable: nullable, defaultValue: nil, isPrimaryKey: primary)
    }

    private func cardinality(
        of columns: String..., in table: [ColumnInfo], unique: [[String]]? = [], matchesPeriod: Bool = false
    ) -> DiagramCardinality {
        let key = ForeignKeyConstraint(
            source: TableRef(name: "child"), target: TableRef(name: "parent"), ordinal: 0,
            pairs: columns.map { .init(column: $0, referencedColumn: $0) }, isEnforced: true, isValidated: true,
            matchesPeriod: matchesPeriod
        )
        return DiagramCardinality(of: key, columns: table, uniqueKeys: unique?.map { UniqueKey(name: nil, columns: $0) })
    }

    @Test(arguments: [
        (nullable: false, unique: false, expected: DiagramCardinality(parent: .exactlyOne, child: .zeroOrMany)),
        (false, true, DiagramCardinality(parent: .exactlyOne, child: .zeroOrOne)),
        (true, false, DiagramCardinality(parent: .zeroOrOne, child: .zeroOrMany)),
        (true, true, DiagramCardinality(parent: .zeroOrOne, child: .zeroOrOne)),
    ])
    func eachEndFollowsTheKeyColumn(nullable: Bool, unique: Bool, expected: DiagramCardinality) {
        let table = [column("id", primary: true), column("parent_id", nullable: nullable)]
        #expect(cardinality(of: "parent_id", in: table, unique: unique ? [["id"], ["parent_id"]] : [["id"]]) == expected)
    }

    @Test func oneNullableColumnMakesAKeyOfSeveralOptional() {
        let table = [column("a"), column("b", nullable: true)]
        #expect(cardinality(of: "a", "b", in: table).parent == .zeroOrOne)
    }

    /// A key wider than a unique key is unique too; one that has only a part
    /// of a unique key is not.
    @Test func theKeyColumnsHaveToContainAWholeUniqueKey() {
        let table = [column("a"), column("b")]
        #expect(cardinality(of: "a", "b", in: table, unique: [["b"]]).child == .zeroOrOne)
        #expect(cardinality(of: "a", "b", in: table, unique: [["b", "a"]]).child == .zeroOrOne)
        #expect(cardinality(of: "a", in: table, unique: [["a", "b"]]).child == .zeroOrMany)
    }

    @Test func unknownUniquenessAndUnreadColumnsClaimLess() {
        #expect(cardinality(of: "a", in: [column("a")], unique: nil).child == .zeroOrMany)
        #expect(cardinality(of: "a", in: []).parent == .zeroOrOne)
    }

    /// SQLite reports every primary key column without NOT NULL as nullable,
    /// and is right about it unless the column is the row id.
    @Test func onlyAnIntegerPrimaryKeyIsNeverNull() {
        func parentEnd(_ table: [ColumnInfo]) -> DiagramCardinality.ParentEnd {
            cardinality(of: "id", in: table, unique: [["id"]]).parent
        }
        #expect(parentEnd([column("id", "INTEGER", nullable: true, primary: true)]) == .exactlyOne)
        #expect(parentEnd([column("id", "integer", nullable: true, primary: true)]) == .exactlyOne)
        #expect(parentEnd([column("id", "INT", nullable: true, primary: true)]) == .zeroOrOne)
        #expect(parentEnd([column("id", "TEXT", nullable: true, primary: true)]) == .zeroOrOne)
        #expect(parentEnd([column("id", "INTEGER", nullable: true)]) == .zeroOrOne)
        #expect(parentEnd([
            column("id", "INTEGER", nullable: true, primary: true), column("part", "INTEGER", primary: true),
        ]) == .zeroOrOne)
    }

    /// Two rows with one id and periods that follow each other can lie in one
    /// referenced period, although no two rows share id and period.
    @Test func aPeriodDoesNotMakeRowsUnique() {
        let table = [column("id"), column("valid", "daterange")]
        #expect(cardinality(of: "id", "valid", in: table, unique: [["id", "valid"]], matchesPeriod: true).child == .zeroOrMany)
        #expect(cardinality(of: "id", "valid", in: table, unique: [["id"]], matchesPeriod: true).child == .zeroOrOne)
    }
}
