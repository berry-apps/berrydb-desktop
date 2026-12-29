import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// What one reading of the statistics gave.
public struct StatsReading: Sendable {
    /// One for each table.
    public var rows: [SchemaStatsRecord]
    /// The time of the server's clock. Nil when it did not say.
    public var countedAt: Date?
    /// What the server refused, or does not count, and which check cannot say
    /// anything for that reason. What an engine has no numbers for at all is
    /// not named.
    public var gaps: [FindingGap]
    /// Whether the server refused the sizes and numbers of rows, and gave
    /// others of `rows`. No check needs them, so no gap says it.
    public var areSizesRefused = false
    /// Whether the scope has tables that are not among `rows`, since another
    /// session was changing them. `gaps` say how many.
    public var leavesOutTables = false

    public init(rows: [SchemaStatsRecord] = [], countedAt: Date? = nil, gaps: [FindingGap] = []) {
        self.rows = rows
        self.countedAt = countedAt
        self.gaps = gaps
    }
}

/// Reads table and index statistics from the engine's own statistics views.
/// Metadata only: the queries read catalog and statistics views and never user
/// data. Best-effort: a missing view or a permissions error yields no numbers
/// of that query and a gap that says why, because statistics only enrich the
/// schema.
public enum StatsHarvester {
    /// Runs the dialect's statistics queries over the metadata connection and
    /// returns one record per table in `scope`, keyed by schema and table name;
    /// empty for an engine without statistics views.
    ///
    /// Within a `withCatalogReads` of the caller, PostgreSQL is not asked for
    /// its sequences, which is a gap: the locks on them would last until that
    /// scope ends (`KeyCounters.lastValuesSQL`).
    public static func harvest(
        profileID: UUID, connection: any DriverConnection, driver: DriverID, scope: SchemaScope, now: Date
    ) async -> StatsReading {
        switch driver {
        case .postgres: await readPostgres(profileID: profileID, connection, scope, now: now)
        case .mysql: await readMySQL(profileID: profileID, connection, scope, now: now)
        case .sqlserver: await SQLServerStatistics.harvest(profileID: profileID, connection: connection, scope: scope, now: now)
        default: StatsReading()
        }
    }

    /// Reads `pg_stat_user_tables` and `pg_stat_user_indexes`
    /// (https://www.postgresql.org/docs/current/monitoring-stats.html), with
    /// the rows of a table from `pg_class`, and the sequences behind its keys.
    ///
    /// The two views share one scope of a connection that has them. Since when
    /// the server counts is read in a scope before it and the sequences in
    /// others after it: a refused statement ends the transaction of its scope, and the
    /// statistics are kept without what it would have told.
    private static func readPostgres(
        profileID: UUID, _ connection: any DriverConnection, _ scope: SchemaScope, now: Date
    ) async -> StatsReading {
        let answer = await answerInOwnScope(to: countingStartSQL, connection), start = answer.rows.first
        // Each table and index has a time of its own since version 19
        // (https://www.postgresql.org/docs/19/monitoring-stats.html). The
        // time of the database moves with the reset of any one of them.
        let version = integer(start?["version"]) ?? 0, hasOwnTimes = version >= 190_000
        // While the server does not count, no scan is not known to be one.
        var counting = Counting(isOn: start?["counting"].map { $0 == "on" } ?? true, isOnStandby: start?["standby"] == "yes")
        if start?["counting"] == "on" {
            counting.since = integer(start?[hasOwnTimes ? "server_counts_since" : "counts_since"])
            // Before version 15 the time of the database is also set when
            // its counters are made anew after a crash
            // (`reset_dbentry_counters` in
            // https://github.com/postgres/postgres/blob/REL_14_STABLE/src/backend/postmaster/pgstat.c).
            counting.wasReset = version >= 150_000 && !hasOwnTimes && start?["was_reset"] == "yes"
        }
        counting.noUpkeep = answer.refusal ?? (counting.isOn ? nil : trackingIsOff) ?? (counting.isOnStandby ? isAStandby : nil)
        var reading = StatsReading(countedAt: integer(start?["read_at"]).map { Date(timeIntervalSince1970: TimeInterval($0)) })
        // Only since version 14 are partitioned tables among the tables, so
        // before that no row can have the size of all partitions, and the keys
        // are told of the partitions.
        let listsPartitioned = version >= 140_000
        // The time of a last scan came with version 16
        // (https://www.postgresql.org/docs/16/release-16.html).
        let hasLastScans = version >= 160_000
        let read = try? await withCatalogReads(on: connection) { () -> (tables: Answer, indexes: Answer) in
            let sql = postgresTablesSQL(
                scope, listsPartitioned: listsPartitioned, hasOwnTimes: hasOwnTimes, hasLastScans: hasLastScans
            )
            let tables = await Self.answer(to: sql, connection)
            // Index counters fold only into tables that were read.
            guard !tables.rows.isEmpty else { return (tables, Answer()) }
            let indexesSQL = postgresIndexesSQL(scope, hasOwnTimes: hasOwnTimes, hasLastScans: hasLastScans)
            return (tables, await Self.answer(to: indexesSQL, connection))
        }
        let (tables, indexes) = read ?? (tables: Answer(refusal: .notGiven), indexes: Answer())
        guard !tables.rows.isEmpty else {
            reading.gaps = gaps(tables.refusal, in: [.keyNearLimit, .oldTransactionIDs, .indexIdle, .upkeepBehind])
            return reading
        }
        let keysSQL = KeyCounters.sequencesSQL(postgresScope(scope, column: "n.nspname"), leavesOutPartitions: listsPartitioned)
        let isWithinScope = CatalogReadScope.current != nil
        let sequences = isWithinScope ? Answer(refusal: .onlyWhenAsked) : await answerInOwnScope(to: keysSQL, connection)
        let keys = await sequenceKeys(sequences, connection)
        reading.rows = postgresRows(
            tables: tables.rows, indexes: indexes.rows, keys: keys.known, counting, profileID: profileID, now: now
        )
        // Without the start nobody can tell for how long an index has no use.
        reading.gaps = keys.gaps + gaps(counting.isOn ? indexes.refusal ?? answer.refusal : trackingIsOff, in: [.indexIdle])
            + gaps(counting.noUpkeep, in: [.upkeepBehind])
        return reading
    }

