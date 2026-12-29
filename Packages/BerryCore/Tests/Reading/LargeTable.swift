import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import SQLite3
import Synchronization

@testable import BerryCore
@testable import BerryDriverSQLite

/// A table of many million rows on one server or in one file, which the
/// server fills by itself. Its measurements are in `LargeTableTests`.
struct LargeTable: Sendable {
    /// From `BERRYDB_LARGE_TABLES`. Nil when it is not set, and then nothing
    /// is measured. A number below a million, such as 1, asks for the usual
    /// size: on a smaller table a statement ends before it is seen.
    static let wantedRows: Int64? = ProcessInfo.processInfo.environment["BERRYDB_LARGE_TABLES"].map { text in
        guard let rows = Int64(text), rows >= 1_000_000 else { return 20_000_000 }
        return min(rows, 1_000_000_000)
    }

    static let name = "berry_large_table"
    static let sideName = "berry_large_side"
    /// Left free on the disk of this Mac after the table is made.
    private static let spaceToLeave: Int64 = 15_000_000_000
    /// With its index and what the server logs while it is filled.
    private static let bytesPerRow: Int64 = 200
    private static let mostRowsInMemory: Int64 = 30_000_000

    let target: ReadingTarget
    let isMariaDB: Bool
    let rowCount: Int64
    /// The session whose reader is measured.
    let user: Session
    /// Another session, which looks on and writes.
    let observer: Session
    let table: TableRef

    var driver: DriverID { target.stop.driver }
    var quotedTable: String { user.dialect.qualifiedName(of: table) }
    var quotedSide: String { user.dialect.qualifiedName(of: TableRef(database: table.database, name: Self.sideName)) }

    // MARK: The table

    /// Makes the table, runs `body`, and drops the table whatever is thrown.
    /// The names are fixed, so that a run that was killed is cleaned up by the
    /// next one. No limit in time is set on the test itself: it would cancel
    /// the task that drops the table.
    static func run(_ target: ReadingTarget, rows: Int64, _ body: (LargeTable, _ filledIn: Duration) async throws -> Void) async throws {
        for driver in [SQLiteDriver.self, PostgresDriver.self, MySQLDriver.self, SQLServerDriver.self] as [any DatabaseDriver.Type] {
            DriverRegistry.register(driver)
        }
        let free = try freeSpace(), needed = rows * bytesPerRow + spaceToLeave
        guard free >= needed else {
            let (has, wants) = (free / 1_000_000_000, needed / 1_000_000_000)
            throw ConformanceFailure("Not measured: \(has) GB are free on this Mac, and \(wants) GB are needed.")
        }
        guard let server = target.stop.server else { return try await onFile(target, rows: rows, body) }
        // The containers of the others keep their data in memory.
        guard target.stop.driver == .sqlserver || rows <= mostRowsInMemory else {
            throw ConformanceFailure("Not measured: at most \(mostRowsInMemory) rows fit in the memory of the container.")
        }

        let schema: String? = switch target.stop.driver {
        case .postgres: "public"
        case .sqlserver: "dbo"
        default: server.database
        }
        let dialect = target.stop.driver.testDialect
        let drops = [name, sideName].map { "DROP TABLE IF EXISTS \(dialect.qualifiedName(of: TableRef(database: schema, name: $0)))" }
        try await AlterationFixture.run(
            AlterationFixture.config(target.stop.driver, server), setup: drops, cleanup: drops
        ) { fixture in
            try await make(target, TableRef(database: schema, name: name), rows: rows, on: fixture, body)
        }
    }

