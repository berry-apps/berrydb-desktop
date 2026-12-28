import BerryCore
import BerryDiagram
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

/// The three texts at every level of detail.
private func texts(of model: DiagramModel) -> [String] {
    let details: [DiagramDetail] = [.names, .keys, .all]
    return details.flatMap { detail -> [String] in
        [
            MermaidWriter.text(of: model, detail: detail).text, DBMLWriter.text(of: model, detail: detail).text,
            PlainTextWriter.text(of: model, detail: detail).text,
        ]
    }
}

/// The diagram of `tables` as the app reads it from the server.
private func live(_ introspector: any Introspector, _ tables: [TableRef], isSQLite: Bool = false) async throws -> DiagramModel {
    let details = try await introspector.tableDetails(tables)
    let keys = try await introspector.foreignKeyConstraints(.from(tables))
    return DiagramModel(details: isSQLite ? details.map { $0.markingRowID() } : details, constraints: keys)
}

/// The diagram of the tables that a whole pass over `introspector` stored.
private func stored(
    _ introspector: any Introspector, driverID: String, schema: String? = nil
) async throws -> DiagramModel {
    let store = try BerryStore(path: ":memory:")
    let profile = ConnectionProfile(driverID: driverID, name: "diagram")
    try store.save(profile)
    if let schema { try store.updateSchemaGraphState(profileID: profile.id) { $0.selectedSchemas = "[\"\(schema)\"]" } }
    let landings = Landings()
    let coordinator = HarvestCoordinator(
        store: store, introspector: { _ in introspector }, onRulesRead: { _ in await landings.add() }
    )
    _ = await coordinator.request(.userAction, for: profile.id)
    try await waitUntil { await landings.count == 1 }
    let reader = GraphReader(store: store)
    let tables = try reader.objectKeys(profileID: profile.id).filter { $0.kind == "table" }
    return try reader.diagram(profileID: profile.id, of: tables).model
}

@Suite("Diagram of the stored schema")
struct StoredDiagramTests {
    /// A real file, with a key to a column in other letters, one to a table
    /// that does not exist and a primary key in another order than its table.
    @Test func aSQLiteFileHasTheTextOfTheApp() async throws {
        let path = NSTemporaryDirectory() + "berrydb-diagram-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try SQLiteConnection(path: path)
        for sql in [
            "CREATE TABLE customers (id INTEGER PRIMARY KEY, code TEXT NOT NULL UNIQUE, email TEXT DEFAULT 'zq-default' CHECK (email <> 'zq-check'))",
            "CREATE UNIQUE INDEX customers_email ON customers (email) WHERE email <> 'zq-filter'",
            "CREATE TABLE parts (region TEXT, number INT, PRIMARY KEY (number, region)) WITHOUT ROWID",
            "CREATE TABLE badges (customer_id INTEGER PRIMARY KEY REFERENCES customers (ID) ON DELETE CASCADE, note TEXT)",
            """
            CREATE TABLE orders (
                id INTEGER PRIMARY KEY, customer_id INTEGER NOT NULL REFERENCES CUSTOMERS ON DELETE SET NULL ON UPDATE CASCADE,
                part_number INT, part_region TEXT, lost INT REFERENCES nowhere, UNIQUE (part_number, part_region),
                FOREIGN KEY (part_number, part_region) REFERENCES parts
            )
            """,
            "CREATE UNIQUE INDEX orders_region ON orders (lower(part_region))",
            "CREATE UNIQUE INDEX orders_lost ON orders (lost)",
        ] {
            for try await _ in connection.execute(sql) {}
        }
        let introspector = connection.introspector
        let tables = ["badges", "customers", "orders", "parts"].map { TableRef(name: $0) }
        let shown = try await live(introspector, tables, isSQLite: true)
        let read = try await stored(introspector, driverID: "sqlite")
        await connection.close()

        #expect(texts(of: read) == texts(of: shown))
        #expect(read.relationships.count == 4)
        let all = texts(of: read).joined()
        #expect(all.contains("customers_email") == false && all.contains("orders_region") == false)
        #expect(all.contains("on delete cascade") && all.contains("at most one row here"))
        #expect(all.contains("zq-") == false)
    }

    // MARK: Rules as each server gives them

    private let definition = SchemaDefinition(columns: [
        .init(name: "a", type: "int", nullable: false, defaultValue: nil, primaryKey: true),
        .init(name: "b", type: "int", nullable: true, defaultValue: nil, primaryKey: false),
    ], indexes: [])

