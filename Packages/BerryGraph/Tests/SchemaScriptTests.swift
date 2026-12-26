import BerryCore
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

/// Each test names the case it covers by its number:
/// 1 new tables that refer to each other, 2 views on a changed table,
/// 3 confirmed renames, 4 objects that were not read or are hidden, 5 what an
/// engine cannot do, 6 what deletes data, 7 differences that need others,
/// 8 the way back, 9 a target that changed meanwhile, 10 nothing chosen,
/// 11 only reads, 12 the gentler form, 13 a run that leaves no difference,
/// 14 schemas of different names, 15 files.
@Suite("Schema script")
struct SchemaScriptTests {
    private typealias Rules = TableRules
    private typealias Item = SchemaScriptItem

    private func dialect(_ engine: SchemaSnapshot.Engine) -> any SQLDialect {
        switch engine {
        case .mysql, .mariadb: MySQLDialect()
        case .sqlserver: SQLServerDialect()
        case .postgres: PostgresDialect()
        case .sqlite: SQLiteDialect()
        }
    }

    private func driver(_ engine: SchemaSnapshot.Engine) -> DriverID {
        switch engine {
        case .mysql, .mariadb: .mysql
        case .sqlserver: .sqlserver
        case .postgres: .postgres
        case .sqlite: .sqlite
        }
    }

    private func compare(
        _ one: [SchemaSnapshot.Object], _ other: [SchemaSnapshot.Object], _ settings: SchemaComparison.Settings = .init(),
        on engine: SchemaSnapshot.Engine = .postgres, seesEverything: Bool = true
    ) throws -> SchemaScriptBuilder {
        var source = Compared.snapshot(engine, one)
        if !seesEverything {
            source = SchemaSnapshot(engine: engine, version: "1", readAt: source.readAt, schemas: source.schemas, objects: one)
        }
        let target = Compared.snapshot(engine, other)
        let comparison = try SchemaComparison(source: source, target: target, settings: settings)
        return SchemaScriptBuilder(comparison: comparison, source: source, target: target, driver: driver(engine), dialect: dialect(engine))
    }

    /// The tables of the target as a server would give them.
    private func read(_ objects: [SchemaSnapshot.Object], _ engine: SchemaSnapshot.Engine = .postgres) -> [SchemaObjectKey: TableDesign] {
        let spelling = SchemaScriptSpelling(engine: engine, dialect: dialect(engine))
        var designs: [SchemaObjectKey: TableDesign] = [:]
        for object in objects where object.key.kind == "table" {
            var design = spelling.table(object)
            for place in design.columns.indices {
                let column = design.columns[place]
                design.columns[place].definition = ColumnDefinition(
                    name: column.name, type: column.type, isNullable: column.isNullable, defaultValue: column.defaultValue
                )
            }
            if design.checks == nil { design.checks = [] }
            designs[object.key] = design
        }
        return designs
    }

    private func sqls(_ script: SchemaScript?) -> [String] { script?.statements.map(\.sql) ?? [] }

    private func key(_ table: String) -> Rules {
        Rules(constraints: [.init(name: "\(table)_pkey", kind: .primaryKey, columns: ["id"], definition: "PRIMARY KEY (id)")])
    }