    /// The keys that PostgreSQL numbers, by `key(schema:name:)` of their table.
    struct SequenceKeys {
        var ofTable: [String: [SchemaKeyUse]] = [:]
        /// Tables with a key whose last value was refused.
        var unread: Set<String> = []
    }

    /// Reads the last values in parts, each in a transaction of its own that
    /// holds few locks for a short time.
    ///
    /// - Parameter sequences: the answer to `KeyCounters.sequencesSQL`.
    private static func sequenceKeys(
        _ sequences: Answer, _ connection: any DriverConnection
    ) async -> (known: SequenceKeys?, gaps: [FindingGap]) {
        guard sequences.refusal == nil else { return (nil, gaps(sequences.refusal, in: [.keyNearLimit])) }
        func table(of row: [String: String]) -> String { key(schema: row["schemaname"] ?? "", name: row["relname"] ?? "") }
        let atOnce = 1_000
        let readable = sequences.rows.filter { $0["unknown"] == nil }
        var lastValues: [String: String?] = [:]
        var refusals: [(reason: Evidence.Reason, tables: Set<String>)] = [], refusedParts = 0
        for start in stride(from: 0, to: readable.count, by: atOnce) {
            let part = readable[start..<min(start + atOnce, readable.count)]
            var reason: Evidence.Reason?
            // One part can wait for a lock that the others do not need. After
            // two the others would take as long.
            if refusedParts == 2 {
                reason = refusals.last?.reason
            } else {
                let sql = KeyCounters.lastValuesSQL(of: part.map { ($0["sequence_schema"] ?? "", $0["sequence_name"] ?? "") })
                let values = await answerInOwnScope(to: sql, connection)
                for row in values.rows {
                    guard let schema = row["schemaname"], let name = row["sequencename"] else { continue }
                    lastValues.updateValue(row["last_value"], forKey: key(schema: schema, name: name))
                }
                reason = values.refusal
                if reason != nil { refusedParts += 1 }
            }
            guard let reason else { continue }
            let tables = Set(part.map(table))
            if let place = refusals.firstIndex(where: { $0.reason == reason }) {
                refusals[place].tables.formUnion(tables)
            } else {
                refusals.append((reason, tables))
            }
        }
        var keys = SequenceKeys()
        for refusal in refusals { keys.unread.formUnion(refusal.tables) }
        for var row in sequences.rows {
            if row["unknown"] == nil, let last = lastValues[key(schema: row["sequence_schema"] ?? "", name: row["sequence_name"] ?? "")] {
                row["last_value"] = last
                if last == nil { row["unknown"] = SchemaKeyUse.Unknown.neverUsed.rawValue }
            }
            // One that has gone since has neither a value nor a reason.
            guard let use = KeyCounters.sequenceUse(row) else { continue }
            keys.ofTable[table(of: row), default: []].append(use)
        }
        return (keys, refusals.map { FindingGap(check: .keyNearLimit, reason: $0.reason, tables: $0.tables.count) })
    }

