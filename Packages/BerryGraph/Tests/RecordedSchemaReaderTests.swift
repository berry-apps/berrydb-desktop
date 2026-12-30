import BerryDriverKit
import Foundation
import GRDB
import Testing

@testable import BerryGraph
@testable import BerryStore

extension Compared {
    static let shopFacts = CatalogFacts(database: "shop", collation: "C", seesEverything: true, version: "17.2")

    /// Writes what a pass at `date` finds, in the way the harvest does.
    static func record(
        _ objects: [SchemaSnapshot.Object], of profile: UUID, at date: Date, facts: CatalogFacts? = shopFacts, in store: BerryStore
    ) throws {
        let listed = try objects.map { object in
            SchemaListedObject(
                database: object.key.database, name: object.key.name, kind: object.key.kind,
                fingerprint: try #require(object.definition).hash
            )
        }
        let relations = objects.flatMap { object -> [ForeignKeyRelation] in
            let source = TableRef(database: object.key.database, name: object.key.name)
            return (object.rules?.foreignKeys ?? []).flatMap { key in
                zip(key.columns, key.referencedColumns).map { pair in
                    ForeignKeyRelation(
                        source: source, column: pair.0, target: TableRef(database: key.referencedSchema, name: key.referencedTable ?? ""),
                        referencedColumn: pair.1, constraintName: key.name
                    )
                }
            }
        }
        _ = try store.applySchemaListing(
            profileID: profile, objects: listed, relations: HarvestPass.listedRelations(relations), now: date
        )
        let details = try objects.map { object in
            let definition = try #require(object.definition)
            return SchemaDetailWrite(
                database: object.key.database, name: object.key.name, kind: object.key.kind, fingerprint: definition.hash,
                definitionHash: definition.hash, definition: try definition.json(), columnText: definition.columnText,
                indexText: definition.indexText
            )
        }
        _ = try store.applySchemaDetails(profileID: profile, details: details, now: date, changeID: nil)
        try store.updateSchemaGraphState(profileID: profile) { $0.lastCheckedAt = date }
        let rules = try objects.compactMap { object in
            try object.rules.map {
                SchemaRulesRecord(database: object.key.database, name: object.key.name, kind: object.key.kind, rules: try $0.json())
            }
        }
        try store.applySchemaRules(
            profileID: profile, rules: rules, scope: nil, history: .init(now: date, readAt: date) { _, _ in .none }
        )
        if let facts { try store.recordCatalogFacts(try facts.json(), profileID: profile, at: date) }
    }
}

@Suite("Comparison with the recorded past")
struct RecordedSchemaReaderTests {
    private typealias Object = SchemaSnapshot.Object
    private let profile = UUID()

