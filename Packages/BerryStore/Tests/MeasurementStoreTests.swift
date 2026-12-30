import BerryDriverKit
import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("Numbers read from the rows of a table")
struct MeasurementStoreTests {
    private let profile = UUID()
    private let orders = TableRef(database: "public", name: "orders")

    private func connection(host: String = "db.example.com") -> ConnectionProfile {
        ConnectionProfile(id: profile, driverID: "postgres", name: "Shop", host: host, port: 5432, database: "shop")
    }

    private func place(_ host: String = "db.example.com") -> String { connection(host: host).placeFingerprint(database: "shop") }

    private func makeStore() throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        try store.save(connection())
        return store
    }

    /// `minute` is when the reading ended.
    private func number(
        _ value: Int64?, isWhole: Bool = true, minute: Int? = 1, measure: String = "rows", column: String? = nil, target: String? = nil,
        table: String = "orders", catalog: String? = "shop", host: String = "db.example.com"
    ) -> MeasurementRecord {
        MeasurementRecord(
            profileID: profile, catalog: catalog, placeFingerprint: place(host), schema: "public", table: table, column: column,
            measure: measure, target: target, isWhole: isWhole, readAt: minute.map { Date(timeIntervalSince1970: Double($0) * 60) },
            value: value, evidenceJSON: #"{"of":\#(minute ?? 0)}"#, tableMark: "mark"
        )
    }

    private func kept(_ store: BerryStore, host: String = "db.example.com") throws -> [MeasurementRecord] {
        try store.measurements(profileID: profile, catalog: "shop", placeFingerprint: place(host), table: orders)
    }

    private func count(in store: BerryStore) throws -> Int? {
        try store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM measurement") }
    }

    // MARK: Keeping

    @Test func aRecordReadsBackAsItWasSaved() throws {
        let store = try makeStore()
        let records = [
            number(3, isWhole: false, measure: "without_parent", column: "customer_id", target: "public.customers (id)"), number(7),
        ]
        let isSaved = try store.saveMeasurements(records)
        #expect(isSaved)
        // Those of the table itself come first.
        #expect(try kept(store) == records.reversed())
    }

    @Test func aLaterReadingTakesThePlaceOfTheEarlier() throws {
        let store = try makeStore()
        // An empty column, target or database is one place and not many.
        try store.saveMeasurements([number(7, minute: 1)])
        try store.saveMeasurements([number(9, minute: 2)])
        #expect(try kept(store) == [number(9, minute: 2)])
        // Two windows: the one that read first saves last.
        try store.saveMeasurements([number(8, minute: 1)])
        #expect(try kept(store) == [number(9, minute: 2)])
        #expect(try count(in: store) == 1)
    }

    @Test func aPartialCountDoesNotReplaceAWholeOne() throws {
        let store = try makeStore()
        try store.saveMeasurements([number(100, minute: 1)])
        try store.saveMeasurements([number(40, isWhole: false, minute: 2)])
        #expect(try kept(store) == [number(100, minute: 1), number(40, isWhole: false, minute: 2)])

        // A later one of the whole table ends it, and nothing brings it back.
        try store.saveMeasurements([number(120, minute: 3)])
        #expect(try kept(store) == [number(120, minute: 3)])
        try store.saveMeasurements([number(40, isWhole: false, minute: 2)])
        #expect(try kept(store) == [number(120, minute: 3)])
        // One of another column is another number.
        try store.saveMeasurements([number(5, isWhole: false, minute: 1, measure: "filled", column: "note")])
        #expect(try kept(store).count == 2)
    }

    @Test func noNumberIsStoredAsNoNumber() throws {
        let store = try makeStore()
        try store.saveMeasurements([number(nil, isWhole: false, minute: nil), number(0, measure: "filled", column: "note")])
        let isNull = try store.read { try Bool.fetchOne($0, sql: "SELECT value IS NULL FROM measurement WHERE measure = 'rows'") }
        #expect(isNull == true)
        #expect(try kept(store).map(\.value) == [nil, 0])
    }

    @Test func aReadingWithoutANumberLeavesTheEarlierNumber() throws {
        let store = try makeStore()
        try store.saveMeasurements([number(40, isWhole: false, minute: 1)])
        try store.saveMeasurements([number(nil, isWhole: false, minute: 2)])
        #expect(try kept(store) == [number(40, isWhole: false, minute: 1)])
        try store.saveMeasurements([number(50, isWhole: false, minute: 3)])
        #expect(try kept(store) == [number(50, isWhole: false, minute: 3)])
    }

    @Test func aNumberIsKeptWhicheverIsSavedFirst() throws {
        let store = try makeStore()
        try store.saveMeasurements([number(nil, isWhole: false, minute: 2)])
        try store.saveMeasurements([number(40, isWhole: false, minute: 1)])
        #expect(try kept(store) == [number(40, isWhole: false, minute: 1)])
    }

    /// The clock was ahead when the first one was read, and is right again.
    @Test func aTimeAheadRefusesNoLaterNumber() throws {
        let inTenYears = Int(Date().timeIntervalSince1970 / 60) + 10 * 365 * 24 * 60
        for isWhole in [true, false] {
            let store = try makeStore()
            try store.saveMeasurements([number(7, isWhole: isWhole, minute: inTenYears)])
            try store.saveMeasurements([number(9, isWhole: isWhole, minute: 1)])
            #expect(try kept(store) == [number(9, isWhole: isWhole, minute: 1)])
        }
        // One of the whole table does not end a part for that time either.
        let store = try makeStore()
        try store.saveMeasurements([number(7, minute: inTenYears)])
        try store.saveMeasurements([number(4, isWhole: false, minute: 1)])
        #expect(try kept(store).map(\.value) == [7, 4])
    }

    @Test func anUnknownMeasureIsKept() throws {
        let store = try makeStore()
        let later = number(12, measure: "of_a_later_version", column: "note")
        try store.saveMeasurements([later, number(7, minute: 1)])
        try store.saveMeasurements([number(9, minute: 2)])
        #expect(try kept(store) == [number(9, minute: 2), later])
    }

    // MARK: Places

    @Test func anotherServerHasItsOwnNumbers() throws {
        let store = try makeStore()
        try store.saveMeasurements([number(7)])
        try store.saveMeasurements([number(1, host: "test.example.com")])
        #expect(try kept(store).map(\.value) == [7])
        #expect(try kept(store, host: "test.example.com").map(\.value) == [1])
    }

    @Test func aDatabaseAndATableHaveTheirOwnNumbers() throws {
        let store = try makeStore()
        try store.saveMeasurements([number(7), number(2, table: "Orders"), number(3, catalog: "archive"), number(4, catalog: nil)])
        func values(_ catalog: String?, _ table: TableRef?) throws -> [Int64?] {
            try store.measurements(profileID: profile, catalog: catalog, placeFingerprint: place(), table: table).map(\.value)
        }
        #expect(try values("shop", orders) == [7])
        #expect(try values("shop", nil) == [2, 7])
        #expect(try values("archive", nil) == [3])
        #expect(try values(nil, orders) == [4])
    }

    // MARK: Deleting

    /// The row of the connection alone is deleted, as by an earlier version of
    /// the app, which does not know the table.
    @Test func deletingTheConnectionDeletesThem() throws {
        let store = try makeStore()
        try store.saveMeasurements([number(7)])
        try store.write { try $0.execute(sql: "DELETE FROM connection_profile WHERE id = ?", arguments: [profile]) }
        #expect(try count(in: store) == 0)

        // A reading that ends after that.
        try store.saveMeasurements([number(7)])
        #expect(try count(in: store) == 0)
    }

    @Test func deletingTheStoredSchemaDeletesThem() throws {
        let store = try makeStore()
        try store.saveMeasurements([number(7), number(1, host: "test.example.com")])
        try store.deleteSchemaGraph(profileID: profile)
        #expect(try count(in: store) == 0)
    }

    @Test func thoseOfOneTableCanBeDeleted() throws {
        let store = try makeStore()
        let others = [number(3, catalog: "archive"), number(1, host: "test.example.com")]
        try store.saveMeasurements([number(7), number(2, table: "customers")] + others)
        try store.deleteMeasurements(profileID: profile, catalog: "shop", placeFingerprint: place(), table: orders)
        #expect(try kept(store).isEmpty)
        #expect(try count(in: store) == 3)
        try store.deleteMeasurements(profileID: profile, catalog: "shop", placeFingerprint: place())
        #expect(try count(in: store) == 2)
        #expect(try kept(store, host: "test.example.com").count == 1)
    }

    /// The numbers of a connection whose schema was never stored are there
    /// again after the next start.
    @Test func openingAStoreOfTheVersionBefore() throws {
        let path = NSTemporaryDirectory() + "berry-measurements-\(UUID().uuidString).sqlite"
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        do {
            let queue = try DatabaseQueue(path: path, configuration: BerryStoreMigrationRecoveryTests.configuration)
            try BerryStore.migrator.migrate(queue, upTo: "v251-schema-health")
            try queue.write { try connection().insertKnownColumns($0) }
        }
        do {
            let store = try BerryStore(path: path)
            #expect(try store.allProfiles().map(\.id) == [profile])
            #expect(try kept(store).isEmpty)
            try store.saveMeasurements([number(7)])
        }
        #expect(try kept(BerryStore(path: path)) == [number(7)])
    }
}
