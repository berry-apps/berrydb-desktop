import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

/// Short forms for the objects of a comparison.
enum Compared {
    typealias Column = SchemaDefinition.Column

    static func column(
        _ name: String, _ type: String = "integer", nullable: Bool = false, default value: String? = nil, key: Bool = false
    ) -> Column {
        Column(name: name, type: type, nullable: nullable, defaultValue: value, primaryKey: key)
    }

    static func table(
        _ name: String, in schema: String? = "public", _ columns: [Column], rules: TableRules? = TableRules(),
        unread: SchemaSnapshot.Unread? = nil
    ) -> SchemaSnapshot.Object {
        SchemaSnapshot.Object(
            key: SchemaObjectKey(database: schema, name: name, kind: "table"),
            definition: unread == nil ? SchemaDefinition(columns: columns, indexes: []) : nil,
            rules: unread == nil ? rules : nil, unread: unread
        )
    }

    /// - Parameter release: that wrote the query, nil also for one that was
    ///   read by an earlier version of the app.
    static func view(_ name: String, in schema: String? = "public", _ query: String?, release: String? = nil) -> SchemaSnapshot.Object {
        var rules = TableRules(viewText: query)
        rules.viewRelease = release
        return SchemaSnapshot.Object(
            key: SchemaObjectKey(database: schema, name: name, kind: "view"),
            definition: SchemaDefinition(columns: [column("id")], indexes: []), rules: rules
        )
    }

    /// The same with a comment of its own: nil for one that was read by an
    /// earlier version of the app, and with `isUnknown` for one that the
    /// server did not give.
    static func described(_ object: SchemaSnapshot.Object, _ comment: String?, isUnknown: Bool = false) -> SchemaSnapshot.Object {
        var rules = object.rules
        rules?.comment = comment
        let unknown = rules?.unknown ?? []
        if isUnknown { rules?.unknown = unknown + ["comment"] }
        return SchemaSnapshot.Object(key: object.key, definition: object.definition, rules: rules, unread: object.unread)
    }

    /// Of an account that sees everything.
    static func snapshot(
        _ engine: SchemaSnapshot.Engine, _ objects: [SchemaSnapshot.Object], database: String? = nil, collation: String? = "C"
    ) -> SchemaSnapshot {
        let schemas = Set(objects.compactMap(\.key.database)).sorted()
        return SchemaSnapshot(
            engine: engine, version: "1", readAt: Date(timeIntervalSince1970: 0), schemas: schemas, objects: objects,
            facts: CatalogFacts(database: database, collation: collation, seesEverything: true)
        )
    }

    static func key(
        _ name: String? = "orders_customer_fkey", _ columns: [String] = ["customer_id"], to table: String, in schema: String? = "public",
        _ referenced: [String] = ["id"], onDelete: ForeignKeyAction? = .noAction, isTargetKnown: Bool = true
    ) -> TableRules.ForeignKey {
        let target = isTargetKnown ? TableRef(database: schema, name: table) : ForeignKeyConstraint.unknownTarget
        let pairs = zip(columns, referenced).map { ForeignKeyConstraint.Pair(column: $0, referencedColumn: isTargetKnown ? $1 : nil) }
        return TableRules.ForeignKey(ForeignKeyConstraint(
            source: TableRef(database: schema, name: "orders"), target: target, name: name, ordinal: 0, pairs: pairs,
            onDelete: onDelete, onUpdate: .noAction, isEnforced: true, isValidated: true
        ))
    }
}

@Suite("Comparison of two schemas")
struct SchemaComparisonTests {
    private typealias Rename = SchemaComparison.Rename

    private func compare(
        _ engine: SchemaSnapshot.Engine, _ source: [SchemaSnapshot.Object], _ target: [SchemaSnapshot.Object],
        _ settings: SchemaComparison.Settings = .init()
    ) throws -> SchemaComparison {
        try SchemaComparison(source: Compared.snapshot(engine, source), target: Compared.snapshot(engine, target), settings: settings)
    }

    /// Of PostgreSQL. An unlabelled first parameter cannot be left out, so it
    /// is no default of the other one.
    private func compare(
        _ source: [SchemaSnapshot.Object], _ target: [SchemaSnapshot.Object], _ settings: SchemaComparison.Settings = .init()
    ) throws -> SchemaComparison {
        try compare(.postgres, source, target, settings)
    }

    private func facts(_ change: TableRuleChange?) -> [String] { (change?.facts ?? []).map(\.name) }

    /// One of everything that is compared.
    private func shop(in schema: String? = "public") -> [SchemaSnapshot.Object] {
        let qualifier = schema.map { "\($0)." } ?? ""
        var index = TableRules.Index(name: "orders_total_idx", method: "btree", isUnique: false, parts: [.init("total", options: "DESC")])
        index.filter = "(total > 0)"
        return [
            Compared.table("customers", in: schema, [
                Compared.column("id", default: "nextval('\(qualifier)customers_id_seq'::regclass)", key: true),
            ], rules: TableRules(
                constraints: [.init(name: "customers_pkey", kind: .primaryKey, columns: ["id"], definition: "PRIMARY KEY (id)")],
                indexes: [.init(name: "customers_pkey", method: "btree", isUnique: true, parts: [.init("id")])]
            )),
            Compared.table("orders", in: schema, [
                Compared.column("id"), Compared.column("customer_id"), Compared.column("total", "numeric(10,2)", nullable: true),
            ], rules: TableRules(
                constraints: [.init(name: "positive", kind: .check, definition: "CHECK ((total > (0)::numeric))")],
                indexes: [index], foreignKeys: [Compared.key(to: "customers", in: schema)]
            )),
            Compared.view("open_orders", in: schema, " SELECT id\n   FROM \(qualifier)orders;"),
        ]
    }

    // MARK: Equal

    @Test func theSameSchemaTwiceHasNoDifferences() throws {
        let result = try compare(shop(), shop())
        #expect(result.differences == 0 && result.isComplete)
        #expect(result.entries.map(\.id.name) == ["customers", "open_orders", "orders"])
        #expect(result.entries.allSatisfy { $0.outcome == .equal && $0.definition == nil && $0.rules.isEmpty })
        #expect(try compare([], []).entries.isEmpty)
    }

    @Test func oneChosenSchemaOnEachSideIsComparedUnderAnyName() throws {
        let settings = SchemaComparison.Settings(sourceSchemas: ["dev"], targetSchemas: ["staging"])
        let result = try compare(shop(in: "dev"), shop(in: "staging"), settings)
        #expect(result.schemaPair == .init(source: "dev", target: "staging"))
        #expect(result.differences == 0, "\(result.entries.filter { $0.outcome != .equal })")
        // Without the choice they are two schemas of different names.
        let all = try compare(shop(in: "dev"), shop(in: "staging"))
        #expect(all.schemaPair == nil && all.count(.onlyInSource) == 3 && all.count(.onlyInTarget) == 3)
    }

    /// There the schema is the database, and two databases on one server
    /// cannot have one name.
    @Test func twoDatabasesOfMySQLAreComparedUnderAnyName() throws {
        func orders(_ database: String) -> [SchemaSnapshot.Object] {
            [Compared.view("v", in: database, "select `\(database)`.`orders`.`id` AS `id` from `\(database)`.`orders`")]
        }
        let result = try compare(.mysql, orders("shop_dev"), orders("shop_staging"))
        #expect(result.differences == 0 && result.entries.count == 1)
    }

    // MARK: Two schemas of different names

    private func comparePair(
        _ engine: SchemaSnapshot.Engine, _ names: [String], _ source: [SchemaSnapshot.Object], _ target: [SchemaSnapshot.Object]
    ) throws -> SchemaComparison {
        try compare(engine, source, target, .init(sourceSchemas: [names[0]], targetSchemas: [names[1]]))
    }

    /// The query of a view in each of two schemas, which both have a table
    /// `orders`. The name of the own schema is no difference, and only that.
    @Test(arguments: [
        (SchemaSnapshot.Engine.postgres, "SELECT id FROM dev.orders", "SELECT id FROM staging.orders", true),
        // One that still reads the other schema, whichever side it is on.
        (.postgres, "SELECT id FROM dev.orders", "SELECT id FROM dev.orders", false),
        (.postgres, "SELECT id FROM staging.orders", "SELECT id FROM staging.orders", false),
        (.postgres, "SELECT id FROM staging.orders", "SELECT id FROM dev.orders", false),
        (.mysql, "select `dev`.`orders`.`id` AS `id` from `dev`.`orders`", "select `staging`.`orders`.`id` AS `id` from `staging`.`orders`", true),
        (.mysql, "select `dev`.`orders`.`id` AS `id` from `dev`.`orders`", "select `dev`.`orders`.`id` AS `id` from `dev`.`orders`", false),
        (.sqlserver, "SELECT id FROM [dev].[orders]", "SELECT id FROM [staging].[orders]", true),
        (.sqlserver, "SELECT id FROM Dev.Orders", "SELECT id FROM Dev.Orders", false),
        (.sqlserver, "SELECT id FROM shop.dev.orders", "SELECT id FROM shop.dev.orders", false),
        // Another object, and a name without a schema.
        (.postgres, "SELECT id FROM dev.orders", "SELECT id FROM staging.items", false),
        (.sqlserver, "SELECT id FROM dev.orders", "SELECT id FROM orders", false),
        // An alias that is called like the schema is not the schema.
        (.postgres, "SELECT dev.id FROM dev.a dev JOIN dev.b staging ON true", "SELECT staging.id FROM staging.a dev JOIN staging.b staging ON true", false),
        (.postgres, "SELECT dev.id FROM dev.orders dev", "SELECT dev.id FROM staging.orders dev", true),
        // Inside the brackets of an array.
        (.postgres, "SELECT ARRAY[dev.total(id)] FROM dev.orders", "SELECT ARRAY[staging.total(id)] FROM staging.orders", true),
        (.postgres, "SELECT ARRAY[dev.total(id)] FROM dev.orders", "SELECT ARRAY[dev.sum(id)] FROM staging.orders", false),
        // Also behind a bracket that a text in it holds.
        (.postgres, "SELECT ARRAY['a]', dev.total(id)] FROM dev.orders", "SELECT ARRAY['a]', staging.total(id)] FROM staging.orders", true),
        (.postgres, "SELECT ARRAY['a]', 'b  c'] FROM dev.orders", "SELECT ARRAY['a]', 'b c'] FROM staging.orders", false),
        // An operator of the own schema, also beside an alias of its name.
        (.postgres, "SELECT a OPERATOR(dev.<->) b FROM dev.orders", "SELECT a OPERATOR(staging.<->) b FROM staging.orders", true),
        (.postgres, "SELECT a OPERATOR(dev.<->) b FROM dev.orders", "SELECT a OPERATOR(staging.<#>) b FROM staging.orders", false),
        (.postgres, "SELECT dev.id OPERATOR(dev.=) 1 FROM dev.orders dev", "SELECT dev.id OPERATOR(staging.=) 1 FROM staging.orders dev", true),
    ] as [(SchemaSnapshot.Engine, String, String, Bool)])
    func aQueryIsEqualOnlyWhenEachSideReadsItsOwnSchema(
        engine: SchemaSnapshot.Engine, one: String, other: String, areEqual: Bool
    ) throws {
        func side(_ schema: String, _ query: String) -> [SchemaSnapshot.Object] {
            [Compared.table("orders", in: schema, [Compared.column("id")]), Compared.view("v", in: schema, query)]
        }
        let results = [
            try comparePair(engine, ["dev", "staging"], side("dev", one), side("staging", other)),
            try comparePair(engine, ["staging", "dev"], side("staging", other), side("dev", one)),
        ]
        for result in results {
            #expect((result.differences == 0) == areEqual)
            // What is shown marks a difference exactly when there is one.
            let entry = try #require(result.entries.first { $0.id.name == "v" })
            let shown = SchemaComparison.Side.allCases.map { result.compared(entry, on: $0)?.rules?.viewText }
            #expect((shown[0] == shown[1]) == areEqual, "\(shown)")
        }
    }

