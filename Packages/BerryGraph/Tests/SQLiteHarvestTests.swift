import BerryDriverKit
import BerryDriverSQLite
import BerryStore
import CryptoKit
import Foundation
import SQLite3
import Testing

@testable import BerryGraph

/// A SQLite file that somebody else changes between two statements of a pass.
private final class InterruptedReading: TableRulesReading, @unchecked Sendable {
    private let file: any TableRulesReading
    private let lock = NSLock()
    private var left = 0
    private var change: (@Sendable () -> Void)?
    private var statement: String?

    init(_ file: any TableRulesReading) { self.file = file }

    /// Runs `change` once, right before the statement `number` from now on,
    /// counted from 1.
    func interrupt(before number: Int, _ change: @escaping @Sendable () -> Void) {
        lock.withLock { (left, self.change, statement) = (number, change, nil) }
    }

    /// The statement that the change ran before. Nil when there were fewer.
    var interrupted: String? { lock.withLock { statement } }

    private func count(_ sql: String) {
        let due = lock.withLock { () -> (@Sendable () -> Void)? in
            left -= 1
            guard left == 0 else { return nil }
            statement = sql
            return change
        }
        due?()
    }

    private func counted<T: Sendable>(_ read: () async throws -> T) async throws -> T {
        try await StatementText.$listener.withValue({ self.count($0) }) { try await read() }
    }

    func databases() async throws -> [DatabaseInfo] { try await file.databases() }
    func objects(in database: String?) async throws -> [SchemaObject] { try await counted { try await file.objects(in: database) } }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail { try await counted { try await file.tableDetail(ref) } }
    func tableStats(_ ref: TableRef) async throws -> TableStats { try await file.tableStats(ref) }
    func ddl(of object: SchemaObject) async throws -> String { try await file.ddl(of: object) }
    func schemaVersionToken(scope: SchemaScope) async throws -> String? {
        try await counted { try await file.schemaVersionToken(scope: scope) }
    }
    func objectSummaries(scope: SchemaScope) async throws -> [SchemaObjectSummary] {
        try await counted { try await file.objectSummaries(scope: scope) }
    }
    func foreignKeys(scope: SchemaScope) async throws -> [ForeignKeyRelation] {
        try await counted { try await file.foreignKeys(scope: scope) }
    }
    func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
        try await counted { try await file.foreignKeyConstraints(reach) }
    }
    func tableDetails(_ refs: [TableRef]) async throws -> [TableDetail] { try await counted { try await file.tableDetails(refs) } }
    var bulkIntrospection: Bool { file.bulkIntrospection }
    func rulesWithoutKeys(of refs: [TableRef]) async throws -> [TableRef: TableRules] {
        try await counted { try await file.rulesWithoutKeys(of: refs) }
    }
}

/// Whole passes over a real SQLite file, whose catalog can hold objects no
/// scripted introspector would think of.
@Suite("Harvest over SQLite")
struct SQLiteHarvestTests {
    let profile = UUID()

