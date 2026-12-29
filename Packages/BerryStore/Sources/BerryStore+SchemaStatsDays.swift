import Foundation
import GRDB

/// The statistics of a table as the last reading of a day found them. A
/// number that was not known is nil.
public struct SchemaStatsDay: Sendable, Equatable {
    /// The calendar day of this Mac, such as 20261228.
    public let day: Int
    /// The first reading of the day with these numbers, in whole seconds, as
    /// is `countsSince`.
    public let readAt: Date
    public let rows, sizeBytes, seqScan, idxScan: Int64?
    /// Since when the server has counted. Nil when it does not say. Counters
    /// of two days are to be subtracted only when both have the same time: two
    /// days without one can be from before and after a crash.
    public let countsSince: Date?

    public init(
        day: Int, readAt: Date, rows: Int64? = nil, sizeBytes: Int64? = nil, seqScan: Int64? = nil, idxScan: Int64? = nil,
        countsSince: Date? = nil
    ) {
        self.day = day
        self.readAt = readAt
        self.rows = rows
        self.sizeBytes = sizeBytes
        self.seqScan = seqScan
        self.idxScan = idxScan
        self.countsSince = countsSince
    }
}

/// How long the scans of an index have been watched, on the one server that
/// the connection leads to: each replica counts its own
/// (https://www.postgresql.org/docs/current/hot-standby.html). Times are of
/// the clock of the server, in whole seconds.
public struct SchemaIndexWatch: Sendable, Equatable {
    public let database: String?
    public let table, index: String
    /// Begin of the present counting period, as far as this app has seen it.
    public let watchedSince: Date
    /// Since when the server has counted.
    public let countsSince: Date
    public let scans: Int64
    public let lastReadAt: Date
    /// The last reading with more scans than the one before.
    public let lastRoseAt: Date?
    /// What the server knows the index by (`SchemaIndexCounters.oid`).
    public let oid: Int64?

    public init(
        database: String?, table: String, index: String, watchedSince: Date, countsSince: Date, scans: Int64,
        lastReadAt: Date, lastRoseAt: Date? = nil, oid: Int64? = nil
    ) {
        self.database = database
        self.table = table
        self.index = index
        self.watchedSince = watchedSince
        self.countsSince = countsSince
        self.scans = scans
        self.lastReadAt = lastReadAt
        self.lastRoseAt = lastRoseAt
        self.oid = oid
    }
}

extension BerryStore {
    /// Calendar days up to the last reading before today of which every one is
    /// kept.
    private static let wholeDays = 90
    /// Of the months before them the first reading is kept.
    private static let keptMonths = 36

    static func createSchemaStatsDays(_ db: Database) throws {
        try db.alter(table: "schema_stats") { t in t.add(column: "countsSince", .datetime) }
        // A table of one server and database. A connection that is edited to
        // lead elsewhere gets other series, and has these again once it leads
        // back.
        try db.create(table: "schema_stats_series") { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("profileID", .blob).notNull().references("connection_profile", onDelete: .cascade)
            t.column("place", .text).notNull()
            t.column("database", .text).notNull()
            t.column("name", .text).notNull()
        }
        // It also serves the deletion of a connection. An index can be
        // replaced later, a constraint of the table cannot.
        try db.execute(sql: """
            CREATE UNIQUE INDEX schema_stats_series_place ON schema_stats_series (profileID, place, database, name)
            """)
        // Times are seconds since 1970 here: as texts they would take more
        // than half of a row, of which a large schema has several 100,000.
        try db.create(table: "schema_stats_day", options: .withoutRowID) { t in
            t.column("seriesID", .integer).notNull().references("schema_stats_series", onDelete: .cascade)
            t.column("day", .integer).notNull()
            t.column("readAt", .integer).notNull()
            t.column("rows", .integer)
            t.column("sizeBytes", .integer)
            t.column("seqScan", .integer)
            t.column("idxScan", .integer)
            t.column("countsSince", .integer)
            t.primaryKey(["seriesID", "day"])
        }
        try db.create(table: "schema_index_watch", options: .withoutRowID) { t in
            t.column("seriesID", .integer).notNull().references("schema_stats_series", onDelete: .cascade)
            t.column("name", .text).notNull()
            t.column("oid", .integer)
            t.column("watchedSince", .integer).notNull()
            t.column("countsSince", .integer).notNull()
            t.column("scans", .integer).notNull()
            t.column("lastReadAt", .integer).notNull()
            t.column("lastRoseAt", .integer)
            t.primaryKey(["seriesID", "name"])
        }
    }