    private func item(_ builder: SchemaScriptBuilder, _ table: String, _ part: Item.Part, _ action: Item.Action) throws -> Item {
        try #require(
            builder.items.first { $0.id.object.name == table && $0.id.part == part && $0.id.action == action },
            "\(builder.items.map(\.id))"
        )
    }

    // MARK: - Order

    @Test("Case 1: two new tables that refer to each other") func newTablesThatReferToEachOther() throws {
        func table(_ name: String, to other: String) -> SchemaSnapshot.Object {
            var rules = key(name)
            rules.foreignKeys = [Compared.key("\(name)_\(other)", ["other_id"], to: other)]
            return Compared.table(name, [Compared.column("id", key: true), Compared.column("other_id", nullable: true)], rules: rules)
        }
        let builder = try compare([table("a", to: "b"), table("b", to: "a")], [])
        let first = try item(builder, "a", .object, .create)
        #expect(builder.adding(first.id, to: []).chosen == builder.usual)
        let all = sqls(builder.script(for: builder.usual, read: [:]))
        #expect(all.count == 3 && all.prefix(2).allSatisfy { $0.hasPrefix("CREATE TABLE") }, "\(all)")
        #expect(all.last?.contains("ADD CONSTRAINT") == true && all.last?.contains("FOREIGN KEY") == true)
    }

    @Test("Case 2: views on a changed table go first and come back last") func viewsOnAChangedTable() throws {
        func objects(_ type: String) -> [SchemaSnapshot.Object] {
            [
                Compared.table("orders", [Compared.column("id", key: true), Compared.column("total", type)], rules: key("orders")),
                Compared.view("big", "SELECT orders.total FROM public.orders;"),
                Compared.view("bigger", "SELECT big.total FROM public.big;"),
            ]
        }
        let target = objects("integer")
        let builder = try compare(objects("bigint"), target)
        let script = try #require(builder.script(for: builder.usual, read: read(target)))
        let all = script.statements.map(\.sql)
        #expect(all.map { String($0.prefix(26)) } == [
            #"DROP VIEW "public"."bigger""#, #"DROP VIEW "public"."big""#, #"ALTER TABLE "public"."orders""#,
            #"CREATE VIEW "public"."big" AS"#, #"CREATE VIEW "public"."bigger" AS"#,
        ].map { String($0.prefix(26)) }, "\(all)")
        #expect(script.statements.allSatisfy { $0.items.count == 1 })
        #expect(script.statements.last?.notes == [.viewMadeAgain("bigger")])
        #expect(script.wayBack.count == 5 && script.wayBack.last?.sql == all.last)
        #expect(builder.watched(by: builder.usual).map(\.name).sorted() == ["big", "bigger", "orders"])
    }

    @Test("Case 2: a materialized view in the way keeps the change out") func aMaterializedViewInTheWay() throws {
        func objects(_ type: String) -> [SchemaSnapshot.Object] {
            var rules = Rules(viewText: "SELECT orders.total FROM public.orders;")
            rules.options = ["MATERIALIZED"]
            let view = SchemaSnapshot.Object(
                key: SchemaObjectKey(database: "public", name: "sums", kind: "view"),
                definition: SchemaDefinition(columns: [], indexes: []), rules: rules
            )
            return [Compared.table("orders", [Compared.column("total", type)]), view]
        }
        let target = objects("integer")
        let builder = try compare(objects("bigint"), target)
        let script = try #require(builder.script(for: builder.usual, read: read(target)))
        #expect(script.isEmpty && Array(script.left.values) == [.materializedView])
    }

    // MARK: - Renames

    @Test("Case 3: a confirmed rename is a rename") func aConfirmedRename() throws {
        let one = [Compared.table("clients", [Compared.column("id", key: true), Compared.column("mail", "text")], rules: key("customers"))]
        let other = [Compared.table("customers", [Compared.column("id", key: true), Compared.column("email", "text")], rules: key("customers"))]
        let settings = SchemaComparison.Settings(renames: [
            .init(schema: "public", table: "clients", target: "customers"),
            .init(schema: "public", table: "clients", column: "mail", target: "email"),
        ])
        let builder = try compare(one, other, settings)
        #expect(Set(builder.items.map(\.id.action)) == [.rename], "\(builder.items.map(\.id))")
        #expect(sqls(builder.script(for: builder.usual, read: read(other))) == [
            #"ALTER TABLE "public"."customers" RENAME TO "clients""#, #"ALTER TABLE "public"."clients" RENAME COLUMN "email" TO "mail""#,
        ])
    }

    // MARK: - What is not offered

    @Test("Case 3: a rename that nobody answered is told at both") func anOpenRename() throws {
        let columns = ["id", "customer", "total"].map { Compared.column($0) }
        func builder(_ settings: SchemaComparison.Settings) throws -> SchemaScriptBuilder {
            try compare([Compared.table("orders", columns)], [Compared.table("orders_old", columns)], settings)
        }
        let open = try builder(.init())
        #expect(open.items.count == 2 && open.items.allSatisfy(\.mayBeRename))
        let declined = try builder(.init(declined: [.init(schema: "public", table: "orders", target: "orders_old")]))
        #expect(declined.items.count == 2 && !declined.items.contains(where: \.mayBeRename))
    }

    @Test("Case 4: what the source may hide is not offered for removal") func whatTheSourceMayHide() throws {
        let one = [Compared.table("a", in: "app", [Compared.column("id")])]
        let other = [Compared.table("orders", in: "app", [Compared.column("id")])]
        let hidden = try compare(one, other, on: .mysql, seesEverything: false)
        let drop = try item(hidden, "orders", .object, .drop)
        #expect(drop.obstacle == .sourceHides && hidden.unasked.isEmpty)
        let open = try compare(one, other, on: .mysql)
        #expect(open.unasked.map(\.id) == [drop.id])
    }

    @Test("Case 4: what the source did not read is not offered for removal") func whatTheSourceDidNotRead() throws {
        let one = [Compared.table("orders", [], unread: .refused("permission denied"))]
        let other = [Compared.table("orders", [Compared.column("id")])]
        let builder = try compare(one, other)
        #expect(builder.items.allSatisfy { $0.obstacle != nil }, "\(builder.items)")
        #expect(builder.usual.isEmpty && builder.unasked.isEmpty)
    }

    @Test("Case 4: a schema that a side was read without is not guessed about") func whatASideDoesNotCover() throws {
        let orders = Compared.table("orders", [Compared.column("id")])
        let audit = [Compared.table("log", in: "audit", [Compared.column("id")]), Compared.view("recent", in: "audit", "SELECT log.id FROM audit.log;")]
        func builder(_ one: [SchemaSnapshot.Object], _ other: [SchemaSnapshot.Object], source: [String]?, target: [String]?) throws -> SchemaScriptBuilder {
            var (from, to) = (Compared.snapshot(.postgres, one), Compared.snapshot(.postgres, other))
            (from.limitedTo, to.limitedTo) = (source, target)
            let comparison = try SchemaComparison(source: from, target: to, settings: .init(sourceSchemas: source, targetSchemas: target))
            return SchemaScriptBuilder(comparison: comparison, source: from, target: to, driver: .postgres, dialect: PostgresDialect())
        }
        let removals = try builder([orders], [orders] + audit, source: ["public"], target: nil)
        #expect(removals.items.count == 2 && removals.usual.isEmpty)
        #expect(removals.items.allSatisfy { $0.obstacle == .schemaNotRead(.source, "audit") })
        let additions = try builder([orders] + audit, [orders], source: nil, target: ["public"])
        #expect(additions.items.count == 2 && additions.usual.isEmpty)
        #expect(additions.items.allSatisfy { $0.obstacle == .schemaNotRead(.target, "audit") })
        // Both read in full, the view can go and the table can be chosen.
        let whole = try builder([orders], [orders] + audit, source: nil, target: nil)
        #expect(whole.items.allSatisfy { $0.obstacle == nil } && whole.usual.count == 1)
        // Two schemas that are compared with each other are both covered.
        let pair = try builder(
            [Compared.table("new", in: "dev", [Compared.column("id")])], [Compared.table("old", in: "staging", [Compared.column("id")])],
            source: ["dev"], target: ["staging"]
        )
        #expect(pair.items.count == 2 && pair.items.allSatisfy { $0.obstacle == nil })
    }

    @Test("Case 4: on MySQL a database without tables is written for by its own name") func anEmptyDatabase() throws {
        var source = Compared.snapshot(.mysql, [Compared.table("orders", in: "shop", [Compared.column("id", "int")])])
        var target = Compared.snapshot(.mysql, [])
        (source.limitedTo, target.limitedTo) = (["shop"], ["shop_new"])
        let builder = SchemaScriptBuilder(
            comparison: try SchemaComparison(source: source, target: target), source: source, target: target, driver: .mysql, dialect: MySQLDialect()
        )
        let all = sqls(builder.script(for: builder.usual, read: [:]))
        #expect(all.count == 1 && all.first?.hasPrefix("CREATE TABLE `shop_new`.`orders`") == true, "\(all)")
    }

    @Test("Case 4: what a past version or a file lacks is not taken for missing") func whatWasNotRecorded() throws {
        func orders(_ type: String, unrecorded: Set<String> = []) -> SchemaSnapshot.Object {
            var object = Compared.table("orders", [Compared.column("id", type)])
            object.unrecorded = unrecorded
            return object
        }
        var coupons = Compared.table("coupons", [Compared.column("id")])
        coupons.unrecorded = ["constraints"]
        for origin in [SchemaSnapshot.Origin.history, .file] {
            var source = Compared.snapshot(.postgres, [orders("bigint", unrecorded: ["constraints"]), coupons, Compared.table("plain", [Compared.column("id")])])
            source.origin = origin
            let target = Compared.snapshot(.postgres, [orders("integer")])
            let builder = SchemaScriptBuilder(
                comparison: try SchemaComparison(source: source, target: target), source: source, target: target, driver: .postgres,
                dialect: PostgresDialect()
            )
            #expect(try item(builder, "coupons", .object, .create).obstacle == .notRecorded)
            #expect(try item(builder, "orders", .column("id"), .change).obstacle == .notRecorded)
            #expect(try item(builder, "plain", .object, .create).obstacle == nil && builder.usual.count == 1)
        }
    }

    @Test("Case 4: a table that was not read is not removed, as it could not come back") func removingWhatWasNotRead() throws {
        let builder = try compare([], [Compared.table("orders", [], unread: .noAnswer)])
        #expect(try item(builder, "orders", .object, .drop).obstacle == .notRead(nil))
    }

    @Test("Case 5: what the engine cannot do stays, with its reason") func whatTheEngineCannotDo() throws {
        let one = [Compared.table("orders", [Compared.column("id", default: "nextval('public.shared'::regclass)"), Compared.column("note", "text")])]
        let other = [Compared.table("orders", [Compared.column("id")])]
        let builder = try compare(one, other)
        let change = try item(builder, "orders", .column("id"), .change)
        #expect(change.obstacle == .sequence("shared") && !builder.usual.contains(change.id))
        let script = try #require(builder.script(for: Set(builder.items.map(\.id)), read: read(other)))
        #expect(script.left == [change.id: .sequence("shared")])
        #expect(sqls(script) == [#"ALTER TABLE "public"."orders" ADD COLUMN "note" text NOT NULL"#])
    }

    @Test("Case 5: a refusal of the engine takes one difference out") func aRefusalOfTheEngine() throws {
        func table(_ rules: Rules, note: Bool) -> [SchemaSnapshot.Object] {
            let columns = [Compared.column("code", "text")] + (note ? [Compared.column("note", "text", nullable: true)] : [])
            return [Compared.table("orders", columns, rules: rules)]
        }
        let index = Rules.Index(name: "by_code", method: "btree", isUnique: true, parts: [.init("code")])
        let other = table(Rules(indexes: [index]), note: false)
        let builder = try compare(table(Rules(), note: true), other)
        var designs = read(other)
        for key in designs.keys {
            designs[key]?.keys = KeyFacts(references: [.init(table: TableRef(database: "public", name: "lines"), columns: ["code"])])
        }
        let drop = try item(builder, "orders", .index("by_code"), .drop)
        let script = try #require(builder.script(for: builder.usual, read: designs))
        #expect(script.statements.count == 1 && Array(script.left.keys) == [drop.id])
        guard case .blocked = script.left[drop.id] else {
            Issue.record("\(script.left)")
            return
        }
        // Without the tables of the target nothing is written.
        #expect(builder.script(for: builder.usual, read: [:])?.left.count == 2)
    }

    // MARK: - Choosing

    @Test("Case 6: what deletes data is not chosen at first") func whatDeletesData() throws {
        let one = [Compared.table("orders", [Compared.column("id"), Compared.column("note", "text", nullable: true)])]
        let other = [
            Compared.table("orders", [Compared.column("id"), Compared.column("old", "text")]), Compared.table("legacy", [Compared.column("id")]),
        ]
        let builder = try compare(one, other)
        #expect(builder.unasked.count == 2 && builder.usual.count == 1)
        #expect(builder.usual.isDisjoint(with: builder.unasked.map(\.id)))
        let all = try #require(builder.script(for: Set(builder.items.map(\.id)), read: read(other)))
        #expect(all.left.isEmpty)
        #expect(all.statements.filter { $0.planned.risks.contains { if case .dataLoss = $0 { true } else { false } } }.count == 2)
    }

    @Test("Case 7: one that needs another brings it along") func oneThatNeedsAnother() throws {
        var rules = Rules()
        rules.indexes = [.init(name: "by_note", method: "btree", isUnique: false, parts: [.init("note")])]
        let one = [Compared.table("orders", [Compared.column("id"), Compared.column("note", "text", nullable: true)], rules: rules)]
        let other = [Compared.table("orders", [Compared.column("id")])]
        let builder = try compare(one, other)
        let index = try item(builder, "orders", .index("by_note"), .create)
        let column = try item(builder, "orders", .column("note"), .create)
        #expect(builder.adding(index.id, to: []).chosen == [index.id, column.id])
        #expect(builder.adding(column.id, to: []).chosen == [column.id])
        #expect(builder.removing(column.id, from: [index.id, column.id]).isEmpty)
        #expect(sqls(builder.script(for: builder.usual, read: read(other))) == [
            #"ALTER TABLE "public"."orders" ADD COLUMN "note" text"#, #"CREATE INDEX "by_note" ON "public"."orders" ("note")"#,
        ])
    }

    @Test("Case 7: one that needs data deleted says so") func oneThatNeedsDataDeleted() throws {
        let index = Rules.Index(name: "by_code", method: "btree", isUnique: true, parts: [.init("code")])
        var lines = Rules()
        lines.foreignKeys = [Compared.key("lines_order", ["code"], to: "orders", ["code"])]
        let one = [Compared.table("orders", [Compared.column("code", "text")])]
        let other = [
            Compared.table("orders", [Compared.column("code", "text")], rules: Rules(indexes: [index])),
            Compared.table("lines", [Compared.column("code", "text")], rules: lines),
        ]
        let builder = try compare(one, other)
        let drop = try item(builder, "orders", .index("by_code"), .drop)
        let table = try item(builder, "lines", .object, .drop)
        let refused = builder.adding(drop.id, to: [])
        #expect(refused.chosen.isEmpty && refused.missing.map(\.id) == [table.id])
        #expect(!builder.usual.contains(drop.id))
        #expect(builder.adding(drop.id, to: [table.id]).chosen == [table.id, drop.id])
    }

    // MARK: - The way back

    @Test("Case 8: the way back says what it cannot restore") func theWayBack() throws {
        let one = [Compared.table("orders", [Compared.column("id"), Compared.column("note", "text", nullable: true)])]
        var rules = Rules()
        rules.indexes = [.init(name: "by_old", method: "btree", isUnique: false, parts: [.init("old")])]
        let other = [Compared.table("orders", [Compared.column("id"), Compared.column("old", "text", nullable: true)], rules: rules)]
        let builder = try compare(one, other)
        let script = try #require(builder.script(for: Set(builder.items.map(\.id)), read: read(other)))
        #expect(script.left.isEmpty, "\(script.left)")
        #expect(script.wayBack.map(\.sql) == [
            #"ALTER TABLE "public"."orders" DROP COLUMN "note""#, #"ALTER TABLE "public"."orders" ADD COLUMN "old" text"#,
            #"CREATE INDEX "by_old" ON "public"."orders" ("old")"#,
        ])
        #expect(script.wayBack.map(\.notes) == [[], [.withoutData], []] && !script.isWayBackPartial)
    }

    // MARK: - The target

    @Test("Case 9: a target that changed meanwhile") func aTargetThatChanged() throws {
        let one = [Compared.table("orders", [Compared.column("id", "bigint")]), Compared.table("lines", [Compared.column("id")])]
        let other = [Compared.table("orders", [Compared.column("id")]), Compared.table("other", [Compared.column("id")])]
        let builder = try compare(one, other)
        let chosen = builder.usual
        #expect(builder.isCurrent([other[0]], for: chosen))
        #expect(!builder.isCurrent([], for: chosen))
        #expect(!builder.isCurrent([Compared.table("orders", [Compared.column("id", "text")])], for: chosen))
        // The name of a new table is taken by now.
        #expect(!builder.isCurrent([other[0], Compared.table("lines", [Compared.column("id")])], for: chosen))
    }

    @Test("Case 10: nothing chosen gives no script") func nothingChosen() throws {
        let builder = try compare([Compared.table("orders", [Compared.column("id")])], [])
        #expect(builder.script(for: [], read: [:]) == nil)
        #expect(builder.script(for: builder.usual, read: [:])?.isEmpty == false)
    }

    @Test("Case 12: an index without blocking writes") func theGentlerForm() throws {
        var rules = Rules()
        rules.indexes = [.init(name: "by_id", method: "btree", isUnique: false, parts: [.init("id")])]
        let other = [Compared.table("orders", [Compared.column("id")])]
        let builder = try compare([Compared.table("orders", [Compared.column("id")], rules: rules)], other)
        let usual = try #require(builder.script(for: builder.usual, read: read(other)))
        #expect(usual.hasGentlerForm && usual.text(of: usual.statements).hasPrefix("BEGIN;\n"))
        let gentle = try #require(builder.script(for: builder.usual, read: read(other), isGentle: true))
        let text = gentle.text(of: gentle.statements)
        #expect(text.contains("CREATE INDEX CONCURRENTLY") && !text.contains("BEGIN;"))
        #expect(gentle.statements.filter { $0.items.isEmpty }.allSatisfy { $0.planned.online?.isSetting == true })
    }

    // MARK: - Names and files

    @Test("Case 14: the script names the schema of the target") func schemasOfDifferentNames() throws {
        var rules = Rules()
        rules.foreignKeys = [Compared.key("lines_order", ["id"], to: "orders", in: "dev")]
        rules.constraints = [.init(name: "known", kind: .check, definition: "CHECK (dev.is_known(id))")]
        let one = [
            Compared.table("orders", in: "dev", [Compared.column("id", key: true)], rules: key("orders")),
            Compared.table("lines", in: "dev", [Compared.column("id")], rules: rules),
            Compared.view("all_lines", in: "dev", "SELECT id FROM dev.lines;"),
        ]
        let other = [Compared.table("orders", in: "staging", [Compared.column("id", key: true)], rules: key("orders"))]
        let builder = try compare(one, other, .init(sourceSchemas: ["dev"], targetSchemas: ["staging"]))
        let all = sqls(builder.script(for: builder.usual, read: read(other)))
        #expect(all.count == 2 && all.allSatisfy { !$0.contains("dev") && $0.contains("staging") }, "\(all)")
    }

    @Test("Case 14: a view of SQL Server is replaced where it is") func aViewOfSQLServer() throws {
        func view(_ schema: String, _ limit: Int) -> [SchemaSnapshot.Object] {
            [Compared.view("big", in: schema, "CREATE VIEW \(schema).big AS SELECT id FROM \(schema).orders WHERE note <> 'it''s' AND id > \(limit)")]
        }
        let builder = try compare(view("dev", 1), view("dbo", 2), .init(sourceSchemas: ["dev"], targetSchemas: ["dbo"]), on: .sqlserver)
        let all = sqls(builder.script(for: builder.usual, read: [:]))
        #expect(all == [
            "EXEC sys.sp_executesql N'CREATE OR ALTER VIEW [dbo].[big] AS SELECT id FROM [dbo].orders WHERE note <> ''it''''s'' AND id > 1'",
        ])
    }

    @Test("Case 8: a default that another type makes again has a name for the way back") func theDefaultOfARetypedColumn() throws {
        func orders(_ type: String) -> [SchemaSnapshot.Object] {
            [Compared.table("orders", in: "dbo", [Compared.column("total", type, default: "((1))")])]
        }
        let target = orders("int")
        let builder = try compare(orders("bigint"), target, on: .sqlserver)
        var designs = read(target, .sqlserver)
        for key in designs.keys {
            designs[key]?.columns[0].definition?.defaultConstraint = "DF__orders__total__3B75D760"
            designs[key]?.columns[0].definition?.isDefaultNamedByServer = true
        }
        let script = try #require(builder.script(for: builder.usual, read: designs))
        let forward = sqls(script)
        #expect(forward.first?.contains("DROP CONSTRAINT [DF__orders__total__3B75D760]") == true, "\(forward)")
        #expect(forward.last?.contains("ADD CONSTRAINT [DF_orders_total] DEFAULT") == true, "\(forward)")
        #expect(script.wayBack.first?.sql.contains("DROP CONSTRAINT [DF_orders_total]") == true, "\(script.wayBack.map(\.sql))")
    }

    @Test("Case 2: a view bound to its table goes for another NULL rule too") func aBoundView() throws {
        for (binding, isRemoved) in [("WITH SCHEMABINDING ", true), ("", false)] {
            func objects(nullable: Bool) -> [SchemaSnapshot.Object] {
                [
                    Compared.table("orders", in: "dbo", [Compared.column("total", "int", nullable: nullable)]),
                    Compared.view("big", in: "dbo", "CREATE VIEW dbo.big \(binding)AS SELECT total FROM dbo.orders"),
                ]
            }
            let target = objects(nullable: true)
            let builder = try compare(objects(nullable: false), target, on: .sqlserver)
            let all = sqls(builder.script(for: builder.usual, read: read(target, .sqlserver)))
            #expect(all.first?.hasPrefix("DROP VIEW") == isRemoved && all.count == (isRemoved ? 3 : 1), "\(all)")
        }
    }

    @Test("Case 5: a partitioned table is neither made nor removed") func partitionedTables() throws {
        func table(_ name: String, _ key: String?) -> SchemaSnapshot.Object {
            var rules = Rules()
            rules.options = key.map { ["PARTITION BY \($0)"] }
            return Compared.table(name, [Compared.column("at", "date")], rules: rules)
        }
        let builder = try compare(
            [table("new", "RANGE (at)"), table("both", "RANGE (at)")], [table("old", "LIST (at)"), table("both", nil)]
        )
        #expect(try item(builder, "new", .object, .create).obstacle == .option("PARTITION BY RANGE (at)"))
        #expect(try item(builder, "old", .object, .drop).obstacle == .partitioned)
        #expect(try item(builder, "both", .options, .change).obstacle == .option("PARTITION BY RANGE (at)"))
    }

    @Test("Case 5: what a statement needs or does unasked is said beside it") func notesOnStatements() throws {
        func notes(_ one: [SchemaSnapshot.Object], _ other: [SchemaSnapshot.Object], _ engine: SchemaSnapshot.Engine) throws -> [[SchemaScript.Statement.Note]] {
            let builder = try compare(one, other, on: engine)
            return builder.script(for: builder.usual, read: read(other, engine))?.statements.map(\.notes) ?? []
        }
        func orders(_ columns: [Compared.Column]) -> SchemaSnapshot.Object { Compared.table("orders", [Compared.column("id")] + columns) }
        let status = Compared.column("status", "public.order_status", nullable: true)
        let type = try notes([orders([status])], [orders([])], .postgres)
        #expect(type == [[.needsType("public.order_status")]])
        let known = try notes([orders([status])], [orders([]), Compared.table("other", [status])], .postgres)
        #expect(known == [[]])
        let cast = try notes([orders([Compared.column("code", "integer")])], [orders([Compared.column("code", "text")])], .postgres)
        #expect(cast == [[.needsCast("integer")]])
        let longer = try notes([orders([Compared.column("code", "text")])], [orders([Compared.column("code", "integer")])], .postgres)
        #expect(longer == [[]])
        let required = try notes([orders([Compared.column("code", "int")])], [orders([])], .mysql)
        #expect(required == [[.implicitValue("code")]])
        let withDefault = try notes([orders([Compared.column("code", "int", default: "1")])], [orders([])], .mysql)
        #expect(withDefault == [[]])
    }

    @Test("Case 2: a view that MySQL replaces gets another definer") func theDefinerOfAView() throws {
        func view(_ limit: Int, _ options: [String]?) -> SchemaSnapshot.Object {
            var rules = Rules(viewText: "select 1 from `shop`.`orders` where `total` > \(limit)")
            rules.options = options
            return SchemaSnapshot.Object(
                key: SchemaObjectKey(database: "shop", name: "big", kind: "view"), definition: SchemaDefinition(columns: [], indexes: []), rules: rules
            )
        }
        for (options, notes) in [([], [.definerChanges]), (["SQL SECURITY INVOKER"], [])] as [([String], [SchemaScript.Statement.Note])] {
            let builder = try compare([view(1, options)], [view(2, options)], on: .mysql)
            let script = try #require(builder.script(for: builder.usual, read: [:]))
            #expect(script.statements.map(\.notes) == [notes] && script.wayBack.map(\.notes) == [notes])
        }
        let new = try compare([view(1, nil)], [], on: .mysql)
        #expect(new.script(for: new.usual, read: [:])?.statements.map(\.notes) == [[]])
    }

    @Test("Case 15: a text with a backslash is right under every sql_mode", arguments: [SchemaSnapshot.Engine.mysql, .mariadb])
    func backslashes(on engine: SchemaSnapshot.Engine) throws {
        let columns = [Compared.column("id", "int"), Compared.column("path", "varchar(20)")]
        func orders(_ comment: String?) -> SchemaSnapshot.Object {
            var rules = Rules()
            var path = Rules.Column(name: "path")
            path.comment = comment
            if comment != nil { rules.columns = [path] }
            return Compared.table("orders", in: "shop", comment == nil ? [columns[0]] : columns, rules: rules)
        }
        // The dialect does not know the mode, as that of a driver.
        for (comment, literal) in [(#"C:\import's"#, #"'C:\\import''s'"#), ("plain", "'plain'")] {
            let target = [orders(nil)]
            let builder = try compare([orders(comment)], target, on: engine)
            let script = try #require(builder.script(for: builder.usual, read: read(target, engine)))
            let added = try #require(script.statements.first?.sql)
            #expect(added.contains("COMMENT \(literal)"), "\(added)")
            for isMigration in [false, true] {
                let lines = script.text(of: script.statements, isMigration: isMigration).split(separator: "\n").map(String.init)
                let setsMode = lines.first == "SET @berrydb_sql_mode = @@SESSION.sql_mode;"
                    && lines.last == "SET SESSION sql_mode = @berrydb_sql_mode;" && lines.contains { $0.contains("'NO_BACKSLASH_ESCAPES', ''") }
                #expect(setsMode == comment.contains(#"\"#), "\(lines)")
            }
        }
    }

    @Test("Case 15: comments cannot break out of a file") func commentsInAFile() throws {
        let builder = try compare([Compared.table("orders", [Compared.column("id")])], [])
        let script = try #require(builder.script(for: builder.usual, read: [:]))
        let text = script.text(of: script.statements, header: ["Target: a\nDROP TABLE b;"], isMigration: true) { _ in ["one", "two"] }
        #expect(text.hasPrefix("-- Target: a\n-- DROP TABLE b;\n\n-- one\n-- two\nCREATE TABLE"))
        #expect(!text.contains("BEGIN;") && text.hasSuffix(");\n"))
        #expect(script.text(of: []).isEmpty)
    }

    @Test("Case 15: the names of a migration and of the way back") func migrationNames() {
        let names = SchemaMigrationName(at: Date(timeIntervalSince1970: 0), title: "Dev → Staging 2")
        #expect(names.forward == "V19700101000000__dev_staging_2.sql" && names.back == "U19700101000000__dev_staging_2.sql")
        #expect(SchemaMigrationName(at: Date(timeIntervalSince1970: 0), title: "→").forward.hasSuffix("__schema.sql"))
    }
}
