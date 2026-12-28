import BerryCore
import BerryDriverKit
import Testing

@Suite("Rules of a table in words")
struct TableRuleWordsTests {
    private func check(_ definition: String?, isEnforced: Bool? = nil, isValidated: Bool? = nil) -> TableRules.Constraint {
        var check = TableRules.Constraint(name: "c", kind: .check, definition: definition)
        (check.isEnforced, check.isValidated) = (isEnforced, isValidated)
        return check
    }

    @Test func aConstraintWithoutADefinitionIsItsKindAndItsColumns() {
        func words(_ kind: TableRules.Constraint.Kind, _ columns: [String]?) -> String {
            TableRules.Constraint(name: "c", kind: kind, columns: columns).wording
        }
        #expect(words(.primaryKey, ["a", "b"]) == "PRIMARY KEY (a, b)")
        #expect(words(.unique, ["a"]) == "UNIQUE (a)")
        #expect(words(.exclusion, ["a"]) == "EXCLUDE (a)")
        // The account may not see the condition.
        #expect(words(.check, nil) == "CHECK")
    }

    @Test func aDefinitionStaysAsItIsButForTheWordOfACheck() {
        #expect(TableRules.Constraint(name: nil, kind: .unique, definition: "unique (a) ON CONFLICT IGNORE").wording == "unique (a) ON CONFLICT IGNORE")
        #expect(check("check (a > 0)").wording == "check (a > 0)")
        #expect(check("(`a` > 0)").wording == "CHECK (`a` > 0)")
        #expect(check("`a` > 0").wording == "CHECK (`a` > 0)")
        #expect(check("(`a` = 1 or `b` = 1) and (`c` = 1)").wording == "CHECK ((`a` = 1 or `b` = 1) and (`c` = 1))")
        #expect(check("(`a` <> ')' and `b` <> '(')").wording == "CHECK (`a` <> ')' and `b` <> '(')")
        #expect(check(#"(`a` <> 'it\'s')"#).wording == #"CHECK (`a` <> 'it\'s')"#)
        #expect(check(#"([a]<>'\')"#).wording == #"CHECK ([a]<>'\')"#)
    }

    @Test func aStateIsSaidOnce() {
        let notValid = check("CHECK ((a > 0)) NOT VALID", isEnforced: true, isValidated: false)
        #expect(notValid.states == [.notValidated])
        #expect(notValid.wordingWithStates == "CHECK ((a > 0)) NOT VALID")
        #expect(check("CHECK ((a > 0)) NOT ENFORCED", isEnforced: false, isValidated: false).wordingWithStates == "CHECK ((a > 0)) NOT ENFORCED")
        #expect(check("([a]>(0))", isEnforced: false, isValidated: false).wordingWithStates == "CHECK ([a]>(0)) NOT ENFORCED NOT VALID")
        #expect(check("(`a` > 0)", isEnforced: true).wordingWithStates == "CHECK (`a` > 0)")
    }

    @Test func aForeignKeyNamesItsTableAndItsActions() {
        func key(_ target: TableRef, _ column: String?, isValidated: Bool?) -> TableRules.ForeignKey {
            .init(ForeignKeyConstraint(
                source: TableRef(name: "orders"), target: target, ordinal: 0, pairs: [.init(column: "customer_id", referencedColumn: column)],
                onDelete: column == nil ? nil : .cascade, onUpdate: column == nil ? nil : .noAction, isEnforced: true, isValidated: isValidated
            ))
        }
        let known = key(TableRef(database: "shop", name: "customers"), "id", isValidated: false)
        #expect(known.wording == "(customer_id) → shop.customers (id) ON DELETE CASCADE ON UPDATE NO ACTION")
        #expect(known.wordingWithStates == known.wording + " NOT VALID")
        #expect(key(ForeignKeyConstraint.unknownTarget, nil, isValidated: true).wordingWithStates == "(customer_id) → ?")
    }
}