    // MARK: Reading

    /// The kept days of a table, the first reading first. A day without a
    /// reading is not among them. West of the time zone before, a later
    /// reading can have an earlier day.
    ///
    /// `place` is where the connection led when it was opened. Without it the
    /// days are those of where the saved one leads now.
    public func schemaStatsDays(profileID: UUID, place: String? = nil, database: String?, name: String) throws -> [SchemaStatsDay] {
        try read { db -> [SchemaStatsDay] in
            guard let place = try place ?? Self.presentPlace(of: profileID, db) else { return [] }
            return try Row.fetchAll(db, sql: """
                SELECT d.day, d.readAt, d.rows, d.sizeBytes, d.seqScan, d.idxScan, d.countsSince
                FROM schema_stats_series s JOIN schema_stats_day d ON d.seriesID = s.id
                WHERE s.profileID = ? AND s.place = ? AND s.database = ? AND s.name = ? ORDER BY d.readAt, d.day
                """, arguments: [profileID, place, SchemaNamespace.stored(database), name]
            ).map { row in
                SchemaStatsDay(
                    day: row[0], readAt: Self.date(row[1]), rows: row[2], sizeBytes: row[3], seqScan: row[4], idxScan: row[5],
                    countsSince: (row[6] as Int64?).map(Self.date)
                )
            }
        }
    }

