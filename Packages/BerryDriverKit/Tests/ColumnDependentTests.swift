import Testing

@testable import BerryDriverKit

/// What uses a column, found in the rules of its table.
@Suite("Dependents of a column")
struct ColumnDependentTests {
    private func dependents(_ rules: TableRules, of column: String) -> [ColumnDependent] {
        rules.dependents(of: ["id", "email", "code", "deleted_at", "Total"]).filter { $0.column == column }
    }

    @Test func aFilterAndAnExpressionUseTheirColumns() {
        var active = TableRules.Index(name: "one_active", method: "BTREE", isUnique: true, parts: [.init("email")])
        active.filter = "`deleted_at` is null"
        let folded = TableRules.Index(name: "folded", method: nil, isUnique: false, parts: [.init("lower([code])", isExpression: true)])
        let rules = TableRules(indexes: [active, folded])
        #expect(dependents(rules, of: "deleted_at")
            == [ColumnDependent(column: "deleted_at", kind: .uniqueIndex, name: "one_active", isCertain: false)])
        #expect(dependents(rules, of: "code")
            == [ColumnDependent(column: "code", kind: .index, name: "folded", isCertain: false)])
        // A column of the index itself is in the design.
        #expect(dependents(rules, of: "email").isEmpty)
        #expect(dependents(rules, of: "id").isEmpty)
    }

    @Test func namesAreComparedWithoutCaseAndNotInsideATextOrAnotherName() {
        let rules = TableRules(constraints: [
            .init(name: "c", kind: .check, definition: "total > 0 AND note <> 'code' AND \"email_2\" <> ''"),
        ])
        #expect(dependents(rules, of: "Total").map(\.name) == ["c"])
        #expect(dependents(rules, of: "code").isEmpty && dependents(rules, of: "email").isEmpty)
    }

    /// The text of a check on MySQL, with an odd number of quotes for an
    /// engine that doubles them.
    @Test func aQuoteBehindABackslashHidesNoName() {
        let rules = TableRules(constraints: [
            .init(name: "c", kind: .check, definition: #"((`email` <> _utf8mb4'it\'s') and (`code` > 0))"#),
        ])
        #expect(dependents(rules, of: "email").count == 1 && dependents(rules, of: "code").count == 1)
        #expect(dependents(rules, of: "id").isEmpty)
    }

    /// The check of one column on SQLite goes with it, and can use others.
    @Test func aCheckWithItsColumnsGoesWithThem() {
        let rules = TableRules(constraints: [
            .init(name: nil, kind: .check, columns: ["code"], definition: "CHECK (code > id)"),
        ])
        #expect(dependents(rules, of: "code")
            == [ColumnDependent(
                column: "code", kind: .constraint, name: "CHECK (code > id)", outcome: .removed, columns: ["id", "code"], owners: ["code"]
            )])
        #expect(dependents(rules, of: "id")
            == [ColumnDependent(
                column: "id", kind: .constraint, name: "CHECK (code > id)", isCertain: false, columns: ["id", "code"], owners: ["code"]
            )])
    }

    /// MySQL and MariaDB quote every name, and `code` is a word of the
    /// expression here.
    @Test func aBareWordIsNoColumnWhereNamesAreQuoted() {
        let rules = TableRules(constraints: [.init(name: "c", kind: .check, definition: "(cast(`email` as code) > `id`)")])
        #expect(rules.dependents(of: ["id", "email", "code"], quotesNames: true).map(\.column) == ["id", "email"])
        #expect(rules.dependents(of: ["id", "email", "code"], quotesNames: true).first?.columns == ["id", "email"])
        #expect(rules.dependents(of: ["id", "email", "code"]).map(\.column) == ["id", "email", "code"])
    }

    @Test func aGeneratedColumnUsesOthers() {
        var twice = TableRules.Column(name: "code")
        twice.generation = .stored
        twice.expression = "(id * 2)"
        #expect(dependents(TableRules(columns: [twice]), of: "id").map(\.kind) == [.generatedColumn])
        #expect(dependents(TableRules(columns: [twice]), of: "email").isEmpty)
    }

    /// A definition that was not given may use any column.
    @Test func whatWasNotReadMayUseEverything() {
        var hidden = TableRules.Constraint(name: "hidden", kind: .check)
        hidden.unknown = ["definition"]
        var filtered = TableRules.Index(name: "i", method: nil, isUnique: false, parts: [.init("email")])
        filtered.unknown = ["filter"]
        var computed = TableRules.Column(name: "code")
        computed.generation = .virtual
        computed.unknown = ["expression"]
        let rules = TableRules(columns: [computed], constraints: [hidden], indexes: [filtered])
        #expect(dependents(rules, of: "id").map(\.name) == ["i", "hidden", "code"])
        #expect(dependents(rules, of: "id").allSatisfy { !$0.isCertain })
        #expect(dependents(rules, of: "code").map(\.name) == ["i", "hidden"])
    }
}