    private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: number * 86_400) }

    private func pass(
        _ objects: [Object], at date: Date, facts: CatalogFacts? = Compared.shopFacts, in store: BerryStore
    ) throws {
        try Compared.record(objects, of: profile, at: date, facts: facts, in: store)
    }

    private func past(
        _ store: BerryStore, _ date: Date, driver: DriverID = .postgres, schemas: [String]? = nil,
        counterpart: SchemaSnapshot.Engine? = nil
    ) throws -> SchemaSnapshot {
        try RecordedSchemaReader(store: store).read(profileID: profile, driver: driver, at: date, schemas: schemas, counterpart: counterpart)
    }

    private func orders(_ columns: String..., rules: TableRules? = TableRules()) -> Object {
        Compared.table("orders", columns.map { Compared.column($0) }, rules: rules)
    }

    @Test("Case 1: the past beside now shows the net result, without a column that came and went")
    func thePastBesideNowShowsTheNetResult() throws {
        let store = try BerryStore(path: ":memory:")
        try pass([orders("id")], at: day(1), in: store)
        try pass([orders("id", "passing")], at: day(2), in: store)
        try pass([orders("id", "kept")], at: day(3), in: store)
        let now = Compared.snapshot(.postgres, [orders("id", "kept")])
        let result = try SchemaComparison(source: past(store, day(1)), target: now)
        #expect(result.entries.map(\.outcome) == [.different])
        #expect(result.entries[0].definition?.columnsAdded == ["kept"] && result.entries[0].definition?.columnsRemoved == [])
        let same = try SchemaComparison(source: past(store, day(3)), target: now)
        #expect(same.isClean, "\(same.doubts) \(same.entries)")
    }

    @Test("Case 2: two dates of one connection are compared, the later one as of the last check")
    func twoDatesAreCompared() throws {
        let store = try BerryStore(path: ":memory:")
        try pass([orders("id"), Compared.table("notes", [Compared.column("id")])], at: day(1), in: store)
        try pass([orders("id", "total")], at: day(2), in: store)
        let (old, new) = (try past(store, day(1)), try past(store, day(9)))
        #expect(new.readAt == day(2) && old.readAt == day(1) && old.origin == .history && old.version == "17.2")
        let result = try SchemaComparison(source: old, target: new)
        #expect(result.entries.map(\.outcome) == [.onlyInSource, .different] && result.sourceOrigin == .history)
    }

    @Test("Case 6: what a later check found can be older than the date, so the two are not called the same")
    func aDateWithoutACheckIsInDoubt() throws {
        let store = try BerryStore(path: ":memory:")
        try pass([orders("id")], at: day(1), in: store)
        try pass([orders("id", "total")], at: day(20), in: store)
        let result = try SchemaComparison(source: past(store, day(10)), target: Compared.snapshot(.postgres, [orders("id")]))
        #expect(result.differences == 0 && !result.isClean)
        #expect(result.doubts == [.unchecked(.source, RecordedSchemaSpan(from: day(1), to: day(20)))])
        #expect(try SchemaComparison(source: past(store, day(1)), target: Compared.snapshot(.postgres, [orders("id")])).isClean)
    }

    @Test("Cases 3 and 5: a date before the first recording is refused with the earliest one, and so is an empty history")
    func aDateWithoutARecordIsRefused() throws {
        let store = try BerryStore(path: ":memory:")
        #expect(throws: RecordedSchemaReader.Refusal.nothingRecorded) { try past(store, day(1)) }
        try pass([orders("id")], at: day(3), in: store)
        #expect(throws: RecordedSchemaReader.Refusal.tooEarly(earliest: day(3))) { try past(store, day(2)) }
        #expect(throws: RecordedSchemaReader.Refusal.engineNotCompared) { try past(store, day(3), driver: .redis) }
    }

    @Test("Cases 5 and 8: a schema that was not recorded all the time is refused, or left out and named")
    func schemasThatWereNotRecordedAreNotTakenForNew() throws {
        let store = try BerryStore(path: ":memory:")
        let audit = Compared.table("log", in: "audit", [Compared.column("id")])
        try pass([orders("id")], at: day(1), in: store)
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["public"], now: day(1))
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["public", "audit"], now: day(2))
        try pass([orders("id"), audit], at: day(3), in: store)
        #expect(throws: RecordedSchemaReader.Refusal.schemasNotRecorded(["audit"])) { try past(store, day(1), schemas: ["audit"]) }
        let now = Compared.snapshot(.postgres, [orders("id"), audit])
        let result = try SchemaComparison(source: past(store, day(1)), target: now)
        #expect(result.differences == 0 && result.uncovered == [.init(side: .source, schemas: ["audit"])] && !result.isClean)
        // Chosen by then, and first read the day after.
        #expect(throws: RecordedSchemaReader.Refusal.schemasNotRecorded(["audit"])) { try past(store, day(2.5), schemas: ["audit"]) }
        #expect(try SchemaComparison(source: past(store, day(2.5)), target: now).differences == 0)
        #expect(try SchemaComparison(source: past(store, day(3)), target: now).isClean)
        // One chosen schema is compared with another on purpose.
        let settings = SchemaComparison.Settings(sourceSchemas: ["public"], targetSchemas: ["audit"])
        let chosen = try SchemaComparison(
            source: past(store, day(1), schemas: ["public"]), target: Compared.snapshot(.postgres, [audit]), settings: settings
        )
        #expect(chosen.uncovered.isEmpty && chosen.differences == 2)
    }

    @Test("Case 7: rules that were not recorded are named and not counted, and the keys are compared all the same")
    func rulesThatWereNotRecordedAreNotCounted() throws {
        let store = try BerryStore(path: ":memory:")
        let bare = Object(
            key: SchemaObjectKey(database: "public", name: "orders", kind: "table"), definition: orders("id").definition,
            rules: TableRules(foreignKeys: [Compared.key(to: "customers", onDelete: .cascade)])
        )
        // The relations of the table are recorded with it, and its rules never.
        try pass([bare], at: day(1), facts: nil, in: store)
        try store.write { try $0.execute(sql: "DELETE FROM schema_object_rules") }
        let checked = TableRules(
            columns: [], constraints: [.init(name: "positive", kind: .check, definition: "CHECK (id > 0)")],
            foreignKeys: [Compared.key(to: "customers", onDelete: .cascade)]
        )
        let result = try SchemaComparison(source: past(store, day(1)), target: Compared.snapshot(.postgres, [orders("id", rules: checked)]))
        let entry = try #require(result.entries.first)
        #expect(result.differences == 0 && entry.outcome == .notCompared && entry.gaps.isEmpty && !result.isClean)
        #expect(entry.unrecorded.compactMap(\.fact) == ["columns", "constraints", "indexes", "key_rules", "options"])
        #expect(entry.unrecorded.allSatisfy { $0.side == .source } && result.unrecordedCount == 1)
        // The default collation of that time is not known either.
        #expect(result.doubts == [.collations(source: nil, target: "C")])
        // A view has no keys and no constraints that could be missing.
        let view = Compared.view("open_orders", "SELECT 1")
        try pass([bare, view], at: day(2), facts: nil, in: store)
        try store.write { try $0.execute(sql: "DELETE FROM schema_object_rules WHERE kind = 'view'") }
        let ofView = try #require(try past(store, day(2)).objects.first { $0.key.kind == "view" })
        #expect(ofView.unrecorded == ["columns", "indexes", "options", "view_text"])
        // Another parent is seen without the rules.
        let other = TableRules(foreignKeys: [Compared.key(to: "clients")])
        let moved = try SchemaComparison(source: past(store, day(1)), target: Compared.snapshot(.postgres, [orders("id", rules: other)]))
        #expect(moved.entries.first?.outcome == .different && moved.entries.first?.rules.map(\.part) == [.foreignKey])
    }

    @Test("Case 7: a version of the first graph has no defaults and no order of its columns")
    func aVersionOfTheFirstGraphSaysNothingOfDefaults() throws {
        let store = try BerryStore(path: ":memory:")
        try pass([orders("b", "a")], at: day(1), in: store)
        try store.write { try $0.execute(sql: "UPDATE schema_object SET fingerprint = NULL, changeID = NULL, previousID = NULL") }
        let now = Compared.table("orders", [Compared.column("a", default: "0"), Compared.column("b")])
        let result = try SchemaComparison(source: past(store, day(1)), target: Compared.snapshot(.postgres, [now]))
        #expect(result.entries.map(\.outcome) == [.notCompared])
        #expect(result.entries[0].unrecorded.compactMap(\.fact) == ["column_order", "default"])
    }

    @Test("Case 7: both sides are compared as the history writes them, and a length it leaves out is named")
    func theFormOfTheHistoryIsUsedOnBothSides() throws {
        let store = try BerryStore(path: ":memory:")
        let recorded = Compared.table("orders", in: "dbo", [Compared.column("name", "nvarchar"), Compared.column("id", "int")])
        try pass([recorded], at: day(1), in: store)
        var live = Compared.table("orders", in: "dbo", [Compared.column("name", "nvarchar(40)"), Compared.column("id", "int")])
        live.listed = recorded.definition
        let now = Compared.snapshot(.sqlserver, [live], database: "shop")
        let result = try SchemaComparison(source: past(store, day(1), driver: .sqlserver), target: now)
        #expect(result.entries.map(\.outcome) == [.notCompared] && result.entries[0].unrecorded.compactMap(\.fact) == ["type_length"])
        // Beside another server the whole type counts.
        #expect(try SchemaComparison(source: now, target: now).isClean)
    }

    @Test("Cases 7 and 9: a recorded length is compared, and beside an older version without one it is not")
    func aRecordedLengthIsCompared() throws {
        func recorded(_ type: String?) -> Object {
            var name = TableRules.Column(name: "name")
            name.exactType = type
            let rules = TableRules(columns: type == nil ? [] : [name])
            return Compared.table("orders", in: "dbo", [Compared.column("name", "nvarchar"), Compared.column("id", "int")], rules: rules)
        }
        let store = try BerryStore(path: ":memory:")
        for (place, type) in [nil, "nvarchar(40)", "nvarchar(80)"].enumerated() {
            try pass([recorded(type)], at: day(Double(place + 1)), in: store)
        }
        func at(_ date: Double) throws -> SchemaSnapshot { try past(store, day(date), driver: .sqlserver) }
        let widened = try SchemaComparison(source: at(2), target: at(3))
        let change = try #require(widened.entries.first?.definition?.columnsChanged.first)
        #expect(change.from.type == "nvarchar(40)" && change.to.type == "nvarchar(80)")
        #expect(widened.entries.first?.rules == [] && widened.unrecordedCount == 0)
        let older = try SchemaComparison(source: at(1), target: at(3))
        #expect(older.differences == 0 && older.entries.first?.unrecorded.compactMap(\.fact) == ["type_length"])
        var live = Compared.table("orders", in: "dbo", [Compared.column("name", "nvarchar(80)"), Compared.column("id", "int")])
        live.listed = recorded(nil).definition
        let now = Compared.snapshot(.sqlserver, [live], database: "shop")
        #expect(try SchemaComparison(source: at(3), target: now).entries.map(\.outcome) == [.equal])
        #expect(try SchemaComparison(source: at(2), target: now).entries.map(\.outcome) == [.different])
    }

    @Test("Case 7: a type that needs a length is whole only with it, and one of the database only with its schema", arguments: [
        ("int", true), ("DateTime", true), ("nvarchar", false), ("nvarchar(40)", true), ("decimal", false), ("decimal(10,2)", true),
        ("Code", false), ("app.Code", true), ("[app].[Code]", true),
    ])
    func aTypeIsWholeOrShort(type: String, isWhole: Bool) {
        #expect(RecordedSchemaReader.isWholeType(type) == isWhole)
    }

    @Test("Case 7: a type of the database is recorded with its schema, or the recording says that its type is short")
    func aTypeOfTheDatabase() throws {
        for (type, missing) in [(nil, ["type_length"]), ("app.Code", [])] as [(String?, [String])] {
            var code = TableRules.Column(name: "code")
            code.exactType = type
            let rules = TableRules(columns: type == nil ? [] : [code])
            let store = try BerryStore(path: ":memory:")
            try pass([Compared.table("orders", in: "dbo", [Compared.column("code", "Code")], rules: rules)], at: day(1), in: store)
            let object = try #require(try past(store, day(1), driver: .sqlserver).objects.first)
            #expect(object.definition?.columns.map(\.type) == [type ?? "Code"] && object.unrecorded.sorted() == missing)
        }
    }

    @Test("Case 7: the search path of the account is no difference beside the past")
    func theSearchPathOfTheAccountIsNoDifference() throws {
        let store = try BerryStore(path: ":memory:")
        // With `app` in the path, and then without it.
        let short = [
            Compared.column("id", default: "nextval('orders_id_seq'::regclass)"),
            Compared.column("state", "status[]", default: "'{x.new}'::status[]"), Compared.column("rate", "numeric", default: "5"),
        ]
        let long = [
            Compared.column("id", default: "nextval('app.orders_id_seq'::regclass)"),
            Compared.column("state", "app.status[]", default: "'{x.new}'::app.status[]"), Compared.column("rate", "numeric", default: "5"),
        ]
        try pass([Compared.table("orders", in: "app", short)], at: day(1), in: store)
        func result(_ columns: [SchemaDefinition.Column]) throws -> SchemaComparison {
            let now = Compared.snapshot(.postgres, [Compared.table("orders", in: "app", columns)])
            return try SchemaComparison(source: past(store, day(1)), target: now)
        }
        let same = try result(long)
        #expect(same.isClean, "\(same.entries)")
        // Another value, number or name is one.
        for (place, column) in [
            (1, Compared.column("state", "app.status[]", default: "'{new}'::app.status[]")),
            (2, Compared.column("rate", "numeric", default: "1.5")),
            (0, Compared.column("id", default: "nextval('app.other_seq'::regclass)")),
        ] {
            var changed = long
            changed[place] = column
            #expect(try result(changed).entries.first?.definition?.columnsChanged.map(\.name) == [column.name])
        }
        // Between two servers the texts are complete, and so are compared.
        let (one, other) = (Compared.table("orders", in: "app", short), Compared.table("orders", in: "app", long))
        #expect(try SchemaComparison(source: Compared.snapshot(.postgres, [one]), target: Compared.snapshot(.postgres, [other])).differences == 1)
    }

    /// The bracket in the first string does not end the array, so the spaces
    /// in the second one are part of the value.
    @Test("Case 7: an array in a default is compared element by element beside the past")
    func anArrayInADefault() throws {
        func orders(_ value: String) -> SchemaSnapshot.Object {
            Compared.table("orders", in: "app", [Compared.column("tags", "app.tag[]", default: value)])
        }
        for (before, value, changed) in [
            ("ARRAY['a]'::tag, 'b  c'::tag]", "ARRAY['a]'::app.tag, 'b  c'::app.tag]", []),
            ("ARRAY['a]'::text, 'b  c'::text]", "ARRAY['a]'::text, 'b c'::text]", ["tags"]),
        ] as [(String, String, [String])] {
            let store = try BerryStore(path: ":memory:")
            try pass([orders(before)], at: day(1), in: store)
            let now = Compared.snapshot(.postgres, [orders(value)])
            let result = try SchemaComparison(source: past(store, day(1)), target: now)
            #expect((result.entries.first?.definition?.columnsChanged ?? []).map(\.name) == changed, "\(value)")
        }
    }

    @Test("Case 7: the history table that SQL Server named for a temporal table is on neither side")
    func aHistoryTableOfTheServerIsNoDifference() throws {
        let store = try BerryStore(path: ":memory:")
        let orders = Compared.table("orders", in: "dbo", [Compared.column("id", "int")])
        let history = Compared.table("MSSQL_TemporalHistoryFor_901578250", in: "dbo", [Compared.column("id", "int")])
        let named = Compared.table("orders_history", in: "dbo", [Compared.column("id", "int")])
        try pass([orders, history, named], at: day(1), in: store)
        // What the reader of a server gives for the same database.
        let now = Compared.snapshot(.sqlserver, [orders, named], database: "shop")
        let result = try SchemaComparison(source: past(store, day(1), driver: .sqlserver), target: now)
        #expect(result.entries.map(\.id.name) == ["orders", "orders_history"] && result.isClean, "\(result.doubts)")
        #expect(try past(store, day(1), driver: .postgres).objects.count == 3)
    }

    @Test("Case 7: a password in a recorded default is not shown")
    func passwordsInDefaultsAreMasked() throws {
        let store = try BerryStore(path: ":memory:")
        let value = "'postgres://app:hunter2@db/shop'::text"
        try pass([Compared.table("t", [Compared.column("url", default: value)])], at: day(1), in: store)
        #expect(try past(store, day(1)).objects[0].definition?.columns[0].defaultValue?.contains("hunter2") == false)
    }

    @Test("Case 19: MariaDB is known from the recorded version, and before that from the other side")
    func mariaDBIsToldFromMySQL() throws {
        let store = try BerryStore(path: ":memory:")
        let table = Compared.table("orders", in: "shop", [Compared.column("id")])
        try pass([table], at: day(1), facts: nil, in: store)
        #expect(try past(store, day(1), driver: .mysql).engine == .mysql)
        #expect(try past(store, day(1), driver: .mysql, counterpart: .mariadb).engine == .mariadb)
        let facts = CatalogFacts(database: "shop", collation: nil, seesEverything: true, version: "11.8.2-MariaDB")
        try store.recordCatalogFacts(try facts.json(), profileID: profile, at: day(2))
        let snapshot = try past(store, day(1), driver: .mysql, counterpart: .mysql)
        #expect(snapshot.engine == .mariadb && snapshot.version.isEmpty && snapshot.limitedTo == ["shop"])
    }

    @Test("Case 7: a pass records what is known of the database once, and again after a refresh by hand")
    func aPassRecordsTheFactsOfTheDatabase() async throws {
        let fake = FactsIntrospector()
        fake.rules.catalog.seed(tables: 1)
        fake.rules.catalog.token = "v1"
        await fake.rules.gate.open()
        let store = try BerryStore(path: ":memory:")
        let landings = Landings()
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in fake }, onRulesRead: { _ in await landings.add() })
        _ = await coordinator.request(.ownDDL, for: profile)
        try await waitUntil { await landings.count == 1 }
        try await waitUntil { (try? store.hasCatalogFacts(profileID: profile)) == true }
        #expect(try past(store, .now).facts == fake.facts)

        // The version of the catalog says nothing of a right that was taken.
        let fewer = CatalogFacts(database: "shop", collation: "C", seesEverything: false, version: "17.2")
        fake.facts = fewer
        _ = await coordinator.request(.ownDDL, for: profile)
        #expect(fake.reads == 1)
        await coordinator.waitUntilIdle(profileID: profile)
        let before = await landings.count
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { (try? self.past(store, .now).facts) == fewer }
        #expect(fake.reads == 2)
        // The rules are as they were, and what the account sees is not.
        try await waitUntil { await landings.count == before + 1 }
    }
}