    /// Two databases of SQL Server, whose schemas can have one name. A query
    /// that names its own database reads the same on both sides, and one that
    /// names that of the other side does not.
    @Test(arguments: [
        ("SELECT id FROM shop_dev.dbo.orders", "SELECT id FROM shop_staging.dbo.orders", true),
        ("SELECT id FROM shop_dev.dbo.orders", "SELECT id FROM shop_dev.dbo.orders", false),
        ("SELECT id FROM shop_staging.dbo.orders", "SELECT id FROM shop_staging.dbo.orders", false),
        ("SELECT id FROM [Shop_Dev]..orders", "SELECT id FROM [Shop_Dev]..orders", false),
        ("SELECT id FROM [shop_dev]..orders", "SELECT id FROM [shop_staging]..orders", true),
        ("SELECT id FROM shop_dev.dbo.orders", "SELECT id FROM shop_staging.sales.orders", false),
        // A third database is one for both, and so is one of another server.
        ("SELECT id FROM archive.dbo.orders", "SELECT id FROM archive.dbo.orders", true),
        ("SELECT id FROM far.shop_dev.dbo.orders", "SELECT id FROM far.shop_dev.dbo.orders", true),
    ])
    func aQueryThatNamesADatabaseIsEqualOnlyWhenItIsItsOwn(one: String, other: String, areEqual: Bool) throws {
        func side(_ database: String, _ query: String) -> SchemaSnapshot {
            Compared.snapshot(.sqlserver, [
                Compared.table("orders", in: "dbo", [Compared.column("id")]), Compared.view("v", in: "dbo", query),
            ], database: database)
        }
        for settings in [SchemaComparison.Settings(), .init(sourceSchemas: ["dbo"], targetSchemas: ["dbo"])] {
            let result = try SchemaComparison(source: side("shop_dev", one), target: side("shop_staging", other), settings: settings)
            #expect(result.isClean == areEqual)
            let entry = try #require(result.entries.first { $0.id.name == "v" })
            let shown = SchemaComparison.Side.allCases.map { result.compared(entry, on: $0)?.rules?.viewText }
            #expect((shown[0] == shown[1]) == areEqual, "\(shown)")
        }
    }

    /// The names of the database and of the schema differ at once, or the
    /// database has one name on two servers.
    @Test func aDatabaseAndItsSchemaAreFollowedTogether() throws {
        func areEqual(_ names: [(database: String, schema: String)], _ queries: [String]) throws -> Bool {
            let sides = zip(names, queries).map { name, query in
                Compared.snapshot(.sqlserver, [
                    Compared.table("orders", in: name.schema, [Compared.column("id")]), Compared.view("v", in: name.schema, query),
                ], database: name.database)
            }
            let settings = SchemaComparison.Settings(sourceSchemas: [names[0].schema], targetSchemas: [names[1].schema])
            return try SchemaComparison(source: sides[0], target: sides[1], settings: settings).isClean
        }
        let both = [(database: "shop_dev", schema: "dev"), (database: "shop_staging", schema: "staging")]
        let own = "SELECT id FROM shop_dev.dev.orders"
        #expect(try areEqual(both, [own, "SELECT id FROM shop_staging.staging.orders"]))
        #expect(try !areEqual(both, [own, own]))
        #expect(try !areEqual(both, [own, "SELECT id FROM shop_staging.dev.orders"]))
        // A schema of that name in a third database is no own one.
        #expect(try areEqual(both, ["SELECT id FROM archive.dev.orders", "SELECT id FROM archive.dev.orders"]))
        let same = [(database: "shop", schema: "dbo"), (database: "shop", schema: "dbo")]
        #expect(try areEqual(same, ["SELECT id FROM shop.dbo.orders", "SELECT id FROM shop.dbo.orders"]))
        let one = [(database: "shop", schema: "dev"), (database: "shop", schema: "staging")]
        #expect(try areEqual(one, ["SELECT id FROM shop.dev.orders", "SELECT id FROM shop.staging.orders"]))
        #expect(try !areEqual(one, ["SELECT id FROM shop.dev.orders", "SELECT id FROM shop.dev.orders"]))
        // A schema that is called like the database, and a column of a table.
        let namesake = [(database: "shop", schema: "shop"), (database: "store", schema: "shop")]
        let column = "SELECT shop.orders.id FROM shop.orders"
        #expect(try areEqual(namesake, [column, column]))
    }

    @Test func whatDiffersInAQueryIsShownWithoutTheOwnSchema() throws {
        let one = Compared.view("v", in: "dev", "SELECT a\n  FROM dev.orders"), other = Compared.view("v", in: "staging", "SELECT b\n  FROM staging.orders")
        let result = try comparePair(.postgres, ["dev", "staging"], [one], [other])
        let entry = try #require(result.entries.first)
        #expect(entry.rules.first?.facts.first?.before == "SELECT a\n  FROM orders")
        #expect(entry.rules.first?.facts.first?.after == "SELECT b\n  FROM orders")
    }

    /// A column in front of which the table stands, and the table has the
    /// name of the schema.
    @Test func aTableCalledLikeItsSchemaIsNotTheSchema() throws {
        func side(_ schema: String) -> [SchemaSnapshot.Object] {
            [
                Compared.table("billing", in: schema, [Compared.column("id")]),
                Compared.view("v", in: schema, "SELECT billing.id FROM \(schema).billing"),
            ]
        }
        for names in [["billing", "billing_dev"], ["billing_dev", "billing"]] {
            let result = try comparePair(.postgres, names, side(names[0]), side(names[1]))
            #expect(result.differences == 0 && result.entries.allSatisfy { $0.shared.isEmpty }, "\(names)")
        }
    }

    @Test func anOperatorThatBothSidesNameAlikeIsNamed() throws {
        func side(_ schema: String) -> [SchemaSnapshot.Object] {
            let check = TableRules.Constraint(name: "c", kind: .check, definition: "CHECK ((a OPERATOR(dev.=) b))")
            return [Compared.table("t", in: schema, [Compared.column("a")], rules: TableRules(constraints: [check]))]
        }
        let entry = try #require(try comparePair(.postgres, ["dev", "staging"], side("dev"), side("staging")).entries.first)
        #expect(entry.outcome == .equal && entry.shared == [.init(side: .source, name: "dev.=")])
    }

    /// The types and functions of an extension are in one schema and used in
    /// all. That they are not the own ones is said.
    @Test func aTypeThatBothSidesNameAlikeIsEqualAndNamed() throws {
        func side(_ schema: String) -> [SchemaSnapshot.Object] {
            let id = Compared.column("id", "uuid", default: "public.uuid_generate_v4()")
            return [Compared.table("t", in: schema, [id, Compared.column("name", "public.citext")])]
        }
        let both: [([String], SchemaComparison.Side)] = [(["public", "tenant1"], .source), (["tenant1", "public"], .target)]
        for (names, owner) in both {
            let result = try comparePair(.postgres, names, side(names[0]), side(names[1]))
            let entry = try #require(result.entries.first)
            #expect(entry.outcome == .equal)
            #expect(entry.shared == [.init(side: owner, name: "public.citext"), .init(side: owner, name: "public.uuid_generate_v4")])
        }
    }