    private static func onFile(
        _ target: ReadingTarget, rows: Int64, _ body: (LargeTable, _ filledIn: Duration) async throws -> Void
    ) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).sqlite").path
        func remove() {
            for end in ["", "-journal", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + end) }
        }
        remove()
        defer { remove() }
        FileManager.default.createFile(atPath: path, contents: nil)
        try await AlterationFixture.run(.sqlite(path: path), setup: [], cleanup: []) { fixture in
            try await make(target, TableRef(name: name), rows: rows, on: fixture, body)
        }
    }

    private static func make(
        _ target: ReadingTarget, _ table: TableRef, rows: Int64, on fixture: AlterationFixture,
        _ body: (LargeTable, _ filledIn: Duration) async throws -> Void
    ) async throws {
        let user = fixture.session, clock = ContinuousClock()
        var isMariaDB = false
        if target.stop.driver == .mysql {
            isMariaDB = MySQLVersion(try await ServerVersion.read(on: user.connection, driver: .mysql)).isMariaDB
        }
        let manager = ConnectionManager()
        let observer = try await manager.open(user.config)
        let large = LargeTable(
            target: target, isMariaDB: isMariaDB, rowCount: rows, user: user, observer: observer, table: table
        )
        var failure: (any Error)?
        do {
            let took = try await clock.measure {
                do {
                    for sql in large.statementsThatMakeIt { try await fixture.rows(sql) }
                } catch {
                    throw ConformanceFailure("Not measured: the server did not make the table of \(rows) rows. \(error)")
                }
            }
            try await body(large, took)
        } catch {
            failure = error
        }
        await manager.closeAll()
        if let failure { throw failure }
    }

    static func freeSpace() throws -> Int64 {
        let values = try FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Int64(values.volumeAvailableCapacity ?? 0)
    }

    private var statementsThatMakeIt: [String] {
        let key = driver == .sqlite ? "INTEGER" : "BIGINT NOT NULL"
        let tables = [
            "CREATE TABLE \(quotedTable) (id \(key) PRIMARY KEY, rare INT, amount BIGINT NOT NULL, note VARCHAR(60) NOT NULL)",
            "CREATE TABLE \(quotedSide) (id \(key) PRIMARY KEY, amount BIGINT NOT NULL)",
            "INSERT INTO \(quotedSide) (id, amount) VALUES (1, 0)",
        ]
        return tables + fill + statistics
    }

    /// The columns of the row `id`. About one row in a thousand has a value in
    /// `rare`, at places that no sample with even steps between its keys
    /// meets more often than others.
    private func columns(of id: String) -> String {
        let note = switch driver {
        case .mysql, .sqlserver: "CONCAT('row ', \(id), ' of a large table')"
        default: "'row ' || \(id) || ' of a large table'"
        }
        return "\(id), CASE WHEN (\(id) * 7919) % 1000003 < 1000 THEN 1 END, \(id) % 1000, \(note)"
    }

    /// One statement in the server fills the table, in the order of its key.
    private var fill: [String] {
        let into = "INSERT INTO \(quotedTable)", names = "(id, rare, amount, note)"
        switch driver {
        case .postgres:
            return ["\(into) \(names) SELECT \(columns(of: "g")) FROM generate_series(1::bigint, \(rowCount)::bigint) AS g"]
        case .sqlserver:
            // From SQL Server 2022 on
            // (https://learn.microsoft.com/en-us/sql/t-sql/functions/generate-series-transact-sql).
            return ["""
                \(into) WITH (TABLOCK) \(names) SELECT \(columns(of: "g.value"))
                FROM GENERATE_SERIES(CAST(1 AS BIGINT), CAST(\(rowCount) AS BIGINT)) AS g
                """]
        case .mysql:
            // A recursion ends after 1,000 steps
            // (https://dev.mysql.com/doc/refman/8.4/en/with.html), so the
            // numbers come from three lists of 1,000. A join through a buffer
            // would mix their order: MySQL 8.4 turns it off by
            // `block_nested_loop`
            // (https://dev.mysql.com/doc/refman/8.4/en/switchable-optimizations.html),
            // MariaDB by the level of its join buffers.
            let inOrder = isMariaDB ? "SET SESSION join_cache_level = 0" : "SET SESSION optimizer_switch = 'block_nested_loop=off'"
            let id = "(a.n * 1000000 + b.n * 1000 + c.n + 1)"
            return ["SET SESSION sql_log_bin = 0", inOrder, """
                \(into) \(names) WITH RECURSIVE d AS (SELECT 0 AS n UNION ALL SELECT n + 1 FROM d WHERE n < 999)
                SELECT \(columns(of: id)) FROM d AS a STRAIGHT_JOIN d AS b STRAIGHT_JOIN d AS c
                WHERE a.n * 1000000 < \(rowCount) AND \(id) <= \(rowCount)
                """]
        default:
            return ["""
                WITH RECURSIVE d(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM d WHERE n < \(rowCount))
                \(into) \(names) SELECT \(columns(of: "n")) FROM d
                """]
        }
    }

    private var statistics: [String] {
        switch driver {
        case .postgres: ["VACUUM (ANALYZE) \(quotedTable)"]
        case .mysql: ["ANALYZE TABLE \(quotedTable)"]
        case .sqlserver: ["UPDATE STATISTICS \(quotedTable)"]
        default: []
        }
    }

    // MARK: What the server says

    /// The whole numbers in the first row that `sql` answers with.
    func integers(_ sql: String, on session: Session) async throws -> [Int64] {
        let answer = try await BerryDriverTestKit.rows(sql, on: session.connection).first ?? []
        return try answer.indices.map { index in
            guard let number = answer.integer(index) else {
                throw ConformanceFailure("The server answered \(answer) to: \(sql)")
            }
            return number
        }
    }

    /// What the server's own record says was read of the table so far. Nil
    /// where the engine does not count that.
    struct Reads: Sendable {
        var rows: Int64?
        var pages: Int64?

        func since(_ before: Reads) -> Reads {
            func difference(_ now: Int64?, _ then: Int64?) -> Int64? { now.flatMap { now in then.map { now - $0 } } }
            return Reads(rows: difference(rows, before.rows), pages: difference(pages, before.pages))
        }

        var text: String {
            [rows.map { "\($0) rows" }, pages.map { "\($0) pages" }].compactMap { $0 }.joined(separator: ", ")
        }

        /// Something was not counted, or the server has begun to count anew.
        var isUnusable: Bool { (rows == nil && pages == nil) || (rows ?? 0) < 0 || (pages ?? 0) < 0 }
    }

    /// Asked for once the sessions are idle.
    func reads() async throws -> Reads {
        // A session of PostgreSQL hands on what it counted when it becomes
        // idle, at most once a second
        // (https://www.postgresql.org/docs/current/monitoring-stats.html), and
        // the rest some seconds later. The scan of the whole table shows that
        // this is long enough.
        try await Task.sleep(for: driver == .postgres ? .seconds(12) : .seconds(1))
        func first(_ sql: String) async throws -> Int64? { try await integers(sql, on: observer).first }
        switch driver {
        case .postgres:
            return Reads(rows: try await first("""
                SELECT (seq_tup_read + COALESCE(idx_tup_fetch, 0))::bigint FROM pg_stat_user_tables
                WHERE schemaname = 'public' AND relname = '\(Self.name)'
                """))
        case .mysql where isMariaDB:
            // Rows of the table that any session read, counted while
            // `userstat` is on
            // (https://mariadb.com/kb/en/information-schema-table_statistics-table/).
            return Reads(rows: try await first("""
                SELECT CAST(COALESCE(SUM(ROWS_READ), 0) AS SIGNED) FROM information_schema.TABLE_STATISTICS
                WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = '\(Self.name)'
                """))
        case .mysql:
            // The first counts fetches by table
            // (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-table-wait-summary-tables.html).
            // InnoDB can count the rows of a table without a fetch, which only
            // the pages show. Those are of the whole server.
            return Reads(rows: try await first("""
                SELECT CAST(COALESCE(SUM(COUNT_FETCH), 0) AS SIGNED) FROM performance_schema.table_io_waits_summary_by_table
                WHERE OBJECT_SCHEMA = DATABASE() AND OBJECT_NAME = '\(Self.name)'
                """), pages: try await first("""
                SELECT CAST(VARIABLE_VALUE AS SIGNED) FROM performance_schema.global_status
                WHERE VARIABLE_NAME = 'Innodb_buffer_pool_read_requests'
                """))
        case .sqlserver:
            // Of all statements that name the table, by any session.
            return Reads(pages: try await first("""
                SELECT COALESCE(SUM(s.total_logical_reads), 0) FROM sys.dm_exec_query_stats AS s
                CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) AS t
                WHERE t.text LIKE '%\(Self.name)%' AND t.text NOT LIKE '%dm_exec_query_stats%'
                """))
        default:
            return Reads(pages: try pagesOfFile())
        }
    }

    /// The pages that the session's connection has asked its cache for,
    /// whether they were there or came from the file
    /// (https://www.sqlite.org/c3ref/c_dbstatus_options.html).
    private func pagesOfFile() throws -> Int64 {
        guard let connection = user.connection as? SQLiteConnection else {
            throw ConformanceFailure("The session has no SQLite connection to ask for its counters.")
        }
        return try [SQLITE_DBSTATUS_CACHE_HIT, SQLITE_DBSTATUS_CACHE_MISS].reduce(0) { sum, counter in
            var now: Int32 = 0, highest: Int32 = 0
            guard sqlite3_db_status(connection.handle.db, counter, &now, &highest, 0) == SQLITE_OK else {
                throw ConformanceFailure("SQLite did not give the counters of its cache.")
            }
            return sum + Int64(now)
        }
    }

    /// Whether a statement of the reader runs, as another session sees it.
    /// SQLite has no list of statements. There a transaction that wants the
    /// file for itself is refused while somebody reads, unless the file has a
    /// write-ahead log (https://www.sqlite.org/lockingv3.html).
    func isRead() async throws -> Bool {
        guard driver == .sqlite else {
            return try await target.sessions(running: Self.name, askedOn: observer) != [[.int(0)]]
        }
        try await BerryDriverTestKit.rows("PRAGMA busy_timeout = 0", on: observer.connection)
        var isRead = false
        do {
            try await BerryDriverTestKit.rows("BEGIN EXCLUSIVE", on: observer.connection)
            try await BerryDriverTestKit.rows("COMMIT", on: observer.connection)
        } catch DriverError.queryFailed(_, SQLITE_BUSY, _) {
            isRead = true
        }
        // The driver's own.
        try await BerryDriverTestKit.rows("PRAGMA busy_timeout = 3000", on: observer.connection)
        return isRead
    }

    /// Runs `body` while MariaDB counts the rows that are read.
    func whileCounted<Value: Sendable>(_ body: () async throws -> Value) async throws -> Value {
        guard isMariaDB, let before = try await integers("SELECT @@GLOBAL.userstat", on: observer).first else { return try await body() }
        // Can be set while the server runs
        // (https://mariadb.com/docs/server/ha-and-performance/optimization-and-tuning/query-optimizations/statistics-for-optimizing-queries/user-statistics).
        try await BerryDriverTestKit.rows("SET GLOBAL userstat = 1", on: observer.connection)
        let result: Result<Value, any Error>
        do { result = .success(try await body()) } catch { result = .failure(error) }
        try await BerryDriverTestKit.rows("SET GLOBAL userstat = \(before)", on: observer.connection)
        return try result.get()
    }
}