/// `RulesIntrospector` with something to tell of the database.
private final class FactsIntrospector: TableRulesReading, CatalogFactsReading, @unchecked Sendable {
    let rules = RulesIntrospector()
    /// Set only while no pass runs.
    var facts = CatalogFacts(database: "shop", collation: "C", seesEverything: true, version: "17.2")
    private(set) var reads = 0

    func catalogFacts(scope: SchemaScope) async throws -> CatalogFacts {
        reads += 1
        return facts
    }
    func databases() async throws -> [DatabaseInfo] { [] }
    func objects(in database: String?) async throws -> [SchemaObject] { [] }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail { try await rules.tableDetail(ref) }
    func tableStats(_ ref: TableRef) async throws -> TableStats { try await rules.tableStats(ref) }
    func ddl(of object: SchemaObject) async throws -> String { "" }
    func schemaVersionToken(scope: SchemaScope) async throws -> String? { try await rules.schemaVersionToken(scope: scope) }
    func objectSummaries(scope: SchemaScope) async throws -> [SchemaObjectSummary] { try await rules.objectSummaries(scope: scope) }
    func foreignKeys(scope: SchemaScope) async throws -> [ForeignKeyRelation] { try await rules.foreignKeys(scope: scope) }
    func tableDetails(_ refs: [TableRef]) async throws -> [TableDetail] { try await rules.tableDetails(refs) }
    var bulkIntrospection: Bool { true }
    func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] { [] }
    func rulesWithoutKeys(of refs: [TableRef]) async throws -> [TableRef: TableRules] { try await rules.rulesWithoutKeys(of: refs) }
}
