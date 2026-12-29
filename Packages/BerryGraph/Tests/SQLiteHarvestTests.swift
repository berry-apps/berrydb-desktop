import BerryDriverKit
import BerryDriverSQLite
import BerryStore
import CryptoKit
import Foundation
import Testing

@testable import BerryGraph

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
}
