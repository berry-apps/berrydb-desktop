import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// Reads table and index statistics from the engine's own statistics views.
/// Metadata only: the queries read catalog and statistics views and never user
/// data. Best-effort: a missing view or a permissions error yields no rows for
/// that query, because statistics only enrich the schema.
public enum StatsHarvester {
    /// Runs the dialect's statistics queries over the metadata connection and
    /// returns one record per table in `scope`, keyed by schema and table name;
    /// empty for an engine without statistics views. `countedAt` is the time
    /// of the server's clock, nil when it did not say since when it counts.
    ///
    /// Postgres reads `pg_stat_user_tables` and `pg_stat_user_indexes`
    /// (https://www.postgresql.org/docs/current/monitoring-stats.html), with
    /// the rows of a table from `pg_class`, MySQL `information_schema.TABLES`
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-tables-table.html),
    /// whose row count is an estimate for InnoDB tables and which has no scan
    /// counters.
    ///
    /// The two reads of Postgres share one scope of a connection that has
    /// them. Since when the server counts is read in a scope before it: a
    /// refused statement ends the transaction of its scope, and the
    /// statistics are kept without that time.
    public static func harvest(
        profileID: UUID, connection: any DriverConnection, driver: DriverID, scope: SchemaScope, now: Date
    ) async -> (rows: [SchemaStatsRecord], countedAt: Date?) {
        switch driver {
        case .postgres:
            let start = (try? await withCatalogReads(on: connection) { await rows(of: countingStartSQL, connection) })?.first
            guard !Task.isCancelled else { return ([], nil) }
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
            let records = try? await withCatalogReads(on: connection) { () -> [SchemaStatsRecord] in
                let tables = await rows(of: postgresTablesSQL(scope, hasOwnTimes: hasOwnTimes), connection)
                // Index counters fold only into tables that were read, and a
                // cancelled harvest is discarded by its caller, so in either
                // case the second query would be wasted.
                guard !Task.isCancelled, !tables.isEmpty else { return [] }
                let indexes = await rows(of: postgresIndexesSQL(scope, hasOwnTimes: hasOwnTimes), connection)
                return postgresRows(tables: tables, indexes: indexes, counting, profileID: profileID, now: now)
            }
            return (records ?? [], integer(start?["read_at"]).map { Date(timeIntervalSince1970: TimeInterval($0)) })
        case .mysql:
            // Only the default scope depends on the connection's database. A
            // query that fails returns no row, while a connection without a
            // database returns one whose value is NULL
            // (https://dev.mysql.com/doc/refman/8.4/en/information-functions.html#function_database);
            // the first must not widen the read to every database on the server.
            var current: String?
            if scope == .allUserSchemas {
                guard let answer = await rows(of: "SELECT DATABASE() AS current_database", connection).first else { return ([], nil) }
                current = answer["current_database"]
            }
            let tables = await rows(of: mysqlTablesSQL(scope, currentDatabase: current), connection)
            return (mysqlRows(tables: tables, profileID: profileID, now: now), nil)
        default:
            return ([], nil)
        }
    }

    /// Whether `harvest` reads anything on this engine.
    public static func reads(_ driver: DriverID) -> Bool { driver == .postgres || driver == .mysql }

    // MARK: - Mapping query rows to records

    /// How the server counts.
    struct Counting {
        /// Since when at all, in seconds since 1970.
        var since: Int64?
        /// Whether somebody reset the counters then.
        var wasReset = false
        var isOn = true
        var isOnStandby = false
    }

    /// One record per table row, with the table's indexes folded into its own
    /// `indexStats`. Both are keyed by schema and table name, so two tables of
    /// one name in different schemas keep their own numbers, and an index of a
    /// table outside `tables` is dropped.
    ///
    /// A row with a later time of its own than that of the server has that one.
    /// Without the one of the server no row has a time: the server can have
    /// lost its counters since the one of the row.
    static func postgresRows(
        tables: [[String: String]], indexes: [[String: String]], _ counting: Counting = Counting(), profileID: UUID, now: Date
    ) -> [SchemaStatsRecord] {
        func start(of row: [String: String]) -> Int64? {
            counting.since.map { max($0, integer(row["counts_since"]) ?? $0) }
        }
        // A row has a time of its own only after a reset.
        func wasReset(_ row: [String: String]) -> Bool {
            guard let since = counting.since, let own = integer(row["counts_since"]) else { return counting.wasReset }
            return own >= since
        }
        var records: [SchemaStatsRecord] = []
        var position: [String: Int] = [:]
        for row in tables {
            guard let schema = row["schemaname"], let name = row["relname"] else { continue }
            position[key(schema: schema, name: name)] = records.count
            records.append(SchemaStatsRecord(
                profileID: profileID, database: schema, name: name,
                rows: integer(row["n_rows"]), sizeBytes: integer(row["size_bytes"]),
                seqScan: integer(row["seq_scan"]), idxScan: integer(row["idx_scan"]), updatedAt: now,
                countsSince: start(of: row).map { Date(timeIntervalSince1970: TimeInterval($0)) }
            ))
        }
        var counters: [Int: [String: SchemaIndexCounters]] = [:]
        for row in indexes {
            guard let schema = row["schemaname"], let table = row["relname"], let index = row["indexrelname"],
                  let scans = integer(row["idx_scan"]), let at = position[key(schema: schema, name: table)]
            else { continue }
            counters[at, default: [:]][index] = SchemaIndexCounters(
                idxScan: scans, countsSince: start(of: row), oid: integer(row["index_oid"]), isCounted: counting.isOn ? nil : false,
                wasReset: wasReset(row) ? true : nil, isOnStandby: counting.isOnStandby ? true : nil
            )
        }
        // Sorted keys keep the stored text identical between passes that
        // report the same numbers.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for (at, byIndex) in counters {
            records[at].indexStats = (try? encoder.encode(byIndex)).flatMap { String(data: $0, encoding: .utf8) }
        }
        return records
    }

    /// One record per base table: a row estimate and a size, no scan counters.
    static func mysqlRows(tables: [[String: String]], profileID: UUID, now: Date) -> [SchemaStatsRecord] {
        tables.compactMap { row in
            guard let schema = row["table_schema"], let name = row["table_name"] else { return nil }
            return SchemaStatsRecord(
                profileID: profileID, database: schema, name: name,
                rows: integer(row["n_rows"]), sizeBytes: integer(row["size_bytes"]), updatedAt: now
            )
        }
    }

    /// Joined with a unit separator so that the pairs (a, bc) and (ab, c) give
    /// different keys.
    private static func key(schema: String, name: String) -> String {
        "\(schema)\u{1F}\(name)"
    }

    private static func integer(_ text: String?) -> Int64? {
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
    /// so it has no number of rows and no size.
    private static func postgresTablesSQL(_ scope: SchemaScope, hasOwnTimes: Bool) -> String {
        """
        SELECT schemaname, s.relname, seq_scan, COALESCE(idx_scan, 0) AS idx_scan,
               CASE WHEN c.relkind = 'p' THEN NULL
                    WHEN c.reltuples > 0 OR (c.reltuples = 0 AND c.relpages > 0) THEN c.reltuples::bigint
                    WHEN pg_relation_size(relid) = 0 THEN 0 END AS n_rows,
               CASE WHEN c.relkind <> 'p' THEN pg_total_relation_size(relid) END AS size_bytes\
        \(hasOwnTimes ? ", \(secondsSQL("s.stats_reset")) AS counts_since" : "")
        FROM pg_stat_user_tables s JOIN pg_catalog.pg_class c ON c.oid = relid
        WHERE \(postgresScope(scope))
        """
    }

    private static func postgresIndexesSQL(_ scope: SchemaScope, hasOwnTimes: Bool) -> String {
        """
        SELECT schemaname, relname, indexrelname, COALESCE(idx_scan, 0) AS idx_scan, indexrelid::bigint AS index_oid\
        \(hasOwnTimes ? ", \(secondsSQL("stats_reset")) AS counts_since" : "")
        FROM pg_stat_user_indexes
        WHERE \(postgresScope(scope))
        """
    }

    /// The tables the catalog listing keeps: MariaDB reports a
    /// system-versioned table as `SYSTEM VERSIONED`
    /// (https://mariadb.com/kb/en/information-schema-tables-table/).
    private static func mysqlTablesSQL(_ scope: SchemaScope, currentDatabase: String?) -> String {
        """
        SELECT TABLE_SCHEMA AS table_schema, TABLE_NAME AS table_name, TABLE_ROWS AS n_rows,
               (DATA_LENGTH + INDEX_LENGTH) AS size_bytes
        FROM information_schema.TABLES
        WHERE TABLE_TYPE IN ('BASE TABLE', 'SYSTEM VERSIONED') AND \(mysqlScope(scope, currentDatabase: currentDatabase))
        """
    }

    /// SQL condition on the schema name of the Postgres statistics views for
    /// `scope`. Without a selection it excludes the same schemas the catalog
    /// listing does, system and per-session temporary ones, with the
    /// underscores of the temporary prefixes escaped so a schema such as
    /// `pgxtemp1` is not mistaken for one.
    static func postgresScope(_ scope: SchemaScope) -> String {
        switch scope {
        case .allUserSchemas:
            return """
                schemaname NOT IN ('pg_catalog', 'information_schema', 'pg_toast') \
                AND schemaname NOT LIKE 'pg!_temp!_%' ESCAPE '!' \
                AND schemaname NOT LIKE 'pg!_toast!_temp!_%' ESCAPE '!'
                """
        case .schemas(let names):
            guard !names.isEmpty else { return "FALSE" }
            return "schemaname IN (" + names.map { SQLQuoting.postgres($0) }.joined(separator: ", ") + ")"
        }
    }

    /// SQL condition on `TABLE_SCHEMA` for `scope`, the scope the catalog
    /// listing reads: by default the connection's database, `currentDatabase`,
    /// and only when it has none every database but the server's own four.
    static func mysqlScope(_ scope: SchemaScope, currentDatabase: String?) -> String {
        switch scope {
        case .allUserSchemas:
            if let currentDatabase { return "TABLE_SCHEMA = \(MySQLStringLiteral.render(currentDatabase))" }
            return "TABLE_SCHEMA NOT IN ('mysql', 'information_schema', 'performance_schema', 'sys')"
        case .schemas(let names):
            guard !names.isEmpty else { return "FALSE" }
            return "TABLE_SCHEMA IN (" + names.map(MySQLStringLiteral.render).joined(separator: ", ") + ")"
        }
    }

    // MARK: - Helpers

    /// Runs a read-only statistics query on the connection and returns its rows
    /// as column-to-string maps. Best-effort: any error yields no rows.
    private static func rows(of sql: String, _ connection: any DriverConnection) async -> [[String: String]] {
        await collect(connection.execute(sql))
    }

    private static func collect(_ events: AsyncThrowingStream<ResultEvent, Error>) async -> [[String: String]] {
        do {
            var columns: [String] = []
            var result: [[String: String]] = []
            for try await event in events {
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
            return result
        } catch {
            return []
        }
    }
}
