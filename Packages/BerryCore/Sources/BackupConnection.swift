import BerryDriverKit
import Foundation

/// Which moment the tables of a backup are from.
public struct BackupReading: Sendable, Equatable {
    /// Why the tables are read one after another.
    public enum OneByOne: Sendable, Equatable {
        /// The SQL Server database does not allow snapshot isolation.
        case snapshotIsolationOff
        /// SQL Server refuses to read these in a snapshot.
        case memoryOptimizedTables
        /// The server ends a transaction that is not used for a short time.
        case shortTransactions
        /// The server refused the snapshot, with this answer.
        case refused(String)
        /// The connection of the editor is read from.
        case openConnection
    }

    /// Nil when all tables are from the same moment.
    public var oneByOne: OneByOne?
    /// Tables whose storage engine has no transactions. Each is read as it is
    /// when its turn comes.
    public var withoutTransactions: [String] = []
    /// Other programs cannot write to the database file until the backup ends.
    public var blocksWriters = false
    /// Other programs cannot empty, change or drop a table of the backup until
    /// it ends.
    public var holdsTables = false

    public init(
        oneByOne: OneByOne? = nil, withoutTransactions: [String] = [], blocksWriters: Bool = false, holdsTables: Bool = false
    ) {
        self.oneByOne = oneByOne
        self.withoutTransactions = withoutTransactions
        self.blocksWriters = blocksWriters
        self.holdsTables = holdsTables
    }

    var consistency: BackupFileHeader.Consistency { oneByOne == nil ? .snapshot : .none }
}

/// Why a backup did not start on a connection of its own. Nothing was
/// written.
public enum BackupConnectionError: Error, Sendable {
    /// The second connection could not be opened.
    case refused(any Error)
    /// The database is in memory or temporary, so only the connection that
    /// made it can see it.
    case privateDatabase
    /// All tables from the same moment were promised, which the server no
    /// longer gives, for this reason.
    case changed(BackupReading)
    /// Another session holds a lock on a table, as while it changes it.
    case tableLocked
}

/// A second connection to the database of a session, for one backup. Its
/// transaction shows every table as it was when the backup started, so the
/// one of the user is neither used nor ended.
///
/// Everything is read on this one connection. PostgreSQL would need an
/// exported snapshot only to share it with others
/// (https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-SNAPSHOT-SYNCHRONIZATION).
struct BackupConnection: Sendable {
    let session: Session
    private(set) var reading: BackupReading

