import Foundation
import GRDB

/// The statistics of a table as the last reading of a day found them. A
/// number that was not known is nil.
public struct SchemaStatsDay: Sendable, Equatable {
    /// The calendar day of this Mac, such as 20261228.
    public let day: Int
    /// The first reading of the day with these numbers, in whole seconds, as
    /// is `countsSince`. The counters can be of an earlier one of that day, when
    /// this one could not read them.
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

/// The last statistics of a table and earlier ones to compare them with.
public struct SchemaStatsSpan: Sendable, Equatable {
    public let database: String?, name: String
    public let last: SchemaStatsDay
    /// Of the days with a size, the latest that was read at least 30 days
    /// before `last`, else the first one. Only days since the schema last lost
    /// a table of this name count, so that a table made anew is not compared
    /// with the one before it. Nil when there is no such day besides `last`.
    public let before: SchemaStatsDay?

    public init(database: String?, name: String, last: SchemaStatsDay, before: SchemaStatsDay? = nil) {
        self.database = database
        self.name = name
        self.last = last
        self.before = before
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
    /// Since when the server has counted, as the first reading of the period
    /// had it (`SchemaIndexCounters.isOfPeriod(from:)`).
    public let countsSince: Date
    public let scans: Int64
    public let lastReadAt: Date
    /// The last reading with more scans than the one before.
    public let lastRoseAt: Date?
    /// What the server knows the index by (`SchemaIndexCounters.oid`).
    public let oid: Int64?
    /// How many readings of the present period there were, the first and the
    /// last among them. What happened between two of them is not seen, so an
    /// index without a scan in two readings is less sure than one in fifty.
    public let readings: Int

    public init(
        database: String?, table: String, index: String, watchedSince: Date, countsSince: Date, scans: Int64,
        lastReadAt: Date, lastRoseAt: Date? = nil, oid: Int64? = nil, readings: Int = 1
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
        self.readings = readings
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

    /// When each place last lost each table, by the seconds that the days hold.
    /// A table made anew is another one, so no reading takes a day before that.
    /// Its arguments are `dropArguments`, so those of the statement around it
    /// begin with ?3.
    ///
    /// Of another place a drop says nothing: once a connection is edited to
    /// lead elsewhere, the tables that only the first place has count as
    /// dropped. A drop without a place, which an earlier version recorded, is
    /// one of the present place, but of none when there are sizes of another,
    /// since it can come from such a move.
    ///
    /// `removedAt` is a text. For SQLite a number is less than any text that is
    /// no number (https://www.sqlite.org/datatype3.html), so the text becomes
    /// seconds.
    private static let dropped = """
        dropped AS (
            SELECT o.database, o.name,
                COALESCE(c.place, CASE WHEN NOT EXISTS (
                    SELECT 1 FROM schema_stats_series WHERE profileID = ?1 AND place <> ?2
                ) THEN ?2 END) AS place,
                CAST(strftime('%s', MAX(o.removedAt)) AS INTEGER) AS at
            FROM schema_object o LEFT JOIN schema_change c ON c.id = o.removedByChangeID
            WHERE o.profileID = ?1 AND o.removedByChangeID IS NOT NULL AND o.replaced = 0 GROUP BY 1, 2, 3
        )
        """

    private static func dropArguments(_ profileID: UUID, _ db: Database) throws -> StatementArguments {
        [profileID, try presentPlace(of: profileID, db)]
    }

    /// The kept days of a table since it was made, as far as the schema history
    /// tells, the first reading first. A day without a reading is not among
    /// them. West of the time zone before, a later reading can have an earlier
    /// day.
    ///
    /// `place` is where the connection led when it was opened. Without it the
    /// days are those of where the saved one leads now.
    public func schemaStatsDays(profileID: UUID, place: String? = nil, database: String?, name: String) throws -> [SchemaStatsDay] {
        try read { db -> [SchemaStatsDay] in
            guard let place = try place ?? Self.presentPlace(of: profileID, db) else { return [] }
            return try Row.fetchAll(db, sql: """
                WITH \(Self.dropped)
                SELECT d.day, d.readAt, d.rows, d.sizeBytes, d.seqScan, d.idxScan, d.countsSince
                FROM schema_stats_series s JOIN schema_stats_day d ON d.seriesID = s.id
                LEFT JOIN dropped x ON x.database = s.database AND x.name = s.name AND x.place = s.place
                WHERE s.profileID = ?1 AND s.place = ?3 AND s.database = ?4 AND s.name = ?5 AND d.readAt > COALESCE(x.at, 0)
                ORDER BY d.readAt, d.day
                """, arguments: Self.dropArguments(profileID, db) + [place, SchemaNamespace.stored(database), name]
            ).map { Self.statsDay($0, from: 0) }
        }
    }

    /// The span of every table with a kept day at `place`. A table that is gone
    /// is among them until its days are deleted, with an older `last`.
    public func schemaStatsSpans(profileID: UUID, place: String) throws -> [SchemaStatsSpan] {
        // SQLite picks the days, so that 20,000 tables with 126 days each give
        // 20,000 rows and not 2.5 million. It finds them by the primary key,
        // without reading every day of a table: 0.2 seconds of processor time
        // with SQLite 3.54.0 on an M1 Pro, where no table was dropped. The time
        // zones are 26 hours apart, so at most two days that were read before
        // the last reading have a later number.
        try read { db in
            try Row.fetchAll(db, sql: """
                WITH \(Self.dropped), series AS (
                    SELECT s.id, s.database, s.name, COALESCE(d.at, 0) AS madeAfter,
                        (SELECT day FROM (SELECT day, readAt FROM schema_stats_day WHERE seriesID = s.id ORDER BY day DESC LIMIT 3)
                            ORDER BY readAt DESC, day DESC LIMIT 1) AS lastDay
                    FROM schema_stats_series s
                    LEFT JOIN dropped d ON d.database = s.database AND d.name = s.name AND d.place = s.place
                    WHERE s.profileID = ?1 AND s.place = ?3
                )
                SELECT s.database, s.name,
                    l.day, l.readAt, l.rows, l.sizeBytes, l.seqScan, l.idxScan, l.countsSince,
                    b.day, b.readAt, b.rows, b.sizeBytes, b.seqScan, b.idxScan, b.countsSince
                FROM series s JOIN schema_stats_day l ON l.seriesID = s.id AND l.day = s.lastDay
                LEFT JOIN schema_stats_day b ON b.seriesID = s.id AND b.day = COALESCE(
                    (SELECT day FROM schema_stats_day WHERE seriesID = s.id AND readAt <= l.readAt - 30 * 86400
                        AND readAt > s.madeAfter AND sizeBytes IS NOT NULL ORDER BY day DESC LIMIT 1),
                    (SELECT day FROM schema_stats_day WHERE seriesID = s.id AND day <> l.day AND readAt > s.madeAfter
                        AND sizeBytes IS NOT NULL ORDER BY day LIMIT 1)
                )
                ORDER BY s.database, s.name
                """, arguments: Self.dropArguments(profileID, db) + [place]
            ).map { row in
                SchemaStatsSpan(
                    database: SchemaNamespace.read(row[0]), name: row[1], last: Self.statsDay(row, from: 2),
                    before: (row[9] as Int?).map { _ in Self.statsDay(row, from: 9) }
                )
            }
        }
    }

    /// A day whose seven columns begin at `first`.
    private static func statsDay(_ row: Row, from first: Int) -> SchemaStatsDay {
        SchemaStatsDay(
            day: row[first], readAt: date(row[first + 1]), rows: row[first + 2], sizeBytes: row[first + 3], seqScan: row[first + 4],
            idxScan: row[first + 5], countsSince: (row[first + 6] as Int64?).map(date)
        )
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
            SELECT s.database, s.name, w.name, w.watchedSince, w.countsSince, w.scans, w.lastReadAt, w.lastRoseAt, w.oid,
                w.readings
            FROM schema_stats_series s JOIN schema_index_watch w ON w.seriesID = s.id
            WHERE s.profileID = ? AND s.place = ? \(condition) ORDER BY s.database, s.name, w.name
            """, arguments: StatementArguments(arguments)
        ).map { row in
            SchemaIndexWatch(
                database: SchemaNamespace.read(row[0]), table: row[1], index: row[2], watchedSince: date(row[3]),
                countsSince: date(row[4]), scans: row[5], lastReadAt: date(row[6]),
                lastRoseAt: (row[7] as Int64?).map(date), oid: row[8], readings: row[9]
            )
        }
    }

    private static func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }

    private static func seconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970.rounded(.down)) }

    // MARK: Writing

    /// `rows` with the size and number of rows of the last day that has a size,
    /// each where `rows` has neither. A row without `health` has no place for
    /// their time and stays as it is.
    static func withEarlierSizes(
        _ rows: [SchemaStatsRecord], profileID: UUID, place: String?, _ db: Database
    ) throws -> [SchemaStatsRecord] {
        guard let place else { return rows }
        var known: [String: [String: SchemaStatsDay]] = [:]
        let stored = try Row.fetchCursor(db, sql: """
            WITH \(dropped)
            SELECT s.database, s.name, d.day, d.readAt, d.rows, d.sizeBytes, d.seqScan, d.idxScan, d.countsSince
            FROM schema_stats_series s
            LEFT JOIN dropped x ON x.database = s.database AND x.name = s.name AND x.place = s.place
            JOIN schema_stats_day d ON d.seriesID = s.id AND d.day = (
                SELECT day FROM schema_stats_day WHERE seriesID = s.id AND sizeBytes IS NOT NULL AND readAt > COALESCE(x.at, 0)
                ORDER BY day DESC LIMIT 1
            )
            WHERE s.profileID = ?1 AND s.place = ?3
            """, arguments: dropArguments(profileID, db) + [place])
        while let row = try stored.next() {
            let (database, name): (String, String) = (row[0], row[1])
            known[database, default: [:]][name] = statsDay(row, from: 2)
        }
        return rows.map { row in
            guard row.rows == nil, row.sizeBytes == nil, var health = row.health,
                  let day = known[SchemaNamespace.stored(row.database)]?[row.name] else { return row }
            health.sizeReadAt = seconds(day.readAt)
            var row = row
            (row.rows, row.sizeBytes, row.health) = (day.rows, day.sizeBytes, health)
            return row
        }
    }

    /// Keeps `rows`, which all have the same time, as the reading of its day in
    /// the series of `place`, and follows `watched`, the counters of the
    /// indexes. A connection that is not saved has no history, and one whose
    /// stored schema was deleted meanwhile begins none. Returns whether it is
    /// the first reading of the day.
    static func keepStatsOfDay(
        profileID: UUID, place: String, rows: [SchemaStatsRecord], watched: IndexReading?, isPartial: Bool, _ db: Database
    ) throws -> Bool {
        guard let time = rows.first?.updatedAt, let state = try Row.fetchOne(db, sql: """
            SELECT g.selectedSchemas FROM schema_graph_state g JOIN connection_profile c ON c.id = g.profileID WHERE g.profileID = ?
            """, arguments: [profileID]) else { return false }
        // The scope can have been narrowed while the reading ran, or by an
        // earlier version of the app, which does not know these tables.
        var rows = rows
        if let scope = state[0] as String?, let selected = try? JSONDecoder().decode([String].self, from: Data(scope.utf8)) {
            try deleteStatsSeries(profileID: profileID, place: place, outside: selected, db)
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
        let new = daysAfterAReading.map(\.value).joined(separator: ", ")
        let old = daysAfterAReading.map { "schema_stats_day.\($0.column)" }.joined(separator: ", ")
        let save = try db.cachedStatement(sql: """
            INSERT INTO schema_stats_day (seriesID, day, readAt, rows, sizeBytes, seqScan, idxScan, countsSince)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (seriesID, day) DO UPDATE SET
                readAt = excluded.readAt, \(daysAfterAReading.map { "\($0.column) = \($0.value)" }.joined(separator: ", "))
            WHERE excluded.readAt >= schema_stats_day.readAt AND (\(new)) IS NOT (\(old))
            """)
        for (row, id) in zip(rows, series) {
            try save.execute(arguments: [
                id, day, readAt, row.rows, row.sizeBytes, row.seqScan, row.idxScan, row.countsSince.map(seconds),
            ])
        }
        if let watched {
            try follow(watched, of: rows, series: series, isPartial: isPartial, profileID: profileID, place: place, db)
        }
        return isFirstOfDay
    }

    /// The columns of a day after a later reading of it, whose values are in
    /// `excluded`. What that one could not read stays as an earlier one had it.
    /// The size and the counters are each taken whole: a counter with the start
    /// of another reading would tell of a period that never was.
    private static let daysAfterAReading: [(column: String, value: String)] = {
        let hasSize = "(excluded.rows, excluded.sizeBytes) IS NOT (NULL, NULL)"
        let hasCounters = "(excluded.seqScan, excluded.idxScan) IS NOT (NULL, NULL) "
            + "AND (excluded.countsSince IS NOT NULL OR schema_stats_day.countsSince IS NULL)"
        let parts = [(["rows", "sizeBytes"], hasSize), (["seqScan", "idxScan", "countsSince"], hasCounters)]
        return parts.flatMap { columns, isRead in
            columns.map { ($0, "CASE WHEN \(isRead) THEN excluded.\($0) ELSE schema_stats_day.\($0) END") }
        }
    }()

    /// Deletes the history of the tables in schemas that are not selected, at
    /// `place`, or where the saved connection leads now. The selection says
    /// nothing about the schemas of another place, which are there again once
    /// the connection leads back.
    static func deleteStatsSeries(profileID: UUID, place: String?, outside selected: [String], _ db: Database) throws {
        guard let place = try place ?? presentPlace(of: profileID, db) else { return }
        try db.execute(literal: """
            DELETE FROM schema_stats_series WHERE profileID = \(profileID) AND place = \(place) AND database NOT IN \(selected)
            """)
    }

    /// Where the saved connection leads now. Nil for one that is not saved.
    static func presentPlace(of profileID: UUID, _ db: Database) throws -> String? {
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
    /// before the last `keptMonths`. A table without new readings keeps its days
    /// until then, or until `deleteDays(beforeForgotten:profileID:_:)`.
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

    /// When a table that has days was last lost at the place of these days, by
    /// their series. An earlier place is among them, since the history forgets
    /// its drops too while the connection leads elsewhere.
    static func knownDrops(profileID: UUID, _ db: Database) throws -> [Int64: Int64] {
        let rows = try Row.fetchAll(db, sql: """
            WITH \(dropped)
            SELECT s.id, x.at FROM schema_stats_series s
            JOIN dropped x ON x.database = s.database AND x.name = s.name AND x.place = s.place
            WHERE s.profileID = ?1
            """, arguments: dropArguments(profileID, db))
        return Dictionary(uniqueKeysWithValues: rows.map { row -> (Int64, Int64) in (row[0], row[1]) })
    }

    /// Deletes the days from before those of `drops`, which `knownDrops` gave,
    /// that the history has forgotten since. Nothing would tell a table made
    /// anew from the one before it any more. While the history knows a drop, the
    /// readers pass over the days before it, and they stay: a table also counts
    /// as dropped when an account did not see it for an hour. The history
    /// forgets a drop sooner when it has more closed rows than it keeps.
    static func deleteDays(beforeForgotten drops: [Int64: Int64], profileID: UUID, _ db: Database) throws {
        guard !drops.isEmpty else { return }
        let known = try knownDrops(profileID: profileID, db)
        let delete = try db.cachedStatement(sql: "DELETE FROM schema_stats_day WHERE seriesID = ? AND readAt <= ?")
        for (series, time) in drops where known[series] == nil { try delete.execute(arguments: [series, time]) }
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
        var readings = 1

        /// Whether a reading says something about this one. Of two windows
        /// that read at once, the later time can go with the lower counter,
        /// which would look like a reset.
        func canBeFollowed(at readAt: Int64) -> Bool { abs(readAt - lastReadAt) >= 60 }

        /// Whether the server began to count anew in between, or may have. A
        /// period that is taken for longer than it is makes an index in use
        /// look unused, one that is taken for shorter only costs time.
        func hasEnded(with counters: SchemaIndexCounters, at readAt: Int64) -> Bool {
            !counters.isOfPeriod(from: countsSince) || counters.idxScan < scans || counters.oid != oid || readAt < lastReadAt
        }
    }

    /// Follows the scans of every index in `reading`. An index that it does
    /// not have, or whose scans the server does not count, is no longer
    /// watched. When the reading is partial, that is true only of the tables in
    /// `rows`: nothing is known about the others.
    private static func follow(
        _ reading: IndexReading, of rows: [SchemaStatsRecord], series: [Int64], isPartial: Bool, profileID: UUID, place: String,
        _ db: Database
    ) throws {
        let readAt = reading.countedAt
        var watches: [Int64: [String: Watch]] = [:]
        let stored = try Row.fetchCursor(db, sql: """
            SELECT w.seriesID, w.name, w.oid, w.watchedSince, w.countsSince, w.scans, w.lastReadAt, w.lastRoseAt,
                w.readings
            FROM schema_stats_series s JOIN schema_index_watch w ON w.seriesID = s.id
            WHERE s.profileID = ? AND s.place = ?
            """, arguments: [profileID, place])
        while let row = try stored.next() {
            let (id, name): (Int64, String) = (row[0], row[1])
            watches[id, default: [:]][name] = Watch(
                oid: row[2], watchedSince: row[3], countsSince: row[4], scans: row[5], lastReadAt: row[6], lastRoseAt: row[7],
                readings: row[8]
            )
        }
        let save = try db.cachedStatement(sql: """
            INSERT OR REPLACE INTO schema_index_watch
                (seriesID, name, oid, watchedSince, countsSince, scans, lastReadAt, lastRoseAt, readings)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        for (row, id) in zip(rows, series) {
            for (name, counter) in reading.counters[IndexReading.Table(database: row.database, name: row.name)] ?? [:] {
                guard counter.isCounted != false, let since = counter.countsSince else { continue }
                let before = watches[id]?.removeValue(forKey: name)
                if let before, !before.canBeFollowed(at: readAt) { continue }
                var watch = Watch(
                    oid: counter.oid, watchedSince: readAt, countsSince: since, scans: counter.idxScan, lastReadAt: readAt
                )
                if let before, !before.hasEnded(with: counter, at: readAt) {
                    watch.watchedSince = before.watchedSince
                    // Followed, a loose start could wander off by a few
                    // seconds at each reading.
                    watch.countsSince = before.countsSince
                    watch.lastRoseAt = counter.idxScan > before.scans ? readAt : before.lastRoseAt
                    watch.readings = before.readings + 1
                }
                try save.execute(arguments: [
                    id, name, watch.oid, watch.watchedSince, watch.countsSince, watch.scans, watch.lastReadAt, watch.lastRoseAt,
                    watch.readings,
                ])
            }
        }
        let delete = try db.cachedStatement(sql: "DELETE FROM schema_index_watch WHERE seriesID = ? AND name = ?")
        let read = Set(series)
        for (id, gone) in watches where !isPartial || read.contains(id) {
            for (name, watch) in gone where watch.canBeFollowed(at: readAt) { try delete.execute(arguments: [id, name]) }
        }
    }
}
