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
    /// empty for an engine without statistics views.
    ///
    /// Postgres reads `pg_stat_user_tables` and `pg_stat_user_indexes`
    /// (https://www.postgresql.org/docs/current/monitoring-stats.html), with
    /// the rows of a table from `pg_class`, MySQL `information_schema.TABLES`
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-tables-table.html),
    /// whose row count is an estimate for InnoDB tables and which has no scan
    /// counters.
    public static func harvest(
        profileID: UUID, connection: any DriverConnection, driver: DriverID, scope: SchemaScope, now: Date
    ) async -> [SchemaStatsRecord] {
        switch driver {
        case .postgres:
            let tables = await rows(of: postgresTablesSQL(scope), connection)
            // Index counters fold only into tables that were read, and a
            // cancelled harvest is discarded by its caller, so in either case
            // the second query would be wasted.
            guard !Task.isCancelled, !tables.isEmpty else { return [] }
            let indexes = await rows(of: postgresIndexesSQL(scope), connection)
            return postgresRows(tables: tables, indexes: indexes, profileID: profileID, now: now)
        case .mysql:
            // Only the default scope depends on the connection's database. A
            // query that fails returns no row, while a connection without a
            // database returns one whose value is NULL
            // (https://dev.mysql.com/doc/refman/8.4/en/information-functions.html#function_database);
            // the first must not widen the read to every database on the server.
            var current: String?
            if scope == .allUserSchemas {
                guard let answer = await rows(of: "SELECT DATABASE() AS current_database", connection).first else { return [] }
                current = answer["current_database"]
            }
            let tables = await rows(of: mysqlTablesSQL(scope, currentDatabase: current), connection)
            return mysqlRows(tables: tables, profileID: profileID, now: now)
        default:
            return []
        }
    }

    // MARK: - Mapping query rows to records

    /// One record per table row, with the table's indexes folded into its own
    /// `indexStats`. Both are keyed by schema and table name, so two tables of
    /// one name in different schemas keep their own numbers, and an index of a
    /// table outside `tables` is dropped.
    static func postgresRows(
        tables: [[String: String]], indexes: [[String: String]], profileID: UUID, now: Date
    ) -> [SchemaStatsRecord] {
        var records: [SchemaStatsRecord] = []
        var position: [String: Int] = [:]
        for row in tables {
            guard let schema = row["schemaname"], let name = row["relname"] else { continue }
            position[key(schema: schema, name: name)] = records.count
            records.append(SchemaStatsRecord(
                profileID: profileID, database: schema, name: name,
                rows: integer(row["n_rows"]), sizeBytes: integer(row["size_bytes"]),
                seqScan: integer(row["seq_scan"]), idxScan: integer(row["idx_scan"]), updatedAt: now
            ))
        }
        var counters: [Int: [String: IndexCounters]] = [:]
        for row in indexes {
            guard let schema = row["schemaname"], let table = row["relname"], let index = row["indexrelname"],
                  let scans = integer(row["idx_scan"]), let at = position[key(schema: schema, name: table)]
            else { continue }
            counters[at, default: [:]][index] = IndexCounters(idxScan: scans)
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

    /// The shape `GraphReader.indexCounters(of:)` decodes.
    private struct IndexCounters: Encodable {
        let idxScan: Int64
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

    /// The rows are those of `PostgresIntrospector.tableStats`: `n_live_tup` is
    /// 0 for a table with rows once the counters were reset. A partitioned
    /// table, which the view lists since version 14, holds no rows of its own,
    /// so it has no number.
    private static func postgresTablesSQL(_ scope: SchemaScope) -> String {
        """
        SELECT schemaname, s.relname, seq_scan, COALESCE(idx_scan, 0) AS idx_scan,
               CASE WHEN c.relkind = 'p' THEN NULL
                    WHEN c.reltuples > 0 OR (c.reltuples = 0 AND c.relpages > 0) THEN c.reltuples::bigint
                    WHEN pg_relation_size(relid) = 0 THEN 0 END AS n_rows,
               pg_total_relation_size(relid) AS size_bytes
        FROM pg_stat_user_tables s JOIN pg_catalog.pg_class c ON c.oid = relid
        WHERE \(postgresScope(scope))
        """
    }

    private static func postgresIndexesSQL(_ scope: SchemaScope) -> String {
        """
        SELECT schemaname, relname, indexrelname, COALESCE(idx_scan, 0) AS idx_scan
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