    /// `t` with the columns `a` and `b`, `a` its primary key, and the table
    /// `p` of the same shape, that `keys` lead from `t` to.
    private func model(
        driverID: String = "postgres", _ rules: TableRules?, parent: TableRules? = nil,
        keys: [(name: String, columns: [String], referenced: [String])] = []
    ) throws -> DiagramModel {
        let store = try BerryStore(path: ":memory:")
        let profile = ConnectionProfile(driverID: driverID, name: "diagram")
        try store.save(profile)
        let now = Date()
        let names = ["p", "t"]
        let objects = names.map { SchemaListedObject(database: "s", name: $0, kind: "table", fingerprint: nil) }
        let relations = keys.flatMap { key -> [SchemaListedRelation] in
            zip(key.columns, key.referenced).enumerated().map { position, pair in
                SchemaListedRelation(
                    srcDatabase: "s", srcName: "t", srcColumn: pair.0, dstDatabase: "s", dstName: "p", dstColumn: pair.1,
                    constraintName: key.name, keyID: key.name, position: position
                )
            }
        }
        let listing = try store.applySchemaListing(profileID: profile.id, objects: objects, relations: relations, now: now)
        let details = try names.map { name in
            SchemaDetailWrite(
                database: "s", name: name, kind: "table", fingerprint: nil, definitionHash: definition.hash, definition: try definition.json()
            )
        }
        _ = try store.applySchemaDetails(profileID: profile.id, details: details, now: now, changeID: listing.changeID)
        var records: [SchemaRulesRecord] = []
        for (name, given) in [("p", parent), ("t", rules)] {
            guard let given else { continue }
            records.append(SchemaRulesRecord(database: "s", name: name, kind: "table", rules: try given.json()))
        }
        try store.applySchemaRules(profileID: profile.id, rules: records, scope: nil)
        let tables = names.map { SchemaObjectKey(database: "s", name: $0, kind: "table") }
        return try GraphReader(store: store).diagram(profileID: profile.id, of: tables).model
    }

    private func index(
        _ name: String, _ parts: [TableRules.Index.Part] = [.init("b")], _ change: (inout TableRules.Index) -> Void = { _ in }
    ) -> TableRules.Index {
        var made = TableRules.Index(name: name, method: "btree", isUnique: true, parts: parts)
        change(&made)
        return made
    }

    private func uniqueNames(_ model: DiagramModel) -> [String?]? {
        model.tables.first { $0.ref.name == "t" }?.uniqueKeys?.map(\.name)
    }

    /// An index over some rows, over an expression, over the first characters
    /// of a column or out of use says nothing about every row.
    @Test func onlyAnIndexOverEveryRowAndWholeColumnsIsAKey() throws {
        let indexes: [TableRules.Index] = [
            index("t_pkey", [.init("a")]), index("whole", [.init("b", options: "DESC")]) { $0.included = ["a"] },
            index("some_rows") { $0.filter = "b > 0" }, index("unread_filter") { $0.unknown = ["filter"] },
            index("expression", [.init("abs(b)", isExpression: true)]), index("prefix", [.init("b", options: "(10)")]),
            index("out_of_use") { $0.isValid = false }, TableRules.Index(name: "plain", method: "btree", isUnique: false, parts: [.init("b")]),
        ]
        let rules = TableRules(indexes: indexes)
        #expect(try uniqueNames(model(rules)) == ["t_pkey", "whole"])
        #expect(try uniqueNames(model(driverID: "sqlserver", rules)) == ["t_pkey", "whole"])
        // An invisible index goes on refusing equal rows.
        #expect(try uniqueNames(model(driverID: "mysql", rules)) == ["t_pkey", "whole", "out_of_use"])
        #expect(try uniqueNames(model(nil)) == nil)
    }

    private func rule(
        _ name: String, _ columns: [String], _ referenced: [String]?, onDelete: ForeignKeyAction? = nil, onDeleteColumns: [String]? = nil,
        onUpdate: ForeignKeyAction? = nil, isEnforced: Bool? = true, isValidated: Bool? = true
    ) -> TableRules.ForeignKey {
        let target = referenced == nil ? ForeignKeyConstraint.unknownTarget : TableRef(database: "s", name: "p")
        let pairs = columns.enumerated().map { place, column in
            ForeignKeyConstraint.Pair(column: column, referencedColumn: referenced?[place])
        }
        return TableRules.ForeignKey(ForeignKeyConstraint(
            source: TableRef(database: "s", name: "t"), target: target, name: name, ordinal: 0, pairs: pairs, onDelete: onDelete,
            onDeleteColumns: onDeleteColumns, onUpdate: onUpdate, isEnforced: isEnforced, isValidated: isValidated
        ))
    }

