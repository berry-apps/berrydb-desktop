import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Findings from the structure")
struct CatalogChecksTests {
    typealias Engine = SchemaSnapshot.Engine
    private typealias Object = SchemaSnapshot.Object

    private static func run(
        _ engine: Engine, _ objects: [Object], dialect: (any SQLDialect)? = nil
    ) throws -> (found: [Finding], gaps: [FindingGap]) {
        try CatalogChecks.run(on: Compared.snapshot(engine, objects), dialect: dialect)
    }

    /// Of PostgreSQL. An unlabelled first parameter cannot be left out, so it
    /// is no default of the other one.
    private static func run(_ objects: [Object], dialect: (any SQLDialect)? = nil) throws -> (found: [Finding], gaps: [FindingGap]) {
        try run(.postgres, objects, dialect: dialect)
    }

    /// What one check found, as `table` or `table.column`.
    private static func places(_ check: Finding.Check, _ found: [Finding]) -> [String] {
        found.filter { $0.check == check }.map { ([$0.table.name] + [$0.place.column].compactMap { $0 }).joined(separator: ".") }
    }

    private static func gaps(_ check: Finding.Check, _ gaps: [FindingGap]) -> [FindingGap] { gaps.filter { $0.check == check } }

    private static let id = Compared.column("id", key: true)

    private static func customers(_ type: String = "integer") -> Object {
        Compared.table("customers", [Compared.column("id", type, key: true)])
    }

    private static func orders(_ rules: TableRules, _ columns: [Compared.Column] = [Compared.column("customer_id")]) -> Object {
        Compared.table("orders", [id] + columns, rules: rules)
    }

    private static func index(_ name: String, _ column: String, method: String = "btree", isValid: Bool? = nil) -> TableRules.Index {
        var index = TableRules.Index(name: name, method: method, isUnique: false, parts: [.init(column)])
        index.isValid = isValid
        return index
    }

    private static func check(_ name: String, isEnforced: Bool?, isValidated: Bool?) -> TableRules.Constraint {
        var check = TableRules.Constraint(name: name, kind: .check, definition: "(total > 0)")
        check.isEnforced = isEnforced
        check.isValidated = isValidated
        return check
    }

    private static func key(isEnforced: Bool? = true, isValidated: Bool? = true) -> TableRules.ForeignKey {
        var key = Compared.key(to: "customers")
        key.isEnforced = isEnforced
        key.isValidated = isValidated
        return key
    }

    // MARK: Constraints

    @Test(arguments: [Engine.postgres, .sqlserver])
    func disabledConstraintIsNotAlsoUnchecked(engine: Engine) throws {
        let rules = TableRules(
            constraints: [
                Self.check("off", isEnforced: false, isValidated: false), Self.check("unchecked", isEnforced: true, isValidated: false),
                Self.check("fine", isEnforced: true, isValidated: true),
            ],
            foreignKeys: [Self.key(isEnforced: false, isValidated: false)]
        )
        let (found, gaps) = try Self.run(engine, [Self.customers(), Self.orders(rules)])
        #expect(Self.places(.constraintOff, found) == ["orders.off", "orders.orders_customer_fkey"])
        #expect(Self.places(.constraintUnchecked, found) == ["orders.unchecked"])
        #expect(gaps.isEmpty)
    }

    @Test func aConstraintWithAnUnknownStateIsAGap() throws {
        let rules = TableRules(constraints: [Self.check("c", isEnforced: nil, isValidated: nil)])
        let (found, gaps) = try Self.run([Self.orders(rules)])
        #expect(Self.places(.constraintOff, found).isEmpty)
        for check in [Finding.Check.constraintOff, .constraintUnchecked] {
            #expect(Self.gaps(check, gaps) == [FindingGap(check: check, reason: .notGiven, tables: 1)])
        }
        // The engines enforce every primary key, so nothing is missing there.
        let key = TableRules(constraints: [.init(name: "orders_pkey", kind: .primaryKey, columns: ["id"])])
        #expect(try Self.run([Self.orders(key)]).gaps.isEmpty)
    }

