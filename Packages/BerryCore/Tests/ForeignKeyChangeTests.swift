import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import Testing

@testable import BerryCore

/// Changes and removals of an existing foreign key, on the engines that can
/// drop one. SQLite and libSQL are in `DesignEditDiffTests`.
@Suite("Change of a foreign key")
struct ForeignKeyChangeTests {
    private static let engines: [DriverID] = [.postgres, .mysql, .sqlserver]
    private static let table = TableRef(database: "s", name: "orders")

    private static func key(_ name: String?, _ pairs: [(String, String)], to parent: String = "customers") -> ForeignKeyConstraint {
        ForeignKeyConstraint(
            source: table, target: TableRef(database: "s", name: parent), name: name, ordinal: 0,
            pairs: pairs.map { .init(column: $0.0, referencedColumn: $0.1) }, onDelete: .cascade, onUpdate: .noAction,
            isEnforced: true, isValidated: true
        )
    }

    private func design(_ keys: [ForeignKeyConstraint]) -> TableDesign {
        TableDesign(
            name: Self.table.name, database: Self.table.database,
            columns: ["id", "tenant", "customer", "payer"].map { ColumnDesign(name: $0, type: "int") },
            foreignKeys: keys.map { ForeignKeyDesign($0) }
        )
    }

    private var pairOfKeys: TableDesign {
        design([
            Self.key("fk_customer", [("tenant", "tenant_id"), ("customer", "id")]),
            Self.key("fk_payer", [("tenant", "tenant_id"), ("payer", "id")]),
        ])
    }

    private func statements(_ driver: DriverID, _ original: TableDesign, _ edit: (inout TableDesign) -> Void) throws -> [PlannedStatement] {
        var edited = original
        edit(&edited)
        let plan = DesignEditDiff.plan(original: original, edited: edited, driver: driver)
        #expect(plan.blocked.isEmpty)
        return try #require(driver.schemaChangeEmitter).statements(for: plan, dialect: driver.testDialect)
    }

    private func reasons(_ original: TableDesign, _ edit: (inout TableDesign) -> Void) -> [BlockedEdit.Reason] {
        var edited = original
        edit(&edited)
        return DesignEditDiff.plan(original: original, edited: edited, driver: .postgres).blocked.map(\.reason)
    }

    /// The other key between the same two tables is not touched.
    @Test(arguments: engines)
    func aChangedKeyIsAddedAgainUnderItsName(driver: DriverID) throws {
        let writer = driver.testDialect
        func quoted(_ names: String...) -> String { names.map(writer.quoteIdentifier).joined(separator: ", ") }
        let alter = "ALTER TABLE \(writer.qualifiedName(of: Self.table)) "
        let drop = driver == .mysql ? "DROP FOREIGN KEY" : "DROP CONSTRAINT"
        let parent = driver == .mysql ? quoted("customers") : writer.qualifiedName(of: TableRef(database: "s", name: "customers"))
        let definition = "ADD CONSTRAINT \(quoted("fk_customer")) FOREIGN KEY (\(quoted("tenant", "customer")))"
            + " REFERENCES \(parent) (\(quoted("tenant_id", "id")))"

        let planned = try statements(driver, pairOfKeys) { $0.foreignKeys[0].onDelete = .noAction }

        #expect(planned.map(\.sql) == [alter + "\(drop) \(quoted("fk_customer"))", alter + definition])
        // The others undo the first statement with the second.
        let risks: Set<ChangeRisk> = driver == .mysql ? [.foreignKeyGap, .nonTransactional] : []
        #expect(planned.first?.risks == risks)
    }

    @Test(arguments: engines)
    func aRemovedKeyIsOneStatement(driver: DriverID) throws {
        let planned = try statements(driver, pairOfKeys) { $0.foreignKeys.remove(at: 0) }
        #expect(planned.count == 1)
        #expect(planned.first?.sql.contains(driver.testDialect.quoteIdentifier("fk_customer")) == true)
        #expect(planned.first?.risks == [])
    }