    @Test func aKeyDoesWhatItsRuleSays() throws {
        let rules = TableRules(indexes: [index("t_b")], foreignKeys: [
            rule("renamed", ["b"], ["a"], onDelete: .setNull, onDeleteColumns: ["b"], onUpdate: .cascade, isEnforced: false, isValidated: false),
            rule("hidden", ["a"], nil, onDelete: .restrict),
            // The rows do not have this one any more.
            rule("gone", ["a", "b"], ["a", "b"]),
        ])
        let read = try model(rules, keys: [("old", ["b"], ["a"]), ("new", ["a", "b"], ["b", "a"])])
        let keys = Dictionary(uniqueKeysWithValues: read.relationships.map { ($0.constraint.name ?? "", $0) })
        #expect(keys.keys.sorted() == ["hidden", "new", "renamed"])
        let renamed = try #require(keys["renamed"])
        #expect(renamed.constraint.onDelete == .setNull && renamed.constraint.onDeleteColumns == ["b"])
        #expect(renamed.constraint.onUpdate == .cascade)
        #expect(renamed.constraint.isEnforced == false && renamed.constraint.isValidated == false)
        #expect(renamed.cardinality == DiagramCardinality(parent: .zeroOrOne, child: .zeroOrOne))
        #expect(keys["hidden"]?.constraint.isTargetKnown == false && keys["hidden"]?.constraint.onDelete == .restrict)
        // Read after the rules were: what it does is not known.
        #expect(keys["new"]?.constraint.isEnforced == nil && keys["new"]?.constraint.onDelete == nil)
    }

    /// PostgreSQL 18 relates a key WITHOUT OVERLAPS by period only.
    @Test func aKeyToPeriodsIsMatchedByPeriod() throws {
        func parent(_ definition: String) -> TableRules {
            TableRules(constraints: [.init(name: "p_key", kind: .unique, columns: ["a", "b"], definition: definition)])
        }
        let rules = TableRules(foreignKeys: [rule("t_p", ["a", "b"], ["a", "b"])])
        let keys = [(name: "t_p", columns: ["a", "b"], referenced: ["a", "b"])]
        let period = try model(rules, parent: parent("UNIQUE (a, b WITHOUT OVERLAPS)"), keys: keys)
        #expect(period.relationships.map(\.constraint.matchesPeriod) == [true])
        let plain = try model(rules, parent: parent("UNIQUE (a, b)"), keys: keys)
        #expect(plain.relationships.map(\.constraint.matchesPeriod) == [false])
        #expect(snapshot(rules, parent: parent("UNIQUE (a, b WITHOUT OVERLAPS)")).model == period)
    }

    // MARK: A snapshot

    private func snapshot(
        _ rules: TableRules?, parent: TableRules? = nil, isRead: Bool = true, unrecorded: Set<String> = []
    ) -> GraphReader.StoredDiagram {
        let objects = [("p", parent), ("t", rules)].map { name, rules -> SchemaSnapshot.Object in
            var object = SchemaSnapshot.Object(
                key: SchemaObjectKey(database: "s", name: name, kind: "table"), definition: isRead ? definition : nil, rules: rules,
                unread: isRead ? nil : .noAnswer
            )
            if name == "t" { object.unrecorded = unrecorded }
            return object
        }
        return GraphReader.StoredDiagram(of: SchemaSnapshot(
            engine: .postgres, version: "18.1", readAt: Date(timeIntervalSince1970: 1_797_000_000), schemas: ["s"], objects: objects
        ))
    }

    /// No rows are kept beside a snapshot, so its rules say which keys there
    /// are.
    @Test func aSnapshotHasTheDiagramOfTheSameStoredTables() throws {
        let rules = TableRules(indexes: [index("t_b")], foreignKeys: [
            rule("t_p", ["b"], ["a"], onDelete: .cascade), rule("hidden", ["a"], nil, onDelete: .restrict),
        ])
        let read = snapshot(rules)
        #expect(read.hasWholeKeys)
        #expect(read.model.relationships.compactMap(\.constraint.name) == ["t_p", "hidden"])
        #expect(try read.model == model(rules, keys: [("t_p", ["b"], ["a"])]))
        #expect(snapshot(nil).model.relationships.isEmpty)
        #expect(snapshot(nil, isRead: false).model.tables.map(\.state) == [.loading, .loading])
    }

