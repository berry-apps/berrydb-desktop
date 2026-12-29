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

    private func place(_ host: String = "db.example.com") -> String { connection(host: host).placeFingerprint(database: "shop") }

    /// Stores a reading of a connection to `host`, whose clock is that of the
    /// Mac unless `countedAt` says another time.
    private func read(
        _ rows: [SchemaStatsRecord], from host: String = "db.example.com", countedAt: Date? = nil, isPartial: Bool = false,
        into store: BerryStore
    ) throws {
        try store.replaceSchemaStats(
            profileID: profile, place: place(host), rows: rows, countedAt: countedAt ?? rows.first?.updatedAt, isPartial: isPartial
        )
    }

    private func counters(_ scans: Int64, since: Int64? = 1_700_000_000, oid: Int64? = 7) -> SchemaIndexCounters {
        SchemaIndexCounters(idxScan: scans, countsSince: since, oid: oid)
    }

    /// No scan, as read from a server that gives an index no identifier and
    /// says only when it was started: `seconds` after the usual time.
    private func looseCounters(movedBy seconds: Int64) -> SchemaIndexCounters {
        SchemaIndexCounters(idxScan: 0, countsSince: 1_700_000_000 + seconds, oid: 0, isStartLoose: true)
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

    /// The schema as it was read at `time`, with tables of these names alone.
    private func list(_ names: [String], version: String, at time: Date, of profile: UUID? = nil, into store: BerryStore) throws {
        let profile = profile ?? self.profile
        let objects = names.map { SchemaListedObject(database: "public", name: $0, kind: "table", fingerprint: version) }
        _ = try store.applySchemaListing(profileID: profile, objects: objects, relations: [], now: time)
        let details = names.map {
            SchemaDetailWrite(
                database: "public", name: $0, kind: "table", fingerprint: version, definitionHash: version, definition: "{}",
                columnText: "id", indexText: ""
            )
        }
        _ = try store.applySchemaDetails(profileID: profile, details: details, now: time, changeID: nil)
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

    /// The statement about the indexes, or the one about the start of the
    /// counters, was refused in the evening. The last reading says so with nil,
    /// and the day keeps the counters of the morning with their start.
    @Test func partThatWasNotReadStaysInItsDay() throws {
        let since = try time(2025, 12, 1), (morning, evening) = (try time(2026, 1, 5, hour: 8), try time(2026, 1, 5, hour: 20))
        for scans in [nil, 9] as [Int64?] {
            let store = try makeStore()
            try read([table(at: morning, rows: 10, indexes: ["orders_pkey": counters(0)], countsSince: since)], into: store)
            let limited = SchemaStatsRecord(
                profileID: profile, database: "public", name: "orders", rows: 12, sizeBytes: 9_000, seqScan: scans, idxScan: scans,
                updatedAt: evening
            )
            try store.replaceSchemaStats(profileID: profile, place: place(), rows: [limited], gaps: "[]")

            #expect(try days(store) == [SchemaStatsDay(
                day: 20_260_105, readAt: evening, rows: 12, sizeBytes: 9_000, seqScan: 3, idxScan: 4, countsSince: since
            )])
            let last = try #require(try store.schemaStats(profileID: profile, database: "public", name: "orders"))
            #expect(last.seqScan == scans && last.indexStats == nil && last.countsSince == nil)
            // Its 0 is of the morning, not of the evening.
            #expect(try store.schemaIndexWatches(profileID: profile).map(\.lastReadAt) == [morning])

            // The next day has nothing to keep.
            try read([SchemaStatsRecord(profileID: profile, database: "public", name: "orders", rows: 12, updatedAt: time(2026, 1, 6))],
                     into: store)
            #expect(try days(store).last?.seqScan == nil)
        }
    }

    /// The keys belong to the last reading alone.
    @Test func refusedKeysLeaveTheDayAsItIsRead() throws {
        let store = try makeStore()
        let since = try time(2025, 12, 1), (morning, evening) = (try time(2026, 1, 5, hour: 8), try time(2026, 1, 5, hour: 20))
        let key = SchemaKeyUse(column: "id", type: "integer", last: 5, first: 1, limit: 100, isCycling: false)
        var row = try table(at: morning, rows: 10, countsSince: since)
        row.health = SchemaTableHealth(keys: [key])
        try read([row], into: store)
        row = try table(at: evening, rows: 12, countsSince: since)
        row.health = SchemaTableHealth()
        let gaps = #"[{"check":"key_near_limit"}]"#
        try store.replaceSchemaStats(profileID: profile, place: place(), rows: [row], countedAt: evening, gaps: gaps)

        let last = try #require(try store.schemaStats(profileID: profile, database: "public", name: "orders"))
        #expect(last.health?.keys == nil && last.health != nil)
        #expect(try store.statisticsGaps(profileID: profile) == gaps)
        #expect(try days(store).map(\.rows) == [12])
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

    // MARK: Refused sizes

    @Test func refusedSizesStayWithTheirTimeAndGetNoDay() throws {
        let store = try makeStore(), monday = try time(2026, 1, 5)
        func refuse(
            from host: String = "db.example.com", at time: Date, health: SchemaTableHealth? = SchemaTableHealth()
        ) throws -> [SchemaStatsRecord] {
            let rows = ["orders", "new"].map {
                SchemaStatsRecord(profileID: profile, database: "public", name: $0, updatedAt: time, health: health)
            }
            try store.replaceSchemaStats(profileID: profile, place: place(host), rows: rows, keepsSizes: true)
            return try store.schemaStats(profileID: profile).sorted { $0.name > $1.name }
        }
        try read([table(at: monday, rows: 10)], into: store)
        // Twice, so that the second finds what the first one kept.
        for day in [6, 7] {
            let last = try refuse(at: time(2026, 1, day))
            #expect(last.map(\.name) == ["orders", "new"] && last.map(\.sizeBytes) == [8_192, nil] && last.map(\.rows) == [10, nil])
            #expect(last.map { $0.health?.sizeReadAt } == [Int64(monday.timeIntervalSince1970), nil])
            #expect(try last.first?.updatedAt == time(2026, 1, day))
        }
        #expect(try days(store).map(\.sizeBytes) == [8_192, nil, nil])
        // There is no place for the time, and the last is another server.
        #expect(try refuse(at: time(2026, 1, 8), health: nil).allSatisfy { $0.sizeBytes == nil })
        #expect(try refuse(from: "other.example.com", at: time(2026, 1, 9)).allSatisfy { $0.sizeBytes == nil })
    }

    // MARK: Spans

    @Test func spanTakesTheReadingThirtyDaysBefore() throws {
        let store = try makeStore()
        // 10 February is 30 days after 11 January. The second table has no
        // reading that old.
        for (month, day) in [(1, 1), (1, 10), (1, 11), (1, 12), (1, 25), (2, 10)] {
            let at = try time(2026, month, day), rows = Int64(month * 100 + day)
            let isLater = (month, day) >= (1, 12)
            try read([table(at: at, rows: rows)] + (isLater ? [table("lines", at: at, rows: rows)] : []), into: store)
        }
        let spans = try store.schemaStatsSpans(profileID: profile, place: place())
        #expect(spans.map(\.name) == ["lines", "orders"] && spans.map(\.database) == ["public", "public"])
        #expect(spans.map(\.last.rows) == [210, 210])
        #expect(spans.map { $0.before?.rows } == [112, 111])
        let kept = try days(store)
        #expect(spans.last?.last == kept.last && spans.last?.before == kept.dropFirst(2).first)
    }

    @Test func spanOfOneReadingHasNothingBefore() throws {
        let store = try makeStore()
        try read([table(at: time(2026, 1, 1))], into: store)
        let span = try #require(try store.schemaStatsSpans(profileID: profile, place: place()).first)
        #expect(span.last.day == 20_260_101 && span.before == nil)
    }

    /// The day of a reading is that of the time zone the Mac is in, so after a
    /// journey west a later reading can have an earlier day.
    @Test func spanEndsWithTheLastReadingAlsoAfterAJourneyWest() throws {
        let store = try makeStore()
        let at = try time(2026, 1, 10)
        try read([table(at: at, rows: 1)], into: store)
        try store.write { try $0.execute(sql: "UPDATE schema_stats_day SET day = 20260112") }
        try read([table(at: at.addingTimeInterval(3_600), rows: 2)], into: store)
        let span = try #require(try store.schemaStatsSpans(profileID: profile, place: place()).first)
        #expect(span.last.rows == 2 && span.before?.rows == 1)
    }

    @Test func spanStaysWithinThePlace() throws {
        let store = try makeStore()
        try read([table(at: time(2026, 1, 1), rows: 10)], into: store)
        try read([table(at: time(2026, 2, 5), rows: 7_000)], from: "other.example.com", into: store)
        let there = try store.schemaStatsSpans(profileID: profile, place: place("other.example.com"))
        #expect(there.map(\.last.rows) == [7_000] && there.first?.before == nil)
        #expect(try store.schemaStatsSpans(profileID: profile, place: place()).map(\.last.rows) == [10])
        #expect(try store.schemaStatsSpans(profileID: UUID(), place: place()).isEmpty)
    }

    @Test func spanLeavesOutADayWithoutASize() throws {
        let store = try makeStore()
        for (day, size) in [(1, 10), (5, 20), (8, nil), (40, 30)] as [(Int, Int64?)] {
            var row = try table(at: time(2026, 1, day))
            row.sizeBytes = size
            try read([row], into: store)
        }
        let span = try #require(try store.schemaStatsSpans(profileID: profile, place: place()).first)
        #expect(span.last.sizeBytes == 30 && span.before?.day == 20_260_105)
    }

    /// A table that was dropped and one of its name that was made later. The
    /// other table only changed, and the same name was dropped elsewhere.
    @Test func noReadingReachesBackPastADrop() throws {
        let store = try makeStore(), another = UUID()
        try list(["orders", "lines"], version: "1", at: time(2026, 1, 1, hour: 8), into: store)
        try list(["lines"], version: "1", at: time(2026, 1, 1, hour: 8), of: another, into: store)
        for day in [1, 10] { try read([table(at: time(2026, 1, day)), table("lines", at: time(2026, 1, day))], into: store) }
        try list(["lines"], version: "2", at: time(2026, 1, 20, hour: 8), into: store)
        try list([], version: "2", at: time(2026, 1, 20, hour: 8), of: another, into: store)
        // Dropped, and it has not been read again: nothing to compare with.
        #expect(try store.schemaStatsSpans(profileID: profile, place: place()).map { $0.before?.day } == [20_260_101, nil])
        #expect(try days(store).isEmpty && days(store, "lines").count == 2)

        try list(["orders", "lines"], version: "2", at: time(2026, 1, 21, hour: 8), into: store)
        for (month, day) in [(1, 21), (1, 25), (2, 15)] {
            let at = try time(2026, month, day)
            try read([table(at: at), table("lines", at: at)], into: store)
        }
        let spans = try store.schemaStatsSpans(profileID: profile, place: place())
        #expect(spans.map(\.name) == ["lines", "orders"])
        #expect(spans.map { $0.before?.day } == [20_260_110, 20_260_121])
        #expect(spans.map(\.last.day) == [20_260_215, 20_260_215])
        #expect(try days(store).map(\.day) == [20_260_121, 20_260_125, 20_260_215] && days(store, "lines").count == 5)

        // Once the history forgets the drop, the days of before are gone too.
        try store.pruneSchemaHistory(profileID: profile, olderThan: time(2026, 2, 1), keepingAtMost: 100)
        let dropped = try store.read {
            try Int.fetchOne($0, sql: """
                SELECT COUNT(*) FROM schema_object WHERE profileID = ? AND name = 'orders' AND removedAt IS NOT NULL
                """, arguments: [profile])
        }
        #expect(dropped == 0)
        #expect(try days(store).map(\.day) == [20_260_121, 20_260_125, 20_260_215] && days(store, "lines").count == 5)
    }

    /// A schema that the account did not see for an hour counts as dropped.
    @Test func daysStayWhileTheHistoryKnowsTheDrop() throws {
        let store = try makeStore()
        try list(["orders"], version: "1", at: time(2026, 1, 1, hour: 8), into: store)
        for day in [1, 10] { try read([table(at: time(2026, 1, day))], into: store) }
        try list([], version: "1", at: time(2026, 1, 20, hour: 8), into: store)
        try list(["orders"], version: "1", at: time(2026, 1, 20, hour: 9), into: store)

        try store.pruneSchemaHistory(profileID: profile, olderThan: time(2026, 1, 5), keepingAtMost: 100)
        #expect(try count("schema_stats_day", in: store) == 2)
        #expect(try days(store).isEmpty)
    }

    /// The tables of the first server count as dropped when the connection is
    /// edited to lead to another one that does not have them.
    @Test func aForgottenDropLeavesTheDaysOfAnotherPlace() throws {
        let store = try makeStore(), other = Self.other
        try list(["orders", "lines"], version: "1", at: time(2026, 1, 1, hour: 8), into: store)
        for day in [1, 10] { try read([table(at: time(2026, 1, day), indexes: ["orders_pkey": counters(3)])], into: store) }
        let (kept, watches) = (try days(store), try store.schemaIndexWatches(profileID: profile))
        #expect(kept.count == 2 && watches.count == 1)

        try store.save(connection(host: other))
        try list(["lines"], version: "1", at: time(2026, 1, 20, hour: 8), into: store)
        try read([table("lines", at: time(2026, 1, 20))], from: other, into: store)
        try store.pruneSchemaHistory(profileID: profile, olderThan: time(2026, 2, 1), keepingAtMost: 100)
        // The first reading of a day also deletes the series without a day.
        try read([table("lines", at: time(2026, 2, 2))], from: other, into: store)

        try store.save(connection())
        #expect(try days(store) == kept && store.schemaIndexWatches(profileID: profile) == watches)
    }

    private static let other = "other.example.com"

    /// Leads the connection to `host`, where the schema has tables of these
    /// names alone, and reads it on a day of January 2026, first the schema and
    /// then the statistics.
    private func visit(_ names: [String], on day: Int, at host: String = "db.example.com", in store: BerryStore) throws {
        try store.save(connection(host: host))
        try list(names, version: "1", at: time(2026, 1, day, hour: 8), into: store)
        try read(names.map { try table($0, at: time(2026, 1, day), indexes: ["\($0)_pkey": counters(3)]) }, from: host, into: store)
    }

    /// Forgets every drop of January 2026.
    private func forgetDrops(in store: BerryStore) throws {
        try store.pruneSchemaHistory(profileID: profile, olderThan: time(2026, 2, 1), keepingAtMost: 100)
    }

    private func januaryDays(_ store: BerryStore, _ name: String, at host: String = "db.example.com") throws -> [Int] {
        try store.schemaStatsDays(profileID: profile, place: place(host), database: "public", name: name).map { $0.day - 20_260_100 }
    }

    /// The other server has `lines` and not `orders`.
    @Test func aConnectionThatLeadsBackHasItsSizesAgain() throws {
        let store = try makeStore()
        for day in [1, 10] { try visit(["orders", "lines"], on: day, in: store) }
        try visit(["lines"], on: 20, at: Self.other, in: store)
        try visit(["orders", "lines"], on: 21, in: store)

        func expectAll(_ moment: Comment) throws {
            #expect(try januaryDays(store, "orders") == [1, 10, 21], moment)
            #expect(try januaryDays(store, "lines") == [1, 10, 21], moment)
            #expect(try januaryDays(store, "lines", at: Self.other) == [20], moment)
            let spans = try store.schemaStatsSpans(profileID: profile, place: place())
            #expect(spans.map { $0.before?.day } == [20_260_101, 20_260_101], moment)
            let watches = try store.schemaIndexWatches(profileID: profile)
            #expect(watches.map(\.index) == ["lines_pkey", "orders_pkey"] && watches.map(\.readings) == [3, 3], moment)
        }
        try expectAll("while the history knows the drop")
        try forgetDrops(in: store)
        try expectAll("once it forgot the drop")
    }

    /// The table was dropped and made anew before the move.
    @Test("A drop counts after a move", arguments: [false, true])
    func aDropCountsAfterAMove(isForgottenElsewhere: Bool) throws {
        let store = try makeStore()
        for day in [1, 10] { try visit(["orders", "lines"], on: day, in: store) }
        try list(["lines"], version: "1", at: time(2026, 1, 12), into: store)
        try visit(["orders", "lines"], on: 13, in: store)
        try visit(["lines"], on: 20, at: Self.other, in: store)
        if isForgottenElsewhere { try forgetDrops(in: store) }
        try visit(["orders", "lines"], on: 21, in: store)

        #expect(try januaryDays(store, "orders") == [13, 21] && januaryDays(store, "lines") == [1, 10, 13, 21])
        try forgetDrops(in: store)
        #expect(try januaryDays(store, "orders") == [13, 21] && januaryDays(store, "lines") == [1, 10, 13, 21])
        #expect(try januaryDays(store, "lines", at: Self.other) == [20])
    }

    /// `orders` became `sales` on the first server, and the other one still has
    /// the earlier name.
    @Test func aRenamedTableKeepsTheDaysOfItsNameAlone() throws {
        let store = try makeStore()
        try visit(["orders"], on: 1, in: store)
        try visit(["sales"], on: 12, in: store)
        try visit(["orders"], on: 20, at: Self.other, in: store)
        try visit(["sales"], on: 21, in: store)

        for _ in 1...2 {
            #expect(try januaryDays(store, "orders").isEmpty && januaryDays(store, "sales") == [12, 21])
            #expect(try januaryDays(store, "orders", at: Self.other) == [20])
            try forgetDrops(in: store)
        }
    }

    private func forgetPlaces(in store: BerryStore) throws {
        try store.write { try $0.execute(sql: "UPDATE schema_change SET place = NULL") }
    }

    /// As an earlier version of the app records it.
    @Test func aDropWithoutAPlaceIsOfTheOnlyPlace() throws {
        let store = try makeStore()
        try visit(["orders"], on: 1, in: store)
        try list([], version: "1", at: time(2026, 1, 12), into: store)
        try forgetPlaces(in: store)
        try visit(["orders"], on: 13, in: store)

        #expect(try januaryDays(store, "orders") == [13])
        try forgetDrops(in: store)
        #expect(try januaryDays(store, "orders") == [13])
    }

    @Test func aDropWithoutAPlaceTakesNothingWhereThereAreTwo() throws {
        let store = try makeStore()
        try visit(["orders", "lines"], on: 1, in: store)
        try visit(["lines"], on: 20, at: Self.other, in: store)
        try visit(["orders", "lines"], on: 21, in: store)
        try forgetPlaces(in: store)

        #expect(try januaryDays(store, "orders") == [1, 21])
        try forgetDrops(in: store)
        #expect(try januaryDays(store, "orders") == [1, 21])
    }

    /// Only the schema was read there, so there are no sizes of that server.
    @Test func aDropWithoutAPlaceTakesNothingOfAnEarlierPlace() throws {
        let store = try makeStore()
        try visit(["orders"], on: 1, in: store)
        try store.save(connection(host: Self.other))
        try list([], version: "1", at: time(2026, 1, 12), into: store)
        try forgetPlaces(in: store)

        #expect(try januaryDays(store, "orders") == [1])
        try forgetDrops(in: store)
        #expect(try januaryDays(store, "orders") == [1])
    }

    /// The second change is written with the columns that version 1.4.0 knows.
    @Test func aChangeSaysWhereItWasSeen() throws {
        let store = try makeStore()
        try list(["orders"], version: "1", at: time(2026, 1, 1), into: store)
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO schema_change (profileID, at, added, changed, removed, relationsAdded, relationsRemoved, rulesChanged,
                    previousCheckAt, finishedAt)
                VALUES (?, ?, 0, 0, 0, 0, 0, 0, NULL, NULL)
                """, arguments: [profile, time(2026, 1, 2)])
        }
        try store.save(connection(host: Self.other))
        try list([], version: "1", at: time(2026, 1, 3), into: store)
        #expect(try store.schemaChangeMarks(profileID: profile).map(\.place) == [place(Self.other), nil, place()])
        let ofOne = try store.schemaChangeMarks(profileID: profile, of: SchemaObjectKey(database: "public", name: "orders", kind: "table"))
        #expect(ofOne.map(\.place) == [place(Self.other), place()])
    }

    // MARK: Health

    @Test func unsignedLimitSurvivesTheStore() throws {
        let store = try makeStore()
        let limit = Decimal(UInt64.max)
        let widest = try #require(Decimal(string: String(repeating: "9", count: 38)))
        let health = SchemaTableHealth(
            keys: [
                SchemaKeyUse(
                    column: "id", type: "bigint unsigned", last: limit - 1, first: 1, limit: limit, isCycling: false, isLookedUp: true
                ),
                SchemaKeyUse(column: "no", type: "decimal(38,0)", first: -widest, limit: widest, isCycling: true, unknown: .noRight),
            ],
            deadRows: 5, changedSinceAnalyze: 0, transactionAge: 1_200_000_000, lastVacuum: 1_700_000_000
        )
        var row = try table(at: time(2026, 1, 1))
        row.health = health
        try read([row, table("lines", at: time(2026, 1, 1))], into: store)

        #expect(try store.schemaStats(profileID: profile, database: "public", name: "orders")?.health == health)
        #expect(try store.schemaStats(profileID: profile, database: "public", name: "lines")?.health == nil)
        let texts = try store.read { try String.fetchAll($0, sql: "SELECT healthJSON FROM schema_stats WHERE healthJSON IS NOT NULL") }
        #expect(texts.count == 1)
        #expect(texts.first?.contains(#""limit":"18446744073709551615""#) == true)
        // Stored only where it is so.
        #expect(texts.first?.components(separatedBy: "isLookedUp").count == 2)
    }

    @Test func shareIsHowFarTheCounterHasCome() {
        func share(_ last: Decimal?, from first: Decimal, to limit: Decimal) -> Double? {
            SchemaKeyUse(column: "id", type: "integer", last: last, first: first, limit: limit, isCycling: false).share
        }
        #expect(share(51, from: 1, to: 101) == 0.5)
        #expect(share(-51, from: -1, to: -101) == 0.5)
        #expect(share(1, from: 1, to: 101) == 0)
        #expect(share(nil, from: 1, to: 101) == nil)
        // Set back before its begin, past what the column holds, and a counter
        // of a single number.
        #expect(share(-5, from: 1, to: 101) == 0)
        #expect(share(500, from: 1, to: 101) == 1)
        #expect(share(7, from: 7, to: 7) == 1)
    }

    @Test func reasonOfALaterVersionCostsNothingElse() throws {
        let store = try makeStore()
        func key(_ unknown: SchemaKeyUse.Unknown?) -> SchemaKeyUse {
            SchemaKeyUse(column: "id", type: "integer", first: 1, limit: 9, isCycling: false, unknown: unknown)
        }
        var row = try table(at: time(2026, 1, 1), rows: 7)
        row.health = SchemaTableHealth(keys: [key(.neverUsed)], deadRows: 5)
        try read([row], into: store)
        try store.write { try $0.execute(sql: "UPDATE schema_stats SET healthJSON = replace(healthJSON, 'neverUsed', 'elsewhere')") }
        #expect(try store.schemaStats(profileID: profile).map(\.health) == [SchemaTableHealth(keys: [key(nil)], deadRows: 5)])

        // The numbers of the table stay readable without the health.
        try store.write { try $0.execute(sql: "UPDATE schema_stats SET healthJSON = '{\"keys\":1}'") }
        let stats = try #require(try store.schemaStats(profileID: profile).first)
        #expect(stats.rows == 7 && stats.health == nil)
    }

    @Test func gapsAreThoseOfTheLastReading() throws {
        let store = try makeStore()
        func read(gaps: String?) throws {
            try store.replaceSchemaStats(profileID: profile, place: nil, rows: [table(at: time(2026, 1, 1))], gaps: gaps)
        }
        try read(gaps: #"["keys"]"#)
        #expect(try store.statisticsGaps(profileID: profile) == #"["keys"]"#)
        // A later write of the state leaves them.
        try store.updateSchemaGraphState(profileID: profile) { $0.objectCount = 2 }
        #expect(try store.statisticsGaps(profileID: profile) == #"["keys"]"#)
        // That nothing was missed is not the same as that nobody said so.
        try read(gaps: "[]")
        #expect(try store.statisticsGaps(profileID: profile) == "[]")
        try read(gaps: nil)
        #expect(try store.statisticsGaps(profileID: profile) == nil)

        // A reading that ends after the stored schema was deleted.
        try store.deleteSchemaGraph(profileID: profile)
        try read(gaps: #"["keys"]"#)
        #expect(try store.statisticsGaps(profileID: profile) == nil)
        #expect(try count("schema_graph_state", in: store) == 0)
    }

    /// The statistics are kept once for a connection.
    @Test func theLastReadingIsOfThePlaceWhereItWasMade() throws {
        let store = try makeStore()
        func read(_ day: Int, from host: String) throws {
            let rows = try ["orders", "lines"].map { name in
                var row = try table(name, at: time(2026, 1, day), rows: Int64(day))
                row.health = SchemaTableHealth()
                return row
            }
            try store.replaceSchemaStats(profileID: profile, place: place(host), rows: rows, gaps: "[\(day)]")
        }
        func last(_ host: String, _ object: (database: String?, name: String)? = nil) throws -> [String] {
            let reading = try store.lastStatistics(profileID: profile, place: place(host), object: object)
            return reading.rows.map { "\($0.name) \($0.rows ?? -1)" } + [reading.gaps ?? "nobody said"]
        }
        let (here, other) = ("db.example.com", "other.example.com")
        #expect(try last(here) == ["nobody said"])
        try read(1, from: here)
        #expect(try last(here) == ["lines 1", "orders 1", "[1]"] && last(other) == ["nobody said"])
        #expect(try last(here, (database: "public", name: "orders")) == ["orders 1", "[1]"])
        #expect(try last(here, (database: "archive", name: "orders")) == ["nobody said"])
        try read(2, from: other)
        #expect(try last(here) == ["nobody said"] && last(other) == ["lines 2", "orders 2", "[2]"])
        // A later write of the state leaves the place.
        try store.updateSchemaGraphState(profileID: profile) { $0.objectCount = 2 }
        #expect(try last(other).count == 3)

        // A version that keeps no place stores its own rows beside that of the
        // reading before.
        try store.write { try $0.execute(sql: "UPDATE schema_stats SET healthJSON = NULL") }
        #expect(try last(other) == ["nobody said"])
        try store.replaceSchemaStats(profileID: profile, place: nil, rows: [table(at: time(2026, 1, 3))], gaps: "[]")
        #expect(try last(other) == ["nobody said"])
    }

    @Test func aFailedReadingIsKeptUntilABetterOne() throws {
        let store = try makeStore()
        let (here, other) = (place(), place("other.example.com"))
        func fail(_ day: Int, at place: String, _ gaps: String? = #"["keys"]"#) throws {
            try store.noteStatisticsFailure(profileID: profile, place: place, at: time(2026, 1, day), gaps: gaps)
        }
        func failure(_ place: String) throws -> Date? { try store.statisticsFailure(profileID: profile, place: place)?.at }
        func read(_ day: Int, health: SchemaTableHealth? = SchemaTableHealth(), at place: String?) throws {
            var row = try table(at: time(2026, 1, day))
            row.health = health
            try store.replaceSchemaStats(profileID: profile, place: place, rows: [row], gaps: "[]")
        }
        let (second, fourth, sixth) = (try time(2026, 1, 2), try time(2026, 1, 4), try time(2026, 1, 6))
        try read(1, at: here)
        try fail(2, at: here)
        try fail(2, at: other)
        #expect(try store.statisticsFailure(profileID: profile, place: here)?.gaps == #"["keys"]"#)
        // The rows stay beside it.
        #expect(try store.lastStatistics(profileID: profile, place: here).rows.count == 1)

        // One of another place says nothing about this one.
        try read(3, at: other)
        let kept = try failure(here), gone = try failure(other)
        #expect(kept == second && gone == nil)
        // A reading that began before the failure and ended after it.
        try fail(4, at: here)
        try read(3, at: here)
        let later = try failure(here)
        #expect(later == fourth)
        // The server answered and has no table.
        try fail(5, at: here, nil)
        let forgotten = try failure(here)
        #expect(forgotten == nil)

        // An earlier version stores its rows and leaves the note.
        try fail(6, at: here)
        try read(5, health: nil, at: nil)
        let before = try failure(here)
        try read(7, health: nil, at: nil)
        let after = try failure(here)
        #expect(before == sixth && after == nil)
    }

    /// A store as version 1.4.0 leaves it, with what the later migrations add
    /// columns to.
    @Test func openingAStoreOfTheLastRelease() throws {
        let path = NSTemporaryDirectory() + "berry-release-\(UUID().uuidString).sqlite"
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        do {
            let queue = try DatabaseQueue(path: path, configuration: BerryStoreMigrationRecoveryTests.configuration)
            try BerryStore.migrator.migrate(queue, upTo: "v247-connection-names")
            try queue.write { try connection().insertKnownColumns($0) }
            try queue.write { db in
                try db.execute(
                    sql: "INSERT INTO schema_graph_state (profileID, objectCount, detailedCount) VALUES (?, 1, 1)", arguments: [profile]
                )
                try db.execute(
                    sql: "INSERT INTO schema_stats (profileID, database, name, rows, updatedAt) VALUES (?, 'public', 'orders', 7, ?)",
                    arguments: [profile, time(2026, 1, 1)]
                )
                try db.execute(
                    sql: "INSERT INTO daily_review (id, profileID, generatedAt, summaryJSON) VALUES (?, ?, ?, '{}')",
                    arguments: [UUID(), profile, time(2026, 1, 1)]
                )
            }
        }
        let store = try BerryStore(path: path)
        #expect(try store.schemaStats(profileID: profile).map(\.rows) == [7])
        let unknown = try store.lastStatistics(profileID: profile, place: place())
        #expect(unknown.rows.isEmpty && unknown.gaps == nil)
        #expect(try store.latestDailyReview(profileID: profile, place: place()) == nil)
        try expectFailureIsKept(in: store)

        var row = try table(at: time(2026, 1, 3), indexes: ["orders_pkey": counters(0)])
        row.health = SchemaTableHealth(deadRows: 3)
        try store.replaceSchemaStats(profileID: profile, place: place(), rows: [row], countedAt: row.updatedAt, gaps: "[]")
        #expect(try store.lastStatistics(profileID: profile, place: place()).rows.map(\.health) == [row.health])
        #expect(try store.schemaIndexWatches(profileID: profile).map(\.readings) == [1] && days(store).count == 1)
        let failure = try store.statisticsFailure(profileID: profile, place: place())
        #expect(failure == nil)
    }

    private func expectFailureIsKept(in store: BerryStore) throws {
        let day = try time(2026, 1, 2)
        try store.noteStatisticsFailure(profileID: profile, place: place(), at: day, gaps: "[]")
        let failure = try store.statisticsFailure(profileID: profile, place: place())
        #expect(failure?.at == day && failure?.gaps == "[]")
    }

    @Test func openingAStoreOfTheVersionBefore() throws {
        let path = NSTemporaryDirectory() + "berry-health-\(UUID().uuidString).sqlite"
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        do {
            let queue = try DatabaseQueue(path: path, configuration: BerryStoreMigrationRecoveryTests.configuration)
            try BerryStore.migrator.migrate(queue, upTo: "v250-schema-stats-days")
            try queue.write { try connection().insertKnownColumns($0) }
            try queue.write { db in
                try db.execute(
                    sql: "INSERT INTO schema_graph_state (profileID, objectCount, detailedCount) VALUES (?, 1, 1)", arguments: [profile]
                )
                try db.execute(
                    sql: "INSERT INTO schema_stats (profileID, database, name, rows, updatedAt) VALUES (?, 'public', 'orders', 7, ?)",
                    arguments: [profile, time(2026, 1, 1)]
                )
                try db.execute(
                    sql: "INSERT INTO schema_stats_series (profileID, place, database, name) VALUES (?, ?, 'public', 'orders')",
                    arguments: [profile, place()]
                )
                let day = try Int64(time(2026, 1, 1).timeIntervalSince1970)
                try db.execute(sql: """
                    INSERT INTO schema_index_watch (seriesID, name, oid, watchedSince, countsSince, scans, lastReadAt)
                    SELECT id, 'orders_pkey', 7, ?, 1700000000, 0, ? FROM schema_stats_series
                    """, arguments: [day, day])
            }
        }
        let store = try BerryStore(path: path)
        #expect(try store.schemaIndexWatches(profileID: profile).map(\.readings) == [1])
        let stats = try #require(try store.schemaStats(profileID: profile).first)
        #expect(stats.rows == 7 && stats.health == nil)
        #expect(try store.statisticsGaps(profileID: profile) == nil)
        #expect(try store.lastStatistics(profileID: profile, place: place()).rows.isEmpty)
        try expectFailureIsKept(in: store)

        var row = try table(at: time(2026, 1, 2), indexes: ["orders_pkey": counters(0)])
        row.health = SchemaTableHealth(deadRows: 3)
        try store.replaceSchemaStats(profileID: profile, place: place(), rows: [row], countedAt: row.updatedAt, gaps: "[]")
        #expect(try store.schemaIndexWatches(profileID: profile).map(\.readings) == [2])
        #expect(try store.schemaStats(profileID: profile).map(\.health) == [SchemaTableHealth(deadRows: 3)])
        #expect(try store.statisticsGaps(profileID: profile) == "[]")
        #expect(try store.lastStatistics(profileID: profile, place: place()).rows.count == 1)
    }

    // MARK: Deleting

    private func fill(_ store: BerryStore, from host: String = "db.example.com") throws {
        try read(["public", "archive"].map {
            try table(in: $0, at: time(2026, 1, 1), indexes: ["orders_pkey": counters(1)])
        }, from: host, into: store)
        try store.noteStatisticsFailure(profileID: profile, place: place(host), at: time(2026, 1, 2), gaps: "[]")
    }

    @Test func deletingTheStoredSchemaDeletesItsDays() throws {
        let store = try makeStore()
        try fill(store)
        // Also those of a server the connection no longer leads to.
        try store.save(connection(host: "other.example.com"))
        try store.deleteSchemaGraph(profileID: profile)
        for table in ["schema_stats_series", "schema_stats_day", "schema_index_watch", "schema_stats_failure"] {
            #expect(try count(table, in: store) == 0, "\(table)")
        }

        // A reading that began before.
        try fill(store)
        #expect(try count("schema_stats_series", in: store) == 0 && count("schema_stats_failure", in: store) == 0)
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

    /// The connection leads to another server by now. The days go with the
    /// selection, or with the next reading where the selection left them.
    @Test(arguments: [true, false])
    func aSelectionInAnOpenWindowIsOfItsServer(isSavedHere: Bool) throws {
        let store = try makeStore()
        try fill(store)
        try store.save(connection(host: Self.other))
        try fill(store, from: Self.other)
        if isSavedHere {
            try store.saveSchemaScope(profileID: profile, selectedSchemas: ["public"], now: time(2026, 1, 1), place: place())
        } else {
            try store.updateSchemaGraphState(profileID: profile) { $0.selectedSchemas = #"["public"]"# }
            try read([table(at: time(2026, 1, 2))], into: store)
        }
        func archived(_ place: String) throws -> Int {
            try store.schemaStatsDays(profileID: profile, place: place, database: "archive", name: "orders").count
        }
        #expect(try archived(place()) == 0 && archived(place(Self.other)) == 1)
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
        for table in ["schema_stats_series", "schema_stats_day", "schema_index_watch", "schema_stats_failure"] {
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
            try queue.write { try connection().insertKnownColumns($0) }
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
            lastRoseAt: try time(2026, 1, 2), oid: 7, readings: 3
        ))
    }

    @Test func lowerCounterStartsANewPeriod() throws {
        let watch = try #require(try watch([10, 15, 3].map { counters($0) }))
        #expect(try watch.watchedSince == time(2026, 1, 3) && watch.scans == 3 && watch.lastRoseAt == nil)
        #expect(watch.readings == 1)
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

    @Test func countersOfTheVersionBeforeDecode() throws {
        let text = #"{"countsSince":1700000000,"idxScan":4,"isOnStandby":true,"oid":7,"wasReset":true}"#
        #expect(try JSONDecoder().decode(SchemaIndexCounters.self, from: Data(text.utf8)) == SchemaIndexCounters(
            idxScan: 4, countsSince: 1_700_000_000, oid: 7, wasReset: true, isOnStandby: true, lastScan: nil, isStartLoose: nil
        ))
    }

    @Test func looseStartMayMoveBySeconds() throws {
        let watch = try #require(try watch([0, 1, -1, 5].map { looseCounters(movedBy: $0) }))
        #expect(try watch.watchedSince == time(2026, 1, 1) && watch.lastReadAt == time(2026, 1, 4))
        #expect(watch.countsSince == Date(timeIntervalSince1970: 1_700_000_000) && watch.oid == 0)

        // Seconds do not add up from one reading to the next.
        let wandered = try #require(try self.watch([0, 4, 8].map { looseCounters(movedBy: $0) }))
        #expect(try wandered.watchedSince == time(2026, 1, 3))
    }

    @Test func restartEndsTheWatchOnMySQL() throws {
        let watch = try #require(try watch([0, 1, 86_400].map { looseCounters(movedBy: $0) }))
        #expect(try watch.watchedSince == time(2026, 1, 3))
        #expect(watch.countsSince == Date(timeIntervalSince1970: 1_700_086_400))
    }

    @Test func exactStartMayNotMove() throws {
        let watch = try #require(try watch([counters(0), counters(0, since: 1_700_000_001)]))
        #expect(try watch.watchedSince == time(2026, 1, 2))
    }

    @Test func aResetTimeThatIsRefusedOnceEndsNothing() throws {
        let store = try makeStore()
        func read(_ day: Int, _ counter: SchemaIndexCounters, isAnswered: Bool) throws {
            try store.replaceSchemaStats(
                profileID: profile, place: place(),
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
        let uncounted = SchemaIndexCounters(idxScan: 0, countsSince: 1_700_000_000, oid: 7, isCounted: false)
        #expect(try watch([counters(0), uncounted]) == nil && watch([uncounted, uncounted]) == nil)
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

    /// Another session was changing `lines` on the second day. On the third
    /// one it has one index of before, and the other was made anew.
    @Test func aTableThatWasLeftOutStaysWatched() throws {
        let store = try makeStore(), first = try time(2026, 1, 1)
        func watches() throws -> [String: SchemaIndexWatch] {
            Dictionary(uniqueKeysWithValues: try store.schemaIndexWatches(profileID: profile).map { ($0.index, $0) })
        }
        func lines(_ day: Int, note oid: Int64) throws -> SchemaStatsRecord {
            try table("lines", at: time(2026, 1, day), indexes: ["lines_pkey": counters(1), "lines_note": counters(0, oid: oid)])
        }
        try read([table(at: first, indexes: ["orders_pkey": counters(1), "orders_note": counters(0)]), lines(1, note: 7)], into: store)
        // `orders_note` was dropped from a table that was read.
        try read([table(at: time(2026, 1, 2), indexes: ["orders_pkey": counters(2)])], isPartial: true, into: store)
        let partly = try watches()
        #expect(partly.keys.sorted() == ["lines_note", "lines_pkey", "orders_pkey"])
        #expect(try partly["orders_pkey"]?.lastReadAt == time(2026, 1, 2) && partly["orders_pkey"]?.watchedSince == first)
        #expect(partly["lines_pkey"]?.lastReadAt == first && partly["lines_note"]?.lastReadAt == first)

        try read([table(at: time(2026, 1, 3), indexes: ["orders_pkey": counters(2)]), lines(3, note: 8)], into: store)
        let whole = try watches()
        #expect(whole["orders_pkey"]?.watchedSince == first && whole["lines_pkey"]?.watchedSince == first)
        #expect(try whole["lines_note"]?.watchedSince == time(2026, 1, 3))

        // Not in a whole reading, so it is gone.
        try read([table(at: time(2026, 1, 4), indexes: ["orders_pkey": counters(2)])], into: store)
        #expect(try watches().keys.sorted() == ["orders_pkey"])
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