    /// Two columns of a table in each of the schemas `dev` and `staging`.
    @Test(arguments: [
        (SchemaSnapshot.Engine.postgres, "dev.status", "staging.status", nil, nil, true),
        (.postgres, "dev.status[]", "staging.status[]", nil, nil, true),
        (.postgres, "dev.status", "staging.state", nil, nil, false),
        // The type of the rows of a table.
        (.postgres, "dev.orders", "staging.orders", nil, nil, true), (.postgres, "dev.orders", "dev.orders", nil, nil, false),
        (.postgres, "bigint", "bigint", "nextval('dev.t_id_seq'::regclass)", "nextval('staging.t_id_seq'::regclass)", true),
        (.postgres, "bigint", "bigint", "nextval('dev.t_id_seq'::regclass)", "nextval('dev.t_id_seq'::regclass)", false),
        (.postgres, "bigint", "bigint", "nextval('staging.t_id_seq'::regclass)", "nextval('staging.t_id_seq'::regclass)", false),
        (.postgres, "bigint", "bigint", "nextval('dev.t_id_seq'::regclass)", "nextval('staging.u_id_seq'::regclass)", false),
        (.postgres, "text", "text", "'dev.x'::text", "'staging.x'::text", false),
        (.sqlserver, "int", "int", "(NEXT VALUE FOR [dev].[numbers])", "(NEXT VALUE FOR [staging].[numbers])", true),
        (.sqlserver, "int", "int", "(NEXT VALUE FOR [dev].[numbers])", "(NEXT VALUE FOR [dev].[numbers])", false),
        (.mariadb, "int", "int", "nextval(`dev`.`numbers`)", "nextval(`staging`.`numbers`)", true),
        (.mariadb, "int", "int", "nextval(`dev`.`numbers`)", "nextval(`dev`.`numbers`)", false),
        // MySQL gives the characters of a text.
        (.mysql, "varchar(20)", "varchar(20)", "dev.x", "staging.x", false),
    ] as [(SchemaSnapshot.Engine, String, String, String?, String?, Bool)])
    func aColumnIsEqualOnlyWhenEachSideUsesItsOwnSchema(
        engine: SchemaSnapshot.Engine, type: String, otherType: String, value: String?, otherValue: String?, areEqual: Bool
    ) throws {
        func side(_ schema: String, _ type: String, _ value: String?) -> [SchemaSnapshot.Object] {
            [
                Compared.table("orders", in: schema, [Compared.column("id")]),
                Compared.table("t", in: schema, [Compared.column("x", type, default: value)]),
            ]
        }
        let (dev, staging) = (side("dev", type, value), side("staging", otherType, otherValue))
        let results = [
            try comparePair(engine, ["dev", "staging"], dev, staging), try comparePair(engine, ["staging", "dev"], staging, dev),
        ]
        for result in results {
            #expect((result.differences == 0) == areEqual)
            let entry = try #require(result.entries.first { $0.id.name == "t" })
            #expect((result.compared(entry, on: .source)?.definition == result.compared(entry, on: .target)?.definition) == areEqual)
            #expect(entry.shared.isEmpty)
        }
    }

    @Test(arguments: [("o'\u{301}x", "\"o''\u{301}x\""), ("o\"\u{301}x", "\"o\"\"\u{301}x\"")])
    func theOwnSchemaIsFoundWhenItsNameHasAQuoteAndACombiningMark(schema: String, written: String) throws {
        func side(_ schema: String, _ written: String) -> [SchemaSnapshot.Object] {
            [Compared.table("t", in: schema, [Compared.column("x", "bigint", default: "nextval('\(written).t_id_seq'::regclass)")])]
        }
        let result = try comparePair(.postgres, [schema, "staging"], side(schema, written), side("staging", "staging"))
        #expect(result.differences == 0)
    }

    @Test func aForeignKeyIntoTheOtherSchemaIsDifferent() throws {
        func side(_ schema: String, to other: String) -> [SchemaSnapshot.Object] {
            let key = TableRules.ForeignKey(ForeignKeyConstraint(
                source: TableRef(database: schema, name: "t"), target: TableRef(database: other, name: "customers"), name: "k", ordinal: 0,
                pairs: [.init(column: "x", referencedColumn: "id")], onDelete: .noAction, onUpdate: .noAction,
                isEnforced: true, isValidated: true
            ))
            return [Compared.table("t", in: schema, [Compared.column("x")], rules: TableRules(foreignKeys: [key]))]
        }
        let names = ["dev", "staging"]
        #expect(try comparePair(.postgres, names, side("dev", to: "dev"), side("staging", to: "staging")).differences == 0)
        for target in names {
            let result = try comparePair(.postgres, names, side("dev", to: target), side("staging", to: target))
            #expect(facts(result.entries.first?.rules.first) == ["references"], "\(target)")
        }
    }

    /// The names can be another on each side, so each text is read beside the
    /// one it agrees with.
    @Test func checksAndIndexesUseTheirOwnSchema() throws {
        func rules(_ schema: String, _ names: [String], _ functions: [String]) -> TableRules {
            let checks = zip(names, functions).map { name, function in
                TableRules.Constraint(name: name, kind: .check, definition: "CHECK (\(schema).\(function)(x))")
            }
            var index = TableRules.Index(name: "i", method: "btree", isUnique: false, parts: [
                .init("\(schema).key(x)", isExpression: true, options: "COLLATE \(schema).nocase DESC"),
            ])
            index.filter = "(\(schema).is_open(x))"
            return TableRules(constraints: checks, indexes: [index])
        }
        func side(_ schema: String, _ rules: TableRules) -> [SchemaSnapshot.Object] {
            [Compared.table("t", in: schema, [Compared.column("x")], rules: rules)]
        }
        let dev = side("dev", rules("dev", ["a", "b"], ["first", "second"]))
        func result(_ staging: TableRules, _ ignored: Set<SchemaComparison.Ignorable> = []) throws -> SchemaComparison {
            try compare(.postgres, dev, side("staging", staging), .init(sourceSchemas: ["dev"], targetSchemas: ["staging"], ignored: ignored))
        }
        #expect(try result(rules("staging", ["a", "b"], ["first", "second"])).differences == 0)
        let crossed = rules("staging", ["b", "a"], ["first", "second"])
        #expect(try result(crossed, [.names]).differences == 0)
        #expect(try result(crossed).entries.first?.rules.flatMap(\.facts).map(\.name) == ["name", "name"])
        #expect(try result(rules("staging", ["a", "b"], ["first", "third"])).differences == 1)
        // Those of the other schema are named, for they may be shared.
        let shared = try #require(try result(rules("dev", ["a", "b"], ["first", "second"])).entries.first)
        #expect(shared.shared.map(\.name).sorted() == ["dev.first", "dev.is_open", "dev.key", "dev.nocase", "dev.second"])
        // A function without a schema is one of the server.
        var plain = rules("staging", ["c", "d"], ["second", "first"])
        for place in plain.constraints.indices {
            plain.constraints[place].definition = plain.constraints[place].definition?.replacingOccurrences(of: "staging.", with: "")
        }
        #expect(try result(plain, [.names]).entries.first?.rules.count == 4)
    }

    @Test(arguments: [
        (SchemaSnapshot.Engine.mysql, "int(11)", "int", true), (.mysql, "bigint(20) unsigned", "bigint unsigned", true),
        (.mysql, "tinyint(1)", "tinyint", false), (.mysql, "int(5) unsigned zerofill", "int unsigned", false),
        (.mysql, "varchar(20)", "varchar(30)", false), (.mysql, "enum('a','B')", "enum('a','b')", false),
        (.sqlite, "INTEGER", "integer", true), (.sqlite, "INT", "INTEGER", false), (.sqlite, "VARCHAR (20)", "varchar(20)", true),
        (.sqlserver, "nvarchar(50)", "nvarchar(100)", false), (.postgres, "numeric(10,2)", "numeric(12,2)", false),
        (.postgres, "timestamp without time zone", "timestamp with time zone", false),
    ] as [(SchemaSnapshot.Engine, String, String, Bool)])
    func typesAreEqualOnlyWhereTheEngineTakesThemForOne(
        engine: SchemaSnapshot.Engine, one: String, other: String, areEqual: Bool
    ) throws {
        let result = try compare(
            engine, [Compared.table("t", [Compared.column("x", one)])], [Compared.table("t", [Compared.column("x", other)])]
        )
        #expect((result.differences == 0) == areEqual)
    }

    @Test(arguments: [
        (SchemaSnapshot.Engine.sqlserver, "((0))", "(0)", true), (.sqlserver, "(getdate())", "getdate()", true),
        (.sqlserver, "((1)+(2))", "((1)-(2))", false), (.sqlserver, "((1)+(2))", "(1)+(2)", true),
        (.postgres, "'now()'::text", "now()", false), (.postgres, "'a'::text", "'a'::character varying", false),
        (.postgres, "'a  b'::text", "'a b'::text", false), (.mysql, "'a  b'", "'a b'", false), (.mysql, "'uuid()'", "(uuid())", false), (.mysql, "'(uuid())'", "(uuid())", false), (.sqlite, "( 1 )", "1", true),
        (.sqlite, "a b", "ab", false),
    ] as [(SchemaSnapshot.Engine, String, String, Bool)])
    func defaultsAreEqualOnlyWhereTheEngineTakesThemForOne(
        engine: SchemaSnapshot.Engine, one: String, other: String, areEqual: Bool
    ) throws {
        let result = try compare(
            engine, [Compared.table("t", [Compared.column("x", default: one)])], [Compared.table("t", [Compared.column("x", default: other)])]
        )
        #expect((result.differences == 0) == areEqual)
    }

    @Test func aNameTheServerMadeUpIsNoDifference() throws {
        func table(_ engine: SchemaSnapshot.Engine, _ name: String) -> [SchemaSnapshot.Object] {
            [Compared.table("orders", [Compared.column("x")], rules: TableRules(
                constraints: [.init(name: name, kind: .check, definition: "([x]>(0))")]
            ))]
        }
        let made: [(SchemaSnapshot.Engine, String, String)] = [
            (.sqlserver, "CK__orders__x__4BAC3F29", "CK__orders__x__5CD6CB2B"), (.mysql, "orders_chk_1", "orders_chk_2"),
            (.mariadb, "CONSTRAINT_1", "CONSTRAINT_2"),
        ]
        for (engine, one, other) in made {
            #expect(try compare(engine, table(engine, one), table(engine, other)).differences == 0, "\(one)")
        }
        let chosen = try compare(.sqlserver, table(.sqlserver, "positive"), table(.sqlserver, "above_zero"))
        #expect(facts(chosen.entries.first?.rules.first) == ["name"])
        // Only one side left the name to the server.
        let half = try compare(.mysql, table(.mysql, "positive"), table(.mysql, "orders_chk_1"))
        #expect(facts(half.entries.first?.rules.first) == ["name"])
    }