    /// The rules of an earlier version are there and empty where nothing was
    /// recorded.
    @Test func whatAnEarlierVersionDoesNotSayIsNotTakenForNone() {
        let read = snapshot(TableRules(), unrecorded: ["indexes", "foreign_keys"])
        #expect(!read.hasWholeKeys && uniqueNames(read.model) == nil)
        // What a key does on delete is not known. The key is.
        let named = snapshot(TableRules(foreignKeys: [rule("t_p", ["b"], ["a"])]), unrecorded: ["key_rules"])
        #expect(named.hasWholeKeys && uniqueNames(named.model) == [] && named.model.relationships.count == 1)
        let whole = snapshot(TableRules())
        #expect(whole.hasWholeKeys && uniqueNames(whole.model) == [])
    }
}

private let diagramServers: [TestServer] = TestServer.postgresFamily + TestServer.mysqlFamily + TestServer.sqlServerFamily

/// Runs on each server that is set; skipped when none is.
@Suite("Stored diagram on servers", .serialized, .enabled(if: !diagramServers.isEmpty))
struct StoredDiagramServerTests {
    private static let schema = "bd_stored_diagram"

    private func drop(_ driver: DriverID) -> [String] {
        switch driver {
        case .postgres: ["DROP SCHEMA IF EXISTS \(Self.schema) CASCADE"]
        case .sqlserver:
            ["item", "purchase", "badge", "person"].map { "DROP TABLE IF EXISTS \(Self.schema).\($0)" }
                + ["DROP SCHEMA IF EXISTS \(Self.schema)"]
        default: ["DROP DATABASE IF EXISTS \(Self.schema)"]
        }
    }

    private func create(_ driver: DriverID) -> [String] {
        let schema = Self.schema
        let label = switch driver {
        case .mysql: "(label(5))"
        default: "(label) WHERE label IS NOT NULL"
        }
        let statements = [
            "CREATE \(driver == .mysql ? "DATABASE" : "SCHEMA") \(schema)",
            "CREATE TABLE \(schema).person (id int PRIMARY KEY, code varchar(20) NOT NULL DEFAULT 'zq-default' UNIQUE)",
            """
            CREATE TABLE \(schema).badge (person int PRIMARY KEY, note varchar(20), CONSTRAINT badge_note CHECK (note <> 'zq-check'),
                CONSTRAINT badge_person FOREIGN KEY (person) REFERENCES \(schema).person (id) ON DELETE CASCADE)
            """,
            """
            CREATE TABLE \(schema).purchase (area int NOT NULL, num int NOT NULL, person int, PRIMARY KEY (num, area),
                CONSTRAINT purchase_person FOREIGN KEY (person) REFERENCES \(schema).person (id) ON DELETE SET NULL)
            """,
            """
            CREATE TABLE \(schema).item (id int PRIMARY KEY, num int NOT NULL, area int NOT NULL, label varchar(40),
                CONSTRAINT item_purchase FOREIGN KEY (num, area) REFERENCES \(schema).purchase (num, area))
            """,
            "CREATE UNIQUE INDEX item_once ON \(schema).item (num, area)",
            "CREATE UNIQUE INDEX item_label ON \(schema).item \(label)",
        ]
        return statements + (driver == .sqlserver ? ["ALTER TABLE \(schema).item NOCHECK CONSTRAINT item_purchase"] : [])
    }

    @Test(arguments: diagramServers)
    func theStoredSchemaHasTheTextOfTheApp(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        let isPostgres = TestServer.postgresFamily.contains { $0.label == server.label }
        let isSQLServer = TestServer.sqlServerFamily.contains { $0.label == server.label }
        let driver: DriverID = isPostgres ? .postgres : isSQLServer ? .sqlserver : .mysql
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver, name: "diagram", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in session.connection.execute(sql) {} }
        }
        do {
            try await exec(drop(driver) + create(driver))
            let introspector = session.connection.introspector
            let tables = ["badge", "item", "person", "purchase"].map { TableRef(database: Self.schema, name: $0) }
            let shown = try await live(introspector, tables)
            let read = try await stored(introspector, driverID: driver.rawValue, schema: Self.schema)
            #expect(texts(of: read) == texts(of: shown))
            #expect(read.tables.count == 4 && read.relationships.count == 3)
            #expect(read.relationships.count { $0.cardinality.child == .zeroOrOne } == 2)
            #expect(texts(of: read).joined().contains("zq-") == false)
        } catch {
            Issue.record(error)
        }
        try? await exec(drop(driver))
        await manager.close(session.id)
    }
}
