import BerryDriverKit
import Foundation

/// What a server says about the tables of a schema change before it runs. A
/// value it did not give, or did not give in time, is nil.
public struct SchemaFacts: Sendable, Equatable {
    public struct Table: Sendable, Equatable {
        public var rows: Int64?
        /// Counted. Otherwise `rows` is the estimate the server plans with.
        public var isCounted = false
        /// With its indexes.
        public var bytes: Int64?
        /// The storage engine on MySQL and MariaDB, the journal mode of the
        /// file on SQLite: what decides who waits for a change.
        public var storage: String?
        public var use: Use?

        public init(rows: Int64? = nil, isCounted: Bool = false, bytes: Int64? = nil, storage: String? = nil, use: Use? = nil) {
            self.rows = rows
            self.isCounted = isCounted
            self.bytes = bytes
            self.storage = storage
            self.use = use
        }
    }

    /// The other sessions whose open transaction holds a table. A change of
    /// the table waits for them, and whoever comes later waits behind it.
    public struct Use: Sendable, Equatable {
        public var sessions: Int
        /// How long the oldest of the transactions is open.
        public var oldest: Duration?

        public init(sessions: Int, oldest: Duration? = nil) {
            self.sessions = sessions
            self.oldest = oldest
        }
    }

    /// By the names the tables have now.
    public var tables: [TableRef: Table]
    public var replicas: Int?

    public init(tables: [TableRef: Table] = [:], replicas: Int? = nil) {
        self.tables = tables
        self.replicas = replicas
    }

    /// More tables than anybody edits by hand are not asked about.
    static let mostTables = 50
}

/// What looking for one row that is in the way found.
public enum RowCheckResult: Sendable, Hashable {
    case found
    case noneFound
    case notChecked(Reason)

    public enum Reason: Sendable, Hashable {
        /// The transaction of the user's own session can hold rows that
        /// another connection does not see, or keep it waiting.
        case openTransaction
        case noReadOnlyConnection
        /// Grouping that many rows takes longer than the check may.
        case tooManyRows
        case tookTooLong
        /// The column is not there before the change, or holds other values.
        case notYetThere
        /// In the words of the server or the driver.
        case failed(String)
    }
}

extension PlanRouter {
    /// How long one statement for a review may take.
    static let reviewTimeout: Duration = .seconds(5)
    /// Rows that are sorted to find two alike.
    static let mostGroupedRows: Int64 = 1_000_000

    /// Asks the server about tables on a connection for plans, so that the
    /// session's own is sent nothing.
    public func schemaFacts(of tables: [TableRef], on session: Session, server: SchemaServer) async -> SchemaFacts {
        let asked = Array(tables.prefix(SchemaFacts.mostTables))
        var facts = SchemaFacts()
        guard !asked.isEmpty else { return facts }
        let queries = SchemaFactQueries(tables: asked, session: session, engine: server.engine)
        for query in queries.sizes {
            guard let rows = await reviewRows(query, on: session) else { continue }
            for record in rows.records {
                guard let table = queries.table(of: record) else { continue }
                facts.tables[table, default: .init()].take(record, isCounted: server.engine == .sqlite)
            }
        }
        if await recordsUse(queries, on: session), let query = queries.use, let rows = await reviewRows(query, on: session) {
            // A table that nobody holds has no row.
            for table in asked { facts.tables[table, default: .init()].use = SchemaFacts.Use(sessions: 0) }
            for record in rows.records {
                guard let table = queries.table(of: record), let count = record.number("sessions") else { continue }
                let oldest = record.number("oldest").flatMap { Duration(serverSeconds: max(0, $0)) }
                // Left out, it would read as a table that nobody holds.
                facts.tables[table]?.use = SchemaFacts.Use(sessions: Int(wholePartOf: count) ?? .max, oldest: oldest)
            }
        }
        if let query = queries.replicas, let rows = await reviewRows(query, on: session) { facts.replicas = rows.rows.count }
        return facts
    }