    /// The catalog of SQL Server says which names it chose, so one that only
    /// looks like it counts.
    @Test func aChosenNameThatLooksLikeOneOfTheServerIsCompared() throws {
        func table(_ name: String, isMade: Bool) -> [SchemaSnapshot.Object] {
            var rules = TableRules(constraints: [.init(name: name, kind: .check, definition: "([x]>(0))")])
            rules.systemNames = isMade ? [name] : []
            return [Compared.table("orders", [Compared.column("x", "int")], rules: rules)]
        }
        let (one, other) = ("CK__orders__20240101", "CK__orders__20250101")
        let chosen = try compare(.sqlserver, table(one, isMade: false), table(other, isMade: false))
        #expect(facts(chosen.entries.first?.rules.first) == ["name"])
        #expect(try compare(.sqlserver, table(one, isMade: true), table(other, isMade: true)).isClean)
    }

    /// Beside another difference both names are shown whole, as they are in
    /// each database. What is laid side by side leaves them out.
    @Test func aNameOfTheServerIsShownAsItIs() throws {
        func table(_ name: String, _ definition: String) -> [SchemaSnapshot.Object] {
            [Compared.table("orders", [Compared.column("x", "int")], rules: TableRules(
                constraints: [.init(name: name, kind: .check, definition: definition)],
                indexes: [.init(name: "by_x", method: "CLUSTERED", isUnique: false, parts: [.init("x")])]
            ))]
        }
        let (one, other) = ("CK__orders__x__4BAC3F29", "CK__orders__x__5CD6CB2B")
        let result = try compare(.sqlserver, table(one, "([x]>(0))"), table(other, "([x]>(1))"))
        let entry = try #require(result.entries.first)
        let change = try #require(entry.rules.first)
        #expect(entry.rules.count == 1 && change.name == other && facts(change) == ["name", "definition"])
        #expect(change.facts.first?.before == one && change.facts.first?.after == other)
        let shown = try #require(result.compared(entry, on: .source)?.rules)
        #expect(shown.constraints.map(\.name) == [nil] && shown.indexes.map(\.name) == ["by_x"])
        let onlyHere = try compare(.sqlserver, table(one, "([x]>(0))"), [Compared.table("orders", [Compared.column("x", "int")])])
        #expect(onlyHere.entries.first?.rules.contains { $0.name == one } == true)
    }

    /// The number is counted for each table, and the table stands in the name.
    @Test func theNamesOfARenamedTableAreNoDifference() throws {
        func table(_ name: String) -> [SchemaSnapshot.Object] {
            let key = Compared.key("\(name)_ibfk_1", to: "customers", in: "shop")
            return [Compared.table(name, in: "shop", [Compared.column("x"), Compared.column("customer_id")], rules: TableRules(
                constraints: [.init(name: "\(name)_chk_1", kind: .check, definition: "(`x` > 0)")], foreignKeys: [key]
            ))]
        }
        let renames: Set<Rename> = [Rename(schema: "shop", table: "orders", target: "sales")]
        let result = try compare(.mysql, table("orders"), table("sales"), .init(renames: renames))
        #expect(result.entries.count == 1 && result.isClean, "\(result.entries.flatMap(\.rules))")
    }

    /// MariaDB 11.8 and 12.1 count foreign keys under different names. A
    /// check cannot be called so by the server.
    @Test func aForeignKeyThatIsANumberIsNamedByMariaDB() throws {
        func table(_ name: String) -> [SchemaSnapshot.Object] {
            [Compared.table("orders", [Compared.column("customer_id")], rules: TableRules(foreignKeys: [Compared.key(name, to: "customers")]))]
        }
        #expect(try compare(.mariadb, table("orders_ibfk_1"), table("1")).isClean)
        #expect(try compare(.mariadb, table("2"), table("1")).isClean)
        #expect(try facts(compare(.mysql, table("orders_ibfk_1"), table("1")).entries.first?.rules.first) == ["name"])
        #expect(try facts(compare(.mariadb, table("buyer"), table("1")).entries.first?.rules.first) == ["name"])
        func check(_ name: String) -> [SchemaSnapshot.Object] {
            [Compared.table("orders", [Compared.column("x")], rules: TableRules(
                constraints: [.init(name: name, kind: .check, definition: "`x` > 0")]
            ))]
        }
        #expect(try facts(compare(.mariadb, check("2"), check("1")).entries.first?.rules.first) == ["name"])
    }

    // MARK: Different

    @Test func whatOnlyOneSideHasIsListed() throws {
        let result = try compare(shop() + [Compared.table("coupons", [Compared.column("id")])], Array(shop().dropLast()))
        #expect(result.entries.filter { $0.outcome == .onlyInSource }.map(\.id.name) == ["coupons", "open_orders"])
        #expect(result.differences == 2 && result.isComplete)
        let back = try compare(Array(shop().dropLast()), shop())
        #expect(back.entries.filter { $0.outcome == .onlyInTarget }.map(\.id.name) == ["open_orders"])
        // A view does not match a table of its name.
        let kinds = try compare([Compared.table("x", [Compared.column("id")])], [Compared.view("x", "SELECT 1")])
        #expect(kinds.count(.onlyInSource) == 1 && kinds.count(.onlyInTarget) == 1)
    }