    /// Reads `information_schema.TABLES`
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-tables-table.html),
    /// whose row count is an estimate for InnoDB tables and whose next number
    /// of a key can be a day old, and the use of indexes where the server
    /// counts it.
    private static func readMySQL(
        profileID: UUID, _ connection: any DriverConnection, _ scope: SchemaScope, now: Date
    ) async -> StatsReading {
        let checks: [Finding.Check] = [.keyNearLimit, .indexIdle]
        // Only the default scope depends on the connection's database. A
        // query that fails returns no row, while a connection without a
        // database returns one whose value is NULL
        // (https://dev.mysql.com/doc/refman/8.4/en/information-functions.html#function_database);
        // the first must not widen the read to every database on the server.
        var current: String?
        if scope == .allUserSchemas {
            let database = await answer(to: "SELECT DATABASE() AS current_database", connection)
            guard let row = database.rows.first else { return StatsReading(gaps: gaps(database.refusal, in: checks)) }
            current = row["current_database"]
        }
        let condition = mysqlScope(scope, currentDatabase: current)
        let tables = await answer(to: mysqlTablesSQL(condition), connection)
        guard !tables.rows.isEmpty else { return StatsReading(gaps: gaps(tables.refusal, in: checks)) }
        let columns = await answer(to: KeyCounters.autoIncrementSQL(condition), connection)
        let cut = cutCounters(tables: tables.rows, columns: columns.rows)
        let lookedUp = cut.isEmpty ? Answer() : await currentNumbers(of: cut, connection)
        let time = await answer(to: mysqlClockSQL, connection), clock = time.rows.first
        // No right is needed for it
        // (https://dev.mysql.com/doc/refman/8.4/en/show-status.html).
        let status = await answer(to: "SHOW GLOBAL STATUS LIKE 'Uptime'", connection), uptime = status.rows.first
        let readAt = integer(clock?["read_at"])
        var uses = Answer(refusal: .serverDoesNotCount("performance_schema = OFF"))
        if clock?["counting"] != "0" {
            let sql = mysqlIndexesSQL(mysqlScope(scope, currentDatabase: current, column: "OBJECT_SCHEMA"))
            uses = await answer(to: sql, connection, right: "SELECT on performance_schema")
        }
        // Without the start nobody can tell for how long an index has no use.
        uses.refusal = uses.refusal ?? time.refusal ?? status.refusal
        // A number, and a word on MariaDB 13.1.2.
        let isReadOnly = clock?["read_only"].map { !["0", "OFF"].contains($0) } ?? false
        return mysqlReading(
            tables: tables.rows, columns: columns, current: lookedUp, uses: uses, readAt: readAt,
            startedAt: readAt.flatMap { at in integer(uptime?["Value"]).map { at - $0 } }, isReadOnly: isReadOnly,
            profileID: profileID, now: now
        )
    }

    /// The tables whose next number may stand for a higher one.
    private static func cutCounters(tables: [[String: String]], columns: [[String: String]]) -> [(schema: String, name: String)] {
        let columnOfTable = byTable(columns)
        return tables.compactMap { row in
            guard let schema = row["table_schema"], let name = row["table_name"],
                  let column = columnOfTable[key(schema: schema, name: name)], KeyCounters.isCut(row, column: column) else { return nil }
            return (schema, name)
        }
    }

    /// Reads the numbers of `tables` past those that MySQL keeps. For that the
    /// session has another setting for one statement, as nothing else reaches
    /// them. The answer is without rows when they are not known to be current.
    private static func currentNumbers(
        of tables: [(schema: String, name: String)], _ connection: any DriverConnection
    ) async -> Answer {
        let former = await answer(to: KeyCounters.expiryQuery, connection)
        // Not known, it could not be put back.
        guard let seconds = integer(former.rows.first?["kept_for"]) else { return Answer(refusal: former.refusal) }
        let change = await answer(to: KeyCounters.settingExpiry(to: 0), connection)
        let numbers = change.refusal == nil ? await answer(to: KeyCounters.currentNumbersSQL(of: tables), connection) : change
        // In a task of its own: a cancelled harvest has to put it back too. It
        // is also sent after a refusal, since a statement that ran out of time
        // can have had its effect.
        _ = await Task { await answer(to: KeyCounters.settingExpiry(to: seconds), connection) }.value
        return numbers.rows.allSatisfy { $0["kept_for"] == "0" } ? numbers : Answer()
    }

    /// Whether `harvest` reads anything on this engine.
    public static func reads(_ driver: DriverID) -> Bool { driver == .postgres || driver == .mysql || driver == .sqlserver }

    // MARK: - Mapping query rows to records

    /// How the server counts.
    struct Counting {
        /// Since when at all, in seconds since 1970.
        var since: Int64?
        /// Whether somebody reset the counters then.
        var wasReset = false
        var isOn = true
        var isOnStandby = false
        /// Why the numbers about VACUUM and ANALYZE say nothing.
        var noUpkeep: Evidence.Reason?
    }

    private static let trackingIsOff = Evidence.Reason.serverDoesNotCount("track_counts = off")
    /// VACUUM and ANALYZE run on the primary, and a standby neither gets their
    /// times nor counts the rows that change: it gives 0 for each (observed on
    /// 18.7).
    static let isAStandby = Evidence.Reason.serverDoesNotCount("pg_is_in_recovery() = true")

    /// One record per table row, with the table's indexes folded into its own
    /// `indexStats`. Both are keyed by schema and table name, so two tables of
    /// one name in different schemas keep their own numbers, and an index of a
    /// table outside `tables` is dropped.
    ///
    /// A row with a later time of its own than that of the server has that one.
    /// Without the one of the server no row has a time: the server can have
    /// lost its counters since the one of the row.
    ///
    /// - Parameter keys: nil when the server refused to tell of any.
    static func postgresRows(
        tables: [[String: String]], indexes: [[String: String]], keys: SequenceKeys? = nil, _ counting: Counting = Counting(),
        profileID: UUID, now: Date
    ) -> [SchemaStatsRecord] {
        func start(of row: [String: String]) -> Int64? {
            counting.since.map { max($0, integer(row["counts_since"]) ?? $0) }
        }
        // A row has a time of its own only after a reset.
        func wasReset(_ row: [String: String]) -> Bool {
            guard let since = counting.since, let own = integer(row["counts_since"]) else { return counting.wasReset }
            return own >= since
        }
        func upkeep(_ text: String?) -> Int64? { counting.noUpkeep == nil ? integer(text) : nil }
        var records: [SchemaStatsRecord] = []
        var position: [String: Int] = [:]
        for row in tables {
            guard let schema = row["schemaname"], let name = row["relname"] else { continue }
            let place = key(schema: schema, name: name)
            position[place] = records.count
            records.append(SchemaStatsRecord(
                profileID: profileID, database: schema, name: name,
                rows: integer(row["n_rows"]), sizeBytes: integer(row["size_bytes"]),
                seqScan: integer(row["seq_scan"]), idxScan: integer(row["idx_scan"]), updatedAt: now,
                countsSince: start(of: row).map { Date(timeIntervalSince1970: TimeInterval($0)) },
                health: SchemaTableHealth(
                    keys: keys.flatMap { $0.unread.contains(place) ? nil : $0.ofTable[place] ?? [] }, deadRows: upkeep(row["dead_rows"]),
                    changedSinceAnalyze: upkeep(row["changed_rows"]), transactionAge: integer(row["transaction_age"]),
                    lastVacuum: upkeep(row["last_vacuum"]), lastAnalyze: upkeep(row["last_analyze"]),
                    lastRead: counting.isOn ? integer(row["last_read"]) : nil, isPartition: row["is_partition"] == "yes" ? true : nil
                )
            ))
        }
        var counters: [Int: [String: SchemaIndexCounters]] = [:]
        for row in indexes {
            guard let schema = row["schemaname"], let table = row["relname"], let index = row["indexrelname"],
                  let scans = integer(row["idx_scan"]), let at = position[key(schema: schema, name: table)]
            else { continue }
            counters[at, default: [:]][index] = SchemaIndexCounters(
                idxScan: scans, countsSince: start(of: row), oid: integer(row["index_oid"]), isCounted: counting.isOn ? nil : false,
                wasReset: wasReset(row) ? true : nil, isOnStandby: counting.isOnStandby ? true : nil,
                lastScan: counting.isOn ? integer(row["last_scan"]) : nil
            )
        }
        store(counters, in: &records)
        return records
    }

    static func store(_ counters: [Int: [String: SchemaIndexCounters]], in records: inout [SchemaStatsRecord]) {
        // Sorted keys keep the stored text identical between passes that
        // report the same numbers.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for (at, byIndex) in counters {
            records[at].indexStats = (try? encoder.encode(byIndex)).flatMap { String(data: $0, encoding: .utf8) }
        }
    }

    /// One record per base table: a row estimate and a size, the counter
    /// behind its key and the uses of its indexes. A table that the server
    /// cannot open has none of the first three.
    ///
    /// An index without a row was not counted: its table was not opened since
    /// the start of the server (observed on 8.4.13), or there was no room for it
    /// (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-status-variables.html).
    /// That is not 0.
    ///
    /// Without a right to the column of its key COLUMNS leaves it out, and
    /// TABLES gives its next number all the same (observed on 8.4.13 and
    /// MariaDB 11.8.10). For a table without such a key that is 1 or NULL.
    ///
    /// - Parameters:
    ///   - columns: the answer to `KeyCounters.autoIncrementSQL`.
    ///   - current: the answer to `KeyCounters.currentNumbersSQL`. A table that
    ///     needs it and is not there has a counter that is not known.
    ///   - uses: the answer to `mysqlIndexesSQL`.
    ///   - startedAt: the start of the server. The counters can have begun
    ///     later: a TRUNCATE clears them, and a change of the indexes may
    ///     (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-table-wait-summary-tables.html),
    ///     and the server does not say when.
    ///   - isReadOnly: as a replica is meant to be, which counts only what is
    ///     read from it. One that takes writes is not told apart.
    static func mysqlReading(
        tables: [[String: String]], columns: Answer = Answer(), current: Answer = Answer(), uses: Answer = Answer(),
        readAt: Int64? = nil, startedAt: Int64? = nil, isReadOnly: Bool = false, profileID: UUID, now: Date
    ) -> StatsReading {
        // Counters without a start say nothing about a period, and with a time
        // of the clock they would end every watch.
        let countedAt = startedAt == nil ? nil : readAt
        var reading = StatsReading(countedAt: countedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) })
        let columnOfTable = byTable(columns.rows), currentOfTable = byTable(current.rows)
        var position: [String: Int] = [:]
        var tablesWithoutCounter = 0, tablesRefused = 0
        for row in tables {
            guard let schema = row["table_schema"], let name = row["table_name"] else { continue }
            let place = key(schema: schema, name: name), count = integer(row["n_rows"])
            let isUnopened = MySQLVersion(row["version"])
                .isUnopenedTable(engine: row["engine"], rows: count, largestSize: integer(row["largest_size"]))
            var keys: [SchemaKeyUse]? = columns.refusal == nil ? [] : nil
            var isRefused = false
            if let column = columnOfTable[place] {
                let isCut = KeyCounters.isCut(row, column: column)
                let numbers = isCut ? currentOfTable[place] : row
                let use = isUnopened ? nil : numbers.flatMap {
                    KeyCounters.autoIncrementUse(column, next: $0["next_number"], rows: integer($0["n_rows"]), isLookedUp: isCut)
                }
                keys = use.map { [$0] }
                isRefused = isCut && current.refusal != nil
            } else if let next = integer(row["next_number"]), next > 1 {
                keys = nil
            }
            if isRefused {
                tablesRefused += 1
            } else if keys == nil, columns.refusal == nil {
                tablesWithoutCounter += 1
            }
            position[place] = reading.rows.count
            reading.rows.append(SchemaStatsRecord(
                profileID: profileID, database: schema, name: name,
                rows: isUnopened ? nil : count, sizeBytes: isUnopened ? nil : integer(row["size_bytes"]), updatedAt: now,
                health: SchemaTableHealth(keys: keys)
            ))
        }
        var counters: [Int: [String: SchemaIndexCounters]] = [:]
        for row in uses.rows {
            guard let schema = row["table_schema"], let table = row["table_name"], let index = row["index_name"],
                  let count = integer(row["uses"]), let at = position[key(schema: schema, name: table)]
            else { continue }
            let isCounted = row["not_counting"] == nil
            // The server gives an index no number of its own. A time in which
            // it does not count is none without a use.
            counters[at, default: [:]][index] = SchemaIndexCounters(
                idxScan: count, countsSince: isCounted ? startedAt : nil, oid: 0, isCounted: isCounted ? nil : false,
                isOnStandby: isReadOnly ? true : nil, isStartLoose: true
            )
        }
        store(counters, in: &reading.rows)

        reading.gaps = gaps(columns.refusal, in: [.keyNearLimit])
        if let refusal = current.refusal, tablesRefused > 0 {
            reading.gaps.append(FindingGap(check: .keyNearLimit, reason: refusal, tables: tablesRefused))
        }
        if tablesWithoutCounter > 0 {
            reading.gaps.append(FindingGap(check: .keyNearLimit, reason: .notGiven, tables: tablesWithoutCounter))
        }
        let notCounting = uses.rows.first?["not_counting"].map(Evidence.Reason.serverDoesNotCount)
        reading.gaps += gaps(uses.refusal ?? notCounting, in: [.indexIdle])
        return reading
    }

    static func gaps(_ reason: Evidence.Reason?, in checks: [Finding.Check]) -> [FindingGap] {
        reason.map { reason in checks.map { FindingGap(check: $0, reason: reason) } } ?? []
    }

    /// Joined with a unit separator so that the pairs (a, bc) and (ab, c) give
    /// different keys.
    static func key(schema: String, name: String) -> String {
        "\(schema)\u{1F}\(name)"
    }

    /// The rows of an answer about MySQL tables by `key(schema:name:)`.
    private static func byTable(_ rows: [[String: String]]) -> [String: [String: String]] {
        var found: [String: [String: String]] = [:]
        for row in rows {
            guard let schema = row["table_schema"], let table = row["table_name"] else { continue }
            found[key(schema: schema, name: table)] = row
        }
        return found
    }

    static func integer(_ text: String?) -> Int64? {
        text.flatMap { Int64($0) }
    }

    // MARK: - Statistics queries

    /// Whole seconds: the time is compared with the one of the last reading,
    /// and the store would cut off a part of the server's microseconds.
    private static func secondsSQL(_ time: String) -> String {
        "floor(extract(epoch FROM \(time)))::bigint"
    }

    /// The `stats_reset` of a database, table or index is NULL while it was
    /// never reset, and again after a crash, which sets all counters to 0. The
    /// one of `pg_stat_bgwriter` is then set anew, and is another one on the
    /// server that takes over (`pgstat_reset_after_failure` in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/utils/activity/pgstat.c).
    /// GREATEST leaves out NULL. `pg_is_in_recovery` is true on a standby
    /// (https://www.postgresql.org/docs/current/functions-admin.html).
    private static var countingStartSQL: String {
        """
        SELECT \(secondsSQL("GREATEST(d.stats_reset, b.stats_reset)")) AS counts_since,
               \(secondsSQL("b.stats_reset")) AS server_counts_since, \(secondsSQL("now()")) AS read_at,
               CASE WHEN d.stats_reset >= b.stats_reset THEN 'yes' END AS was_reset,
               CASE WHEN pg_is_in_recovery() THEN 'yes' END AS standby,
               current_setting('track_counts') AS counting, current_setting('server_version_num') AS version
        FROM pg_stat_database d, pg_stat_bgwriter b WHERE d.datname = current_database()
        """
    }

    /// The rows are those of `PostgresIntrospector.tableStats`: `n_live_tup` is
    /// 0 for a table with rows once the counters were reset. A partitioned
    /// table, which the view lists since version 14, holds nothing of its own,
    /// so it has no number of rows, and nothing to clean up. Its `relfrozenxid`
    /// is 0, whose age would be the highest there is. The age of a table is
    /// with that of its TOAST table, as in
    /// https://www.postgresql.org/docs/current/routine-vacuuming.html.
    ///
    /// The size of a partitioned table is that of its partitions at any depth
    /// and in any schema. They are marked, so that nothing counts them twice,
    /// but not those of a table outside of the scope, which has no row. The
    /// tree is walked once for all tables, for the marks and the sizes, and not
    /// for each as in `PostgresDriverConnection.tableSizeSQL`.
    ///
    /// - Parameter listsPartitioned: whether the view has partitioned tables.
    private static func postgresTablesSQL(
        _ scope: SchemaScope, listsPartitioned: Bool, hasOwnTimes: Bool, hasLastScans: Bool
    ) -> String {
        let parts = """
            WITH RECURSIVE parts(root, id) AS (
                SELECT i.inhparent, i.inhrelid
                FROM pg_catalog.pg_inherits i JOIN pg_catalog.pg_class r ON r.oid = i.inhparent
                JOIN pg_catalog.pg_namespace n ON n.oid = r.relnamespace
                WHERE r.relkind = 'p' AND NOT r.relispartition AND \(postgresScope(scope, column: "n.nspname"))
                UNION ALL
                SELECT p.root, i.inhrelid FROM parts p JOIN pg_catalog.pg_inherits i ON i.inhparent = p.id
            ), whole AS (
                SELECT root, sum(pg_total_relation_size(id))::bigint AS size_bytes FROM parts GROUP BY root
            )

            """
        let joins = """

            LEFT JOIN whole w ON w.root = c.oid
            LEFT JOIN parts p ON p.id = c.oid
            """
        return """
        \(listsPartitioned ? parts : "")SELECT schemaname, s.relname, seq_scan, COALESCE(idx_scan, 0) AS idx_scan,
               CASE WHEN c.relkind = 'p' THEN NULL
                    WHEN c.reltuples > 0 OR (c.reltuples = 0 AND c.relpages > 0) THEN c.reltuples::bigint
                    WHEN pg_relation_size(relid) = 0 THEN 0 END AS n_rows,
               CASE WHEN c.relkind <> 'p' THEN pg_total_relation_size(relid)\
        \(listsPartitioned ? " WHEN NOT c.relispartition THEN COALESCE(w.size_bytes, 0)" : "") END AS size_bytes,
               CASE WHEN c.relkind <> 'p' THEN n_dead_tup END AS dead_rows,
               CASE WHEN c.relkind <> 'p' THEN n_mod_since_analyze END AS changed_rows,
               \(secondsSQL("GREATEST(last_vacuum, last_autovacuum)")) AS last_vacuum,
               \(secondsSQL("GREATEST(last_analyze, last_autoanalyze)")) AS last_analyze,
               GREATEST(age(NULLIF(c.relfrozenxid, '0'::xid)), age(NULLIF(t.relfrozenxid, '0'::xid))) AS transaction_age\
        \(listsPartitioned ? ", CASE WHEN p.id IS NOT NULL THEN 'yes' END AS is_partition" : "")\
        \(hasLastScans ? ", \(secondsSQL("GREATEST(last_seq_scan, last_idx_scan)")) AS last_read" : "")\
        \(hasOwnTimes ? ", \(secondsSQL("s.stats_reset")) AS counts_since" : "")
        FROM pg_stat_user_tables s JOIN pg_catalog.pg_class c ON c.oid = relid
        LEFT JOIN pg_catalog.pg_class t ON t.oid = c.reltoastrelid\(listsPartitioned ? joins : "")
        WHERE \(postgresScope(scope))
        """
    }

    private static func postgresIndexesSQL(_ scope: SchemaScope, hasOwnTimes: Bool, hasLastScans: Bool) -> String {
        """
        SELECT schemaname, relname, indexrelname, COALESCE(idx_scan, 0) AS idx_scan, indexrelid::bigint AS index_oid\
        \(hasLastScans ? ", \(secondsSQL("last_idx_scan")) AS last_scan" : "")\
        \(hasOwnTimes ? ", \(secondsSQL("stats_reset")) AS counts_since" : "")
        FROM pg_stat_user_indexes
        WHERE \(postgresScope(scope))
        """
    }

    /// The tables the catalog listing keeps: MariaDB reports a
    /// system-versioned table as `SYSTEM VERSIONED`
    /// (https://mariadb.com/kb/en/information-schema-tables-table/).
    private static func mysqlTablesSQL(_ condition: String) -> String {
        """
        SELECT TABLE_SCHEMA AS table_schema, TABLE_NAME AS table_name, TABLE_ROWS AS n_rows,
               (DATA_LENGTH + INDEX_LENGTH) AS size_bytes, AUTO_INCREMENT AS next_number,
               ENGINE AS engine, MAX_DATA_LENGTH AS largest_size, VERSION() AS version
        FROM information_schema.TABLES
        WHERE TABLE_TYPE IN ('BASE TABLE', 'SYSTEM VERSIONED') AND \(condition)
        """
    }

    /// `performance_schema` is off on MariaDB unless it is turned on
    /// (https://mariadb.com/docs/server/reference/system-tables/performance-schema/performance-schema-system-variables).
    private static let mysqlClockSQL = """
        SELECT UNIX_TIMESTAMP() AS read_at, @@performance_schema AS counting, @@GLOBAL.read_only AS read_only
        """

    /// How often each index was used, in rows and not in scans. MySQL counts a
    /// lookup that finds no row as well, and MariaDB can leave it out. The
    /// checks that InnoDB makes for a foreign key are not counted, neither in
    /// the table of the key nor in the one it refers to (observed on 8.4.13 and
    /// MariaDB 11.8.10). A row without an index is for what used none.
    ///
    /// While one of these settings keeps the server from counting, new indexes
    /// stand there with 0 all the same (observed on 8.4.13):
    /// - https://dev.mysql.com/doc/refman/8.4/en/performance-schema-instrument-filtering.html
    /// - https://dev.mysql.com/doc/refman/8.4/en/performance-schema-consumer-filtering.html
    /// - https://dev.mysql.com/doc/refman/8.4/en/performance-schema-setup-actors-table.html
    /// - https://dev.mysql.com/doc/refman/8.4/en/performance-schema-setup-objects-table.html
    ///
    /// Some of them can leave out a part of the tables or accounts, and then no
    /// index is said to be counted.
    private static func mysqlIndexesSQL(_ condition: String) -> String {
        """
        SELECT OBJECT_SCHEMA AS table_schema, OBJECT_NAME AS table_name, INDEX_NAME AS index_name, COUNT_STAR AS uses,
               CASE WHEN NOT EXISTS (SELECT 1 FROM performance_schema.setup_instruments
                                     WHERE NAME = 'wait/io/table/sql/handler' AND ENABLED = 'YES') THEN 'wait/io/table/sql/handler = NO'
                    WHEN NOT EXISTS (SELECT 1 FROM performance_schema.setup_consumers
                                     WHERE NAME = 'global_instrumentation' AND ENABLED = 'YES') THEN 'global_instrumentation = NO'
                    WHEN EXISTS (SELECT 1 FROM performance_schema.setup_actors WHERE ENABLED = 'NO')
                      OR NOT EXISTS (SELECT 1 FROM performance_schema.setup_actors WHERE HOST = '%' AND USER = '%' AND ENABLED = 'YES')
                    THEN 'setup_actors.ENABLED = NO'
                    WHEN EXISTS (SELECT 1 FROM performance_schema.setup_objects WHERE OBJECT_TYPE = 'TABLE' AND ENABLED = 'NO'
                                 AND OBJECT_SCHEMA NOT IN ('mysql', 'information_schema', 'performance_schema'))
                      OR NOT EXISTS (SELECT 1 FROM performance_schema.setup_objects
                                     WHERE OBJECT_TYPE = 'TABLE' AND OBJECT_SCHEMA = '%' AND OBJECT_NAME = '%' AND ENABLED = 'YES')
                    THEN 'setup_objects.ENABLED = NO' END AS not_counting
        FROM performance_schema.table_io_waits_summary_by_index_usage
        WHERE OBJECT_TYPE = 'TABLE' AND INDEX_NAME IS NOT NULL AND \(condition)
        """
    }

    /// SQL condition on the schema name of the Postgres statistics views for
    /// `scope`. Without a selection it excludes the same schemas the catalog
    /// listing does, system and per-session temporary ones, with the
    /// underscores of the temporary prefixes escaped so a schema such as
    /// `pgxtemp1` is not mistaken for one.
    static func postgresScope(_ scope: SchemaScope, column: String = "schemaname") -> String {
        switch scope {
        case .allUserSchemas:
            return """
                \(column) NOT IN ('pg_catalog', 'information_schema', 'pg_toast') \
                AND \(column) NOT LIKE 'pg!_temp!_%' ESCAPE '!' \
                AND \(column) NOT LIKE 'pg!_toast!_temp!_%' ESCAPE '!'
                """
        case .schemas(let names):
            guard !names.isEmpty else { return "FALSE" }
            return "\(column) IN (" + names.map { SQLQuoting.postgres($0) }.joined(separator: ", ") + ")"
        }
    }

    /// SQL condition on the schema of a table for `scope`, the scope the catalog
    /// listing reads: by default the connection's database, `currentDatabase`,
    /// and only when it has none every database but the server's own four.
    static func mysqlScope(_ scope: SchemaScope, currentDatabase: String?, column: String = "TABLE_SCHEMA") -> String {
        switch scope {
        case .allUserSchemas:
            if let currentDatabase { return "\(column) = \(MySQLStringLiteral.render(currentDatabase))" }
            return "\(column) NOT IN ('mysql', 'information_schema', 'performance_schema', 'sys')"
        case .schemas(let names):
            guard !names.isEmpty else { return "FALSE" }
            return "\(column) IN (" + names.map(MySQLStringLiteral.render).joined(separator: ", ") + ")"
        }
    }

    // MARK: - Helpers

    /// The rows of a statement as column-to-string maps, or why it gave none.
    struct Answer {
        var rows: [[String: String]] = []
        var refusal: Evidence.Reason?
        /// The server's number for the error behind `refusal`.
        var code: Int32?
    }

    /// - Parameter right: what the account lacks when the server refuses the
    ///   statement. The server's own words say it otherwise.
    private static func answer(to sql: String, _ connection: any DriverConnection, right: String? = nil) async -> Answer {
        // A cancelled harvest is discarded by its caller.
        guard !Task.isCancelled else { return Answer() }
        do {
            var columns: [String] = []
            var result: [[String: String]] = []
            for try await event in connection.execute(sql) {
                switch event {
                case let .columns(metas):
                    columns = metas.map(\.name)
                case let .rows(batch):
                    for row in batch {
                        var map: [String: String] = [:]
                        for (index, value) in row.enumerated() where index < columns.count {
                            if let string = value.displayString { map[columns[index]] = string }
                        }
                        result.append(map)
                    }
                case .complete:
                    break
                }
            }
            return Answer(rows: result)
        } catch {
            let known = error as? DriverError
            // The drivers report their own time limit as a cancel.
            if error.isCancellation || known?.isStopByServer == true { return Answer(refusal: .tookTooLong) }
            if let right, known?.isRefusal == true { return Answer(refusal: .missingRight(right)) }
            var code: Int32?
            if case .queryFailed(_, let number, _)? = known { code = number }
            return Answer(refusal: .failed(known?.detail ?? error.localizedDescription), code: code)
        }
    }

    /// The right is as for `answer(to:_:right:)`.
    static func answerInOwnScope(to sql: String, _ connection: any DriverConnection, right: String? = nil) async -> Answer {
        (try? await withCatalogReads(on: connection) { await answer(to: sql, connection, right: right) }) ?? Answer(refusal: .notGiven)
    }
}
