import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("Statistics of tables and indexes by day")
struct SchemaStatsDayTests {
    private let profile = UUID()

    private func connection(host: String = "db.example.com") -> ConnectionProfile {
        ConnectionProfile(id: profile, driverID: "postgres", name: "Shop", host: host, port: 5432, database: "shop")
    }

    private func makeStore() throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        try store.save(connection())
        try store.updateSchemaGraphState(profileID: profile) { $0.objectCount = 1 }
        return store
    }

    /// Stores a reading of a connection to `host`, whose clock is that of the
    /// Mac unless `countedAt` says another time.
    private func read(
        _ rows: [SchemaStatsRecord], from host: String = "db.example.com", countedAt: Date? = nil, into store: BerryStore
    ) throws {
        try store.replaceSchemaStats(
            profileID: profile, place: connection(host: host).placeFingerprint(database: "shop"), rows: rows,
            countedAt: countedAt ?? rows.first?.updatedAt
        )
    }

    private func counters(_ scans: Int64, since: Int64? = 1_700_000_000, oid: Int64? = 7) -> SchemaIndexCounters {
        SchemaIndexCounters(idxScan: scans, countsSince: since, oid: oid)
    }

    /// A time of the calendar the store counts days by, so that the tests do
    /// not depend on the time zone. A day past the end of a month is one of
    /// the next.
    private func time(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) throws -> Date {
        let parts = DateComponents(year: year, month: month, day: day, hour: hour)
        return try #require(Calendar(identifier: .gregorian).date(from: parts))
    }

    private func table(
        _ name: String = "orders", in database: String = "public", at time: Date, rows: Int64? = 1,
        indexes: [String: SchemaIndexCounters]? = nil, countsSince: Date? = nil
    ) throws -> SchemaStatsRecord {
        let json = try indexes.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        return SchemaStatsRecord(
            profileID: profile, database: database, name: name, rows: rows, sizeBytes: 8_192, seqScan: 3, idxScan: 4, indexStats: json,
            updatedAt: time, countsSince: countsSince
        )
    }

    private func days(_ store: BerryStore, _ name: String = "orders", in database: String = "public") throws -> [SchemaStatsDay] {
        try store.schemaStatsDays(profileID: profile, database: database, name: name)
    }

    private func count(_ table: String, in store: BerryStore) throws -> Int? {
        try store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") }
    }

    // MARK: Days

    @Test func laterReadingOfTheDayReplacesTheEarlier() throws {
        let store = try makeStore()
        let since = try time(2025, 12, 1)
        let (morning, evening) = (try time(2026, 1, 5, hour: 8), try time(2026, 1, 5, hour: 20))
        try read([table(at: morning, rows: 10)], into: store)
        try read([table(at: evening, rows: 12, countsSince: since)], into: store)

        let last = SchemaStatsDay(day: 20_260_105, readAt: evening, rows: 12, sizeBytes: 8_192, seqScan: 3, idxScan: 4, countsSince: since)
        #expect(try days(store) == [last])
        #expect(try store.schemaStats(profileID: profile, database: "public", name: "orders")?.countsSince == since)

        // Another window read earlier and stores later.
        try read([table(at: morning, rows: 11)], into: store)
        #expect(try days(store) == [last])

        // Nothing changed since.
        try read([table(at: time(2026, 1, 5, hour: 22), rows: 12, countsSince: since)], into: store)
        #expect(try days(store) == [last])
    }

    @Test func dayWithoutAReadingIsAGap() throws {
        let store = try makeStore()
        for day in [1, 2, 5] { try read([table(at: time(2026, 1, day))], into: store) }
        #expect(try days(store).map(\.day) == [20_260_101, 20_260_102, 20_260_105])
    }

    @Test func aNumberThatIsNotKnownIsNotZero() throws {
        let store = try makeStore()
        try read([table(at: time(2026, 1, 1, hour: 8), rows: 10)], into: store)
        try read([table(at: time(2026, 1, 1, hour: 9), rows: nil)], into: store)
        let day = try #require(try days(store).first)
        #expect(day.rows == nil && day.countsSince == nil && day.sizeBytes == 8_192)
    }

    @Test func oldDaysBecomeOnePerMonth() throws {
        let store = try makeStore()
        // From 10 January to 28 July.
        for day in 0..<200 { try read([table(at: time(2026, 1, 10 + day))], into: store) }
        let kept = try days(store).map(\.day)
        #expect(kept.count == 95)
        #expect(Array(kept.prefix(6)) == [20_260_110, 20_260_201, 20_260_301, 20_260_401, 20_260_429, 20_260_430])
        #expect(kept.last == 20_260_728)
    }

    @Test func olderThanThreeYearsGoes() throws {
        let store = try makeStore()
        try read([
            table(at: time(2023, 1, 15)), table("gone", at: time(2023, 1, 15)),
        ], into: store)
        for (year, month, day) in [(2023, 2, 3), (2026, 2, 10), (2026, 2, 11)] {
            try read([table(at: time(year, month, day))], into: store)
        }
        #expect(try days(store).map(\.day) == [20_230_203, 20_260_210, 20_260_211])
        #expect(try days(store, "gone").isEmpty)
        #expect(try count("schema_stats_series", in: store) == 1)
    }

    @Test func aClockThatIsYearsAheadOnceDeletesNothing() throws {
        let store = try makeStore()
        for (year, day) in [(2026, 1), (2026, 2), (2036, 3), (2026, 3), (2026, 4)] {
            try read([table(at: time(year, 1, day))], into: store)
        }
        #expect(try days(store).map(\.day) == [20_260_101, 20_260_102, 20_260_103, 20_260_104, 20_360_103])
    }

    /// The day before is read later, after a flight to the west.
    @Test func daysAreInTheOrderOfTheReadings() throws {
        let store = try makeStore()
        try read([table(at: time(2026, 1, 28))], into: store)
        try store.write { try $0.execute(sql: "UPDATE schema_stats_day SET day = 20260129") }
        try read([table(at: time(2026, 1, 28, hour: 13))], into: store)
        #expect(try days(store).map(\.day) == [20_260_129, 20_260_128])
    }

    @Test func tableThatIsGoneKeepsItsDays() throws {
        let store = try makeStore()
        try read([table(at: time(2026, 1, 1)), table("old", at: time(2026, 1, 1))], into: store)
        try read([table(at: time(2026, 1, 2))], into: store)
        #expect(try days(store, "old").map(\.day) == [20_260_101])
        #expect(try store.schemaStats(profileID: profile).map(\.name) == ["orders"])
    }

    /// The statistics of a file that was opened without being saved have no
    /// connection to go with.
    @Test func aConnectionThatIsNotSavedHasNoHistory() throws {
        let store = try BerryStore(path: ":memory:")
        try store.updateSchemaGraphState(profileID: profile) { $0.objectCount = 1 }
        try read([
            table(at: time(2026, 1, 1), indexes: ["orders_pkey": counters(1)]),
        ], into: store)
        #expect(try store.schemaStats(profileID: profile).count == 1)
        #expect(try count("schema_stats_series", in: store) == 0)
        #expect(try days(store).isEmpty && store.schemaIndexWatches(profileID: profile).isEmpty)
    }

    @Test func aReadingWithoutAPlaceHasNoHistory() throws {
        let store = try makeStore()
        try store.replaceSchemaStats(profileID: profile, place: nil, rows: [table(at: time(2026, 1, 1))])
        #expect(try store.schemaStats(profileID: profile).count == 1)
        #expect(try count("schema_stats_series", in: store) == 0)
    }

    @Test func anotherServerStartsASeriesOfItsOwn() throws {
        let store = try makeStore()
        func read(_ day: Int, from host: String = "db.example.com", rows: Int64, scans: Int64) throws {
            try self.read(
                [table(at: time(2026, 1, day), rows: rows, indexes: ["orders_pkey": counters(scans)])], from: host, into: store
            )
        }
        try read(1, rows: 10, scans: 100)
        try store.save(connection(host: "other.example.com"))
        #expect(try days(store).isEmpty && store.schemaIndexWatches(profileID: profile).isEmpty)
        try read(2, from: "other.example.com", rows: 7_000, scans: 5)
        #expect(try days(store).map(\.rows) == [7_000])

        try store.save(connection())
        #expect(try days(store).map(\.rows) == [10])
        try read(3, rows: 11, scans: 120)
        #expect(try days(store).map(\.rows) == [10, 11])
        let watch = try #require(try store.schemaIndexWatches(profileID: profile).first)
        #expect(try watch.watchedSince == time(2026, 1, 1) && watch.scans == 120)
    }

    /// The connection is edited while it is open.
    @Test func aReadingBelongsToTheServerThatWasRead() throws {
        let store = try makeStore()
        try store.save(connection(host: "other.example.com"))
        try read([table(at: time(2026, 1, 1), indexes: ["orders_pkey": counters(0)])], into: store)
        #expect(try days(store).isEmpty && store.schemaIndexWatches(profileID: profile).isEmpty)

        try store.save(connection())
        #expect(try days(store).count == 1 && store.schemaIndexWatches(profileID: profile).count == 1)
    }

    // MARK: Deleting

    private func fill(_ store: BerryStore, from host: String = "db.example.com") throws {
        try read(["public", "archive"].map {
            try table(in: $0, at: time(2026, 1, 1), indexes: ["orders_pkey": counters(1)])
        }, from: host, into: store)
    }

    @Test func deletingTheStoredSchemaDeletesItsDays() throws {
        let store = try makeStore()
        try fill(store)
        // Also those of a server the connection no longer leads to.
        try store.save(connection(host: "other.example.com"))
        try store.deleteSchemaGraph(profileID: profile)
        for table in ["schema_stats_series", "schema_stats_day", "schema_index_watch"] {
            #expect(try count(table, in: store) == 0, "\(table)")
        }

        // A reading that began before.
        try fill(store)
        #expect(try count("schema_stats_series", in: store) == 0)
    }

    /// The selection is of the schemas of the present server.
    @Test func aSelectionLeavesTheDaysOfAnEarlierServer() throws {
        let store = try makeStore()
        try fill(store)
        try store.save(connection(host: "other.example.com"))
        try fill(store, from: "other.example.com")
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["public"], now: time(2026, 1, 1))
        try read([table(at: time(2026, 1, 2))], from: "other.example.com", into: store)
        #expect(try days(store).count == 2 && days(store, in: "archive").isEmpty)

        try store.save(connection())
        #expect(try days(store).count == 1 && days(store, in: "archive").count == 1)
    }

    @Test func aSchemaThatIsNotSelectedLosesItsDays() throws {
        let store = try makeStore()
        try fill(store)
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["public"], now: time(2026, 1, 1))
        #expect(try days(store).count == 1 && days(store, in: "archive").isEmpty)
        #expect(try store.schemaIndexWatches(profileID: profile).map(\.database) == ["public"])

        // A reading that began before the selection was saved.
        try fill(store)
        #expect(try days(store, in: "archive").isEmpty)
    }

    /// An earlier version of the app saves a selection and leaves the days.
    @Test func aSelectionOfAnEarlierVersionHoldsFromTheNextReading() throws {
        let store = try makeStore()
        try fill(store)
        try store.updateSchemaGraphState(profileID: profile) { $0.selectedSchemas = #"["public"]"# }
        try read([table(at: time(2026, 1, 2))], into: store)
        #expect(try days(store).count == 2 && days(store, in: "archive").isEmpty)
    }

    /// The row of the connection alone is deleted, as by an earlier version of
    /// the app, which does not know the tables.
    @Test func deletingTheConnectionDeletesItsDays() throws {
        let store = try makeStore()
        try fill(store)
        try store.write { try $0.execute(sql: "DELETE FROM connection_profile WHERE id = ?", arguments: [profile]) }
        for table in ["schema_stats_series", "schema_stats_day", "schema_index_watch"] {
            #expect(try count(table, in: store) == 0, "\(table)")
        }
    }

    /// A store of the version before, with statistics in it. An earlier
    /// version that deletes the stored schema leaves the days until the store
    /// is opened next.
    @Test func openingAStoreThatAnEarlierVersionUsed() throws {
        let path = NSTemporaryDirectory() + "berry-days-\(UUID().uuidString).sqlite"
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        do {
            let queue = try DatabaseQueue(path: path, configuration: BerryStoreMigrationRecoveryTests.configuration)
            try BerryStore.migrator.migrate(queue, upTo: "v249-schema-annotations")
            try BerryStore(dbQueue: queue).save(connection())
            try queue.write { db in
                try db.execute(
                    sql: "INSERT INTO schema_stats (profileID, database, name, rows, updatedAt) VALUES (?, 'public', 'orders', 7, ?)",
                    arguments: [profile, time(2026, 1, 1)]
                )
            }
        }
        do {
            let store = try BerryStore(path: path)
            let stats = try #require(try store.schemaStats(profileID: profile).first)
            #expect(stats.rows == 7 && stats.countsSince == nil)
            #expect(try days(store).isEmpty)
            try store.updateSchemaGraphState(profileID: profile) { $0.objectCount = 1 }
            try fill(store)
        }
        do {
            let store = try BerryStore(path: path)
            #expect(try days(store).count == 1)
            try store.write { try $0.execute(sql: "DELETE FROM schema_graph_state") }
        }
        #expect(try count("schema_stats_series", in: BerryStore(path: path)) == 0)
    }

    // MARK: Counting periods

    /// The watch after each of `readings`, on successive days from 1 January.
    private func watch(_ readings: [SchemaIndexCounters?]) throws -> SchemaIndexWatch? {
        let store = try makeStore()
        for (offset, counter) in readings.enumerated() {
            var indexes = ["orders_pkey": counters(0)]
            indexes["orders_note"] = counter
            try read([table(at: time(2026, 1, 1 + offset), indexes: indexes)], into: store)
        }
        return try store.schemaIndexWatches(profileID: profile).first { $0.index == "orders_note" }
    }

    private func seconds(_ day: Int) throws -> Int64 { Int64(try time(2026, 1, day, hour: 6).timeIntervalSince1970) }

    @Test func aRisingCounterStaysInItsPeriod() throws {
        let watch = try #require(try watch([10, 15, 15].map { counters($0) }))
        #expect(watch == SchemaIndexWatch(
            database: "public", table: "orders", index: "orders_note", watchedSince: try time(2026, 1, 1),
            countsSince: Date(timeIntervalSince1970: 1_700_000_000), scans: 15, lastReadAt: try time(2026, 1, 3),
            lastRoseAt: try time(2026, 1, 2), oid: 7
        ))
    }

    @Test func lowerCounterStartsANewPeriod() throws {
        let watch = try #require(try watch([10, 15, 3].map { counters($0) }))
        #expect(try watch.watchedSince == time(2026, 1, 3) && watch.scans == 3 && watch.lastRoseAt == nil)
    }

    @Test func anotherResetTimeStartsANewPeriod() throws {
        let watch = try #require(try watch([counters(10), counters(20, since: seconds(2))]))
        #expect(try watch.watchedSince == time(2026, 1, 2) && watch.lastRoseAt == nil)
        #expect(try watch.countsSince == time(2026, 1, 2, hour: 6))
    }

    /// The index was scanned between the readings, and the server lost its
    /// counters after that. A failover to a server that has counted for longer
    /// looks the same, with an earlier time.
    @Test(arguments: [1_750_000_000, 1_600_000_000] as [Int64])
    func anIndexAtZeroStartsANewPeriodAfterACrash(since: Int64) throws {
        let watch = try #require(try watch([counters(0), counters(0, since: since), counters(0, since: since)]))
        #expect(try watch.watchedSince == time(2026, 1, 2) && watch.lastReadAt == time(2026, 1, 3))
    }

    @Test func aResetTimeThatIsRefusedOnceEndsNothing() throws {
        let store = try makeStore()
        func read(_ day: Int, _ counter: SchemaIndexCounters, isAnswered: Bool) throws {
            try store.replaceSchemaStats(
                profileID: profile, place: connection().placeFingerprint(database: "shop"),
                rows: [table(at: time(2026, 1, day), indexes: ["orders_pkey": counter])],
                countedAt: isAnswered ? time(2026, 1, day) : nil
            )
        }
        try read(1, counters(10, since: nil), isAnswered: false)
        #expect(try store.schemaIndexWatches(profileID: profile).isEmpty)
        try read(2, counters(10), isAnswered: true)
        let first = try store.schemaIndexWatches(profileID: profile)
        #expect(try first.map(\.watchedSince) == [time(2026, 1, 2)])
        try read(3, counters(3, since: nil), isAnswered: false)
        #expect(try store.schemaIndexWatches(profileID: profile) == first)
        try read(4, counters(11), isAnswered: true)
        let last = try #require(try store.schemaIndexWatches(profileID: profile).first)
        #expect(try last.watchedSince == time(2026, 1, 2) && last.lastRoseAt == time(2026, 1, 4))
        #expect(try days(store).count == 4)
    }

    /// Scans that the server did not count meanwhile are not known.
    @Test func aWatchEndsWhenTheServerDoesNotCount() throws {
        #expect(try watch([counters(0), counters(0, since: nil)]) == nil)
        let after = try #require(try watch([counters(0), counters(0, since: nil), counters(0)]))
        #expect(try after.watchedSince == time(2026, 1, 3))
    }

    @Test func watchBeginsAgainWhenTheIndexIsMadeAgain() throws {
        let between = try #require(try watch([7, 8].map { counters(0, oid: $0) }))
        #expect(try between.watchedSince == time(2026, 1, 2))
        let seenGone = try #require(try watch([counters(0), nil, counters(0)]))
        #expect(try seenGone.watchedSince == time(2026, 1, 3))
        #expect(try watch([counters(0), nil]) == nil)
    }

    @Test func indexesThatCouldNotBeReadStayWatched() throws {
        let store = try makeStore()
        let readings: [(day: Int, indexes: [String: SchemaIndexCounters]?)] = [
            (1, ["orders_pkey": counters(1)]), (2, nil),
        ]
        for (day, indexes) in readings {
            try read([table(at: time(2026, 1, day), indexes: indexes)], into: store)
        }
        let watch = try #require(try store.schemaIndexWatches(profileID: profile).first)
        #expect(try watch.lastReadAt == time(2026, 1, 1))
    }

    /// The reading with the later time can have the lower counter.
    @Test func twoWindowsThatReadAtOnceStartNoNewPeriod() throws {
        let store = try makeStore()
        let first = try time(2026, 1, 1)
        for (offset, scans) in [(0, 100), (86_400, 205), (86_401, 200), (86_399, 190), (172_800, 210)] as [(TimeInterval, Int64)] {
            try read([
                table(at: first + offset, indexes: ["orders_pkey": counters(scans)]),
            ], into: store)
        }
        let watch = try #require(try store.schemaIndexWatches(profileID: profile).first)
        #expect(watch.watchedSince == first && watch.scans == 210)
    }

    /// A Mac without a battery can wake up in another year.
    @Test func theClockOfTheMacDoesNotCount() throws {
        let store = try makeStore()
        for (year, day) in [(2026, 1), (2001, 2), (2026, 3)] {
            try read(
                [table(at: time(year, 1, day), indexes: ["orders_pkey": counters(0)])], countedAt: time(2026, 1, day), into: store
            )
        }
        let watch = try #require(try store.schemaIndexWatches(profileID: profile).first)
        #expect(try watch.watchedSince == time(2026, 1, 1) && watch.lastReadAt == time(2026, 1, 3))
    }

    @Test func watchesOfSomeTablesAreThoseAlone() throws {
        let store = try makeStore(), day = try time(2026, 1, 1)
        let index = ["i": counters(0)]
        try read([
            table(at: day, indexes: index), table("lines", at: day, indexes: index), table(in: "archive", at: day, indexes: index),
        ], countedAt: day, into: store)
        let some = try store.schemaIndexWatches(profileID: profile, objects: [("public", "lines"), ("archive", "orders"), ("public", "gone")])
        #expect(some.map(\.database) == ["archive", "public"] && some.map(\.table) == ["orders", "lines"])
        #expect(try store.schemaIndexWatches(profileID: profile).count == 3)
        #expect(try store.schemaIndexWatches(profileID: profile, objects: []).isEmpty)
        #expect(try store.schemaIndexWatches(profileID: profile, place: "elsewhere").isEmpty)
    }

    /// A server that is resumed from a snapshot has the time of the snapshot
    /// until its clock is set.
    @Test func aServerClockThatWasBehindOnceDoesNotProlongThePeriod() throws {
        let store = try makeStore()
        for (day, serverDay, scans) in [(100, 100, 400), (101, 101, 500), (102, 81, 510), (103, 103, 510)] as [(Int, Int, Int64)] {
            try read(
                [table(at: time(2026, 1, day), indexes: ["orders_pkey": counters(scans)])], countedAt: time(2026, 1, serverDay), into: store
            )
        }
        let watch = try #require(try store.schemaIndexWatches(profileID: profile).first)
        #expect(try watch.watchedSince == time(2026, 1, 100) && watch.lastRoseAt == time(2026, 1, 103))
    }

    @Test func aServerWhoseClockWasAheadDoesNotStopTheWatch() throws {
        let store = try makeStore()
        for (year, scans) in [(2031, 5), (2026, 6)] as [(Int, Int64)] {
            try read([
                table(at: time(year, 1, 1), indexes: ["orders_pkey": counters(scans)]),
            ], into: store)
        }
        let watch = try #require(try store.schemaIndexWatches(profileID: profile).first)
        #expect(try watch.watchedSince == time(2026, 1, 1) && watch.lastReadAt == time(2026, 1, 1))
    }
}