/// One line of the table that a run prints.
struct LargeTableNote: Sendable {
    enum Verdict: String, Sendable {
        case passed = "ok"
        case failed = "FAIL"
        /// The server or the machine kept it from being measured, which says
        /// nothing of the app and is no pass either.
        case notMeasured = "NOT MEASURED"
        /// A number to know, without a limit.
        case noted
        case doesNotApply = "does not apply"
    }

    let what: String
    let measured: String
    var allowed = "-"
    let verdict: Verdict

    static let head = ["server", "what", "measured", "allowed", "result"]

    func cells(on server: String) -> [String] { [server, what, measured, allowed, verdict.rawValue] }

    /// Printed at once, so that a run that is killed leaves what it has. Only
    /// ASCII, since the output of `swift test` can lose text that is cut
    /// within a character, and with a prefix to find it by.
    static func print(_ cells: [String]) {
        let texts = cells.map { cell in
            String(cell.unicodeScalars.map { scalar -> Character in
                scalar.isASCII && scalar.value >= 32 && scalar != "|" ? Character(scalar) : " "
            })
        }
        Swift.print("LARGE | \(texts.joined(separator: " | ")) |")
    }
}

/// Set once, by one task for another.
final class LargeTableFlag: Sendable {
    private let state = Mutex(false)
    var isSet: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}