    @Test func whatAnEngineDoesNotHaveIsSaidOnce() throws {
        let expected: [(Engine, [Finding.Check])] = [
            (.postgres, []), (.sqlserver, []), (.mysql, [.constraintUnchecked, .indexBroken]),
            (.mariadb, [.constraintOff, .constraintUnchecked, .indexBroken]), (.sqlite, [.constraintOff, .constraintUnchecked, .indexBroken]),
        ]
        for (engine, checks) in expected {
            let gaps = try Self.run(engine, [Self.customers()]).gaps
            #expect(gaps == checks.map { FindingGap(check: $0, reason: .engineHasNone) }, "\(engine)")
        }
    }

    // MARK: Indexes

    @Test func invisibleMySQLIndexIsNotBroken() throws {
        let objects = [Self.orders(TableRules(indexes: [Self.index("i", "customer_id", isValid: false)]))]
        for engine in [Engine.mysql, .mariadb] { #expect(try Self.places(.indexBroken, Self.run(engine, objects).found).isEmpty) }
        for engine in [Engine.postgres, .sqlserver] {
            let found = try Self.run(engine, objects).found
            #expect(Self.places(.indexBroken, found) == ["orders.i"])
        }
    }

    @Test func aDisabledClusteredIndexHoldsTheRows() throws {
        let indexes = [Self.index("rows", "id", method: "CLUSTERED", isValid: false), Self.index("i", "id", method: "NONCLUSTERED", isValid: false)]
        let found = try Self.run(.sqlserver, [Self.orders(TableRules(indexes: indexes))]).found.filter { $0.check == .indexBroken }
        #expect(found.map(\.detail) == [.indexBroken(holdsRows: false), .indexBroken(holdsRows: true)])
    }

    @Test func onlyTheSameIndexGetsAStatement() throws {
        var rules = TableRules(indexes: [
            Self.index("a", "customer_id"), Self.index("b", "customer_id"),
            TableRules.Index(name: "c", method: "btree", isUnique: false, parts: [.init("id")]),
            TableRules.Index(name: "d", method: "btree", isUnique: false, parts: [.init("id"), .init("customer_id")]),
        ])
        rules.tableKind = .ordinary
        let objects = [Self.orders(rules)]
        func statements(_ engine: Engine, _ dialect: (any SQLDialect)?) throws -> [String?] {
            try Self.run(engine, objects, dialect: dialect).found.filter { $0.check == .indexRepeated }.map(\.suggestedSQL)
        }
        #expect(try statements(.postgres, PostgresDialect()) == [#"DROP INDEX "public"."b""#, nil])
        #expect(try statements(.mysql, MySQLDialect()) == ["ALTER TABLE `public`.`orders` DROP INDEX `b`", nil])
        #expect(try statements(.sqlserver, SQLServerDialect()) == ["DROP INDEX [b] ON [public].[orders]", nil])
        #expect(try statements(.postgres, nil) == [nil, nil])
    }

    @Test func aTableThatNeedsAnotherStatementSaysWhy() throws {
        func found(
            _ engine: Engine, options: [String]? = nil, kind: TableRules.TableKind? = nil, unrecorded: Set<String> = []
        ) throws -> Finding? {
            var rules = TableRules(indexes: [Self.index("a", "customer_id"), Self.index("b", "customer_id")])
            (rules.options, rules.tableKind) = (options, kind)
            var orders = Self.orders(rules)
            orders.unrecorded = unrecorded
            return try Self.run(engine, [orders], dialect: PostgresDialect()).found.first { $0.check == .indexRepeated }
        }
        func expect(_ finding: Finding?, _ obstacle: Finding.DropObstacle?) {
            #expect(finding?.detail == .indexRepeated(by: "a", isSame: true, obstacle: obstacle), "\(String(describing: obstacle))")
            #expect((finding?.suggestedSQL == nil) == (obstacle != nil), "\(String(describing: obstacle))")
        }
        #expect(try found(.mariadb)?.suggestedFor == .mariadb)
        expect(try found(.postgres), nil)
        expect(try found(.postgres, options: ["PARTITION BY RANGE (day)"]), .partitioned)
        expect(try found(.mysql, options: ["PARTITION BY RANGE (`day`)"]), nil)
        expect(try found(.mariadb, options: ["PARTITION BY RANGE (`day`)"]), nil)
        expect(try found(.postgres, unrecorded: ["options"]), .notRead)
        expect(try found(.sqlserver, options: ["ON [by_year] ([day])"], kind: .ordinary), .partitioned)
        expect(try found(.sqlserver, kind: .memoryOptimized), .memoryOptimized)
        expect(try found(.sqlserver, kind: .ordinary), nil)
        expect(try found(.sqlserver), .notRead)
    }

    /// The first one would be named as the one that does the work of the
    /// other, and it leaves rows out.
    @Test func anIndexWithAnUnknownConditionRepeatsNothing() throws {
        var partial = Self.index("a", "customer_id")
        partial.unknown = ["filter"]
        let rules = TableRules(indexes: [partial, Self.index("b", "customer_id")], foreignKeys: [Self.key()])
        let (found, gaps) = try Self.run(.sqlite, [Self.customers(), Self.orders(rules)], dialect: PostgresDialect())
        #expect(Self.places(.indexRepeated, found).isEmpty)
        #expect(Self.gaps(.indexRepeated, gaps) == [FindingGap(check: .indexRepeated, reason: .notGiven, tables: 1)])
    }

    /// The two are not equal, so the one that has less is not called the same.
    @Test func anIndexThatHoldsMoreColumnsIsNotTheSame() throws {
        var narrow = Self.index("narrow", "customer_id"), wide = Self.index("wide", "customer_id")
        (narrow.included, wide.included) = (["day"], ["day", "total"])
        let found = try Self.run([Self.orders(TableRules(indexes: [narrow, wide]))], dialect: PostgresDialect()).found
            .filter { $0.check == .indexRepeated }
        let finding = try #require(found.first)
        #expect(found.count == 1 && finding.detail == .indexRepeated(by: "wide", isSame: false) && finding.suggestedSQL == nil)
        #expect(FindingWords.title(finding, in: .english) == "The columns of index narrow of orders are the first columns of wide")
    }

    /// A foreign key of another table can rest on it.
    @Test func aRepeatedUniqueIndexGetsNoStatement() throws {
        let indexes = ["a", "b"].map { TableRules.Index(name: $0, method: "btree", isUnique: true, parts: [.init("id")]) }
        let found = try Self.run([Self.orders(TableRules(indexes: indexes))], dialect: PostgresDialect()).found
            .filter { $0.check == .indexRepeated }
        #expect(found.map(\.detail) == [.indexRepeated(by: "a", isSame: true)] && found.first?.suggestedSQL == nil)
    }

    @Test func aForeignKeyWithoutAFittingIndexIsFound() throws {
        func found(_ indexes: [TableRules.Index], _ key: TableRules.ForeignKey = Self.key(), on engine: Engine = .postgres) throws -> [Finding] {
            try Self.run(engine, [Self.customers(), Self.orders(TableRules(indexes: indexes, foreignKeys: [key]))]).found
                .filter { $0.check == .foreignKeyUnindexed }
        }
        let missing = try found([])
        #expect(missing.map(\.detail) == [
            .foreignKeyUnindexed(columns: ["customer_id"], target: TableRef(database: "public", name: "customers")),
        ])
        #expect(missing.map(\.formerIDs) == [["index.unindexed_fk.public.orders.customer_id"]])
        #expect(try found([Self.index("i", "customer_id")]).isEmpty)
        #expect(try found([], Self.key(isEnforced: false)).isEmpty)
        // The optimizer leaves such an index out, and the key has it.
        let left = [Self.index("i", "customer_id", isValid: false)]
        #expect(try found(left, on: .mysql).isEmpty)
        #expect(try found(left).count == 1)
        // Only the whole key of a hash is looked up.
        for (method, count) in [("HASH", 1), ("BTREE", 0)] {
            let wide = TableRules.Index(name: "wide", method: method, isUnique: false, parts: [.init("customer_id"), .init("id")])
            #expect(try found([wide], on: .mysql).count == count)
            #expect(try found([Self.index("i", "customer_id", method: method)], on: .mysql).isEmpty)
        }
    }

    // MARK: Primary keys

    @Test func aTableWithoutAPrimaryKeyNamesWhatIsUnique() throws {
        func unique(_ name: String, _ columns: [String]) -> TableRules.Index {
            TableRules.Index(name: name, method: "btree", isUnique: true, parts: columns.map { .init($0) })
        }
        let columns = [Compared.column("code"), Compared.column("day"), Compared.column("mail", nullable: true)]
        let rules = TableRules(indexes: [unique("two", ["code", "day"]), unique("mail", ["mail"]), unique("day", ["day"])])
        let empty = Compared.table("notes", [Compared.column("a", nullable: true)])
        let found = try Self.run([
            Compared.table("logs", columns, rules: rules), empty, Self.customers(), Compared.view("latest", "SELECT 1"),
        ]).found.filter { $0.check == .noPrimaryKey }
        // The one with the fewest columns that are never empty.
        #expect(found.map(\.detail) == [
            .noPrimaryKey(uniqueKey: ["day"], isEveryColumnNullable: false), .noPrimaryKey(uniqueKey: nil, isEveryColumnNullable: true),
        ])
        #expect(found.first?.formerIDs == ["schema.missing_pk.public.logs", "schema.missing_pk.logs"])
    }

    /// The rules name the key, and the column that it is made of is not listed.
    @Test func aKeyOfHiddenColumnsIsNotMissed() throws {
        let key = TableRules.Constraint(name: "PRIMARY", kind: .primaryKey, columns: ["id"])
        let logs = Compared.table("logs", in: "shop", [Compared.column("note", nullable: true)], rules: TableRules(constraints: [key]))
        let (found, gaps) = try Self.run(.mysql, [logs])
        #expect(Self.places(.noPrimaryKey, found).isEmpty)
        #expect(Self.gaps(.noPrimaryKey, gaps) == [FindingGap(check: .noPrimaryKey, reason: .notGiven, tables: 1)])
    }

    /// What MariaDB answers to an account with a right to one column: no
    /// index, no key and no error.
    @Test func aTableOfWhichOneColumnIsSeenIsAGapAndNoFinding() throws {
        let rules = TableRules(unknown: ["checks", "indexes", "constraints", "foreign_keys"])
        let orders = Compared.table("orders", in: "shop", [Compared.column("customer_id", nullable: true)], rules: rules)
        let customers = Compared.table("customers", in: "shop", [Self.id])
        let (found, gaps) = try Self.run(.mariadb, [customers, orders])
        #expect(found.isEmpty)
        for check in [Finding.Check.noPrimaryKey, .foreignKeyUnindexed, .indexRepeated, .likelyRelationship, .keyTypeDiffers, .referenceCycle] {
            #expect(Self.gaps(check, gaps) == [FindingGap(check: check, reason: .notGiven, tables: 1)], "\(check)")
        }
    }

    /// A column that is not listed can be one that is never empty.
    @Test func everyColumnIsNullableOnlyWhereAllAreListed() throws {
        let note = [Compared.column("note", nullable: true)]
        func isEvery(_ engine: Engine, _ rules: TableRules?, seesEverything: Bool = true, unrecorded: Set<String> = []) throws -> Bool? {
            var logs = Compared.table("logs", in: engine == .sqlite ? nil : "shop", note, rules: rules)
            logs.unrecorded = unrecorded
            let whole = Compared.snapshot(engine, [logs])
            let snapshot = SchemaSnapshot(
                engine: engine, version: "1", readAt: whole.readAt, schemas: whole.schemas, objects: whole.objects,
                facts: CatalogFacts(database: nil, collation: nil, seesEverything: seesEverything)
            )
            let details = try CatalogChecks.run(on: snapshot, dialect: nil).found.filter { $0.check == .noPrimaryKey }.map(\.detail)
            guard case .noPrimaryKey(_, let isEvery)? = details.first else { return nil }
            return isEvery
        }
        for engine in [Engine.mysql, .mariadb] {
            #expect(try isEvery(engine, TableRules()) == true)
            #expect(try isEvery(engine, TableRules(), seesEverything: false) == false)
        }
        // PostgreSQL lists every column to every account.
        #expect(try isEvery(.postgres, TableRules(), seesEverything: false) == true)

        var total = TableRules.Column(name: "total")
        total.generation = .stored
        #expect(try isEvery(.sqlite, TableRules()) == true)
        #expect(try isEvery(.sqlite, TableRules(columns: [total])) == false)
        #expect(try isEvery(.sqlite, TableRules(), unrecorded: ["columns"]) == false)
    }

    @Test func aVirtualTableIsNotAskedForAKey() throws {
        var rules = TableRules()
        rules.options = ["USING fts5(title, body)"]
        let columns = [Compared.column("title", "")]
        let found = try Self.run(.sqlite, [
            Compared.table("search", in: nil, columns, rules: rules), Compared.table("plain", in: nil, columns),
        ]).found
        #expect(Self.places(.noPrimaryKey, found) == ["plain"])
    }

    /// With the indexes unknown nobody knows whether there is a unique key, and
    /// an answer would look old as soon as they are read.
    @Test func aKeyWithoutKnownIndexesHasNoMark() throws {
        func marks(_ unrecorded: Set<String>) throws -> [String?] {
            var logs = Compared.table("logs", [Compared.column("a")])
            logs.unrecorded = unrecorded
            return try Self.run([logs]).found.filter { $0.check == .noPrimaryKey }.map(\.mark)
        }
        #expect(try marks(["indexes"]) == [nil])
        let known = try marks([])
        #expect(known.count == 1 && known != [nil])
    }

    /// Nothing can be declared on them, so there is nothing to miss.
    @Test func aTableThatCannotHaveAKeyIsNotAskedForOne() throws {
        let checks: [Finding.Check] = [.noPrimaryKey, .likelyRelationship, .keyTypeDiffers]
        func run(_ kind: TableRules.TableKind?) throws -> (found: [Finding.Check], gaps: [FindingGap]) {
            var rules = TableRules()
            rules.tableKind = kind
            let columns = [Compared.column("customer_id"), Compared.column("region_code", "nvarchar(10)")]
            let regions = Compared.table("regions", [Compared.column("region_code", "nvarchar(20)", key: true)])
            let (found, gaps) = try Self.run(.sqlserver, [Self.customers(), regions, Compared.table("orders_history", columns, rules: rules)])
            #expect(found.allSatisfy { $0.table.name == "orders_history" })
            return (found.map(\.check), gaps)
        }
        for kind in [TableRules.TableKind.ordinary, .memoryOptimized] {
            let (found, gaps) = try run(kind)
            #expect(Set(found) == Set(checks) && gaps.isEmpty)
        }
        for kind in [TableRules.TableKind.history, .external] {
            let (found, gaps) = try run(kind)
            #expect(found.isEmpty && gaps.isEmpty)
        }
        let (found, gaps) = try run(nil)
        #expect(found.isEmpty && gaps == checks.map { FindingGap(check: $0, reason: .notGiven, tables: 1) })
    }

    /// The rules leave out the tables that the server made.
    @Test func aServerTableWithoutRulesIsAGap() throws {
        let made = Compared.table("change_tables", [Compared.column("a")], rules: nil)
        let (found, gaps) = try Self.run(.sqlserver, [made])
        #expect(found.isEmpty)
        #expect(Self.gaps(.noPrimaryKey, gaps) == [FindingGap(check: .noPrimaryKey, reason: .notGiven, tables: 1)])
    }

    // MARK: Relationships

    @Test func aColumnThatSeemsToReferHasTheOldIDs() throws {
        let found = try Self.run([Self.customers(), Self.orders(TableRules())]).found
        #expect(Self.places(.likelyRelationship, found) == ["orders.customer_id"])
        let finding = try #require(found.first { $0.check == .likelyRelationship })
        #expect(finding.detail == .likelyRelationship(target: TableRef(database: "public", name: "customers"), column: "id"))
        #expect(finding.evidence.source == .names && finding.evidence.count == .estimate)
        #expect(finding.formerIDs == ["schema.hidden_fk.public.orders.customer_id", "schema.hidden_fk.orders.customer_id"])
        // A key that is not known can be declared.
        let (unsure, gaps) = try Self.run([Self.customers(), Self.orders(TableRules(unknown: ["foreign_keys"]))])
        #expect(Self.places(.likelyRelationship, unsure).isEmpty)
        #expect(Self.gaps(.likelyRelationship, gaps) == [FindingGap(check: .likelyRelationship, reason: .notGiven, tables: 1)])
    }

    @Test func aDeclaredKeyWithTwoTypesIsFound() throws {
        let rules = TableRules(foreignKeys: [Self.key()])
        #expect(try Self.places(.keyTypeDiffers, Self.run([Self.customers(), Self.orders(rules)]).found).isEmpty)
        let found = try Self.run([Self.customers("bigint"), Self.orders(rules)]).found.filter { $0.check == .keyTypeDiffers }
        #expect(found.map(\.detail) == [.keyTypeDiffers(
            type: "integer", key: TableRef(database: "public", name: "customers"), keyColumn: "id", keyType: "bigint", isDeclared: true
        )])
        #expect(found.first?.evidence.source == .catalog)
    }

    @Test func aColumnWithTheNameOfAKeyIsCompared() throws {
        let customers = Compared.table("customers", [Compared.column("customer_no", "bigint", key: true)])
        let orders = Self.orders(TableRules(), [Compared.column("customer_no")])
        let found = try Self.run([customers, orders]).found.filter { $0.check == .keyTypeDiffers }
        #expect(found.map(\.place.column) == ["customer_no"] && found.first?.evidence.source == .names)
        // The name does not say which table it belongs to.
        let archive = Compared.table("archive", [Compared.column("customer_no", "bigint", key: true)])
        #expect(try Self.places(.keyTypeDiffers, Self.run([archive, customers, orders]).found).isEmpty)
    }

    @Test func idInTwoTablesIsNoKeyName() throws {
        let logs = Compared.table("logs", [Compared.column("id", "uuid", nullable: true)])
        #expect(try Self.places(.keyTypeDiffers, Self.run([Self.customers(), Self.orders(TableRules()), logs]).found).isEmpty)
        // Not in one table either: the name fits every table.
        #expect(try Self.places(.keyTypeDiffers, Self.run([Self.customers(), logs]).found).isEmpty)
    }

    /// By the affinity on SQLite, and nothing is said where a length is not
    /// known.
    @Test(arguments: [
        (Engine.sqlite, "INT", "INTEGER", 0), (.sqlite, "TEXT", "INTEGER", 1), (.sqlite, "", "INTEGER", 0),
        (.mysql, "int(11)", "int", 0), (.mysql, "int unsigned", "int", 1), (.postgres, "character varying(10)", "character varying(20)", 1),
        (.sqlserver, "nvarchar(10)", "nvarchar(20)", 1), (.sqlserver, "nvarchar(20)", "nvarchar(10)", 0),
        (.sqlserver, "varchar(20)", "nvarchar(10)", 1), (.postgres, "character varying", "character varying(20)", 0),
        (.postgres, "numeric(12,2)", "numeric(10,2)", 1),
    ])
    func typesAreComparedAsTheEngineReadsThem(engine: Engine, type: String, keyType: String, count: Int) throws {
        let orders = Self.orders(TableRules(foreignKeys: [Self.key()]), [Compared.column("customer_id", type)])
        let found = try Self.run(engine, [Self.customers(keyType), orders]).found
        #expect(Self.places(.keyTypeDiffers, found).count == count)
    }

    @Test func aTypeWithoutItsLengthIsAGap() throws {
        func result(_ type: String, _ keyType: String) throws -> [Int] {
            var orders = Self.orders(TableRules(foreignKeys: [Self.key()]), [Compared.column("customer_id", type)])
            orders.unrecorded = ["type_length"]
            let (found, gaps) = try Self.run(.sqlserver, [Self.customers(keyType), orders])
            return [Self.places(.keyTypeDiffers, found).count, Self.gaps(.keyTypeDiffers, gaps).count]
        }
        #expect(try result("nvarchar", "nvarchar(20)") == [0, 1])
        #expect(try result("nvarchar", "int") == [1, 0])
        #expect(try result("int", "int") == [0, 0])
    }

    @Test func tablesInACircleAreOneFinding() throws {
        func table(_ name: String, to other: String, isEnforced: Bool = true) -> Object {
            var key = Compared.key("\(name)_fkey", ["other_id"], to: other)
            key.isEnforced = isEnforced
            return Compared.table(name, [Self.id, Compared.column("other_id")], rules: TableRules(foreignKeys: [key]))
        }
        let found = try Self.run([table("b", to: "a"), table("a", to: "b"), table("self", to: "self")]).found.filter { $0.check == .referenceCycle }
        let group = ["a", "b"].map { TableRef(database: "public", name: $0) }
        #expect(found.map(\.detail) == [.referenceCycle(group)] && found.first?.table.name == "a")
        #expect(found.first?.formerIDs == ["schema.cycle.public.a-public.b", "schema.cycle.a-b"])
        #expect(try Self.places(.referenceCycle, Self.run([table("b", to: "a"), table("a", to: "b", isEnforced: false)]).found).isEmpty)
    }

    /// SQL Server takes them for one name in most of its collations.
    @Test func aNameInOtherLettersIsTheSameOnSQLServer() throws {
        func key(_ column: String, to table: String) -> TableRules {
            TableRules(foreignKeys: [Compared.key("fkey", [column], to: table)])
        }
        let orders = Compared.table("orders", [Self.id, Compared.column("Customer_ID")], rules: key("CUSTOMER_ID", to: "Customers"))
        let customers = Compared.table("customers", [Compared.column("ID", "bigint", key: true)], rules: key("ID", to: "ORDERS"))
        let snapshot = Compared.snapshot(.sqlserver, [orders, customers], collation: "Latin1_General_CI_AS")
        let found = try CatalogChecks.run(on: snapshot, dialect: nil).found
        #expect(Self.places(.keyTypeDiffers, found) == ["customers.ID", "orders.Customer_ID"])
        #expect(Self.places(.referenceCycle, found) == ["customers"])
    }

    // MARK: All checks

    @Test func unreadRulesBecomeAGapAndNoFinding() throws {
        let refused = Compared.table("secret", [], unread: .refused("permission denied"))
        let slow = Compared.table("slow", [], unread: .failed("timeout")), gone = Compared.table("gone", [], unread: .noAnswer)
        let withoutRules = Compared.table("old", [Self.id], rules: nil)
        let (found, gaps) = try Self.run([refused, slow, gone, withoutRules])
        #expect(found.isEmpty)
        #expect(Self.gaps(.foreignKeyUnindexed, gaps) == [
            FindingGap(check: .foreignKeyUnindexed, reason: .failed("permission denied"), tables: 2),
            FindingGap(check: .foreignKeyUnindexed, reason: .notGiven, tables: 2),
        ])
        // The columns are enough for this one.
        #expect(Self.gaps(.noPrimaryKey, gaps).last?.tables == 1)
    }

    @Test(arguments: ["constraints", "indexes", "foreign_keys"])
    func aPartThatWasNotRecordedIsAGap(part: String) throws {
        var orders = Self.orders(TableRules(foreignKeys: [Self.key()]))
        orders.unrecorded = [part]
        let (found, gaps) = try Self.run([Self.customers(), orders])
        #expect(Self.places(.foreignKeyUnindexed, found).isEmpty)
        #expect(Self.gaps(.foreignKeyUnindexed, gaps) == [FindingGap(check: .foreignKeyUnindexed, reason: .notGiven, tables: 1)])
    }

    @Test func sameSnapshotGivesTheSameOrder() throws {
        let rules = TableRules(indexes: ["y", "x", "z"].map { Self.index($0, "customer_id") }, foreignKeys: [Self.key()])
        let objects = [
            Compared.table("logs", [Compared.column("a")]), Self.orders(rules), Self.customers("bigint"),
            Compared.table("logs", in: "archive", [Compared.column("a")]),
        ]
        let first = try Self.run(objects), second = try Self.run(objects.reversed())
        #expect(first.found == second.found && first.gaps == second.gaps && !first.found.isEmpty)
        let checks = first.found.compactMap(\.check.known), order = Finding.Check.Known.allCases
        #expect(checks == checks.sorted { (order.firstIndex(of: $0) ?? 0) < (order.firstIndex(of: $1) ?? 0) })
        #expect(first.found.filter { $0.check == .noPrimaryKey }.map(\.table.database) == ["archive", "public"])
    }

    @Test func aCheckThatIsPutOffFindsTheSame() throws {
        let rules = TableRules(constraints: [Self.check("c", isEnforced: false, isValidated: nil)])
        let snapshot = Compared.snapshot(.mysql, [Self.customers(), Self.orders(rules), Compared.table("logs", [Compared.column("a")])])
        func run(_ checks: Set<Finding.Check.Known>?) throws -> (found: [Finding], gaps: [FindingGap]) {
            try CatalogChecks.run(on: snapshot, dialect: nil, checks: checks)
        }
        let late = Finding.Check.Known.likelyRelationship
        let all = try run(nil), first = try run(Set(Finding.Check.Known.allCases).subtracting([late])), second = try run([late])
        #expect(first.found == all.found.filter { $0.check != .likelyRelationship } && first.gaps == all.gaps)
        #expect(second.found == all.found.filter { $0.check == .likelyRelationship } && second.found.count == 1 && second.gaps.isEmpty)
        // One of two checks that are made together.
        let off = try run([.constraintOff])
        #expect(off.found.map(\.check) == [.constraintOff] && off.gaps.isEmpty)
    }

    /// Reading the schema again does not make an answer old, and a file takes
    /// a mark only in this form.
    @Test func aMarkIsOfWhatWasFound() throws {
        func marks(_ index: String, _ column: String) throws -> [String] {
            let rules = TableRules(indexes: [Self.index(index, column, isValid: false)])
            return try Self.run([Self.orders(rules)]).found.filter { $0.check == .indexBroken }.compactMap(\.mark)
        }
        let mark = try marks("i", "customer_id")
        #expect(mark.count == 1 && mark.allSatisfy { $0.wholeMatch(of: /[0-9a-f]{16}/) != nil })
        let renamed = try marks("j", "customer_id"), changed = try marks("i", "id")
        #expect(mark == renamed && mark != changed)
    }

    /// An answer goes on being that of an index or a constraint that somebody
    /// gave another name.
    @Test func aNewNameLeavesTheMark() throws {
        func found(_ prefix: String, condition: String = "(total > 0)", column: String = "customer_id") throws -> [Finding] {
            func check(_ name: String, isEnforced: Bool) -> TableRules.Constraint {
                var check = TableRules.Constraint(name: prefix + name, kind: .check, definition: condition)
                check.isEnforced = isEnforced
                check.isValidated = false
                return check
            }
            func key(_ name: String, isEnforced: Bool) -> TableRules.ForeignKey {
                var key = Compared.key(prefix + name, [column], to: "customers")
                key.isEnforced = isEnforced
                key.isValidated = false
                return key
            }
            let rules = TableRules(
                constraints: [check("check_off", isEnforced: false), check("check_unchecked", isEnforced: true)],
                indexes: [
                    Self.index(prefix + "broken", column, isValid: false),
                    Self.index(prefix + "one", column, method: "gin"), Self.index(prefix + "two", column, method: "gin"),
                ],
                foreignKeys: [key("key_off", isEnforced: false), key("key_unchecked", isEnforced: true)]
            )
            let columns = [Compared.column("customer_id"), Compared.column("payer_id")]
            // Only what has a name of its own.
            return try Self.run([Self.customers(), Self.orders(rules, columns)]).found
                .filter { ![nil, "customer_id", "payer_id"].contains($0.place.column) }
        }
        let first = try found("a_"), renamed = try found("b_")
        #expect(first.map(\.check) == [
            .constraintOff, .constraintOff, .constraintUnchecked, .constraintUnchecked, .indexBroken, .indexRepeated, .foreignKeyUnindexed,
        ])
        #expect(first.map(\.check) == renamed.map(\.check))
        #expect(first.map(\.mark) == renamed.map(\.mark) && !first.contains { $0.mark == nil })
        #expect(Set(first.map(\.id)).isDisjoint(with: renamed.map(\.id)))
        // What it says is another thing.
        let changed = try found("a_", condition: "(total > 1)", column: "payer_id")
        #expect(first.map(\.id) == changed.map(\.id))
        #expect(!zip(first, changed).contains { $0.mark == $1.mark })
    }

    @Test func cancelledCheckThrows() async {
        let snapshot = Compared.snapshot(.postgres, [Self.customers()])
        let task = Task { () throws -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            return try CatalogChecks.run(on: snapshot, dialect: nil).found.count
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