    /// Everything that is not a key that comes back stays in one ALTER TABLE.
    @Test func mysqlDoesTheRestInTheSecondStatement() throws {
        let planned = try statements(.mysql, pairOfKeys) { design in
            design.columns.remove(at: 3)
            design.columns[2].name = "client"
            design.foreignKeys.remove(at: 1)
            design.foreignKeys[0].onDelete = .restrict
        }
        #expect(planned.map(\.sql) == [
            "ALTER TABLE `s`.`orders` DROP FOREIGN KEY `fk_customer`",
            """
            ALTER TABLE `s`.`orders`
              DROP FOREIGN KEY `fk_payer`,
              DROP COLUMN `payer`,
              RENAME COLUMN `customer` TO `client`,
              ADD CONSTRAINT `fk_customer` FOREIGN KEY (`tenant`, `client`) REFERENCES `customers` (`tenant_id`, `id`) ON DELETE RESTRICT
            """,
        ])
    }

    @Test func pairsKeepTheirOrder() throws {
        let sql = try statements(.postgres, pairOfKeys) { design in
            design.foreignKeys[0].pairs = [
                .init(column: "customer", referencedColumn: "id"), .init(column: "tenant", referencedColumn: "tenant_id"),
            ]
            design.foreignKeys.append(ForeignKeyDesign(column: "tenant", referencedTable: "tenants", referencedColumn: "id"))
            design.foreignKeys[2].pairs.append(.init(column: "id", referencedColumn: "no"))
        }.map(\.sql)
        #expect(sql.count == 3)
        #expect(sql[1].contains(#"FOREIGN KEY ("customer", "tenant") REFERENCES "s"."customers" ("id", "tenant_id")"#))
        #expect(sql[2].contains(#"ADD FOREIGN KEY ("tenant", "id") REFERENCES "s"."tenants" ("id", "no")"#))
    }

    @Test func aRenamedColumnLeavesTheKeyAlone() throws {
        let sql = try statements(.postgres, pairOfKeys) { $0.columns[1].name = "tenant_id" }.map(\.sql)
        #expect(sql == [#"ALTER TABLE "s"."orders" RENAME COLUMN "tenant" TO "tenant_id""#])
    }

    /// Added again, a key that was not checked or not enforced would be both.
    @Test func aKeyThatBecameNotValidIsAChangedTable() {
        var loosened = pairOfKeys
        loosened.foreignKeys[0].obstacle = "NOT VALID"
        #expect(!pairOfKeys.hasSameDefinition(as: loosened))
    }

    @Test func matchAndDeferralAreKept() throws {
        let key = ForeignKeyConstraint(
            source: Self.table, target: TableRef(database: "s", name: "customers"), name: "k", ordinal: 0,
            pairs: [.init(column: "tenant", referencedColumn: "id")], onDelete: .noAction, onUpdate: .noAction, isEnforced: true,
            isValidated: true, match: "MATCH FULL", attributes: "DEFERRABLE INITIALLY DEFERRED"
        )
        let sql = try statements(.postgres, design([key])) { $0.foreignKeys[0].onDelete = .cascade }.map(\.sql)
        #expect(sql.last?.hasSuffix(#"("id") MATCH FULL ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED"#) == true)
    }

    /// The statement that brings a dropped key back runs after the renames
    /// that were applied before the failure.
    @Test func aDroppedKeyFollowsRenames() {
        let key = ForeignKeySpec(constraintName: "k", column: "a", referencedTable: "orders", referencedColumn: "b")
        var renamed = SchemaChange.addForeignKey(Self.table, key)
        let statements: [SchemaChange] = [
            .renameColumn(Self.table, from: "a", to: "c"),
            .alterColumn(Self.table, from: ColumnSpec(name: "b", type: "int"), to: ColumnSpec(name: "d", type: "int")),
            .renameColumn(TableRef(database: "s", name: "other"), from: "c", to: "x"),
        ]
        for change in statements { renamed = renamed.renamed(by: [change]) }
        #expect(renamed == .addForeignKey(Self.table, ForeignKeySpec(
            constraintName: "k", column: "c", referencedTable: "orders", referencedColumn: "d"
        )))
    }

    // MARK: Refusals

    @Test func aColumnOfAKeyCannotGoAlone() throws {
        #expect(reasons(pairOfKeys) { $0.columns.remove(at: 1) } == [.usesRemovedColumn("tenant"), .usesRemovedColumn("tenant")])
        let sql = try statements(.postgres, pairOfKeys) { design in
            design.columns.remove(at: 1)
            design.foreignKeys = []
        }.map(\.sql)
        #expect(sql == [
            #"ALTER TABLE "s"."orders" DROP CONSTRAINT "fk_customer""#, #"ALTER TABLE "s"."orders" DROP CONSTRAINT "fk_payer""#,
            #"ALTER TABLE "s"."orders" DROP COLUMN "tenant""#,
        ])
    }

    @Test func aKeyThatWasNotReadWholeIsBlocked() {
        func key(name: String? = "k", target: TableRef = TableRef(name: "p"), onUpdate: ForeignKeyAction? = .noAction) -> TableDesign {
            design([ForeignKeyConstraint(
                source: Self.table, target: target, name: name, ordinal: 0, pairs: [.init(column: "tenant", referencedColumn: "id")],
                onDelete: .cascade, onUpdate: onUpdate, isEnforced: true, isValidated: true
            )])
        }
        for original in [key(name: nil), key(target: ForeignKeyConstraint.unknownTarget), key(onUpdate: nil)] {
            #expect(reasons(original) { $0.foreignKeys[0].onDelete = .noAction } == [.foreignKeyUnread])
            #expect(reasons(original) { $0.foreignKeys = [] } == [.foreignKeyUnread])
            #expect(reasons(original) { $0.columns[0].name = "no" } == [])
        }
    }

    /// The statements that replace a key do not repeat its comment.
    @Test func aKeyWithACommentIsNotReplaced() {
        func key(_ properties: [String]?) -> TableDesign {
            var design = pairOfKeys
            design.foreignKeys = [ForeignKeyDesign(Self.key("k", [("tenant", "id")]), properties: properties)]
            return design
        }
        let expected: [([String]?, BlockedEdit.Reason)] = [(["COMMENT"], .foreignKeyHas("COMMENT")), (nil, .foreignKeyUnread)]
        for (properties, reason) in expected {
            #expect(reasons(key(properties)) { $0.foreignKeys[0].onDelete = .noAction } == [reason])
            #expect(reasons(key(properties)) { $0.foreignKeys = [] } == [])
        }
        #expect(!key(["COMMENT"]).hasSameDefinition(as: key([])))
    }

    /// Each can be removed, and none can be added again as it was.
    @Test func whatNoStatementGivesBackIsBlocked() {
        func key(
            columns: [String]? = nil, isEnforced: Bool? = true, isValidated: Bool? = true, matchesPeriod: Bool = false
        ) -> TableDesign {
            design([ForeignKeyConstraint(
                source: Self.table, target: TableRef(name: "p"), name: "k", ordinal: 0,
                pairs: [.init(column: "tenant", referencedColumn: "id")], onDelete: .setNull, onDeleteColumns: columns,
                onUpdate: .noAction, isEnforced: isEnforced, isValidated: isValidated, matchesPeriod: matchesPeriod
            )])
        }
        let keys: [(TableDesign, String)] = [
            (key(columns: ["tenant"]), "ON DELETE SET NULL (tenant)"), (key(isEnforced: false, isValidated: false), "NOT ENFORCED"),
            (key(isValidated: false), "NOT VALID"), (key(matchesPeriod: true), "PERIOD"),
        ]
        for (original, attribute) in keys {
            #expect(reasons(original) { $0.foreignKeys[0].onUpdate = .cascade } == [.foreignKeyHas(attribute)])
            #expect(reasons(original) { $0.foreignKeys = [] } == [])
        }
        // MySQL and MariaDB never say whether the rows were checked.
        #expect(reasons(key(isValidated: nil)) { $0.foreignKeys[0].onUpdate = .cascade } == [])
    }

    @Test func aHalfFilledPairIsBlocked() {
        #expect(reasons(pairOfKeys) { $0.foreignKeys[0].pairs.append(.init(column: "payer")) } == [.incomplete])
    }

    /// One ALTER TABLE of MySQL can swap two names.
    @Test func aKeyIsBroughtBackByTheNamesAfterASwap() {
        let key = ForeignKeySpec(constraintName: "k", column: "a", referencedTable: "p", referencedColumn: "id")
        let swap = [SchemaChange.renameColumn(Self.table, from: "a", to: "b"), .renameColumn(Self.table, from: "b", to: "a")]
        guard case .addForeignKey(_, let after) = SchemaChange.addForeignKey(Self.table, key).renamed(by: swap) else {
            Issue.record("no key")
            return
        }
        #expect(after.pairs == [.init(column: "b", referencedColumn: "id")])
    }
}
