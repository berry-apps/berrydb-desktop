import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryGraph

@Suite("Numbers of a table and how they are known")
struct MeasurementsTests {
    private let profile = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example.com", port: 5432, database: "shop")
    private let orders = TableRef(database: "public", name: "orders")
    private let columns = [
        ColumnInfo(name: "id", declaredType: "bigint", isNullable: false, defaultValue: nil, isPrimaryKey: true),
        ColumnInfo(name: "email", declaredType: "text", isNullable: true, defaultValue: nil, isPrimaryKey: false),
    ]

    private func makeStore(path: String = ":memory:") throws -> BerryStore {
        let store = try BerryStore(path: path)
        try store.save(profile)
        return store
    }

    private func measurements(_ store: BerryStore) -> Measurements {
        Measurements(store: store, profileID: profile.id, catalog: "shop", placeFingerprint: profile.placeFingerprint(database: "shop"))
    }

    private func records(_ store: BerryStore) throws -> [MeasurementRecord] {
        try store.measurements(profileID: profile.id, catalog: "shop", placeFingerprint: profile.placeFingerprint(database: "shop"))
    }

    private func evidence(_ count: Evidence.Count = .exact, minute: Double = 1, reason: Evidence.Reason? = nil) -> Evidence {
        Evidence(
            count: count, source: .query, readAt: Date(timeIntervalSince1970: minute * 60), rowsRead: 50,
            sampleKind: count == .sample ? .pages : nil, reason: reason
        )
    }

    @discardableResult
    private func keep(
        _ numbers: [ReadingResult.Number], values: [String: RowValues] = [:], mark: ReadingMark? = nil, of table: TableRef? = nil,
        in store: BerryStore
    ) throws -> Bool {
        let reading = TableReading(table: table ?? orders, measures: numbers.map(\.measure))
        let result = ReadingResult(numbers: numbers, values: values, rowsRead: 50, isOver: mark == nil, mark: mark)
        return try measurements(store).keep(result, of: reading, columns: columns)
    }

