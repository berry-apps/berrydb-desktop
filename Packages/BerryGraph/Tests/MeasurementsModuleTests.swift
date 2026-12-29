import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryGraph
import BerryStore
import Foundation
import Testing

/// The body of an `@inlinable` function takes nothing that is less than
/// public, so this compiles only while each part that it uses is public.
@inlinable
public func changedTables(
    in schema: SchemaSnapshot, since measurements: Measurements
) throws -> (counted: Int, changed: [String]) {
    let all = try measurements.all()
    let changed = schema.objects.filter { object in
        guard let now = Measurements.mark(of: object) else { return false }
        let kept = all[TableRef(database: object.key.database, name: object.key.name)] ?? []
        return kept.contains { $0.tableMark != nil && $0.tableMark != now }
    }
    return (all.count, changed.map(\.key.name).sorted())
}

@Suite("The numbers of every table from public parts")
struct MeasurementsModuleTests {
    /// On the servers in `RecordedSchemaServerTests`.
    @Test func aStoredSchemaGivesTheSameMark() async throws {
        let path = NSTemporaryDirectory() + "berry-marks-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let connection = try SQLiteConnection(path: path)
        defer { Task { await connection.close() } }
        func run(_ statements: [String]) async throws {
            for sql in statements { for try await _ in connection.execute(sql) {} }
        }
        try await run([
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, code VARCHAR(20) NOT NULL, any, twice INT GENERATED ALWAYS AS (id * 2) STORED)",
            "CREATE TABLE lines (\"order\" INT, place INT, note TEXT, PRIMARY KEY (\"order\", place)) WITHOUT ROWID",
            "CREATE VIEW codes AS SELECT code FROM orders",
        ])
        let store = try BerryStore(path: ":memory:"), profile = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: path)
        try store.save(profile)
        let introspector = connection.introspector, names = ["codes", "lines", "orders"]
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in introspector })
        func latest() async throws -> SchemaSnapshot {
            _ = await coordinator.request(.userAction, for: profile.id)
            await coordinator.waitUntilIdle(profileID: profile.id)
            return try RecordedSchemaReader(store: store).latest(profileID: profile.id, driver: .sqlite)
        }

        let measurements = Measurements(
            store: store, profileID: profile.id, catalog: nil, placeFingerprint: profile.placeFingerprint(database: nil)
        )
        let rows = ReadingResult.Number(measure: .rows, value: 0, evidence: Evidence(count: .exact, source: .query, readAt: Date(), rowsRead: 0))
        for name in names {
            let table = TableRef(name: name), columns = try await introspector.tableDetail(table).columns
            #expect(!columns.isEmpty)
            let result = ReadingResult(numbers: [rows], rowsRead: 0, isOver: true)
            #expect(try measurements.keep(result, of: TableReading(table: table, measures: [.rows]), columns: columns))
        }
        let stored = try await latest()
        #expect(stored.objects.map(\.key.name).sorted() == names)
        #expect(stored.objects.filter { Measurements.mark(of: $0) == nil }.isEmpty)
        let before = try changedTables(in: stored, since: measurements)
        #expect(before.counted == 3 && before.changed.isEmpty, "\(before)")

        try await run(["ALTER TABLE lines ADD COLUMN weight REAL"])
        let after = try changedTables(in: try await latest(), since: measurements)
        #expect(after.counted == 3 && after.changed == ["lines"], "\(after)")
    }
}