    private func recordsUse(_ queries: SchemaFactQueries, on session: Session) async -> Bool {
        guard let query = queries.isUseRecorded else { return true }
        return await reviewRows(query, on: session)?.rows.isEmpty == false
    }

    /// Looks for one row that is in the way of a change. Reads only, on a
    /// connection the server keeps read-only, and returns no value of a row.
    /// - Parameter rows: how many the table has, as far as that is known.
    public func check(_ requirement: RowRequirement, rows: Int64?, on session: Session) async -> RowCheckResult {
        guard let queries = requirement.queries else { return .notChecked(.notYetThere) }
        guard ReadOnlyConnections.supports(session) else { return .notChecked(.noReadOnlyConnection) }
        guard !SessionStateTracker.shared.state(for: session.id).hasOpenTransaction else { return .notChecked(.openTransaction) }
        if case .unique = requirement.rule, let rows, rows > Self.mostGroupedRows { return .notChecked(.tooManyRows) }
        do {
            guard let answer = try await answer(queries.first, on: session) else { return .notChecked(.tookTooLong) }
            return answer.rows.isEmpty ? .noneFound : .found
        } catch let error as ReadOnlyConnectionUnavailable {
            return .notChecked(.failed(error.reason))
        } catch {
            return .notChecked(error.isCancellation ? .tookTooLong : .failed(error.localizedDescription))
        }
    }

    private func reviewRows(_ sql: String, on session: Session) async -> ActivityRows? {
        do {
            return try await answer(sql, on: session)
        } catch {
            return nil
        }
    }

    /// Nil when the server took longer than `reviewTimeout`. Opening the
    /// connection has a limit of its own.
    private func answer(_ sql: String, on session: Session) async throws -> ActivityRows? {
        let timeout = reviewTimeout
        guard ReadOnlyConnections.supports(session) else {
            let connections = plain
            return try await boundedResult(within: timeout) {
                try await connections.withLease(for: session) { try await Self.rows(of: $0.execute(sql)) }
            }
        }
        let lease = try await readOnly.lease(for: session)
        do {
            // SQLite has no limit of its own.
            let rows = try await boundedResult(within: timeout) {
                try await Self.rows(of: lease.connection.executeReadOnly(sql, timeout: timeout))
            }
            await lease.finish(failed: false)
            return rows
        } catch {
            await lease.finish(failed: !error.isCancellation)
            throw error
        }
    }

    private static func rows(of answer: AsyncThrowingStream<ResultEvent, any Error>) async throws -> ActivityRows {
        var columns: [String] = []
        var rows: [[BerryValue]] = []
        for try await event in answer {
            switch event {
            case .columns(let metas): columns = metas.map(\.name)
            case .rows(let batch): rows.append(contentsOf: batch)
            case .complete: break
            }
        }
        // The stream of a cancelled task ends without an error.
        try Task.checkCancellation()
        return ActivityRows(columns: columns, rows: rows)
    }
}

extension SchemaFacts.Table {
    fileprivate mutating func take(_ record: ActivityRecord, isCounted: Bool) {
        // SQLite answers in two rows.
        if let count = record.number("table_rows").flatMap({ Int64(wholePartOf: $0) }) {
            rows = count
            self.isCounted = isCounted
        }
        if let size = record.number("bytes").flatMap({ Int64(wholePartOf: $0) }) { bytes = size }
        if let name = record.text("storage") { storage = name }
    }
}

/// The statements that read `SchemaFacts`. Each answers a row for a table
/// with `table_schema` and `table_name`.
struct SchemaFactQueries {
    /// Rows, size and `SchemaFacts.Table.storage`.
    var sizes: [String] = []
    /// `sessions` that hold the table and the age of the `oldest`
    /// transaction in seconds.
    var use: String?
    /// Has a row when the server records what `use` reads.
    var isUseRecorded: String?
    /// A row for each replica.
    var replicas: String?
    private let tables: [String: TableRef]