    @Test func eachPartOfATableIsCompared() throws {
        let plain = [Compared.column("a", "text"), Compared.column("b", "text")]
        func difference(_ old: TableRules, _ new: TableRules, _ columns: [Compared.Column]? = nil) throws -> SchemaComparison.Entry {
            let result = try compare([Compared.table("t", plain, rules: old)], [Compared.table("t", columns ?? plain, rules: new)])
            #expect(result.differences == 1 && result.isComplete)
            return try #require(result.entries.first)
        }
        let columns = try #require(try difference(TableRules(), TableRules(), [
            Compared.column("b", "text", nullable: true, default: "'x'::text"), Compared.column("a", "text"), Compared.column("c", "text"),
        ]).definition)
        #expect(columns.columnsAdded == ["c"] && columns.columnsReordered)
        #expect(columns.columnsChanged.first?.from.nullable == false && columns.columnsChanged.first?.to.nullable == true)

        let check = TableRules.Constraint(name: "c", kind: .check, definition: "CHECK ((a <> b))")
        var other = check
        other.definition = "CHECK ((a = b))"
        #expect(facts(try difference(TableRules(constraints: [check]), TableRules(constraints: [other])).rules.first) == ["definition"])
        other = check
        other.isValidated = false
        #expect(facts(try difference(TableRules(constraints: [check]), TableRules(constraints: [other])).rules.first) == ["validated"])

        // As PostgreSQL and SQL Server tell it, which always know it.
        var valid = check
        valid.isValidated = true
        #expect(facts(try difference(TableRules(constraints: [valid]), TableRules(constraints: [other])).rules.first) == ["validated"])
        #expect(facts(try difference(TableRules(constraints: [other]), TableRules(constraints: [valid])).rules.first) == ["validated"])
        #expect(try compare(
            [Compared.table("t", plain, rules: TableRules(constraints: [check]))], [Compared.table("t", plain, rules: TableRules(constraints: [valid]))]
        ).isClean)

        let index = TableRules.Index(name: "i", method: "btree", isUnique: false, parts: [.init("a")])
        var partial = index
        partial.filter = "(a IS NOT NULL)"
        #expect(facts(try difference(TableRules(indexes: [index]), TableRules(indexes: [partial])).rules.first) == ["filter"])

        let key = Compared.key(nil, ["a"], to: "p"), cascading = Compared.key(nil, ["a"], to: "p", onDelete: .cascade)
        #expect(facts(try difference(TableRules(foreignKeys: [key]), TableRules(foreignKeys: [cascading])).rules.first) == ["on_delete"])

        var comment = TableRules.Column(name: "a")
        comment.comment = "in cents"
        #expect(facts(try difference(TableRules(), TableRules(columns: [comment])).rules.first) == ["comment"])
        comment = TableRules.Column(name: "a")
        comment.collation = "C"
        #expect(facts(try difference(TableRules(), TableRules(columns: [comment])).rules.first) == ["collation"])
    }

    /// PostgreSQL does not say whether a foreign key holds for all rows while
    /// its triggers are off.
    @Test func aForeignKeyThatWasNotValidatedIsListedBesideAnUnknownOne() throws {
        func side(_ isValidated: Bool?) -> [SchemaSnapshot.Object] {
            let key = TableRules.ForeignKey(ForeignKeyConstraint(
                source: TableRef(database: "public", name: "t"), target: TableRef(database: "public", name: "p"), name: "k", ordinal: 0,
                pairs: [.init(column: "a", referencedColumn: "id")], onDelete: .noAction, onUpdate: .noAction,
                isEnforced: false, isValidated: isValidated
            ))
            return [Compared.table("t", [Compared.column("a")], rules: TableRules(foreignKeys: [key]))]
        }
        for (one, other) in [(Bool?.none, Bool?.some(false)), (.some(false), .none)] {
            #expect(facts(try compare(side(one), side(other)).entries.first?.rules.first) == ["validated"])
        }
        #expect(try compare(side(nil), side(true)).isClean)
    }

    /// What decides which rows a table takes or a view shows, on each engine.
    @Test(arguments: [
        (SchemaSnapshot.Engine.sqlite, "STRICT"), (.sqlite, "USING fts5(a, tokenize = 'porter')"), (.postgres, "ROW LEVEL SECURITY"),
        (.postgres, "security_invoker=true"), (.mysql, "WITH CASCADED CHECK OPTION"), (.mariadb, "WITH SYSTEM VERSIONING"),
    ])
    func theOptionsOfATableOrViewAreCompared(engine: SchemaSnapshot.Engine, option: String) throws {
        func table(_ options: [String]?) -> [SchemaSnapshot.Object] {
            var rules = TableRules()
            rules.options = options
            return [Compared.table("t", [Compared.column("a")], rules: rules)]
        }
        let result = try compare(engine, table([option]), table(nil))
        let change = try #require(result.entries.first?.rules.first)
        #expect(result.differences == 1 && !result.isClean && change.part == .table && change.facts.first?.before == option)
        #expect(try compare(engine, table([option]), table([option])).differences == 0)
        // Nor may one that was not read pass for none.
        var unread = TableRules()
        unread.unknown = ["options"]
        let half = try compare(engine, table([option]), [Compared.table("t", [Compared.column("a")], rules: unread)])
        #expect(half.entries.first?.outcome == .notCompared && !half.isClean)
    }

    /// Disabled on SQL Server, never finished on PostgreSQL, invisible or
    /// ignored on MySQL and MariaDB. The index of a constraint too, which
    /// then no longer has to be unique.
    @Test func anIndexTheServerDoesNotUseIsDifferent() throws {
        func table(isUsed: Bool) -> [SchemaSnapshot.Object] {
            var index = TableRules.Index(name: "k", method: "btree", isUnique: true, parts: [.init("a")])
            index.isValid = isUsed ? nil : false
            let key = TableRules.Constraint(name: "k", kind: .unique, columns: ["a"])
            return [Compared.table("t", [Compared.column("a")], rules: TableRules(constraints: [key], indexes: [index]))]
        }
        for isUsed in [true, false] {
            let result = try compare(table(isUsed: isUsed), table(isUsed: !isUsed))
            #expect(facts(result.entries.first?.rules.first) == ["valid"] && !result.isClean)
            #expect(try compare(table(isUsed: isUsed), table(isUsed: isUsed)).isClean)
        }
    }

    /// Of the properties of an index only those that decide which rows the
    /// table takes.
    @Test(arguments: [(SchemaSnapshot.Engine.postgres, "NULLS NOT DISTINCT"), (.sqlserver, "IGNORE_DUP_KEY = ON")])
    func whatAUniqueIndexTakesIsCompared(engine: SchemaSnapshot.Engine, property: String) throws {
        func table(_ properties: [String]?, constraint: String? = nil) -> [SchemaSnapshot.Object] {
            var index = TableRules.Index(name: "k", method: "btree", isUnique: true, parts: [.init("a")])
            index.properties = properties
            let key = constraint.map { TableRules.Constraint(name: "k", kind: .unique, columns: ["a"], definition: $0) }
            return [Compared.table("t", [Compared.column("a")], rules: TableRules(constraints: key.map { [$0] } ?? [], indexes: [index]))]
        }
        let result = try compare(engine, table(["WITH (fillfactor=70)", property]), table(["TABLESPACE fast"]))
        let change = try #require(result.entries.first?.rules.first)
        #expect(facts(change) == ["properties"] && change.facts.first?.before == property && change.facts.first?.after == nil)
        #expect(try compare(engine, table(["COMMENT"]), table(nil)).isClean)
        // PostgreSQL says it in the constraint of that index as well.
        let keys = try compare(
            engine, table([property], constraint: "UNIQUE NULLS NOT DISTINCT (a)"), table(nil, constraint: "UNIQUE (a)")
        )
        #expect(keys.entries.first?.rules.map(\.part) == [.unique])
    }

    /// The space is in the text and not between two words.
    @Test(arguments: [SchemaSnapshot.Engine.mysql, .mariadb])
    func aQuoteBehindABackslashDoesNotEndAText(engine: SchemaSnapshot.Engine) throws {
        let one = [Compared.view("v", in: "shop", #"SELECT 'it\'s  here' AS a"#)]
        let other = [Compared.view("v", in: "shop", #"SELECT 'it\'s here' AS a"#)]
        #expect(try compare(engine, one, other).entries.first?.rules.map(\.part) == [.viewQuery])
        #expect(try compare(engine, one, one).isClean)
    }

    /// The rules of SQL Server have no index of type XML, spatial or JSON.
    @Test func anIndexThatTheRulesLeaveOutIsCompared() throws {
        func side(_ columns: [String]?) -> [SchemaSnapshot.Object] {
            let known = SchemaDefinition.Index(name: "by_name", unique: false, columns: ["name"])
            let place = columns.map { SchemaDefinition.Index(name: "by_place", unique: false, columns: $0) }
            let rules = TableRules(indexes: [.init(name: "by_name", method: "NONCLUSTERED", isUnique: false, parts: [.init("name")])])
            let definition = SchemaDefinition(
                columns: ["name", "place", "area"].map { Compared.column($0) }, indexes: [known] + (place.map { [$0] } ?? [])
            )
            return [SchemaSnapshot.Object(key: SchemaObjectKey(database: "dbo", name: "t", kind: "table"), definition: definition, rules: rules)]
        }
        let missing = try compare(.sqlserver, side(["place"]), side(nil))
        #expect(missing.entries.first?.definition?.indexesRemoved == ["by_place"] && missing.entries.first?.rules == [])
        let changed = try compare(.sqlserver, side(["place"]), side(["area"]))
        let entry = try #require(changed.entries.first)
        #expect(entry.definition?.indexesChanged.map(\.name) == ["by_place"])
        #expect(changed.compared(entry, on: .source)?.definition?.indexes.map(\.name) == ["by_place"])
        #expect(try compare(.sqlserver, side(["place"]), side(["place"])).isClean)
    }

    /// On SQLite the definition of a table has no generated column.
    @Test func theTypeOfAGeneratedColumnIsCompared() throws {
        func rules(_ declared: String) -> TableRules {
            var total = TableRules.Column(name: "total")
            (total.expression, total.generation, total.declared) = ("(a * 2)", .stored, declared)
            return TableRules(columns: [total])
        }
        func side(_ declared: String) -> [SchemaSnapshot.Object] { [Compared.table("t", in: "main", [Compared.column("a")], rules: rules(declared))] }
        let result = try compare(.sqlite, side("INTEGER"), side("TEXT NOT NULL"))
        let change = try #require(result.entries.first?.rules.first)
        #expect(change.name == "total" && facts(change) == ["type"])
        #expect(change.facts.first?.before == "integer" && change.facts.first?.after == "text not null")
        #expect(try compare(.sqlite, side("INTEGER"), side("integer")).isClean)
        // The history keeps no such type, so it has none to tell of.
        #expect(TableRuleChange.all(from: rules("INTEGER"), to: rules("TEXT")).isEmpty)
    }

    /// Read as ending at the quote, the text would leave a comment behind it,
    /// which counts for nothing.
    @Test(arguments: [SchemaSnapshot.Engine.mysql, .mariadb])
    func whatFollowsAQuoteBehindABackslashIsNoComment(engine: SchemaSnapshot.Engine) throws {
        func side(_ text: String) -> [SchemaSnapshot.Object] {
            let check = TableRules.Constraint(name: "c", kind: .check, definition: "(`x` <> \(text))")
            var made = TableRules.Column(name: "x")
            (made.expression, made.generation) = ("concat(`y`,\(text))", .stored)
            return [Compared.table("t", in: "shop", [Compared.column("x", "text")], rules: TableRules(columns: [made], constraints: [check]))]
        }
        let one = side(#"'it\'s -- a'"#), other = side(#"'it\'s -- b'"#)
        let changes = try compare(engine, one, other).entries.first?.rules ?? []
        #expect(changes.map(\.part) == [.check, .column], "\(changes)")
        #expect(try compare(engine, one, one).isClean)
    }

    /// SQLite and SQL Server keep them.
    @Test(arguments: [SchemaSnapshot.Engine.sqlite, .sqlserver])
    func aCommentInAQueryCanBeIgnored(engine: SchemaSnapshot.Engine) throws {
        let one = [Compared.view("v", in: "main", "SELECT id -- the key\nFROM t")]
        let other = [Compared.view("v", in: "main", "SELECT id /* a key */ FROM t")]
        #expect(try compare(engine, one, other).differences == 1)
        #expect(try compare(engine, one, other, .init(ignored: [.comments])).isClean)
        let glued = [Compared.view("v", in: "main", "SELECT id/**/no FROM t")], word = [Compared.view("v", in: "main", "SELECT idno FROM t")]
        #expect(try compare(engine, glued, word, .init(ignored: [.comments])).differences == 1)
        let changed = [Compared.view("v", in: "main", "SELECT no FROM t")]
        #expect(try compare(engine, one, changed, .init(ignored: [.comments])).differences == 1)
    }

    @Test func thatNoRenameWasLookedForIsKnown() throws {
        func side(_ prefix: String, _ count: Int) -> [SchemaSnapshot.Object] {
            (0..<count).map { Compared.table("\(prefix)\($0)", ["a", "b", "c"].map { Compared.column($0) }) }
        }
        let many = try compare(side("old", 201), side("new", 200))
        #expect(many.isWithoutTableRenames && many.entries.allSatisfy { $0.suggestions.isEmpty })
        let few = try compare(side("old", 2), side("new", 2))
        #expect(!few.isWithoutTableRenames && few.entries.contains { !$0.suggestions.isEmpty })
    }

    @Test func aDifferentQueryOfAViewIsReported() throws {
        let result = try compare([Compared.view("v", "SELECT 1")], [Compared.view("v", "SELECT 2")])
        #expect(result.entries.first?.rules.first?.part == .viewQuery && result.differences == 1)
        #expect(try compare([Compared.view("v", "SELECT  1")], [Compared.view("v", "SELECT\n1")]).differences == 0)
    }

    /// MySQL and MariaDB list a unique index as a constraint too.
    @Test func anIndexThatBecameUniqueIsOneDifference() throws {
        func side(_ isUnique: Bool, _ name: String = "i") -> [SchemaSnapshot.Object] {
            let index = TableRules.Index(name: name, method: "BTREE", isUnique: isUnique, parts: [.init("a")])
            let constraints = isUnique ? [TableRules.Constraint(name: name, kind: .unique, columns: ["a"])] : []
            return [Compared.table("t", [Compared.column("a")], rules: TableRules(constraints: constraints, indexes: [index]))]
        }
        for engine in [SchemaSnapshot.Engine.mysql, .mariadb] {
            for (one, other) in [(false, true), (true, false)] {
                let rules = try compare(engine, side(one), side(other)).entries.first?.rules ?? []
                #expect(rules.map(\.part) == [.index] && facts(rules.first) == ["unique"], "\(rules)")
                let renamed = try compare(engine, side(one), side(other, "j")).entries.first?.rules ?? []
                #expect(renamed.map(\.part) == [.index] && facts(renamed.first) == ["name", "unique"], "\(renamed)")
            }
        }
        // On PostgreSQL a unique index and a unique constraint are two things.
        #expect(try compare(side(false), side(true)).entries.first?.rules.map(\.part) == [.unique, .index])
    }

    /// The server keeps an index for each, under the same name.
    @Test func aPrimaryKeyAndItsIndexAreOneDifference() throws {
        func table(_ columns: [String]) -> SchemaSnapshot.Object {
            let rules = columns.isEmpty ? TableRules() : TableRules(
                constraints: [.init(name: "t_pkey", kind: .primaryKey, columns: columns)],
                indexes: [.init(name: "t_pkey", method: "btree", isUnique: true, parts: columns.map { .init($0) })]
            )
            return Compared.table("t", ["a", "b"].map { Compared.column($0, key: columns.contains($0)) }, rules: rules)
        }
        let pairs: [([String], [String])] = [(["a"], ["a", "b"]), (["a"], []), ([], ["a"])]
        for (one, other) in pairs {
            let entry = try #require(try compare([table(one)], [table(other)]).entries.first)
            #expect(entry.rules.map(\.part) == [.primaryKey] && entry.definition == nil, "\(one) \(other)")
        }
    }

    /// A MySQL column names its collation only when it is not the table's.
    @Test func theCollationOfATableCountsForItsColumns() throws {
        func table(_ collation: String) -> [SchemaSnapshot.Object] {
            var rules = TableRules()
            rules.collation = collation
            return [Compared.table("t", [Compared.column("id", "int"), Compared.column("name", "varchar(20)")], rules: rules)]
        }
        let entry = try #require(try compare(.mysql, table("utf8mb4_bin"), table("utf8mb4_0900_ai_ci")).entries.first)
        #expect(entry.rules.map(\.name) == ["name"] && facts(entry.rules.first) == ["collation"])
        #expect(try compare(.mysql, table("utf8_general_ci"), table("utf8mb3_general_ci")).differences == 0)
        #expect(try compare(.mysql, table("utf8mb4_bin"), table("utf8mb4_0900_ai_ci"), .init(ignored: [.collation])).differences == 0)
    }

    /// A SQL Server column names its collation only when it is not that of the
    /// database.
    @Test func theCollationOfADatabaseCountsForItsColumns() throws {
        func side(_ collation: String?, own: String? = nil) -> SchemaSnapshot {
            var name = TableRules.Column(name: "name")
            name.collation = own
            let columns = [Compared.column("id", "int"), Compared.column("name", "nvarchar(20)")]
            let rules = TableRules(columns: own == nil ? [] : [name])
            return Compared.snapshot(.sqlserver, [Compared.table("t", in: "dbo", columns, rules: rules)], collation: collation)
        }
        let differing = try SchemaComparison(source: side("Latin1_General_CI_AS"), target: side("Latin1_General_BIN2"))
        let entry = try #require(differing.entries.first)
        #expect(entry.rules.map(\.name) == ["name"] && facts(entry.rules.first) == ["collation"])
        #expect(try SchemaComparison(source: side("Latin1_General_CI_AS"), target: side("Latin1_General_CI_AS")).isClean)
        // The same collation, which only one side has to name.
        #expect(try SchemaComparison(source: side("A"), target: side("B", own: "A")).isClean)
        let unread = try SchemaComparison(source: side("A"), target: side(nil))
        #expect(unread.differences == 0 && unread.doubts == [.collations(source: "A", target: nil)])
    }

    /// PostgreSQL has it at the database alone, so it is said once and not at
    /// every column.
    @Test func otherDefaultsOfTwoDatabasesAreADoubt() throws {
        let objects = [Compared.table("t", [Compared.column("name", "text")])]
        let (one, other) = (Compared.snapshot(.postgres, objects), Compared.snapshot(.postgres, objects, collation: "en_US.UTF-8"))
        let result = try SchemaComparison(source: one, target: other)
        #expect(!result.isClean && result.doubts == [.collations(source: "C", target: "en_US.UTF-8")])
        #expect(try SchemaComparison(source: one, target: other, settings: .init(ignored: [.collation])).isClean)
        #expect(try SchemaComparison(source: one, target: one).isClean)
    }

    @Test func whatIsIgnoredIsNoDifference() throws {
        var comment = TableRules.Column(name: "a")
        comment.comment = "in cents"
        let index = TableRules.Index(name: "i", method: "btree", isUnique: false, parts: [.init("a")])
        let renamed = TableRules.Index(name: "j", method: "btree", isUnique: false, parts: [.init("a")])
        let one = [Compared.table("t", [Compared.column("a"), Compared.column("b")], rules: TableRules(indexes: [index]))]
        let other = [Compared.table("t", [Compared.column("b"), Compared.column("a")], rules: TableRules(columns: [comment], indexes: [renamed]))]
        let entry = try #require(try compare(one, other).entries.first)
        #expect(entry.definition?.columnsReordered == true && entry.rules.map(\.part) == [.index, .column])
        #expect(try compare(one, other, .init(ignored: [.columnOrder, .comments, .names])).differences == 0)
        #expect(try compare(one, other, .init(ignored: [.columnOrder, .comments])).differences == 1)
    }

    // MARK: Not compared

    /// These servers leave out a table or a check without a word.
    @Test(arguments: SchemaSnapshot.Engine.allCases)
    func anAccountThatMayNotSeeEverythingIsADoubt(engine: SchemaSnapshot.Engine) throws {
        func side(_ seesEverything: Bool?) -> SchemaSnapshot {
            SchemaSnapshot(
                engine: engine, version: "1", readAt: Date(timeIntervalSince1970: 0), schemas: ["public"],
                objects: [Compared.table("t", [Compared.column("a")])],
                facts: seesEverything.map { CatalogFacts(database: "shop", collation: "C", seesEverything: $0) }
            )
        }
        #expect(try SchemaComparison(source: side(true), target: side(true)).isClean)
        let doubts = try SchemaComparison(source: side(true), target: side(false)).doubts
        #expect(doubts == (engine.hidesObjectsWithoutRights ? [.rights([.target])] : []))
        let unread = try SchemaComparison(source: side(nil), target: side(nil))
        #expect(unread.isClean == (engine == .sqlite))
    }

    /// Nothing that was not read may pass for equal.
    @Test func whatWasNotReadIsNeverEqual() throws {
        let columns = [Compared.column("a")]
        var check = TableRules.Constraint(name: "c", kind: .check)
        check.unknown = ["definition"]
        var column = TableRules.Column(name: "a")
        column.unknown = ["expression"]
        var index = TableRules.Index(name: "i", method: nil, isUnique: false, parts: [.init("a")])
        index.unknown = ["filter"]
        let hidden = Compared.key("k", ["a"], to: "", isTargetKnown: false)
        let cases: [(SchemaSnapshot.Object, String?, String?)] = [
            (Compared.table("t", columns, unread: .refused("no")), nil, nil), (Compared.table("t", columns, unread: .noAnswer), nil, nil),
            (Compared.table("t", columns, rules: nil), nil, "rules"),
            (Compared.table("t", columns, rules: TableRules(unknown: ["constraints"])), nil, "constraints"),
            (Compared.table("t", columns, rules: TableRules(unknown: ["checks"])), nil, "checks"),
            (Compared.table("t", columns, rules: TableRules(constraints: [check])), "c", "definition"),
            (Compared.table("t", columns, rules: TableRules(columns: [column])), "a", "expression"),
            (Compared.table("t", columns, rules: TableRules(indexes: [index])), "i", "filter"),
            (Compared.table("t", columns, rules: TableRules(foreignKeys: [hidden])), "k", "references"),
            (Compared.view("t", nil), nil, "view_text"),
        ]
        for (object, part, fact) in cases {
            let result = try compare([object], [object])
            let entry = try #require(result.entries.first)
            #expect(entry.outcome == .notCompared && !result.isComplete, "\(fact ?? "all")")
            for side in SchemaComparison.Side.allCases {
                let gap = SchemaComparison.Gap(side: side, part: part, fact: fact)
                #expect(entry.gaps.contains(gap))
            }
        }
        // A side that has it does not make up for the other one.
        for sides in [(nil, "SELECT 1"), ("SELECT 1", nil)] as [(String?, String?)] {
            let result = try compare([Compared.view("v", sides.0)], [Compared.view("v", sides.1)])
            #expect(result.entries.first?.outcome == .notCompared && result.differences == 0)
        }
    }

    @Test func aDefaultThatOneSideHidesIsNotCompared() throws {
        var column = TableRules.Column(name: "a")
        column.unknown = ["default"]
        let hidden = Compared.table("t", [Compared.column("a")], rules: TableRules(columns: [column]))
        let shown = Compared.table("t", [Compared.column("a", default: "((0))")])
        for (one, other) in [(hidden, shown), (shown, hidden)] {
            let entry = try #require(try compare(.sqlserver, [one], [other]).entries.first)
            #expect(entry.outcome == .notCompared && entry.gaps.map(\.fact) == ["default"])
        }
    }

    /// What is not known speaks for no rename and against none.
    @Test func aRenameIsOfferedBesideADefaultThatIsKeptBack() throws {
        let one = Compared.table("t", [Compared.column("id"), Compared.column("smtp_pass", "text", default: TableRules.keptBack)])
        let other = Compared.table("t", [Compared.column("id"), Compared.column("smtp_password", "text", default: "'x7Kq'::text")])
        #expect(try compare([one], [other]).entries.first?.suggestions.map(\.target) == ["smtp_password"])
    }

    @Test func anObjectThatIsOnlyOnOneSideIsCertainWithoutItsDetails() throws {
        let result = try compare([Compared.table("t", [], unread: .refused("no"))], [])
        #expect(result.count(.onlyInSource) == 1 && result.isComplete)
    }

    @Test func differentEnginesAreRefused() {
        #expect(throws: SchemaComparison.Failure.differentEngines(.mysql, .mariadb)) {
            try SchemaComparison(source: Compared.snapshot(.mysql, []), target: Compared.snapshot(.mariadb, []))
        }
    }

    // MARK: Renames

    @Test func aRenameIsOfferedAndCountsOnlyOnceConfirmed() throws {
        func customers(_ column: String) -> SchemaSnapshot.Object {
            Compared.table("customers", [Compared.column("id"), Compared.column(column, "text"), Compared.column("note", "text")], rules: TableRules(
                constraints: [.init(name: "c", kind: .check, definition: "CHECK ((\(column) <> ''::text))")],
                indexes: [.init(name: "i", method: "btree", isUnique: true, parts: [.init(column)])]
            ))
        }
        let (old, new) = ([customers("email")], [customers("email_address")])
        let rename = Rename(schema: "public", table: "customers", column: "email", target: "email_address")
        let entry = try #require(try compare(old, new).entries.first)
        #expect(entry.definition?.columnsRemoved == ["email"] && entry.definition?.columnsAdded == ["email_address"])
        #expect(entry.suggestions == [rename])
        let confirmed = try compare(old, new, .init(renames: [rename]))
        #expect(confirmed.differences == 0 && confirmed.entries.first?.suggestions == [])
        #expect(try compare(old, new, .init(declined: [rename])).entries.first?.suggestions == [])
    }

    @Test func aRenamedTableIsFollowedByWhatRefersToIt() throws {
        func shop(_ name: String) -> [SchemaSnapshot.Object] {
            let columns = [Compared.column("id"), Compared.column("name", "text"), Compared.column("city", "text")]
            return [
                Compared.table(name, columns),
                Compared.table("orders", [Compared.column("customer_id")], rules: TableRules(foreignKeys: [Compared.key(to: name)])),
                Compared.view("v", "SELECT \(name).id FROM public.\(name)"),
            ]
        }
        let result = try compare(shop("customers"), shop("clients"))
        let rename = Rename(schema: "public", table: "customers", target: "clients")
        #expect(result.entries.first { $0.id.name == "customers" }?.suggestions == [rename])
        #expect(result.count(.onlyInSource) == 1 && result.count(.onlyInTarget) == 1 && result.count(.different) == 2)
        let confirmed = try compare(shop("customers"), shop("clients"), .init(renames: [rename]))
        #expect(confirmed.differences == 0 && confirmed.entries.count == 3)
        #expect(confirmed.entries.first { $0.id.name == "customers" }?.targetName == "clients")
    }

    /// The table `status` with a column of its name became `state` and got a
    /// column of the new name. A view that reads the one column is not the
    /// view that reads the other, in whatever form a server writes them.
    @Test func aColumnThatIsCalledLikeARenamedTableIsNotTheTable() throws {
        let cases: [(engine: SchemaSnapshot.Engine, old: (text: String, release: String), new: (text: String, release: String))] = [
            (.postgres, (" SELECT status.status AS code FROM public.status;", "15"), (" SELECT state AS code FROM public.state;", "16")),
            (.postgres, (" SELECT status AS code FROM public.status;", "16"), (" SELECT state.state AS code FROM public.state;", "15")),
            (.postgres, (" SELECT status AS code FROM public.status;", "16"), (" SELECT state AS code FROM public.state;", "16")),
            (.mysql, ("select `status`.`status` AS `code` from `status`", "8.4"), ("select `state`.`state` AS `code` from `state`", "8.4")),
        ]
        for (engine, old, new) in cases {
            let status = [
                Compared.table("status", [Compared.column("id"), Compared.column("status", "text")]),
                Compared.view("v", old.text, release: old.release),
            ]
            let state = [
                Compared.table("state", [Compared.column("id"), Compared.column("status", "text"), Compared.column("state", "text")]),
                Compared.view("v", new.text, release: new.release),
            ]
            let there = try compare(engine, status, state, .init(renames: [Rename(schema: "public", table: "status", target: "state")]))
            let back = try compare(engine, state, status, .init(renames: [Rename(schema: "public", table: "state", target: "status")]))
            for result in [there, back] {
                #expect(result.entries.count == 2, "\(old.text)")
                let view = try #require(result.entries.first { $0.id.name == "v" })
                #expect(view.outcome == .different && view.rules.map(\.part) == [.viewQuery], "\(old.text)")
            }
        }
    }

    // MARK: Upper and lower case

    /// A table with everything that names one of its columns.
    private func shouted(_ table: String, _ column: String, index: String) -> [SchemaSnapshot.Object] {
        let columns = [Compared.column(column, "int"), Compared.column("note", "text")]
        let rules = TableRules(
            constraints: [.init(name: "positive", kind: .check, definition: "(`\(column)` > 0)")],
            indexes: [.init(name: index, method: "BTREE", isUnique: false, parts: [.init(column)])]
        )
        return [
            Compared.table(table, in: "shop", columns, rules: rules),
            Compared.table("lines", in: "shop", [Compared.column("order_id", "int")], rules: TableRules(
                foreignKeys: [Compared.key("k", ["order_id"], to: table, in: "shop", [column])]
            )),
            Compared.view("v", in: "shop", "select `\(table)`.`note` from `\(table)`"),
        ]
    }

    @Test(arguments: [SchemaSnapshot.Engine.mysql, .mariadb, .sqlite])
    func aNameInAnotherCaseIsOneNameAndListed(engine: SchemaSnapshot.Engine) throws {
        let one = shouted("Orders", "Id", index: "By_Id"), other = shouted("orders", "id", index: "by_id")
        let result = try compare(engine, one, other)
        #expect(result.entries.count == 3 && result.differences == 1 && !result.isClean, "\(result.entries.map(\.rules))")
        let entry = try #require(result.entries.first { $0.id.name == "Orders" })
        #expect(entry.outcome == .different && entry.definition == nil && entry.targetName == "orders" && entry.suggestions.isEmpty)
        #expect(entry.rules.map(\.part) == [.index, .table, .column] && entry.rules.allSatisfy { facts($0) == ["name"] })
        #expect(entry.rules.last?.facts.first?.before == "Id" && entry.rules.last?.facts.first?.after == "id")
        #expect(try compare(engine, one, other, .init(ignored: [.nameCase])).isClean)
    }

    /// Beside another difference of the same thing.
    @Test func aNameInAnotherCaseIsListedOnce() throws {
        func table(_ column: String, _ type: String, _ comment: String, isUnique: Bool) -> [SchemaSnapshot.Object] {
            var rule = TableRules.Column(name: column)
            rule.comment = comment
            let index = TableRules.Index(name: column, method: "BTREE", isUnique: isUnique, parts: [.init(column), .init(isUnique ? "a" : "b")])
            return [Compared.table("t", [Compared.column(column, type)], rules: TableRules(columns: [rule], indexes: [index]))]
        }
        let result = try compare(.mysql, table("Id", "int", "one", isUnique: true), table("id", "bigint", "two", isUnique: false))
        let entry = try #require(result.entries.first)
        #expect(entry.definition?.columnsChanged.map(\.name) == ["Id"] && entry.definition?.columnsAdded == [])
        #expect(entry.rules.map(\.part) == [.index, .column])
        #expect(entry.rules.map { facts($0) } == [["name", "columns", "unique"], ["name", "comment"]])
    }

    /// Where the engine keeps both names apart, or a side has both.
    @Test func namesThatAreTwoAreNotPaired() throws {
        let one = [Compared.table("t", [Compared.column("Id"), Compared.column("a", "text")])]
        let other = [Compared.table("t", [Compared.column("id"), Compared.column("a", "text")])]
        let entry = try #require(try compare(one, other).entries.first)
        #expect(entry.definition?.columnsRemoved == ["Id"] && entry.definition?.columnsAdded == ["id"])
        let both = [Compared.table("Orders", [Compared.column("a")]), Compared.table("orders", [Compared.column("b")])]
        let shouting = try compare(.mysql, both, [Compared.table("ORDERS", [Compared.column("a")])])
        #expect(shouting.count(.onlyInSource) == 2 && shouting.count(.onlyInTarget) == 1)
        // The collation of a database of SQL Server decides.
        func side(_ objects: [SchemaSnapshot.Object], _ collation: String) -> SchemaSnapshot {
            Compared.snapshot(.sqlserver, objects, collation: collation)
        }
        for (collation, isOne) in [("Latin1_General_CI_AS", true), ("Latin1_General_CS_AS", false)] {
            let result = try SchemaComparison(source: side(one, collation), target: side(other, collation))
            #expect((result.entries.first?.definition == nil) == isOne)
        }
    }

    /// The names are one for the comparison of the objects, and two in a text
    /// that can mean something else by them.
    @Test(arguments: [Set<SchemaComparison.Ignorable>(), [.nameCase]])
    func aNameInAnotherCaseMakesNoOtherTextEqual(ignored: Set<SchemaComparison.Ignorable>) throws {
        let settings = SchemaComparison.Settings(ignored: ignored)
        func outcome(_ one: [SchemaSnapshot.Object], _ other: [SchemaSnapshot.Object]) throws -> SchemaComparison.Outcome? {
            try compare(.mysql, one, other, settings).entries.first { $0.id.name == "v" }?.outcome
        }
        // A column of a third table does not make two tables one.
        func side(_ name: String) -> [SchemaSnapshot.Object] {
            let both = ["Status", "status"].map { Compared.table($0, in: "shop", [Compared.column("id", "int")]) }
            let third = Compared.table("third", in: "shop", [Compared.column(name, "int")])
            return both + [third, Compared.view("v", in: "shop", "select `\(name)`.`id` from `\(name)`")]
        }
        #expect(try outcome(side("Status"), side("status")) == .different)
        // Nor does a table of one database those of another one.
        func databases(_ name: String) -> [SchemaSnapshot.Object] {
            let both = ["Orders", "orders"].map { Compared.table($0, in: "old", [Compared.column("id", "int")]) }
            let view = Compared.view("v", in: "old", "select `old`.`\(name)`.`id` from `old`.`\(name)`")
            return both + [view, Compared.table(name, in: "shop", [Compared.column("id", "int")])]
        }
        #expect(try outcome(databases("Orders"), databases("orders")) == .different)
        // A database that was not read can have both.
        func elsewhere(_ name: String) -> [SchemaSnapshot.Object] {
            let view = Compared.view("v", in: "shop", "select `far`.`\(name)`.`id` from `far`.`\(name)`")
            return [view, Compared.table("third", in: "shop", [Compared.column(name, "int")])]
        }
        #expect(try outcome(elsewhere("Status"), elsewhere("status")) == .different)
    }

    /// SQLite inserts `Active` for `DEFAULT "Active"`, whatever else has the
    /// name.
    @Test func aWordInADefaultOfSQLiteIsAText() throws {
        func side(_ column: String, _ value: String) -> [SchemaSnapshot.Object] {
            [Compared.table("t", in: "main", [Compared.column(column, "int"), Compared.column("state", "text", default: value)])]
        }
        func isStateListed(_ result: SchemaComparison) -> Bool {
            result.entries.first?.definition?.columnsChanged.map(\.name) == ["state"]
        }
        for (one, other) in [("\"Active\"", "\"active\""), ("Active", "active")] {
            let result = try compare(.sqlite, side("Active", one), side("active", other), .init(ignored: [.nameCase]))
            #expect(isStateListed(result), "\(one)")
        }
        let rename = Rename(schema: "main", table: "t", column: "open", target: "active")
        #expect(isStateListed(try compare(.sqlite, side("open", "open"), side("active", "active"), .init(renames: [rename]))))
        #expect(try compare(.sqlite, side("Active", "\"x\""), side("active", "\"x\""), .init(ignored: [.nameCase])).isClean)
    }

    /// `state <> "Active"` compares with a text where the table has no such
    /// column.
    @Test func aTextInACheckOfSQLiteIsNoTable() throws {
        func side(_ name: String, _ column: String) -> [SchemaSnapshot.Object] {
            let check = TableRules.Constraint(name: "c", kind: .check, definition: "CHECK (state <> \"\(name)\")")
            let columns = [Compared.column(column, "int"), Compared.column("state", "text")]
            return [
                Compared.table(name, in: "main", [Compared.column("id", "int")]),
                Compared.table("t", in: "main", columns, rules: TableRules(constraints: [check])),
            ]
        }
        let settings = SchemaComparison.Settings(ignored: [.nameCase])
        let result = try compare(.sqlite, side("Active", "id"), side("active", "id"), settings)
        #expect(result.entries.first { $0.id.name == "t" }?.rules.map(\.part) == [.check])
        // Its own column is one.
        #expect(try compare(.sqlite, side("Active", "Active"), side("active", "active"), settings).isClean)
    }

    /// SQLite folds the letters of ASCII alone.
    @Test func onlyTheCaseThatTheEngineIgnoresIsIgnored() throws {
        func side(_ name: String) -> [SchemaSnapshot.Object] {
            let index = TableRules.Index(name: name, method: nil, isUnique: false, parts: [.init("a")])
            return [Compared.table("t", in: "main", [Compared.column("a")], rules: TableRules(indexes: [index]))]
        }
        let settings = SchemaComparison.Settings(ignored: [.nameCase])
        let result = try compare(.sqlite, side("\u{C9}"), side("\u{E9}"), settings)
        #expect(facts(result.entries.first?.rules.first) == ["name"])
        #expect(try compare(.sqlite, side("E"), side("e"), settings).isClean)
        #expect(try compare(.mysql, side("\u{C9}"), side("\u{E9}"), settings).isClean)
    }

    /// Beside renames that were confirmed.
    @Test func aConfirmedRenameGoesBeforeTheCase() throws {
        let one = [Compared.table("Orders", [Compared.column("Id"), Compared.column("total")])]
        let other = [Compared.table("sales", [Compared.column("id"), Compared.column("sum")])]
        let result = try compare(.mysql, one, other, .init(renames: [
            Rename(schema: "public", table: "Orders", target: "sales"), Rename(schema: "public", table: "Orders", column: "total", target: "sum"),
        ]))
        let entry = try #require(result.entries.first)
        #expect(result.entries.count == 1 && entry.definition == nil)
        #expect(entry.rules.map(\.part) == [.column] && entry.rules.first?.name == "Id")
    }

    /// A saved answer can be older than a table that took the old name since.
    /// Every object of the target must still be in the result.
    @Test func aRenameOntoATakenNameIsNotApplied() throws {
        let columns = [Compared.column("id"), Compared.column("a"), Compared.column("b")]
        let source = [Compared.table("customers", columns)]
        let target = [Compared.table("clients", columns), Compared.table("customers", columns)]
        let table = Rename(schema: "public", table: "customers", target: "clients")
        let both = try compare(source, target, .init(renames: [table]))
        #expect(both.entries.map(\.id.name) == ["clients", "customers"] && both.count(.onlyInTarget) == 1)
        let two = try compare(source, [target[0], Compared.table("buyers", columns)], .init(renames: [
            table, Rename(schema: "public", table: "customers", target: "buyers"),
        ]))
        #expect(two.entries.count == 2 && two.count(.onlyInTarget) == 1)
        let column = Rename(schema: "public", table: "customers", column: "a", target: "b")
        #expect(try compare(source, [target[1]], .init(renames: [column])).differences == 0)
        // Of a renamed table.
        let moved = Compared.table("clients", [Compared.column("id"), Compared.column("a"), Compared.column("c")])
        let last = Rename(schema: "public", table: "customers", column: "b", target: "c")
        #expect(try compare(source, [moved], .init(renames: [table, last])).differences == 0)
    }

    /// A key can be there without its parent, and SQLite then has no spelling
    /// of the catalog and no primary key to go by.
    @Test func aKeyWhoseParentIsMissingOnOneSideIsTheSame() throws {
        func orders(to table: String, _ columns: [String]) -> SchemaSnapshot.Object {
            var key = Compared.key(nil, to: table, in: nil)
            key.referencedColumns = columns
            return Compared.table("orders", in: nil, [Compared.column("customer_id")], rules: TableRules(foreignKeys: [key]))
        }
        let parent = Compared.table("legacy", in: nil, [Compared.column("id", key: true), Compared.column("code")], rules: TableRules(
            constraints: [.init(name: nil, kind: .primaryKey, columns: ["id"])]
        ))
        for (table, columns, isSame) in [
            ("Legacy", ["ID"], true), ("Legacy", [], true), ("Legacy", ["code"], false), ("other", ["id"], false),
        ] as [(String, [String], Bool)] {
            for isTurned in [false, true] {
                let without = [orders(to: table, columns)], with = [orders(to: "legacy", ["id"]), parent]
                let result = try compare(.sqlite, isTurned ? with : without, isTurned ? without : with)
                let entry = try #require(result.entries.first { $0.id.name == "orders" })
                #expect(entry.rules.isEmpty == isSame, "\(table) \(columns): \(entry.rules)")
            }
        }
    }

    /// What the screen shows of a definition marks nothing that was not
    /// counted as different.
    @Test func theComparedObjectsAreSpelledAlike() throws {
        let settings = SchemaComparison.Settings(sourceSchemas: ["dev"], targetSchemas: ["staging"])
        let result = try compare(shop(in: "dev"), shop(in: "staging"), settings)
        for entry in result.entries {
            let one = try #require(result.compared(entry, on: .source)), other = try #require(result.compared(entry, on: .target))
            #expect(one.definition == other.definition && one.rules == other.rules, "\(entry.id.name)")
            #expect(entry.changes.isEmpty)
        }
        let different = try compare([Compared.view("v", "SELECT 1")], [Compared.view("v", "SELECT 2")])
        #expect(different.entries.first?.changes.map(\.kind) == [.rulesChanged])
        #expect(different.entries.first.flatMap { result.compared($0, on: .source)?.key.name } == "v")
    }

    // MARK: - Comments of tables and views

    private var notes: SchemaSnapshot.Object { Compared.table("notes", [Compared.column("id")]) }
    private var recent: SchemaSnapshot.Object { Compared.view("recent", "SELECT notes.id FROM public.notes;") }

    @Test func aTableAndAViewWithOtherCommentsAreDifferent() throws {
        for object in [notes, recent] {
            let result = try compare([Compared.described(object, "A")], [Compared.described(object, "B")])
            let entry = try #require(result.entries.first)
            #expect(entry.outcome == .different && entry.definition == nil && entry.rules.count == 1)
            #expect(entry.rules.first?.part == .table && facts(entry.rules.first) == ["comment"])
            #expect(entry.hasOtherComment && !entry.differsBesidesComment)
            #expect(try compare([Compared.described(object, "A")], [Compared.described(object, "A")]).isClean)
        }
    }

    @Test func commentsAreLeftOutWhenIgnored() throws {
        let one = [Compared.described(notes, "A"), Compared.described(recent, nil)]
        let other = [Compared.described(notes, "B"), Compared.described(recent, nil, isUnknown: true)]
        let result = try compare(one, other, .init(ignored: [.comments]))
        #expect(result.isClean && result.sidesWithoutTableComments.isEmpty)
        for entry in result.entries {
            let rules = SchemaComparison.Side.allCases.map { result.compared(entry, on: $0)?.rules }
            #expect(rules.allSatisfy { $0?.comment == nil && $0?.unknown == nil })
        }
    }

    /// What the server did not give is no difference, and the table is not
    /// called equal.
    @Test func aCommentThatTheServerDidNotGiveIsSaid() throws {
        let hidden = Compared.described(notes, nil, isUnknown: true)
        let result = try compare([Compared.described(notes, "A")], [hidden])
        let entry = try #require(result.entries.first)
        #expect(entry.outcome == .notCompared && entry.gaps.map(\.fact) == ["comment"])
        #expect(result.sidesWithoutTableComments.isEmpty && !result.isClean)
        // Beside a side that never read one it says nothing.
        let old = try compare([notes], [hidden])
        #expect(old.entries.map(\.outcome) == [.equal] && old.entries.first?.gaps.isEmpty == true)
        #expect(old.sidesWithoutTableComments == [.source])
    }

    /// Both are read as having none, which is not the same as not read.
    @Test func sqliteAndViewsOfMySQLCountAsRead() throws {
        let file = [notes, recent].map { Compared.described($0, "") }
        #expect(try compare(.sqlite, file, file).sidesWithoutTableComments.isEmpty)
        let shop = [Compared.described(notes, "A"), Compared.described(recent, "")]
        #expect(try compare(.mysql, shop, shop).sidesWithoutTableComments.isEmpty)
        #expect(try compare(.mysql, shop, [shop[0], recent]).sidesWithoutTableComments == [.target])
    }

    @Test func settingsAreTheSameAfterTheyWereStored() throws {
        let settings = SchemaComparison.Settings(
            sourceSchemas: ["a"], ignored: [.names, .collation], renames: [Rename(schema: nil, table: "t", column: "x", target: "y")]
        )
        #expect(try JSONDecoder().decode(SchemaComparison.Settings.self, from: JSONEncoder().encode(settings)) == settings)
    }
}