    /// `objects` are what the backup reads, nil for the whole database, and
    /// `locksTables` is off where nothing is read. `lockWait` is how long it
    /// waits for a table that another session has locked.
    static func open(
        for user: Session, objects: [SchemaObject]? = nil, locksTables: Bool = true, lockWait: String = "30s",
        driverType: @Sendable (DriverID) -> (any DatabaseDriver.Type)? = DriverRegistry.driverType,
        ownSessions: OwnServerSessions = .shared
    ) async throws -> BackupConnection {
        var config = user.effectiveConfig
        // In read-only mode the driver sends a query right after BEGIN, which
        // would take the snapshot before the tables are locked. The
        // transaction of the backup is read-only by itself.
        if config.driver == .postgres { config.isReadOnly = false }
        if config.driver == .sqlite, PlanRouter.isPrivateDatabase(config.filePath) { throw BackupConnectionError.privateDatabase }
        guard let driver = driverType(config.driver) else {
            throw DriverError.unsupported("Driver \(config.driver.rawValue) is not registered")
        }
        let id = UUID()
        let connection: any DriverConnection
        do {
            connection = try await OwnConnection.open(
                config, named: OwnSessionRole.backup.applicationName, role: .backup, sessionID: user.id,
                profileID: user.profileID, driver: driver, ownSessions: ownSessions
            )
        } catch {
            throw BackupConnectionError.refused(error)
        }
        // Without the tunnel, which belongs to the user's session.
        let own = Session(
            id: id, profileID: user.profileID, protection: user.protection, config: user.config, connection: connection,
            capabilities: user.capabilities, dialect: user.dialect, driverDisplayName: user.driverDisplayName, tunnel: nil,
            recordHistory: false
        )
        let database = user.requiredDatabase ?? (user.connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase
        do {
            if let database, let switching = connection as? any DatabaseSwitching {
                let current = try await switching.currentDatabase()
                let isThere = if let current { await switching.isSameDatabase(current, database) } else { false }
                if !isThere { try await connection.setDatabase(database) }
            }
            try Task.checkCancellation()
            let reading = try await startReading(
                of: objects?.filter { $0.kind == .table }, on: connection, driver: config.driver,
                lockWait: locksTables ? lockWait : nil
            )
            return BackupConnection(session: own.requiring(database: database), reading: reading)
        } catch {
            end(own)
            throw error
        }
    }

    /// Ends the transaction and closes the connection. It waits for the
    /// statement still running, since MySQLNIO asserts when a connection
    /// closes under one (see `ReadOnlyConnections`), and runs in a task of
    /// its own, as a cancelled one sends nothing.
    @discardableResult
    static func end(_ session: Session) -> Task<Void, Never> {
        Task {
            if let rollback = session.dialect.transactions.rollback { _ = try? await rows(rollback, on: session.connection) }
            session.gate.close()
            await session.connection.close()
            SessionStateTracker.shared.forget(sessionID: session.id)
        }
    }

    // MARK: - The snapshot of each engine

    /// Sets up a transaction in which every read sees one moment, where the
    /// engine and the settings of the server give one.
    private static func startReading(
        of tables: [SchemaObject]?, on connection: any DriverConnection, driver: DriverID, lockWait: String?
    ) async throws -> BackupReading {
        var reading = BackupReading()
        let begin: [String]
        switch driver {
        case .postgres:
            // https://www.postgresql.org/docs/current/transaction-iso.html#XACT-REPEATABLE-READ
            // The first query takes the snapshot. It also lifts the time
            // limits of this transaction alone, as pg_dump does for its
            // session; a name the server does not know has no row.
            //
            // Before that the tables are locked, as pg_dump locks them: one
            // that is emptied or rewritten later looks empty to the snapshot
            // (https://www.postgresql.org/docs/current/mvcc-caveats.html).
            // The lock lets others read and write.
            reading.holdsTables = true
            let locked = lockWait == nil ? [] : try await readableTables(on: connection, among: tables)
            var statements = ["BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY"]
            if let lockWait, !locked.isEmpty {
                statements.append("SET LOCAL lock_timeout = '\(lockWait)'")
                statements.append("LOCK TABLE \(locked.joined(separator: ", ")) IN ACCESS SHARE MODE")
            }
            statements.append("""
                SELECT pg_catalog.set_config(name, '0', true) FROM pg_catalog.pg_settings
                WHERE name IN ('statement_timeout', 'lock_timeout', 'idle_in_transaction_session_timeout', 'transaction_timeout')
                """)
            begin = statements
        case .mysql:
            // The snapshot needs this isolation level, or the server passes
            // over it with a warning
            // (https://dev.mysql.com/doc/refman/8.4/en/commit.html).
            begin = ["SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ", "START TRANSACTION WITH CONSISTENT SNAPSHOT"]
            // The server converts a TIMESTAMP to the time zone of the session,
            // and the file has it in UTC, as one of mysqldump does
            // (https://dev.mysql.com/doc/refman/8.4/en/mysqldump.html#option_mysqldump_tz-utc).
            // Where this is refused the dump converts each value itself.
            _ = try? await rows("SET SESSION time_zone = '+00:00'", on: connection)
            reading.withoutTransactions = try await rows(
                """
                SELECT t.TABLE_NAME FROM information_schema.TABLES t LEFT JOIN information_schema.ENGINES e ON e.ENGINE = t.ENGINE
                WHERE t.TABLE_SCHEMA = DATABASE() AND t.TABLE_TYPE NOT IN ('VIEW', 'SYSTEM VIEW', 'SEQUENCE')
                  AND t.ENGINE IS NOT NULL AND COALESCE(e.TRANSACTIONS, 'NO') <> 'YES'
                ORDER BY t.TABLE_NAME
                """, on: connection
            ).compactMap { $0.text(0) }
        case .sqlite:
            // A read transaction starts with the first read. It keeps others
            // from writing unless the file has a write-ahead log
            // (https://www.sqlite.org/isolation.html, https://www.sqlite.org/wal.html#concurrency).
            begin = ["BEGIN", "SELECT count(*) FROM sqlite_master"]
            reading.blocksWriters = try await rows("PRAGMA journal_mode", on: connection).first?.text(0)?.lowercased() != "wal"
        case .sqlserver:
            // https://learn.microsoft.com/en-us/sql/t-sql/statements/set-transaction-isolation-level-transact-sql
            // 1 is on; 2 and 3 are on the way to the other setting.
            let state = try await rows(
                "SELECT CONVERT(int, snapshot_isolation_state) FROM sys.databases WHERE database_id = DB_ID()", on: connection
            )
            guard state.first?.integer(0) == 1 else { return BackupReading(oneByOne: .snapshotIsolationOff) }
            // https://learn.microsoft.com/en-us/sql/relational-databases/in-memory-oltp/transactions-with-memory-optimized-tables
            // Asked for as text, since the column is not there before SQL
            // Server 2014, where the question then fails.
            let inMemory = try? await rows("SELECT TOP 1 1 FROM sys.tables WHERE is_memory_optimized = 1", on: connection)
            guard inMemory?.isEmpty ?? true else { return BackupReading(oneByOne: .memoryOptimizedTables) }
            // The moment is that of the first read of a table's rows. A read
            // of the catalog or of a temporary table does not count (tried on
            // SQL Server 2022), so this reads a row of a table the user may
            // read. EXEC does nothing when there is none.
            begin = ["SET TRANSACTION ISOLATION LEVEL SNAPSHOT", "BEGIN TRANSACTION", """
                DECLARE @read nvarchar(max) = (
                  SELECT TOP 1 N'SELECT TOP 1 1 FROM ' + t.name
                  FROM (SELECT QUOTENAME(SCHEMA_NAME(schema_id)) + N'.' + QUOTENAME(name) AS name FROM sys.tables) t
                  WHERE HAS_PERMS_BY_NAME(t.name, 'OBJECT', 'SELECT') = 1);
                EXEC (@read)
                """]
        // The server closes a stream, and the transaction in it, after a short
        // time without a request
        // (https://github.com/tursodatabase/libsql/blob/main/docs/HRANA_3_SPEC.md),
        // which writing the rows of a large table takes.
        case .libsql: return BackupReading(oneByOne: .shortTransactions)
        case .redis, .dynamodb, .mongodb, .qdrant, .elasticsearch:
            return BackupReading(oneByOne: .openConnection)
        }
        do {
            for sql in begin { _ = try await rows(sql, on: connection) }
        } catch let error as DriverError {
            // A pooler that hands out the server for one statement at a time
            // refuses a transaction. A SQLite file that is locked refuses
            // every read, so there it is an error.
            guard case .queryFailed(let message, _, let fields) = error, driver != .sqlite else { throw error }
            try Task.checkCancellation()
            if fields?.isStop == true { throw BackupConnectionError.tableLocked }
            _ = try? await rows("ROLLBACK", on: connection)
            return BackupReading(oneByOne: .refused(message))
        }
        return reading
    }

    /// The tables of a PostgreSQL database that this user may read, as a
    /// statement names them; those of `tables` only where it is not nil.
    private static func readableTables(
        on connection: any DriverConnection, among tables: [SchemaObject]?
    ) async throws -> [String] {
        let found = try await rows(
            """
            SELECT n.nspname::text, c.relname::text, pg_catalog.format('%I.%I', n.nspname, c.relname)
            FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r', 'p') AND n.nspname <> 'information_schema' AND n.nspname !~ '^pg_'
              AND pg_catalog.has_schema_privilege(n.oid, 'USAGE') AND pg_catalog.has_table_privilege(c.oid, 'SELECT')
            ORDER BY c.oid
            """, on: connection
        )
        let wanted = tables.map { Set($0.map { [$0.database ?? "public", $0.name] }) }
        return found.compactMap { row in
            guard let schema = row.text(0), let name = row.text(1), wanted?.contains([schema, name]) != false else { return nil }
            return row.text(2)
        }
    }

    private static func rows(_ sql: String, on connection: any DriverConnection) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