    private static func key(_ schema: String?, _ name: String) -> String { TableRef(database: schema, name: name).spelledOut }

    init(tables: [TableRef], session: Session, engine: KeptPlan.Engine?) {
        self.tables = Dictionary(tables.map { (Self.key($0.database, $0.name), $0) }, uniquingKeysWith: { first, _ in first })
        let ownID = (session.connection as? any ServerSessionIdentifying)?.serverSessionID.flatMap { Int64($0.text) } ?? 0
        let dialect = session.dialect
        // Only a table whose schema is known is known for certain.
        let named = tables.compactMap { table in table.database.map { ($0, table.name) } }
        func condition(_ schema: String, _ name: String) -> String {
            let each = named.map { "(\(schema) = \(dialect.stringLiteral($0.0)) AND \(name) = \(dialect.stringLiteral($0.1)))" }
            return "(" + each.joined(separator: " OR ") + ")"
        }
        switch engine {
        case .sqlite:
            // Only the size of the whole file is known without reading it.
            // The mode comes first, since counting can take too long.
            sizes = tables.flatMap { table -> [String] in
                let schema = table.database.map { dialect.stringLiteral($0) } ?? "NULL"
                let name = "SELECT \(schema) AS table_schema, \(dialect.stringLiteral(table.name)) AS table_name"
                return [
                    "\(name), journal_mode AS storage FROM pragma_journal_mode",
                    "\(name), COUNT(*) AS table_rows FROM \(dialect.qualifiedName(of: table))",
                ]
            }
        case .postgres where !named.isEmpty: readPostgres(condition("n.nspname", "c.relname"), ownID: ownID)
        case .mysql where !named.isEmpty: readMySQL(condition, ownID: ownID)
        case .mariadb where !named.isEmpty:
            readMySQL(condition, ownID: ownID)
            replicas = "SHOW REPLICA HOSTS"
        case .sqlserver where !named.isEmpty:
            if let database = session.requiredDatabase ?? session.config.database {
                readSQLServer(condition("s.name", "t.name"), database: database, ownID: ownID, dialect: dialect)
            }
        default: break
        }
    }

    func table(of record: ActivityRecord) -> TableRef? {
        guard let name = record.text("table_name") else { return nil }
        return tables[Self.key(record.text("table_schema"), name)]
    }

    /// `reltuples` is -1 for a table that was never analyzed, 0 before
    /// version 14, and that of a partitioned table is not kept up to date
    /// (https://www.postgresql.org/docs/current/catalog-pg-class.html). A 0
    /// beside `relpages` is the estimate of an analyzed table. Every
    /// session may read `pg_locks`; the start of another role's transaction
    /// needs pg_read_all_stats. Sessions of the server itself, such as
    /// autovacuum, are left out.
    private mutating func readPostgres(_ condition: String, ownID: Int64) {
        sizes = ["""
            SELECT n.nspname::text AS table_schema, c.relname::text AS table_name, pg_total_relation_size(c.oid)::float8 AS bytes,
                   CASE WHEN c.relkind = 'r' AND (c.reltuples > 0 OR (c.reltuples = 0 AND c.relpages > 0) OR pg_relation_size(c.oid) = 0)
                        THEN GREATEST(c.reltuples, 0)::float8 END AS table_rows
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r', 'p') AND \(condition)
            """]
        use = """
            SELECT n.nspname::text AS table_schema, c.relname::text AS table_name, COUNT(DISTINCT l.pid)::float8 AS sessions,
                   MAX(EXTRACT(EPOCH FROM (now() - a.xact_start)))::float8 AS oldest
            FROM pg_locks l JOIN pg_class c ON c.oid = l.relation JOIN pg_namespace n ON n.oid = c.relnamespace
            JOIN pg_stat_activity a ON a.pid = l.pid
            WHERE l.locktype = 'relation' AND l.granted AND l.pid NOT IN (pg_backend_pid(), \(ownID))
              AND l.database = (SELECT oid FROM pg_database WHERE datname = current_database())
              AND COALESCE(a.backend_type, 'client backend') = 'client backend' AND \(condition)
            GROUP BY n.nspname, c.relname
            """
        replicas = "SELECT pid FROM pg_stat_replication"
    }