    @Test func eachMeasureReadsBackWithItsEvidence() throws {
        let store = try makeStore()
        let customers = TableRef(database: "crm", name: "customers.old")
        let measures: [ReadingMeasure] = [
            .rows, .filled("email"), .filled(""), .longest("email"),
            .withoutParent(ParentKey(columns: ["customer id"], parent: customers, key: ["id"])),
            .withoutParent(ParentKey(columns: ["region", "customer"], parent: customers, key: ["region", "a, b"])),
        ]
        let numbers = measures.enumerated().map { place, measure in
            ReadingResult.Number(measure: measure, value: Int64(place), evidence: evidence())
        }
        try keep(numbers, in: store)
        let known = try measurements(store).numbers(of: orders)
        #expect(known.count == numbers.count)
        for number in numbers { #expect(known.contains(number), "\(number.measure)") }
        #expect(try measurements(store).numbers(of: customers).isEmpty)
    }

    /// `TableRef` compares the database too, and the stored text has none.
    @Test func theParentIsInTheDatabaseOfTheTable() throws {
        let store = try makeStore()
        let table = TableRef(database: "dbo", name: "orders", catalog: "shop")
        let parent = TableRef(database: "dbo", name: "customers", catalog: "shop")
        let measure = ReadingMeasure.withoutParent(ParentKey(columns: ["customer_id"], parent: parent, key: ["id"]))
        try keep([.init(measure: measure, value: 0, evidence: evidence())], of: table, in: store)
        #expect(try measurements(store).numbers(of: table).map(\.measure) == [measure])
    }

    /// As after `USE archive`, where the same schema and name are another table.
    @Test func aTableOfAnotherDatabaseHasNoNumbersHere() throws {
        let store = try makeStore()
        let here = TableRef(database: "dbo", name: "orders", catalog: "shop")
        let other = TableRef(database: "dbo", name: "orders", catalog: "archive")
        let rows = ReadingResult.Number(measure: .rows, value: 9_000_000, evidence: evidence(minute: 1))
        let isKept = try keep([rows], of: here, in: store)
        let isOtherKept = try keep([.init(measure: .rows, value: 12, evidence: evidence(minute: 2))], of: other, in: store)
        #expect(isKept && !isOtherKept)
        #expect(try measurements(store).numbers(of: here) == [rows])
        #expect(try measurements(store).numbers(of: other).isEmpty)
        // A connection that cannot change its database does not name it.
        #expect(try measurements(store).numbers(of: TableRef(database: "dbo", name: "orders")) == [rows])
    }

    /// Two columns with a comma in a name read as three.
    @Test func whatCannotBeReadBackIsNotStored() throws {
        let store = try makeStore()
        let customers = TableRef(database: "public", name: "customers")
        let measures: [ReadingMeasure] = [
            .withoutParent(ParentKey(columns: ["a, b", "c"], parent: customers, key: ["id", "region"])),
            .withoutParent(ParentKey(columns: ["customer_id"], parent: TableRef(database: "public", name: ""), key: ["id"])),
        ]
        try keep(measures.map { .init(measure: $0, value: 1, evidence: evidence()) }, in: store)
        #expect(try records(store).isEmpty)
    }

    @Test func aPartialCountStandsBehindTheWholeOne() throws {
        let store = try makeStore()
        let whole = ReadingResult.Number(measure: .rows, value: 100, evidence: evidence(minute: 1))
        let part = ReadingResult.Number(measure: .rows, value: 40, evidence: evidence(.atLeast, minute: 2, reason: .stopped))
        try keep([whole], in: store)
        try keep([part], in: store)
        #expect(try measurements(store).numbers(of: orders) == [whole, part])
    }

    /// So that a screen can say that the table has changed since.
    @Test func aNumberComesWithWhatTheTableWasLike() throws {
        let store = try makeStore()
        let rows = ReadingResult.Number(measure: .rows, value: 100, evidence: evidence())
        try keep([rows], in: store)
        #expect(try measurements(store).kept(of: orders) == [.init(number: rows, tableMark: Measurements.mark(of: columns))])
        #expect(Measurements.mark(of: columns) != Measurements.mark(of: Array(columns.prefix(1))))
    }

    @Test func aSampleAndNoNumberAreNotOfTheWholeTable() throws {
        let store = try makeStore()
        let sample = ReadingResult.Number(measure: .filled("email"), value: 0, evidence: evidence(.sample))
        let none = ReadingResult.Number(measure: .rows, value: nil, evidence: evidence(.notCounted, reason: .tookTooLong))
        try keep([none, sample], in: store)
        let kept = try records(store)
        #expect(kept.map(\.value) == [nil, 0])
        #expect(kept.filter(\.isWhole).isEmpty)
        #expect(try measurements(store).numbers(of: orders) == [none, sample])
    }

    @Test func aMeasureOfALaterVersionStays() throws {
        let store = try makeStore()
        let later = MeasurementRecord(
            profileID: profile.id, catalog: "shop", placeFingerprint: profile.placeFingerprint(database: "shop"), schema: "public",
            table: "orders", column: "email", measure: "of_a_later_version", isWhole: true, value: 3, evidenceJSON: "{}"
        )
        try store.saveMeasurements([later])
        let rows = ReadingResult.Number(measure: .rows, value: 7, evidence: evidence())
        try keep([rows], in: store)
        #expect(try records(store).contains(later))
        #expect(try measurements(store).numbers(of: orders) == [rows])
    }

    /// Looks into the files of the store, so that no column of any table can
    /// hold one.
    @Test func aResultWithValuesStoresNumbersAlone() throws {
        let path = NSTemporaryDirectory() + "berry-values-\(UUID().uuidString).sqlite"
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let store = try makeStore(path: path)
        let secret = "mary@example.com"
        let failed = evidence(.notCounted, reason: .failed("invalid input syntax for type integer: \"\(secret)\""))
        try keep(
            [
                .init(measure: .rows, value: 2, evidence: evidence()),
                .init(measure: .values("email", atMost: 20), value: 1, evidence: evidence()),
                .init(measure: .longest("email"), value: nil, evidence: failed),
            ],
            values: ["email": RowValues(counts: [(value: .text(secret), rows: 2)], isComplete: true)],
            mark: ReadingMark(place: .key([.text(secret)])), in: store
        )
        #expect(try records(store).map(\.measure) == ["rows", "longest"])
        let numbers = try measurements(store).numbers(of: orders)
        #expect(numbers.last?.evidence.reason == .serverError(code: nil))

        var bytes = Data()
        for suffix in ["", "-wal"] { bytes += (try? Data(contentsOf: URL(fileURLWithPath: path + suffix))) ?? Data() }
        #expect(bytes.range(of: Data(#""rowsRead":50"#.utf8)) != nil, "the numbers are in these files")
        #expect(bytes.range(of: Data(secret.utf8)) == nil)
    }

    // MARK: Of every table

    @Test func everyTableComesFromOneReadOfTheStore() throws {
        let store = try makeStore(), counted = measurements(store)
        let customers = TableRef(database: "public", name: "customers"), archived = TableRef(database: "archive", name: "orders")
        let parent = ReadingMeasure.withoutParent(ParentKey(columns: ["customer_id"], parent: customers, key: ["id"]))
        for (place, table) in [orders, customers, archived].enumerated() {
            let part = ReadingResult.Number(measure: .rows, value: 3, evidence: evidence(.atLeast, minute: 2, reason: .stopped))
            let whole = [(measure: ReadingMeasure.rows, value: Int64(place)), (measure: parent, value: 0)].map {
                ReadingResult.Number(measure: $0.measure, value: $0.value, evidence: evidence())
            }
            try keep(whole, of: table, in: store)
            try keep([part], of: table, in: store)
        }
        let (all, statements) = try StatementLog.recording(store) { try counted.all() }
        #expect(statements.filter { $0.contains("FROM measurement") }.count == 1, "\(statements)")
        #expect(Set(all.keys) == [orders, customers, archived])
        #expect(all[orders]?.count == 3)
        for (table, kept) in all { #expect(try counted.kept(of: table) == kept) }
        #expect(try measurements(makeStore()).all().isEmpty)
    }

    /// As of a test server, or of another database of the same connection.
    @Test func aTableOfAnotherPlaceIsNotAmongThem() throws {
        let store = try makeStore()
        var test = profile
        test.host = "test.example.com"
        let there = Measurements(store: store, profileID: profile.id, catalog: "shop", placeFingerprint: test.placeFingerprint(database: "shop"))
        let archive = Measurements(
            store: store, profileID: profile.id, catalog: "archive", placeFingerprint: profile.placeFingerprint(database: "shop")
        )
        let rows = ReadingResult.Number(measure: .rows, value: 100, evidence: evidence())
        let result = ReadingResult(numbers: [rows], rowsRead: 100, isOver: true)
        try keep([rows], in: store)
        try there.keep(result, of: TableReading(table: TableRef(database: "public", name: "refunds"), measures: [.rows]), columns: columns)
        try archive.keep(result, of: TableReading(table: TableRef(database: "public", name: "invoices"), measures: [.rows]), columns: columns)
        #expect(try measurements(store).all().keys.map(\.name) == ["orders"])
        #expect(try there.all().keys.map(\.name) == ["refunds"])
        #expect(try archive.all().keys.map(\.name) == ["invoices"])
    }

    /// The names of a table carry no database, also where it was given with one.
    @Test func aTableIsFoundByItsSchemaAndName() throws {
        let store = try makeStore(), rows = ReadingResult.Number(measure: .rows, value: 100, evidence: evidence())
        try keep([rows], of: TableRef(database: "dbo", name: "orders", catalog: "shop"), in: store)
        let all = try measurements(store).all()
        #expect(all[TableRef(database: "dbo", name: "orders")]?.map(\.number) == [rows])
        #expect(all.keys.allSatisfy { $0.catalog == nil })
    }

    @Test func whatALaterVersionWroteIsLeftOut() throws {
        let store = try makeStore()
        func later(_ table: String, _ measure: String, evidence: String = "{}") -> MeasurementRecord {
            MeasurementRecord(
                profileID: profile.id, catalog: "shop", placeFingerprint: profile.placeFingerprint(database: "shop"), schema: "public",
                table: table, measure: measure, isWhole: true, value: 3, evidenceJSON: evidence
            )
        }
        let word = "of_a_later_version"
        try store.saveMeasurements([later("orders", word), later("customers", word), later("refunds", "rows", evidence: "[]")])
        let rows = ReadingResult.Number(measure: .rows, value: 7, evidence: evidence())
        try keep([rows], in: store)
        let all = try measurements(store).all()
        #expect(all.mapValues { $0.map(\.number) } == [orders: [rows]])
        #expect(try records(store).count == 4)
    }

    // MARK: What the table was like

    @Test func aTableWithoutColumnsHasNoMark() {
        let id = Compared.column("id", "int", key: true), note = Compared.column("note", "varchar(20)", nullable: true)
        #expect(Measurements.mark(of: Compared.table("orders", [id, note])) != nil)
        #expect(Measurements.mark(of: Compared.table("orders", [])) == nil)
        #expect(Measurements.mark(of: Compared.table("orders", [id], unread: .noAnswer)) == nil)
        // Of a type of which only the name is stored nobody can tell.
        var short = Compared.table("orders", [id, Compared.column("note", "varchar")])
        #expect(Measurements.mark(of: short) != nil)
        short.unrecorded = ["type_length"]
        #expect(Measurements.mark(of: short) == nil)
    }

    @Test func theMarkChangesWithTheColumnsAndTheKey() {
        func column(_ name: String, _ type: String, isNullable: Bool = true, isKey: Bool = false, exact: String? = nil) -> ColumnInfo {
            ColumnInfo(name: name, declaredType: type, isNullable: isNullable, defaultValue: nil, isPrimaryKey: isKey, exactType: exact)
        }
        let id = column("id", "int", isKey: true), note = column("note", "varchar", exact: "varchar(20)")
        let mark = Measurements.mark(of: [id, note])
        #expect(Measurements.mark(of: [note, id]) == mark)
        #expect(Measurements.mark(of: [id, column("note", "varchar", isNullable: false, exact: "varchar(20)")]) == mark)
        for other in [
            [id], [id, column("note", "varchar", exact: "varchar(40)")], [id, column("notes", "varchar", exact: "varchar(20)")],
            [column("id", "int"), note],
        ] {
            #expect(Measurements.mark(of: other) != mark)
        }
    }

    /// PostgreSQL names the schema of a type unless the search path of the
    /// session finds it, so one table reads in two ways.
    @Test(arguments: [
        ("mood", "public.mood"), ("mood[]", "public.mood[]"), (#""Mood""#, #""My types"."Mood""#),
        ("numeric(10,2)", "pg_catalog.numeric(10,2)"),
    ])
    func theSchemaOfATypeIsNoChange(short: String, whole: String) {
        func mark(_ type: String) -> String? { Measurements.mark(of: Compared.table("orders", [Compared.column("state", type)])) }
        #expect(mark(short) != nil && mark(short) == mark(whole))
        #expect(mark(short) != mark("integer"))
    }

    /// A point elsewhere in a type belongs to it.
    @Test func onlyASchemaIsLeftOutOfAType() {
        for type in ["enum('a.b','c')", "decimal(10.5)", "double precision", "geometry(Point,4326)", "", "."] {
            #expect(SearchPath.withoutSchemas(type) == type)
        }
        #expect(SearchPath.withoutSchemas("shop.public.mood") == "mood")
        #expect(SearchPath.withoutSchemas("setof  app.status []") == "setof  status []")
    }
}