/// How long the statements of another session took.
struct LargeTableDelays: Sendable {
    var writes: [Duration] = []
    /// Of a table that nobody else reads.
    var sideWrites: [Duration] = []
    var reads: [Duration] = []
    var errors: [String] = []
    /// By how much a short sleep of this process was exceeded at most. A long
    /// one means that the Mac stood still, and not the server.
    var longestPause: Duration = .zero

    static func median(_ times: [Duration]) -> Duration { times.isEmpty ? .zero : times.sorted()[times.count / 2] }

    static func + (one: Self, other: Self) -> Self {
        LargeTableDelays(
            writes: one.writes + other.writes, sideWrites: one.sideWrites + other.sideWrites, reads: one.reads + other.reads,
            errors: one.errors + other.errors, longestPause: max(one.longestPause, other.longestPause)
        )
    }
}

extension LargeTable {
    /// About a hundred rounds a second of a write and a read by the key, all
    /// over the table, and a write to the side table, until `isOver`.
    func load(until isOver: @escaping @Sendable () -> Bool) async -> LargeTableDelays {
        let clock = ContinuousClock()
        async let longestPause = Self.longestPause(until: isOver)
        var delays = LargeTableDelays()
        func time(_ sql: String) async -> Duration {
            let start = clock.now
            do {
                try await BerryDriverTestKit.rows(sql, on: observer.connection)
            } catch {
                delays.errors.append("\(error)")
            }
            return clock.now - start
        }
        var round: Int64 = 0
        while !isOver() {
            round += 1
            let id = (round * 7_368_787) % rowCount + 1
            let write = await time("UPDATE \(quotedTable) SET amount = amount + 1 WHERE id = \(id)")
            let sideWrite = await time("UPDATE \(quotedSide) SET amount = amount + 1 WHERE id = 1")
            let read = await time("SELECT note FROM \(quotedTable) WHERE id = \(id)")
            delays.writes.append(write)
            delays.sideWrites.append(sideWrite)
            delays.reads.append(read)
            try? await Task.sleep(for: .milliseconds(10))
        }
        delays.longestPause = await longestPause
        return delays
    }

    func load(for time: Duration) async -> LargeTableDelays {
        let clock = ContinuousClock(), end = clock.now + time
        return await load { clock.now >= end }
    }

    private static func longestPause(until isOver: @Sendable () -> Bool) async -> Duration {
        let clock = ContinuousClock(), nap = Duration.milliseconds(50)
        var longest = Duration.zero
        while !isOver() {
            let start = clock.now
            try? await Task.sleep(for: nap)
            longest = max(longest, clock.now - start - nap)
        }
        return longest
    }
}