    /// The names come back under the names given here: MySQL 8 answers with
    /// the column's own in capitals. Without the instrument the table of
    /// locks is empty, whoever holds one
    /// (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-metadata-locks-table.html).
    /// It is on from MySQL 8.0 on, and MariaDB has the whole schema off.
    private mutating func readMySQL(_ condition: (String, String) -> String, ownID: Int64) {
        sizes = ["""
            SELECT TABLE_SCHEMA AS table_schema, TABLE_NAME AS table_name, TABLE_ROWS AS table_rows, DATA_LENGTH + INDEX_LENGTH AS bytes,
                   ENGINE AS storage
            FROM information_schema.TABLES WHERE TABLE_TYPE = 'BASE TABLE' AND \(condition("TABLE_SCHEMA", "TABLE_NAME"))
            """]
        isUseRecorded = """
            SELECT 1 FROM performance_schema.setup_instruments WHERE NAME = 'wait/lock/metadata/sql/mdl' AND ENABLED = 'YES'
            """
        use = """
            SELECT m.OBJECT_SCHEMA AS table_schema, m.OBJECT_NAME AS table_name, COUNT(DISTINCT m.OWNER_THREAD_ID) AS sessions, NULL AS oldest
            FROM performance_schema.metadata_locks m
            WHERE m.OBJECT_TYPE = 'TABLE' AND m.LOCK_STATUS = 'GRANTED' AND m.LOCK_DURATION = 'TRANSACTION'
              AND m.OWNER_THREAD_ID NOT IN (SELECT THREAD_ID FROM performance_schema.threads WHERE PROCESSLIST_ID IN (CONNECTION_ID(), \(ownID)))
              AND \(condition("m.OBJECT_SCHEMA", "m.OBJECT_NAME"))
            GROUP BY m.OBJECT_SCHEMA, m.OBJECT_NAME
            """
        replicas = "SHOW REPLICAS"
    }

    /// `sys.partitions` says itself that its rows are approximate
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-partitions-transact-sql).
    /// The locks of others need VIEW SERVER STATE, and the server refuses the
    /// statement without it.
    private mutating func readSQLServer(_ condition: String, database: String, ownID: Int64, dialect: any SQLDialect) {
        let sys = dialect.quoteIdentifier(database) + ".sys"
        sizes = ["""
            SELECT s.name AS table_schema, t.name AS table_name,
                   (SELECT SUM(p.rows) FROM \(sys).partitions p WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)) AS table_rows,
                   (SELECT SUM(a.total_pages) * 8192 FROM \(sys).partitions p JOIN \(sys).allocation_units a ON a.container_id = p.partition_id
                    WHERE p.object_id = t.object_id) AS bytes
            FROM \(sys).tables t JOIN \(sys).schemas s ON s.schema_id = t.schema_id WHERE \(condition)
            """]
        use = """
            SELECT s.name AS table_schema, t.name AS table_name, COUNT(DISTINCT l.request_session_id) AS sessions,
                   MAX(DATEDIFF(SECOND, x.transaction_begin_time, SYSDATETIME())) AS oldest
            FROM sys.dm_tran_locks l
            JOIN \(sys).tables t ON t.object_id = l.resource_associated_entity_id JOIN \(sys).schemas s ON s.schema_id = t.schema_id
            LEFT JOIN sys.dm_tran_active_transactions x ON x.transaction_id = l.request_owner_id AND l.request_owner_type = 'TRANSACTION'
            WHERE l.resource_type = 'OBJECT' AND l.request_status = 'GRANT' AND l.resource_database_id = DB_ID(\(dialect.stringLiteral(database)))
              AND l.request_session_id NOT IN (@@SPID, \(ownID)) AND \(condition)
            GROUP BY s.name, t.name
            """
    }
}