    /// A view over a dropped table cannot be described, and it must not stop
    /// the pass that reads the rest of the file: every other object gets its
    /// definition, the check is recorded, and the view stays pending, so the
    /// next pass tries it again.
    @Test func aViewOverADroppedTableLeavesThePassComplete() async throws {
        let path = NSTemporaryDirectory() + "berrydb-harvest-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try SQLiteConnection(path: path)
        defer { Task { await connection.close() } }
        for sql in [
            "CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT)",
            "CREATE TABLE gone (id INTEGER)",
            "CREATE VIEW broken AS SELECT id FROM gone",
            "CREATE VIEW names AS SELECT name FROM customers",
            "DROP TABLE gone",
        ] {
            for try await _ in connection.execute(sql) {}
        }
        let store = try BerryStore(path: ":memory:")
        let introspector = connection.introspector
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in introspector })

        let outcome = await coordinator.request(.userAction, for: profile)

        guard case .updated = outcome else { Issue.record("the pass did not complete: \(outcome)"); return }
        let state = try #require(try store.schemaGraphState(profileID: profile))
        #expect(state.lastCheckedAt != nil && state.lastErrorCode == nil)
        let objects = try store.currentSchemaObjects(profileID: profile)
        #expect(objects.map(\.name) == ["broken", "customers", "names"])
        #expect(objects.filter { $0.definition != nil }.map(\.name) == ["customers", "names"])
    }

    /// SQLite tells neither what a view reads nor what a trigger does, so both
    /// come from the texts.
    @Test func triggersAndViewsAreReadFromTheirTexts() async throws {
        let path = NSTemporaryDirectory() + "berrydb-harvest-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try SQLiteConnection(path: path)
        defer { Task { await connection.close() } }
        for sql in [
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, total REAL)",
            "CREATE TABLE log (id INTEGER)",
            "CREATE VIEW open_orders AS SELECT id FROM orders",
            "CREATE TRIGGER note AFTER INSERT ON orders BEGIN INSERT INTO log SELECT id FROM open_orders; END",
        ] {
            for try await _ in connection.execute(sql) {}
        }
        let store = try BerryStore(path: ":memory:")
        let connected = ConnectionProfile(id: profile, driverID: "sqlite", name: "File", filePath: path)
        try store.save(connected, key: SymmetricKey(size: .bits256))
        let introspector = connection.introspector
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in introspector })
        _ = await coordinator.request(.userAction, for: profile)
        await coordinator.waitUntilIdle(profileID: profile)

        let reader = try #require(introspector as? any RoutineReading)
        let pass = RoutinePass(
            store: store, profile: connected, database: nil,
            source: RoutineSource(reader: reader, driver: .sqlite), limits: .init(), clock: .system,
            areTablesRead: { _ in true }, progress: { _ in }
        )
        let state = try #require(try store.schemaGraphState(profileID: profile))
        #expect(try await pass.read(.opened, state: state))

        let catalog = try #require(try RoutineReader(store: store).catalog(profileID: profile))
        let trigger = RoutineID(kind: .trigger, name: "note", table: TableRef(name: "orders"))
        #expect(catalog.routines.map(\.id) == [trigger])
        #expect(catalog.using(TableRef(name: "log")).writes.map(\.id) == [trigger])
        #expect(catalog.viewsReadFromText == [TableRef(name: "open_orders")])
        #expect(catalog.using(TableRef(name: "orders")).through.map(\.view.name) == ["open_orders"])
        #expect(catalog.using(TableRef(name: "orders")).alsoWrites == [trigger: [TableRef(name: "log")]])

        let graph = try GraphReader(store: store).routineGraph(profileID: profile)
        let view = GraphID.node(.view, database: nil, name: "open_orders")
        #expect(graph.edges.filter { $0.src == view && $0.kind == .derivesFrom }.map(\.attrs) == [["basis": "text"]])
    }

    /// What somebody else changed since the pass before.
    enum Changed: String, CaseIterable, Sendable {
        case nothing = ""
        case anotherTable = "ALTER TABLE customers ADD COLUMN city TEXT"
        case theTable = """
            DROP TABLE reviews;
            CREATE TABLE reviews (
                id INTEGER PRIMARY KEY, product_id INTEGER REFERENCES products (id), customer_id INTEGER REFERENCES customers,
                rating INTEGER CHECK (rating BETWEEN 1 AND 10)
            );
            CREATE INDEX reviews_product_id ON reviews (product_id);
            """
    }

    /// Another connection can drop a table between any two statements of a
    /// pass. Its history then has the table as it was, and one change that
    /// removes it with its keys. A pass that finds nothing changed reads the
    /// rules alone, and one that finds the table changed reads its rules twice.
    @Test(arguments: Changed.allCases)
    func aTableDroppedBetweenTwoStatementsOfAPassIsRemovedByOneChange(changed: Changed) async throws {
        var entries: [Int] = []
        while let count = try await rulesEntries(droppedBefore: entries.count + 1, changed) { entries.append(count) }
        // The version, then two for the keys and two for the other rules.
        #expect(entries.count >= (changed == .nothing ? 5 : 10))
        // Before the last statement of the pass the rules had been read in
        // full, and the second reading had found the table.
        #expect(entries.last == (changed == .theTable ? 1 : 0) && entries.dropLast().filter { $0 != 0 }.isEmpty)
    }

    /// Runs `sql` on a connection of its own before it returns, as the
    /// listener of a statement needs it.
    private static func run(_ sql: String, on path: String) {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(path, &db) == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            Issue.record("\(String(cString: sqlite3_errmsg(db)))")
            return
        }
    }

    /// How many changes of its rules the history then has for the table. Nil
    /// when the pass had fewer statements.
    private func rulesEntries(droppedBefore number: Int, _ changed: Changed) async throws -> Int? {
        let path = NSTemporaryDirectory() + "berrydb-harvest-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        Self.run("""
            CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT);
            CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT);
            CREATE TABLE reviews (
                id INTEGER PRIMARY KEY, product_id INTEGER REFERENCES products (id), customer_id INTEGER REFERENCES customers,
                rating INTEGER CHECK (rating BETWEEN 1 AND 5)
            );
            CREATE INDEX reviews_product_id ON reviews (product_id);
            CREATE VIEW names AS SELECT name FROM customers;
            """, on: path)
        let connection = try SQLiteConnection(path: path)
        let reading = InterruptedReading(try #require(connection.introspector as? any TableRulesReading))
        let store = try BerryStore(path: ":memory:")
        let clock = ManualClock()
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in reading }, now: { clock.now })
        func pass() async {
            clock.advance(by: 60)
            _ = await coordinator.request(.userAction, for: profile)
            await coordinator.waitUntilIdle(profileID: profile)
        }
        await pass()
        Self.run(changed.rawValue, on: path)

        reading.interrupt(before: number) { Self.run("DROP TABLE reviews", on: path) }
        await pass()
        let interrupted = reading.interrupted
        await pass()
        await connection.close()

        guard let interrupted else { return nil }
        let reviews = SchemaObjectKey(database: nil, name: "reviews", kind: "table")
        let marks = try store.schemaChangeMarks(profileID: profile, of: reviews)
        if changed == .theTable {
            #expect(marks.first?.removed == 1, "dropped before \(interrupted)")
        } else {
            #expect(marks.map(\.removed) == [1, 0] && marks.map(\.itemCount) == [3, 3], "dropped before \(interrupted)")
        }
        let changes = try marks.compactMap(\.id).flatMap {
            try store.schemaRulesChanges(profileID: profile, changeID: $0, of: reviews, limit: 10)
        }
        for text in try store.schemaRulesTexts(ids: changes.map(\.id)).values {
            #expect(TableRules(json: text.after)?.indexes.map(\.name) == ["reviews_product_id"], "dropped before \(interrupted)")
        }
        return changes.count
    }
}