    /// Whether days of the table are kept that were read when the connection
    /// led elsewhere than to `place`.
    public func hasStatsOfAnotherPlace(profileID: UUID, than place: String, database: String?, name: String) throws -> Bool {
        try read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM schema_stats_series WHERE profileID = ? AND place <> ? AND database = ? AND name = ?)
                """, arguments: [profileID, place, SchemaNamespace.stored(database), name]) ?? false
        }
    }

    /// The watched indexes by schema, table and name, of every table or of
    /// `objects` alone, at `place` as for `schemaStatsDays`. They are those of
    /// the last reading that had any: when the indexes could not be read, or
    /// the last one was dropped, they stay, and `lastReadAt` tells how old
    /// they are.
    public func schemaIndexWatches(
        profileID: UUID, place: String? = nil, objects: [(database: String?, name: String)]? = nil
    ) throws -> [SchemaIndexWatch] {
        try read { db -> [SchemaIndexWatch] in
            guard let place = try place ?? Self.presentPlace(of: profileID, db) else { return [] }
            guard let objects else { return try Self.indexWatches("", [profileID, place], db) }
            return try stride(from: 0, to: objects.count, by: Self.statsLookupsPerStatement).flatMap { start -> [SchemaIndexWatch] in
                let chunk = objects[start..<min(start + Self.statsLookupsPerStatement, objects.count)]
                var arguments: [(any DatabaseValueConvertible)?] = [profileID, place]
                for object in chunk { arguments += [SchemaNamespace.stored(object.database), object.name] }
                return try Self.indexWatches("AND (s.database, s.name) IN (VALUES \(Self.pairs(chunk.count)))", arguments, db)
            }
        }
    }

    private static func indexWatches(
        _ condition: String, _ arguments: [(any DatabaseValueConvertible)?], _ db: Database
    ) throws -> [SchemaIndexWatch] {
        try Row.fetchAll(db, sql: """
            SELECT s.database, s.name, w.name, w.watchedSince, w.countsSince, w.scans, w.lastReadAt, w.lastRoseAt, w.oid
            FROM schema_stats_series s JOIN schema_index_watch w ON w.seriesID = s.id
            WHERE s.profileID = ? AND s.place = ? \(condition) ORDER BY s.database, s.name, w.name
            """, arguments: StatementArguments(arguments)
        ).map { row in
            SchemaIndexWatch(
                database: SchemaNamespace.read(row[0]), table: row[1], index: row[2], watchedSince: date(row[3]),
                countsSince: date(row[4]), scans: row[5], lastReadAt: date(row[6]),
                lastRoseAt: (row[7] as Int64?).map(date), oid: row[8]
            )
        }
    }

    private static func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }

    private static func seconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970.rounded(.down)) }

    // MARK: Writing

    /// Keeps `rows`, which all have the same time, as the reading of its day in
    /// the series of `place`, and follows `watched`, the counters of the
    /// indexes. A connection that is not saved has no history, and one whose
    /// stored schema was deleted meanwhile begins none. Returns whether it is
    /// the first reading of the day.
    static func keepStatsOfDay(
        profileID: UUID, place: String, rows: [SchemaStatsRecord], watched: IndexReading?, _ db: Database
    ) throws -> Bool {
        guard let time = rows.first?.updatedAt, let state = try Row.fetchOne(db, sql: """
            SELECT g.selectedSchemas FROM schema_graph_state g JOIN connection_profile c ON c.id = g.profileID WHERE g.profileID = ?
            """, arguments: [profileID]) else { return false }
        // The scope can have been narrowed while the reading ran, or by an
        // earlier version of the app, which does not know these tables.
        var rows = rows
        if let scope = state[0] as String?, let selected = try? JSONDecoder().decode([String].self, from: Data(scope.utf8)) {
            try deleteStatsSeries(profileID: profileID, outside: selected, db)
            let names = Set(selected)
            rows.removeAll { !names.contains(SchemaNamespace.stored($0.database)) }
        }
        let day = number(of: time)
        let isFirstOfDay = try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS (SELECT 1 FROM schema_stats_series s JOIN schema_stats_day d ON d.seriesID = s.id
                WHERE s.profileID = ? AND d.day = ?)
            """, arguments: [profileID, day]) ?? true

        let readAt = seconds(time)
        let series = try seriesIDs(of: rows, profileID: profileID, place: place, db)
        // Of two windows that read at once, the one that read first can come
        // last. Each day of a table is on a page of its own, so the days that
        // stay the same are left alone: writing them all again would hold up
        // the other writers for longer.
        let save = try db.cachedStatement(sql: """
            INSERT INTO schema_stats_day (seriesID, day, readAt, rows, sizeBytes, seqScan, idxScan, countsSince)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (seriesID, day) DO UPDATE SET
                readAt = excluded.readAt, rows = excluded.rows, sizeBytes = excluded.sizeBytes, seqScan = excluded.seqScan,
                idxScan = excluded.idxScan, countsSince = excluded.countsSince
            WHERE excluded.readAt >= schema_stats_day.readAt
                AND (excluded.rows, excluded.sizeBytes, excluded.seqScan, excluded.idxScan, excluded.countsSince)
                    IS NOT (schema_stats_day.rows, schema_stats_day.sizeBytes, schema_stats_day.seqScan, schema_stats_day.idxScan,
                        schema_stats_day.countsSince)
            """)
        for (row, id) in zip(rows, series) {
            try save.execute(arguments: [
                id, day, readAt, row.rows, row.sizeBytes, row.seqScan, row.idxScan, row.countsSince.map(seconds),
            ])
        }
        if let watched { try follow(watched, of: rows, series: series, profileID: profileID, place: place, db) }
        return isFirstOfDay
    }

    /// Deletes the history of the tables in schemas that are not selected, on
    /// the server and database that the connection leads to now. The selection
    /// says nothing about the schemas of an earlier place, which are there
    /// again once the connection leads back.
    static func deleteStatsSeries(profileID: UUID, outside selected: [String], _ db: Database) throws {
        guard let place = try presentPlace(of: profileID, db) else { return }
        try db.execute(literal: """
            DELETE FROM schema_stats_series WHERE profileID = \(profileID) AND place = \(place) AND database NOT IN \(selected)
            """)
    }

    private static func presentPlace(of profileID: UUID, _ db: Database) throws -> String? {
        try ConnectionProfile.fetchOne(db, key: profileID).map { $0.placeFingerprint(database: $0.database) }
    }

    /// Not the calendar of the Mac, which can be one with other years.
    private static var calendar: Calendar { Calendar(identifier: .gregorian) }

    private static func number(of date: Date) -> Int {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return (parts.year ?? 0) * 10_000 + (parts.month ?? 0) * 100 + (parts.day ?? 0)
    }

    /// The series of each of `rows`, made where there is none.
    private static func seriesIDs(
        of rows: [SchemaStatsRecord], profileID: UUID, place: String, _ db: Database
    ) throws -> [Int64] {
        var known: [String: [String: Int64]] = [:]
        let stored = try Row.fetchCursor(
            db, sql: "SELECT id, database, name FROM schema_stats_series WHERE profileID = ? AND place = ?", arguments: [profileID, place]
        )
        while let row = try stored.next() {
            let (id, database, name): (Int64, String, String) = (row[0], row[1], row[2])
            known[database, default: [:]][name] = id
        }
        let add = try db.cachedStatement(
            sql: "INSERT INTO schema_stats_series (profileID, place, database, name) VALUES (?, ?, ?, ?)"
        )
        return try rows.map { row in
            let database = SchemaNamespace.stored(row.database)
            if let id = known[database]?[row.name] { return id }
            try add.execute(arguments: [profileID, place, database, row.name])
            known[database, default: [:]][row.name] = db.lastInsertedRowID
            return db.lastInsertedRowID
        }
    }

    /// Leaves one day of each month before the last `wholeDays`, and nothing
    /// before the last `keptMonths`. A table that is gone keeps its days until
    /// then.
    ///
    /// Counts back from the last kept day before that of `time`, so that one
    /// reading while the clock is years ahead deletes nothing.
    static func thinOutDays(profileID: UUID, at time: Date, _ db: Database) throws {
        let last = try Int.fetchOne(db, sql: """
            SELECT MAX((SELECT MAX(day) FROM schema_stats_day WHERE seriesID = s.id AND day < ?))
            FROM schema_stats_series s WHERE s.profileID = ?
            """, arguments: [number(of: time), profileID])
        guard let last,
              let lastDay = calendar.date(from: DateComponents(year: last / 10_000, month: last / 100 % 100, day: last % 100, hour: 12)),
              let firstWhole = calendar.date(byAdding: .day, value: 1 - wholeDays, to: lastDay),
              let firstMonth = calendar.date(byAdding: .month, value: -keptMonths, to: lastDay) else { return }
        // The day that a month kept can be any of it, so whole months go.
        let first = number(of: firstMonth) / 100 * 100 + 1
        try db.execute(sql: """
            DELETE FROM schema_stats_day
            WHERE seriesID IN (SELECT id FROM schema_stats_series WHERE profileID = ?) AND day < ? AND (day < ? OR EXISTS (
                SELECT 1 FROM schema_stats_day AS earlier
                WHERE earlier.seriesID = schema_stats_day.seriesID
                  AND earlier.day >= schema_stats_day.day / 100 * 100 AND earlier.day < schema_stats_day.day
            ))
            """, arguments: [profileID, number(of: firstWhole), first])
        try db.execute(sql: """
            DELETE FROM schema_stats_series
            WHERE profileID = ? AND NOT EXISTS (SELECT 1 FROM schema_stats_day WHERE seriesID = schema_stats_series.id)
            """, arguments: [profileID])
    }

    // MARK: Watching indexes

    /// The counters of the indexes of each table, by the clock of the server.
    struct IndexReading {
        fileprivate let countedAt: Int64
        fileprivate let counters: [Table: [String: SchemaIndexCounters]]

        fileprivate struct Table: Hashable {
            let database: String?
            let name: String
        }

        /// Nil when no table has an index, which can mean that they could not
        /// be read.
        init?(of rows: [SchemaStatsRecord], countedAt: Date) throws {
            let decoder = JSONDecoder()
            var counters: [Table: [String: SchemaIndexCounters]] = [:]
            for row in rows {
                guard let json = row.indexStats else { continue }
                counters[Table(database: row.database, name: row.name)] = try decoder.decode(
                    [String: SchemaIndexCounters].self, from: Data(json.utf8)
                )
            }
            guard !counters.isEmpty else { return nil }
            self.countedAt = BerryStore.seconds(countedAt)
            self.counters = counters
        }
    }

    /// All times are of the server's clock.
    private struct Watch {
        var oid: Int64?
        var watchedSince: Int64
        var countsSince: Int64
        var scans: Int64
        var lastReadAt: Int64
        var lastRoseAt: Int64?

        /// Whether a reading says something about this one. Of two windows
        /// that read at once, the later time can go with the lower counter,
        /// which would look like a reset.
        func canBeFollowed(at readAt: Int64) -> Bool { abs(readAt - lastReadAt) >= 60 }

        /// Whether the server began to count anew in between, or may have. A
        /// period that is taken for longer than it is makes an index in use
        /// look unused, one that is taken for shorter only costs time.
        func hasEnded(with counters: SchemaIndexCounters, since: Int64, at readAt: Int64) -> Bool {
            since != countsSince || counters.idxScan < scans || counters.oid != oid || readAt < lastReadAt
        }
    }

    /// Follows the scans of every index in `reading`. An index that it does
    /// not have, or whose scans the server does not count, is no longer
    /// watched.
    private static func follow(
        _ reading: IndexReading, of rows: [SchemaStatsRecord], series: [Int64], profileID: UUID, place: String, _ db: Database
    ) throws {
        let readAt = reading.countedAt
        var watches: [Int64: [String: Watch]] = [:]
        let stored = try Row.fetchCursor(db, sql: """
            SELECT w.seriesID, w.name, w.oid, w.watchedSince, w.countsSince, w.scans, w.lastReadAt, w.lastRoseAt
            FROM schema_stats_series s JOIN schema_index_watch w ON w.seriesID = s.id
            WHERE s.profileID = ? AND s.place = ?
            """, arguments: [profileID, place])
        while let row = try stored.next() {
            let (id, name): (Int64, String) = (row[0], row[1])
            watches[id, default: [:]][name] = Watch(
                oid: row[2], watchedSince: row[3], countsSince: row[4], scans: row[5], lastReadAt: row[6], lastRoseAt: row[7]
            )
        }
        let save = try db.cachedStatement(sql: """
            INSERT OR REPLACE INTO schema_index_watch
                (seriesID, name, oid, watchedSince, countsSince, scans, lastReadAt, lastRoseAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """)
        for (row, id) in zip(rows, series) {
            for (name, counter) in reading.counters[IndexReading.Table(database: row.database, name: row.name)] ?? [:] {
                guard let since = counter.countsSince else { continue }
                let before = watches[id]?.removeValue(forKey: name)
                if let before, !before.canBeFollowed(at: readAt) { continue }
                var watch = Watch(
                    oid: counter.oid, watchedSince: readAt, countsSince: since, scans: counter.idxScan, lastReadAt: readAt
                )
                if let before, !before.hasEnded(with: counter, since: since, at: readAt) {
                    watch.watchedSince = before.watchedSince
                    watch.lastRoseAt = counter.idxScan > before.scans ? readAt : before.lastRoseAt
                }
                try save.execute(arguments: [
                    id, name, watch.oid, watch.watchedSince, watch.countsSince, watch.scans, watch.lastReadAt, watch.lastRoseAt,
                ])
            }
        }
        let delete = try db.cachedStatement(sql: "DELETE FROM schema_index_watch WHERE seriesID = ? AND name = ?")
        for (id, gone) in watches {
            for (name, watch) in gone where watch.canBeFollowed(at: readAt) { try delete.execute(arguments: [id, name]) }
        }
    }
}
