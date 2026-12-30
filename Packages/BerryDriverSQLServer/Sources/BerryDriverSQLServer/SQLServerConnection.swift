import BerryDriverKit
import CFreeTDS
import Foundation
import os

/// The raw `DBPROCESS` pointer, wrapped so it can be stored on a `nonisolated
/// let` inside the actor below (`OpaquePointer` needs a `Sendable` wrapper to
/// cross the actor boundary at all — see `SQLServerRuntime.open`'s own doc
/// comment on why it returns this type instead of a raw pointer), and what a
/// stop needs to reach the statement that runs on it.
///
/// A DBPROCESS belongs to one thread at a time: `dbcancel` from a second one
/// would write to the socket and read the answer while the first does the
/// same (`tds_send_cancel` and `tds_process_cancel` in FreeTDS 1.6.6
/// `src/tds`). So whoever wants a statement to end only makes a request, and
/// the thread that runs the statement sends the attention itself: between two
/// rows or results, or from the interrupt handler, which DB-Library calls on
/// that thread once a second while the server sends nothing (`tds_select` in
/// `src/tds/net.c`). Either way DB-Library then reads up to the server's
/// answer to the attention before the call returns
/// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/dc28579f-49b1-4a78-9c5f-63fbda002d2e),
/// so nothing of it is left to reach the next statement.
final class SQLServerHandle: @unchecked Sendable {
    let dbproc: OpaquePointer
    private let lock = NSLock()
    private var running: SQLServerStop?
    /// Whether the interrupt handler has asked for the attention. Only the
    /// thread that runs the statement uses it.
    private var hasInterrupted = false

    init(dbproc: OpaquePointer) {
        self.dbproc = dbproc
        // Not retained: the connection holds the handle as long as it calls
        // DB-Library, and only such a call calls back.
        dbsetuserdata(dbproc, Unmanaged.passUnretained(self).toOpaque().assumingMemoryBound(to: UInt8.self))
        dbsetinterrupt(
            dbproc, { SQLServerHandle.of($0.map { OpaquePointer($0) })?.isInterruptDue == true ? 1 : 0 }, { _ in INT_CANCEL }
        )
    }

    private static func of(_ dbproc: OpaquePointer?) -> SQLServerHandle? {
        guard let dbproc, let data = dbgetuserdata(dbproc) else { return nil }
        return Unmanaged.fromOpaque(data).takeUnretainedValue()
    }

    /// From here to `end()`, a stop reaches this statement.
    func begin(_ stop: SQLServerStop) {
        hasInterrupted = false
        lock.withLock { running = stop }
    }

    func end() { lock.withLock { running = nil } }

    /// Asks the statement that runs now to end, from any thread.
    func askToStop() { lock.withLock { running }?.turn.cancel() }

    private var isInterruptDue: Bool { !hasInterrupted && lock.withLock { running }?.isDue == true }

    /// Whether the timeout DB-Library reports on `dbproc` is the interrupt
    /// handler's. True once for each statement: from then on the wait is for
    /// the answer to the attention.
    static func interrupts(_ dbproc: OpaquePointer?) -> Bool {
        guard let handle = of(dbproc), handle.isInterruptDue else { return false }
        handle.hasInterrupted = true
        return true
    }
}

/// Why one statement is to end before the server is done with it.
struct SQLServerStop: Sendable {
    /// Cancelled by the user, or because its reader has gone, or full.
    let turn: StatementTurn
    /// Whether it may end because its reader keeps no more rows.
    let endsWhenFull: Bool

    var isDue: Bool { turn.isCancelled || endsWhenFull && turn.isFull }
}

/// What the server said of a connection, readable from outside the actor
/// while it runs a command.
private final class SQLServerSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var spid: Int32?
    private var currentDatabase: String?

    /// The session id the server gave the connection.
    var id: Int32? {
        get { lock.withLock { spid } }
        set { lock.withLock { spid = newValue } }
    }

    var database: String? {
        get { lock.withLock { currentDatabase } }
        set { lock.withLock { currentDatabase = newValue } }
    }
}

public actor SQLServerConnection: TransactionStateReporting, TransactionLosingOnStop, ServerSessionIdentifying,
    DatabaseSwitching, AffectedRowCounting, PlanCapturing, CurrentDatabaseAnnouncing, ParameterBinding {
    public nonisolated let id = UUID()
    nonisolated let handle: SQLServerHandle
    /// DB-Library blocks the thread that sent a statement until the server
    /// answers. The cooperative pool that all tasks share has one thread per
    /// core, so the actor runs on a queue of its own.
    private nonisolated let queue = DispatchSerialQueue(label: "dev.berrydb.sqlserver.connection")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private nonisolated let sessionBox = SQLServerSessionBox()
    /// What the server can do, read once at the start:
    /// `SQLServerVersionGate.featureVersion`. Nil when it was not read.
    nonisolated let version: Int64?
    private let config: ConnectionConfig
    private var isClosed = false

    /// One command at a time on the DBPROCESS. `run` suspends at
    /// `Task.yield()` between row batches, and the actor then admits other
    /// calls; DB-Library refuses a new command while rows of the current one
    /// are unread (`dbresults` in FreeTDS 1.6.5 `src/dblib/dblib.c` raises
    /// SYBERPND in that state). Every entry point takes the turn and checks
    /// `isClosed` and `isBroken` only once it holds it, because a `run` ahead
    /// in the queue may close the handle while the caller waits.
    private let turn = ConnectionTurn()

    /// Set by whichever of `run` and `close()` calls `dbclose`, so the handle
    /// is freed exactly once.
    private var isHandleReleased = false

    /// Set when no further command may be sent: the results of one could not
    /// be read to the end, and the DBPROCESS still expects them, or the
    /// session may still answer statements with plans instead of running them.
    private var isBroken = false

    /// The size the session is asked to send long values up to.
    private let textSize: SQLServerTextSize

    /// Set when the session may cut long values shorter than `textSize`:
    /// from the moment a batch that names TEXTSIZE is sent, whether it
    /// succeeds or not, until `askForWholeValues` has read the size back.
    private var mayCutValues = true

    /// Whether the session may have XACT_ABORT on. The server then rolls the
    /// open transaction back when a statement is stopped
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql),
    /// so a query whose reader has enough is read to its end instead. Read
    /// once at the start, and true for good once a batch names the option:
    /// reading it again would change the `@@ROWCOUNT` the user can ask for
    /// next.
    private var mayAbortTransaction: Bool

    /// Rows per batch: the low end of the 500–1000 rows per batch that
    /// `ResultEvent.rows` specifies.
    static let batchSize = 500

    /// A batch of rows with long values ends once it holds this many bytes,
    /// so that whoever reads the stream can write them out or let go of them
    /// before the next ones are in memory.
    static let batchByteLimit = 16 * 1024 * 1024

    public init(config: ConnectionConfig) async throws {
        try await self.init(config: config, textSize: .whole)
    }

    /// `textSize` is smaller than `.whole` only in a test of what happens to
    /// a value that reaches it, and `sessionSettings` are others only in a
    /// test of what a server says that refuses them.
    init(
        config: ConnectionConfig, textSize: SQLServerTextSize = .whole, sessionSettings: [String] = SQLServerConnection.sessionSettings
    ) async throws {
        let target = try SQLServerTarget(config)
        self.config = config
        self.textSize = textSize
        let handle = try await SQLServerRuntime.shared.open(
            target,
            username: config.username ?? "sa", password: config.password ?? "",
            appName: config.applicationName ?? "BerryDB"
        )
        self.handle = handle
        // The init itself runs on the queue only once every property is set.
        let start = try await queue.answer {
            try SQLServerConnection.setUp(handle, database: config.database, settings: sessionSettings, textSize: textSize)
        }
        version = start.version
        mayAbortTransaction = start.mayAbortTransaction
        mayCutValues = start.mayCutValues
        sessionBox.id = start.sessionID
        sessionBox.database = start.database
    }

    /// What is known of a session once it is set up.
    private struct SessionStart: Sendable {
        let version: Int64?
        let sessionID: Int32?
        let mayAbortTransaction: Bool
        let mayCutValues: Bool
        let database: String?
    }

    /// An init that throws never reaches `close()`, so every failure after
    /// login, a refused server version or a database that cannot be
    /// selected, frees the handle here. The error is built from the
    /// handle's messages before `dbclose` runs.
    private static func setUp(
        _ handle: SQLServerHandle, database: String?, settings: [String], textSize: SQLServerTextSize
    ) throws -> SessionStart {
        let dbproc = handle.dbproc
        do {
            let version = try checkServerVersion(dbproc)
            try turnOn(settings, dbproc)
            if let database, !database.isEmpty {
                try runCommand(dbproc, "USE \(SQLServerDialect().quoteIdentifier(database))")
            }
            let session = try readSession(dbproc)
            return SessionStart(
                version: version, sessionID: session.id, mayAbortTransaction: session.mayAbortTransaction,
                mayCutValues: try !askForWholeValues(dbproc, textSize),
                database: announcedDatabase(dbproc).flatMap { isWhole($0) ? $0 : nil }
            )
        } catch {
            SQLServerErrorBox.shared.forget(dbproc: dbproc)
            dbclose(dbproc)
            throw (error as? UnreadResults)?.reported ?? error
        }
    }

    /// What Microsoft's ODBC and OLE DB drivers sign in with
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-index-transact-sql#required-set-options-for-filtered-indexes,
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/set-ansi-defaults-transact-sql),
    /// and ARITHABORT as in SQL Server Management Studio
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-arithabort-transact-sql).
    /// DB-Library leaves them off. The server then stores NULL for a number
    /// that is too large and cuts a text that is too long, without an error
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-ansi-warnings-transact-sql),
    /// and refuses to change a table with a filtered index or an indexed view
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-statements-transact-sql).
    /// So a connection that cannot set them is not used. They are sent once:
    /// what the user sets afterwards stays. ANSI_DEFAULTS would turn
    /// IMPLICIT_TRANSACTIONS on as well.
    static let sessionSettings = [
        "ANSI_NULLS", "ANSI_NULL_DFLT_ON", "ANSI_PADDING", "ANSI_WARNINGS", "ARITHABORT", "CONCAT_NULL_YIELDS_NULL",
        "QUOTED_IDENTIFIER",
    ]

    private static func turnOn(_ settings: [String], _ dbproc: OpaquePointer) throws {
        let names = settings.joined(separator: ", ")
        do {
            try switchOption(dbproc, "SET \(names) ON")
        } catch DriverError.queryFailed(let reason, _, _) {
            throw DriverError.connectionFailed(
                "The server refused settings without which values can be lost unnoticed (\(names)). Its answer: \(reason)"
            )
        }
    }

    /// `@@SPID`, the `session_id` the server lists this connection under
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/spid-transact-sql),
    /// and whether XACT_ABORT is on, which a server can be configured to turn
    /// on for every session
    /// (https://learn.microsoft.com/en-us/sql/database-engine/configure-windows/configure-the-user-options-server-configuration-option).
    /// A read that fails without breaking the connection leaves the id
    /// unknown and the connection usable; unread results break it, as they
    /// do for the version probe.
    private static func readSession(_ dbproc: OpaquePointer) throws -> (id: Int32?, mayAbortTransaction: Bool) {
        do {
            let row = try queryAll(dbproc, "SELECT CAST(@@SPID AS int), @@OPTIONS & 16384").first
            guard let row, row.count == 2, case .int(let id) = row[0] else { return (nil, true) }
            return (Int32(exactly: id), row[1] != .int(0))
        } catch let unread as UnreadResults {
            throw unread
        } catch {
            log.notice("SQL Server session id not read: \(error.localizedDescription, privacy: .public)")
            return (nil, true)
        }
    }

    public nonisolated var serverSessionID: ServerSessionID? {
        sessionBox.id.map { ServerSessionID(Int64($0)) }
    }

 // MARK: - Execute

    public nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        stream(sql, in: nil)
    }

    public nonisolated func execute(_ sql: String, in database: String) -> AsyncThrowingStream<ResultEvent, Error> {
        stream(sql, in: database)
    }

    public nonisolated func execute(
        _ sql: String, binding: [TypedParameter], in database: String?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        stream(sql, binding: binding, in: database)
    }

    /// The count is read with `ROWCOUNT_BIG()` in the same batch, which gives
    /// the rows of the statement before it. The counts DB-Library reports are
    /// those the server announces, also for the statements of a trigger, and
    /// none at all under `SET NOCOUNT ON`, which `ROWCOUNT_BIG()` ignores
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-nocount-transact-sql).
    public nonisolated func executeCountingRows(
        _ sql: String, in database: String?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        stream(sql + "\n;SELECT ROWCOUNT_BIG() AS \(Self.countColumn)", in: database, readsCount: true)
    }

    private static let countColumn = "berrydb_affected_rows"

    private nonisolated func stream(
        _ sql: String, binding: [TypedParameter] = [], in database: String?, readsCount: Bool = false
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        // The thread that runs the statement asks its turn.
        StatementTurn.stream(stop: { _ in }) {
            await self.run(
                sql: sql, binding: binding, in: database, readsCount: readsCount, statement: $0, continuation: $1
            )
        }
    }

    /// Holds the turn until the DBPROCESS has no unread results, on success,
    /// on error and when the stream's consumer has gone away, so the next
    /// command never starts behind leftovers of this one.
    private func run(
        sql: String, binding: [TypedParameter], in database: String?, readsCount: Bool, statement: StatementTurn,
        continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async {
        await turn.take()
        defer { endTurn() }
        guard !isClosed, !isBroken else {
            continuation.finish(throwing: DriverError.notConnected)
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        let dbproc = handle.dbproc
        do {
            try restoreTextSize(dbproc)
            try Self.requireDatabase(database, dbproc)
        } catch {
            continuation.finish(throwing: reported(error))
            return
        }
        let stop = SQLServerStop(turn: statement, endsWhenFull: !mayAbortTransaction)
        handle.begin(stop)
        defer { handle.end() }
        defer { statement.end() }
        // Asked while it waited for its turn.
        guard statement.begin() else {
            continuation.finish(throwing: DriverError.cancelled)
            return
        }
        let startedIn = Self.announcedDatabase(dbproc)
        var cutsValues = mayCutValues
        if SQLServerTextSize.isNamed(in: sql) {
            cutsValues = cutsValues || textSize.isLowered(by: sql)
            mayCutValues = true
        }
        if sql.names("xact_abort") { mayAbortTransaction = true }

        SQLServerErrorBox.shared.clear(dbproc: dbproc)
        // `dbsqlok` returns FAIL when the batch's first statement fails, and
        // leaves the later statements' results pending when the server marks
        // more to come (FreeTDS 1.6.5 `src/dblib/dblib.c`), so a failed
        // `dbsqlexec` is drained too.
        let sent: RETCODE
        do {
            sent = try SQLServerCall.send(sql, binding: binding, on: dbproc)
        } catch {
            continuation.finish(throwing: error)
            return
        }
        var isStopped = sent != SUCCEED
        guard !isStopped || stop.isDue else {
            continuation.finish(throwing: reported(Self.failure(dbproc)))
            return
        }

        // Stays nil when no statement reported a count, as for DDL.
        var totalAffected: Int64?
        var resultCount = 0
        results: while !isStopped {
            let result = dbresults(dbproc)
            if result == NO_MORE_RESULTS {
                break
            }
            resultCount += 1
            // The first result says that a single statement is done. Another
            // one says that the batch went on, which a loop does without a
            // pause for the interrupt handler. The count is not such a one.
            if stop.isDue, result != SUCCEED || resultCount > 1 && !readsCount {
                isStopped = true
                break
            }
            guard result == SUCCEED else {
                continuation.finish(throwing: reported(Self.failure(dbproc)))
                return
            }

            let metas = Self.columns(dbproc)
            let columnCount = metas.count
            if columnCount > 0 {
                if cutsValues, Self.hasLongColumn(dbproc, count: columnCount) {
                    continuation.finish(throwing: reported(Self.abandon(dbproc, throwing: DriverError.valuesMayBeCut)))
                    return
                }
                let isCount = readsCount && metas.map(\.name) == [Self.countColumn]
                if !isCount { continuation.yield(.columns(metas)) }

                var batch: [[BerryValue]] = []
                batch.reserveCapacity(Self.batchSize)
                var batchBytes = 0
                rowLoop: while true {
                    let rc = dbnextrow(dbproc)
                    if stop.isDue, rc == Int32(FAIL) || rc == Int32(REG_ROW) && !isCount {
                        isStopped = true
                        break results
                    }
                    switch rc {
                    case Int32(REG_ROW):
                        do {
                            let row = try Self.readRow(dbproc, metas, textSize)
                            batch.append(row.values)
                            batchBytes += row.byteCount
                        } catch {
                            continuation.finish(throwing: reported(Self.abandon(dbproc, throwing: error)))
                            return
                        }
                        if batch.count >= Self.batchSize || batchBytes >= Self.batchByteLimit {
                            continuation.yield(.rows(batch))
                            batch.removeAll(keepingCapacity: true)
                            batchBytes = 0
                            await Task.yield()
                            // `close()` may have run during the yield. It
                            // waits for the turn, so the handle is still
                            // valid here, and is freed before the turn moves
                            // on.
                            if isClosed {
                                releaseHandle()
                                continuation.finish(throwing: DriverError.notConnected)
                                return
                            }
                        }
                    case Int32(NO_MORE_ROWS):
                        break rowLoop
                    case Int32(FAIL):
                        // A failed `dbnextrow` leaves DB-Library expecting
                        // rows, and every later `dbresults` fails with
                        // SYBERPND, so nothing more can be read on this
                        // DBPROCESS.
                        isBroken = true
                        continuation.finish(throwing: Self.currentError(dbproc))
                        return
                    default:
                        // A buffered/computed row id — not a plain data row
                        // (e.g. a compute-by-row from an old-style query).
                        // Not produced by any statement this app generates;
                        // skip rather than fail the whole result set.
                        continue rowLoop
                    }
                }
                if isCount {
                    if case .int(let count)? = batch.first?.first { totalAffected = count }
                } else if !batch.isEmpty {
                    continuation.yield(.rows(batch))
                }
            } else {
                let affected = dbcount(dbproc)
                if affected >= 0 { totalAffected = (totalAffected ?? 0) + Int64(affected) }
            }
            if let error = Self.lateFailure(dbproc) {
                continuation.finish(throwing: reported(error))
                return
            }
        }
        do {
            if isStopped {
                handle.end()
                try Self.end(dbproc, for: stop)
                totalAffected = nil
            }
            if let error = Self.lateFailure(dbproc) { throw error }
        } catch {
            continuation.finish(throwing: reported(error))
            return
        }

        // The server finishes the answer of a session it ends while rows are
        // sent, so DB-Library reports no failure although rows are missing.
        if Self.isLost(dbproc) {
            continuation.finish(throwing: reported(Self.unreadResults(dbproc)))
            return
        }
        continuation.yield(.complete(QueryStats(
            rowsAffected: totalAffected,
            duration: clock.now - started,
            database: databaseRead(on: dbproc, startedIn: startedIn)
        )))
        continuation.finish()
    }

    /// The columns of the current result set, none for a statement that
    /// returns no rows.
    private static func columns(_ dbproc: OpaquePointer) -> [ColumnMeta] {
        let count = Int(dbnumcols(dbproc))
        guard count > 0 else { return [] }
        return (1...count).map { index in
            let name = dbcolname(dbproc, Int32(index)).map { String(cString: $0) } ?? "col\(index)"
            return ColumnMeta(name: name, declaredType: typeName(dbcoltype(dbproc, Int32(index))))
        }
    }

    // MARK: - Value mapping

    /// SYBCHAR/VARCHAR/TEXT decode directly (already text bytes); fixed-width
    /// numeric types decode directly from their known TDS wire layout;
    /// everything else (money, numeric/decimal) goes through `dbconvert()`
    /// to SYBCHAR — FreeTDS's own, already-correct conversion logic, instead
    /// of hand-rolling TDS's binary decimal encodings here. It writes all four
    /// decimals of `money` since release 1.1 (`NEWS.md` of FreeTDS 1.6.6).
    static func berryValue(_ dbproc: OpaquePointer, column: Int32) -> BerryValue {
        guard let data = dbdata(dbproc, column) else { return .null }
        let len = dbdatlen(dbproc, column)
        let type = dbcoltype(dbproc, column)
        // `dbdata` is nil for NULL alone, so a length of 0 is an empty value
        // (`dbdata` in FreeTDS 1.6.5 `src/dblib/dblib.c`).
        guard len > 0 else {
            switch Int(type) {
            case SYBCHAR, SYBVARCHAR, SYBTEXT: return .text("")
            case SYBBINARY, SYBVARBINARY, SYBIMAGE: return .bytes(Data())
            default: return .null
            }
        }

        // FreeTDS's SYB* type constants (sybdb.h) import as plain `Int`
        // (unnamed C enum), not `Int32` — `dbcoltype` itself returns `int`
        // (imported as `Int32`), hence the conversion here.
        switch Int(type) {
        case SYBCHAR, SYBVARCHAR, SYBTEXT:
            return .text(String(decoding: UnsafeBufferPointer(start: data, count: Int(len)), as: UTF8.self))
        case SYBBIT, SYBBITN:
            return .bool(data.pointee != 0)
        case SYBINT1:
            return .int(Int64(data.pointee))
        case SYBINT2:
            return .int(Int64(data.withMemoryRebound(to: Int16.self, capacity: 1) { $0.pointee }))
        case SYBINT4:
            return .int(Int64(data.withMemoryRebound(to: Int32.self, capacity: 1) { $0.pointee }))
        case SYBINT8:
            return .int(data.withMemoryRebound(to: Int64.self, capacity: 1) { $0.pointee })
        case SYBFLT8:
            return .double(data.withMemoryRebound(to: Double.self, capacity: 1) { $0.pointee })
        case SYBREAL:
            return .double(Double(data.withMemoryRebound(to: Float.self, capacity: 1) { $0.pointee }))
        case SYBBINARY, SYBVARBINARY, SYBIMAGE:
            return .bytes(Data(bytes: data, count: Int(len)))
        case SYBMONEY, SYBMONEY4, SYBMONEYN, SYBNUMERIC, SYBDECIMAL:
            if let text = convertToString(data, len: len, srcType: type) { return .decimal(text) }
            return .unknown(raw: Data(bytes: data, count: Int(len)), typeName: typeName(type))
        case SYBDATETIME:
            return .timestamp(Self.decodeDateTime(data), hasTimezone: false)
        case SYBDATETIME4:
            return .timestamp(Self.decodeSmallDateTime(data), hasTimezone: false)
        case SYBMSDATE, SYBMSTIME, SYBMSDATETIME2, SYBMSDATETIMEOFFSET:
            var value = DBDATETIMEALL()
            memcpy(&value, data, MemoryLayout<DBDATETIMEALL>.size)
            if let decoded = decodeDateTimeAll(value, type: Int(type)) { return decoded }
        case Self.uniqueType where len == 16:
            return .uuid(decodeUnique(data))
        default:
            break
        }
        return .unknown(raw: Data(bytes: data, count: Int(len)), typeName: typeName(type))
    }

    /// Converts a raw column value to text using DB-Library's own
    /// `dbconvert` — the safe way to render types (money, numeric/decimal,
    /// datetime) whose on-wire binary layout this driver doesn't decode by
    /// hand.
    static func convertToString(_ data: UnsafeMutablePointer<UInt8>, len: DBINT, srcType: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 64)
        let written = buffer.withUnsafeMutableBufferPointer { dest -> DBINT in
            dbconvert(nil, srcType, data, len, Int32(SYBCHAR), dest.baseAddress, DBINT(dest.count))
        }
        guard written > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(written)), as: UTF8.self)
    }

    /// The TDS `1900-01-01` epoch, computed once — every DATETIME/SMALLDATETIME
    /// decode below is an offset from this instant.
    private static let tdsEpoch: Date = {
        var components = DateComponents()
        components.year = 1900; components.month = 1; components.day = 1
        components.timeZone = TimeZone(identifier: "UTC")
        return Calendar(identifier: .gregorian).date(from: components)!
    }()

    /// TDS `DATETIME` (SYBDATETIME) wire format, 8 bytes: a signed 32-bit
    /// little-endian day count since 1900-01-01 (can be negative for dates
    /// before 1900), followed by an unsigned 32-bit little-endian count of
    /// 1/300-second ticks since midnight. Decoded directly rather than via
    /// `dbconvert`'s text format — confirmed via a real conformance test
    /// failure that the text format is locale/version-sensitive
    /// (double-spaced single-digit days, `HH:MM:SS:mmmAM/PM` rather than the
    /// assumed `HH:MMAM/PM`) and not worth chasing when the binary layout is
    /// simple and exactly documented.
    ///
    /// The ticks are rounded to the millisecond, as the server prints them:
    /// .003 and .007 for one and two ticks
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/datetime-transact-sql).
    private static func decodeDateTime(_ data: UnsafeMutablePointer<UInt8>) -> Date {
        let days = data.withMemoryRebound(to: Int32.self, capacity: 2) { $0[0] }
        let ticks = data.withMemoryRebound(to: UInt32.self, capacity: 2) { $0[1] }
        let milliseconds = (Double(ticks) * 10 / 3).rounded()
        let seconds = Double(days) * 86400 + milliseconds / 1000
        return tdsEpoch.addingTimeInterval(seconds)
    }

    /// TDS `SMALLDATETIME` (SYBDATETIME4), 4 bytes: unsigned 16-bit
    /// little-endian day count since 1900-01-01, followed by unsigned 16-bit
    /// little-endian minutes since midnight (no seconds — smalldatetime's
    /// own resolution).
    private static func decodeSmallDateTime(_ data: UnsafeMutablePointer<UInt8>) -> Date {
        let days = data.withMemoryRebound(to: UInt16.self, capacity: 2) { $0[0] }
        let minutes = data.withMemoryRebound(to: UInt16.self, capacity: 2) { $0[1] }
        let seconds = Double(days) * 86400 + Double(minutes) * 60
        return tdsEpoch.addingTimeInterval(seconds)
    }

    /// GUIDTYPE of the protocol, which `sybdb.h` has no name for
    /// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/859eb3d2-80d3-40f6-a637-414552c9c552).
    private static let uniqueType = 0x24

    /// The first three groups are numbers with the low byte first
    /// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-dtyp/001eec5a-7f8b-4293-9e21-ca349392db40).
    private static func decodeUnique(_ data: UnsafeMutablePointer<UInt8>) -> UUID {
        var id = UUID().uuid
        withUnsafeMutableBytes(of: &id) { bytes in
            for (index, place) in [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15].enumerated() { bytes[index] = data[place] }
        }
        return UUID(uuid: id)
    }

    /// `date`, `time`, `datetime2` and `datetimeoffset`, which FreeTDS hands
    /// on as a `DBDATETIMEALL`: the time in units of 100 ns, the days since
    /// 1900-01-01 and the offset in minutes. Day and time are those of UTC
    /// where there is an offset.
    ///
    /// A `Date` cannot hold 100 ns, so all but a day are texts in ISO 8601,
    /// which the server reads back whatever its language is. A fraction has
    /// no zeros at its end, as in a value that was typed.
    ///
    /// Nil for a time of a day or more, and for a day outside the years 1 to
    /// 9999 that these types hold
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/datetime2-transact-sql).
    /// The day of UTC can lie one before or after them.
    static func decodeDateTimeAll(_ value: DBDATETIMEALL, type: Int) -> BerryValue? {
        let second: Int64 = 10_000_000, dayLength = 86_400 * second
        let firstDay: Int64 = -693_595, lastDay: Int64 = 2_958_463
        guard value.time < UInt64(dayLength), (firstDay - 1...lastDay + 1).contains(Int64(value.date)) else { return nil }
        let offset = type == SYBMSDATETIMEOFFSET ? Int64(value.offset) : 0
        // The offset can put the time on the day before or after.
        let local = Int64(value.date) * dayLength + Int64(value.time) + offset * 60 * second
        let days = local / dayLength - (local % dayLength < 0 ? 1 : 0), rest = local - days * dayLength
        guard (firstDay...lastDay).contains(days) else { return nil }

        let (year, month, day) = BerryValue.day(since1970: Int(days) - 25_567)
        if type == SYBMSDATE { return .date(DateComponents(year: year, month: month, day: day)) }
        let seconds = rest / second
        var text = String(format: "%02lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
        if rest % second > 0 {
            text += String(format: ".%07lld", rest % second)
            while text.hasSuffix("0") { text.removeLast() }
        }
        if type == SYBMSTIME { return .text(text) }
        text = String(format: "%04d-%02d-%02dT", year, month, day) + text
        guard type == SYBMSDATETIMEOFFSET else { return .text(text) }
        return .text(text + String(format: "%@%02lld:%02lld", offset < 0 ? "-" : "+", abs(offset) / 60, abs(offset) % 60))
    }

    private static func typeName(_ type: Int32) -> String {
        switch Int(type) {
        case SYBCHAR: "char"
        case SYBVARCHAR: "varchar"
        case SYBTEXT: "text"
        case SYBBIT, SYBBITN: "bit"
        case SYBINT1: "tinyint"
        case SYBINT2: "smallint"
        case SYBINT4: "int"
        case SYBINT8: "bigint"
        case SYBFLT8: "float"
        case SYBREAL: "real"
        case SYBBINARY: "binary"
        case SYBVARBINARY: "varbinary"
        case SYBIMAGE: "image"
        case SYBMONEY, SYBMONEY4, SYBMONEYN: "money"
        case SYBNUMERIC: "numeric"
        case SYBDECIMAL: "decimal"
        case SYBDATETIME, SYBDATETIME4: "datetime"
        case SYBMSDATE: "date"
        case SYBMSTIME: "time"
        case SYBMSDATETIME2: "datetime2"
        case SYBMSDATETIMEOFFSET: "datetimeoffset"
        case uniqueType: "uniqueidentifier"
        default: "unknown(\(type))"
        }
    }

    /// The session is gone, and any transaction with it: DB-Library has seen
    /// the end of the connection, or the server has said that it follows.
    private static func isLost(_ dbproc: OpaquePointer) -> Bool {
        dbdead(dbproc) != 0 || SQLServerErrorBox.shared.hasEnded(dbproc: dbproc)
    }

    /// The error of the call that just failed: the first one the server sent
    /// for it, or the last one when that ended the session.
    static func currentError(_ dbproc: OpaquePointer) -> DriverError {
        let last = SQLServerErrorBox.shared.take(dbproc: dbproc)
        if isLost(dbproc) { return .connectionLost(last?.text ?? "Unknown SQL Server error") }
        let message = SQLServerErrorBox.shared.takeServerError(dbproc: dbproc) ?? last
        return message?.error ?? .queryFailed(message: "Unknown SQL Server error", code: nil)
    }

    // MARK: - Draining

    /// A command whose results could not be read to the end. `reported` is
    /// the error the caller sees; the connection is marked broken.
    struct UnreadResults: Error {
        let reported: DriverError
    }

    /// The error of a failed command, taken before the rest of its batch is
    /// read, so the first failure is the one reported. The session can end
    /// during a later statement of the batch.
    static func failure(_ dbproc: OpaquePointer) -> any Error {
        let error = currentError(dbproc)
        guard !drainResults(dbproc) else { return error }
        if case .queryFailed(let message, _, _) = error, isLost(dbproc) {
            return UnreadResults(reported: .connectionLost(message))
        }
        return UnreadResults(reported: error)
    }

    /// For a command that worked, up to a result that could not be read or
    /// the end of the session.
    private static func unreadResults(_ dbproc: OpaquePointer) -> UnreadResults {
        UnreadResults(reported: isLost(dbproc) ? currentError(dbproc) : .notConnected)
    }

    /// The error of a statement that failed after sending its column
    /// metadata, nil when there is none. DB-Library ends such a result like a
    /// whole one, so this is asked after the rows, before the drain clears
    /// it.
    private static func lateFailure(_ dbproc: OpaquePointer) -> (any Error)? {
        guard let message = SQLServerErrorBox.shared.takeServerError(dbproc: dbproc) else { return nil }
        guard !drainResults(dbproc) else { return message.error }
        return UnreadResults(reported: isLost(dbproc) ? .connectionLost(message.text) : message.error)
    }

    /// Unwraps `UnreadResults` and marks the connection broken.
    private func reported(_ error: any Error) -> any Error {
        guard let unread = error as? UnreadResults else { return error }
        isBroken = true
        return unread.reported
    }

    /// The longest run of failed `dbresults` calls a drain reads through.
    /// Each failed statement of a batch is one such call, so the limit is
    /// far above any script. It bounds a loop that makes no progress yet
    /// records a message on every call: DB-Library's own errors also reach
    /// the error handler, through `dbperror` in FreeTDS 1.6.5
    /// `src/dblib/dblib.c`, so they do not count as silent failures.
    static let drainFailureLimit = 10_000

    /// Reads every remaining result of the current command and returns true
    /// once `dbresults` reports NO_MORE_RESULTS. Returns false when the
    /// DBPROCESS can no longer get there or the session has ended, whose
    /// reason is left for `currentError`. In FreeTDS 1.6.5
    /// `src/dblib/dblib.c`:
    /// - `dbresults` on a dead DBPROCESS returns FAIL every time (its
    ///   CHECK_CONN guard), never NO_MORE_RESULTS, so `dbdead` ends the drain.
    /// - A statement that failed inside the batch before sending column
    ///   metadata also makes `dbresults` return FAIL, but after reading that
    ///   statement's tokens, so the next call moves on. `_dbresults` checks
    ///   the DONE token's error bit only outside a result set: a statement
    ///   that sent column metadata first ends with SUCCEED, and its error is
    ///   not seen here. The server sends that statement's ERROR token ahead
    ///   of the DONE token that carries the error bit
    ///   (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/9805e9fa-1f8b-4cf8-8f78-8d2602228635),
    ///   and `dbresults` hands message tokens to the message handler while it
    ///   reads up to the DONE token (`tds_process_tokens` in
    ///   `src/tds/token.c`), so the message is recorded during the same call.
    ///   Two failures in a row with no message recorded therefore mean no
    ///   progress.
    /// - Rows left unread make `dbresults` fail without moving, so each
    ///   result set's rows are read before the next call.
    static func drainResults(_ dbproc: OpaquePointer) -> Bool {
        var failures = 0
        var silentFailures = 0
        while !isLost(dbproc) {
            SQLServerErrorBox.shared.clear(dbproc: dbproc)
            switch dbresults(dbproc) {
            case NO_MORE_RESULTS:
                return !isLost(dbproc)
            case SUCCEED:
                failures = 0
                silentFailures = 0
                guard discardRows(dbproc) else { return false }
            default:
                if isLost(dbproc) { return false }
                failures += 1
                let reportedMessage = SQLServerErrorBox.shared.take(dbproc: dbproc) != nil
                silentFailures = reportedMessage ? 0 : silentFailures + 1
                if silentFailures >= 2 || failures >= drainFailureLimit { return false }
            }
        }
        return false
    }

    /// Reads the current result set's remaining rows. False when `dbnextrow`
    /// fails, which leaves DB-Library expecting rows that can no longer be
    /// read.
    private static func discardRows(_ dbproc: OpaquePointer) -> Bool {
        while true {
            switch dbnextrow(dbproc) {
            case Int32(NO_MORE_ROWS): return true
            case Int32(FAIL): return false
            default: continue
            }
        }
    }

    /// Ends the command on the server, unless the interrupt handler has done
    /// that. `dbcancel` returns once the server has answered, and does nothing
    /// when the command was over. Returns when its reader has enough, and
    /// throws when it was asked to stop. An error the server sent before is
    /// thrown in any case, since it can have undone the transaction.
    ///
    /// A write can be finished by then, or never have begun. The server says
    /// which, but DB-Library does not hand that on, and `ROWCOUNT_BIG()` does
    /// not tell: it is 0 behind some writes that were carried out, and the
    /// count of the statement before when the server had not begun this one
    /// (observed on SQL Server 2022).
    private static func end(_ dbproc: OpaquePointer, for stop: SQLServerStop) throws {
        dbcancel(dbproc)
        guard !isLost(dbproc) else { throw unreadResults(dbproc) }
        if let refusal = SQLServerErrorBox.shared.takeServerError(dbproc: dbproc) { throw refusal.error }
        if stop.turn.isCancelled { throw DriverError.cancelled }
    }

    /// Reads past the rest of the current result set and of the batch, for a
    /// result that is not handed on because of `error`.
    private static func abandon(_ dbproc: OpaquePointer, throwing error: any Error) -> any Error {
        if discardRows(dbproc), drainResults(dbproc) { return error }
        guard !isLost(dbproc), let error = error as? DriverError else { return unreadResults(dbproc) }
        return UnreadResults(reported: error)
    }

    // MARK: - Long values

    /// Asks for whole values and reads the size back. A login through
    /// DB-Library starts at 4096 bytes. FreeTDS takes another size for it
    /// only from its configuration file (`src/tds/config.c` in FreeTDS
    /// 1.6.5). `dbsetopt` with `DBTEXTSIZE` sends the same `SET`, but drops
    /// what the server answers (`dbsqlsend` in `src/dblib/dblib.c`), and
    /// `DBTEXTLIMIT` does nothing there.
    ///
    /// False when the size is not in force: a session with SHOWPLAN, NOEXEC
    /// or PARSEONLY on runs no `SET`, and one with FMTONLY on answers without
    /// a row.
    private static func askForWholeValues(_ dbproc: OpaquePointer, _ textSize: SQLServerTextSize) throws -> Bool {
        do {
            try switchOption(dbproc, "SET TEXTSIZE \(textSize.bytes)")
            return try queryScalarInt(dbproc, "SELECT @@TEXTSIZE") == textSize.bytes
        } catch let unread as UnreadResults {
            throw unread
        } catch {
            log.notice("SQL Server text size not set: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Runs before every command, and sends nothing unless a batch since the
    /// last one may have changed the size. A `SET` inside a procedure or a
    /// dynamic batch ends with it
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-statements-transact-sql),
    /// and `USE` leaves the size alone, so the text of the batches is all
    /// there is to look at.
    private func restoreTextSize(_ dbproc: OpaquePointer) throws {
        guard mayCutValues else { return }
        mayCutValues = try !Self.askForWholeValues(dbproc, textSize)
    }

    /// Whether the current result set has a column of a type the size
    /// applies to. A length of 2^30 bytes or more tells a `(max)` type from
    /// one of at most 32,000. The length of `text`, `ntext` and `image`
    /// follows the size itself, so these are known by their type, which
    /// `xml` shares. (Observed with FreeTDS 1.6 on SQL Server 2022 and 2025.)
    private static func hasLongColumn(_ dbproc: OpaquePointer, count: Int) -> Bool {
        for index in 0..<count {
            let column = Int32(index + 1)
            switch Int(dbcoltype(dbproc, column)) {
            case SYBTEXT, SYBIMAGE:
                return true
            case SYBCHAR, SYBVARCHAR, SYBBINARY, SYBVARBINARY:
                if dbcollen(dbproc, column) > 1_000_000 { return true }
            default:
                break
            }
        }
        return false
    }

    /// The current row, and how many bytes DB-Library held it in. Throws for
    /// a value the server may have cut at `textSize`.
    private static func readRow(
        _ dbproc: OpaquePointer, _ columns: [ColumnMeta], _ textSize: SQLServerTextSize
    ) throws -> (values: [BerryValue], byteCount: Int) {
        var values: [BerryValue] = []
        values.reserveCapacity(columns.count)
        var byteCount = 0
        for (index, meta) in columns.enumerated() {
            let column = Int32(index + 1)
            let length = Int(dbdatlen(dbproc, column))
            if textSize.mayHaveCut(length: length, type: dbcoltype(dbproc, column)) {
                throw DriverError.valueTooLong(column: meta.name)
            }
            values.append(berryValue(dbproc, column: column))
            byteCount += length
        }
        return (values, byteCount)
    }

    // MARK: - Control

    /// Stops the statement of `execute` or `readCatalog` that runs now. The
    /// app's other questions, such as the one for the open transaction, are not
    /// stopped. While the server sends nothing, the stop takes up to a second
    /// to reach it (see `SQLServerHandle`), and a write that is stopped is
    /// over once the server has undone it.
    public nonisolated func cancelCurrentQuery() { handle.askToStop() }

    /// SQL Server can switch databases on the same connection via `USE`,
    /// unlike Postgres (which requires a reconnect — see
    /// `PostgresDriverConnection.setDatabase`).
    public func setDatabase(_ name: String) async throws {
        try await inTurn { dbproc in
            try Self.runCommand(dbproc, "USE \(SQLServerDialect().quoteIdentifier(name))")
        }
    }

    public nonisolated var introspector: any Introspector {
        SQLServerIntrospector(connection: self)
    }

    // MARK: - DatabaseSwitching

    public nonisolated var objectNamesCarryDatabase: Bool { false }

    public func currentDatabase() async throws -> String? {
        try await inTurn { dbproc in try Self.reportedDatabase(dbproc) }
    }

    public nonisolated func introspector(in database: String) -> any Introspector {
        SQLServerIntrospector(connection: self, database: database)
    }

    /// The server's collation decides whether names that differ in case are
    /// the same, and `DB_ID` applies it.
    public func isSameDatabase(_ name: String, _ other: String) async -> Bool {
        if name == other { return true }
        guard name.caseInsensitiveCompare(other) == .orderedSame else { return false }
        let dialect = SQLServerDialect()
        let rows = try? await queryAll(
            "SELECT CASE WHEN DB_ID(\(dialect.stringLiteral(name))) = DB_ID(\(dialect.stringLiteral(other))) THEN 1 ELSE 0 END"
        )
        return rows?.first?.first == .int(1)
    }

    public nonisolated var announcedDatabase: String? { sessionBox.database }

    /// The current database as the server last announced it. It announces
    /// every change
    /// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/2b3eb7e5-d43d-4d1b-bf4d-76b9e3afc791),
    /// so this takes no round trip. `dbname` gives at most 128 bytes of it
    /// (observed with FreeTDS 1.6 on SQL Server 2022 and 2025), and a name
    /// can be 128 characters long, so `isWhole` tells whether it can be
    /// compared. `SQLServerCurrentDatabaseTests` checks both against
    /// `DB_NAME()` on a server.
    private static func announcedDatabase(_ dbproc: OpaquePointer) -> String? {
        dbname(dbproc).map { String(cString: $0) }
    }

    /// The current database's name now, which a rename changes without an
    /// announcement. With NOEXEC on, for one, the server answers with no row,
    /// and the last announced name stands if it is whole.
    private static func reportedDatabase(_ dbproc: OpaquePointer) throws -> String? {
        do {
            if case .text(let name)? = try queryAll(dbproc, "SELECT DB_NAME()").first?.first { return name }
        } catch let unread as UnreadResults {
            throw unread
        } catch {
            log.notice("SQL Server current database not read: \(error.localizedDescription, privacy: .public)")
        }
        return announcedDatabase(dbproc).flatMap { isWhole($0) ? $0 : nil }
    }

    /// False for an announced name that may be cut. The last character can
    /// take four bytes, and a cut may leave out the whole of it.
    static func isWhole(_ announced: String) -> Bool { announced.utf8.count < 124 }

    /// The database a statement that began in `startedIn` was read in, nil
    /// when it moved the connection. The results were read to the end.
    private func databaseRead(on dbproc: OpaquePointer, startedIn: String?) -> String? {
        guard let name = Self.announcedDatabase(dbproc), name == startedIn else { return nil }
        guard !Self.isWhole(name) else { return name }
        do {
            return try Self.reportedDatabase(dbproc)
        } catch {
            _ = reported(error)
            return nil
        }
    }

    private static func requireDatabase(_ database: String?, _ dbproc: OpaquePointer) throws {
        guard let database else { return }
        if let announced = announcedDatabase(dbproc), announced == database, isWhole(announced) { return }
        let current = try reportedDatabase(dbproc)
        guard current == database else { throw DriverError.databaseChanged(expected: database, current: current) }
    }

    public func ping() async -> Bool {
        (try? await inTurn { dbproc in try Self.queryScalarInt(dbproc, "SELECT 1") }) != nil
    }

    /// Waits for the turn, so `dbclose` never runs while `run` still reads
    /// from the handle. A streaming `run` that holds the turn sees `isClosed`
    /// at its next yield and frees the handle itself instead of reading the
    /// rest of its result. A second call waits for the turn as well, so no
    /// caller returns before the handle is freed; a caller that closes the
    /// SSH tunnel next relies on that.
    public func close() async {
        isClosed = true
        // The server may give the session id to another session from now on.
        sessionBox.id = nil
        await turn.take()
        defer { endTurn() }
        releaseHandle()
    }

    /// Publishes the database the command left the connection in, and gives
    /// the turn back.
    private func endTurn() {
        let announced = isClosed || isBroken || isHandleReleased ? nil : Self.announcedDatabase(handle.dbproc)
        sessionBox.database = announced.flatMap { Self.isWhole($0) ? $0 : nil }
        turn.give()
    }

    private func releaseHandle() {
        guard !isHandleReleased else { return }
        isHandleReleased = true
        SQLServerErrorBox.shared.forget(dbproc: handle.dbproc)
        dbclose(handle.dbproc)
    }

    /// Runs a synchronous DB-Library exchange under the turn, on an open
    /// connection whose earlier results were all read.
    private func inTurn<T: Sendable>(_ body: (OpaquePointer) throws -> T) async throws -> T {
        await turn.take()
        defer { endTurn() }
        guard !isClosed, !isBroken else { throw DriverError.notConnected }
        do {
            try restoreTextSize(handle.dbproc)
            return try body(handle.dbproc)
        } catch {
            throw reported(error)
        }
    }

    // MARK: - TransactionStateReporting

    /// Read from `@@TRANCOUNT`, which is above zero while a transaction is
    /// open, nested ones included
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/trancount-transact-sql).
    /// A SELECT without a table opens no transaction of its own when
    /// IMPLICIT_TRANSACTIONS is on
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-implicit-transactions-transact-sql).
    ///
    /// DB-Library takes no command while rows are unread, so this waits for
    /// the turn like any other statement, behind those already running or
    /// queued.
    public func serverTransactionState() async -> ServerTransactionState {
        guard let rows = try? await queryAll("SELECT @@TRANCOUNT") else { return .unknown }
        return Self.transactionState(fromTrancount: rows)
    }

    /// `.unknown` for anything but one integer: with SHOWPLAN, NOEXEC,
    /// PARSEONLY or FMTONLY on, the server answers with a plan or no row,
    /// which says nothing about the transaction.
    static func transactionState(fromTrancount rows: [[BerryValue]]) -> ServerTransactionState {
        guard rows.count == 1, rows[0].count == 1, case .int(let count) = rows[0][0] else { return .unknown }
        return count > 0 ? .open : .none
    }

    // MARK: - TransactionLosingOnStop

    /// Asks the server only when XACT_ABORT may be on, and waits for its turn
    /// then, as `serverTransactionState` does.
    public func losesTransactionOnStop() async -> Bool {
        (try? await inTurn { try undoesTransactionOnStop($0) }) ?? true
    }

    /// Always: XACT_ABORT is on by default while a trigger runs
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql),
    /// a procedure can set it for itself, and the server tells neither.
    public nonisolated var mayLoseTransactionOnStop: Bool { true }

    // MARK: - PlanCapturing

    /// The turn is held from the first batch to the last, and nothing in
    /// between suspends, so a cancelled caller finds the session switched back
    /// or the connection broken.
    public func capturePlan(_ steps: PlanSteps, in database: String?) async throws -> RawPlan {
        await turn.take()
        defer { endTurn() }
        guard !isClosed, !isBroken else { throw DriverError.notConnected }
        guard !Task.isCancelled else { throw DriverError.cancelled }
        let dbproc = handle.dbproc
        SQLServerErrorBox.shared.clearNotes(dbproc: dbproc)
        let clock = ContinuousClock()
        let began = clock.now
        var leavesResults = false
        do {
            try restoreTextSize(dbproc)
            try Self.requireDatabase(database, dbproc)
            if SQLServerTextSize.isNamed(in: steps.plan) { mayCutValues = true }
            if steps.plan.names("xact_abort") { mayAbortTransaction = true }
            var plan = try Self.run(steps, on: dbproc, leavesResults: &leavesResults)
            plan.duration = clock.now - began
            return plan
        } catch {
            if leavesResults || error is PlanCleanupFailed { isBroken = true }
            let isDenied = SQLServerErrorBox.shared.takeNote(.databasePermissionDenied, dbproc: dbproc)
            let isBlocked = SQLServerErrorBox.shared.takeNote(.lockTimeout, dbproc: dbproc)
            let failure = reported(error)
            if error is PlanCleanupFailed { throw failure }
            if isDenied { throw PlanPermissionMissing() }
            if isBlocked { throw PlanBlockedByLock() }
            throw failure
        }
    }

    /// `leavesResults` is set when one of the batches could not be read to
    /// its end, whatever is thrown in the end.
    private static func run(
        _ steps: PlanSteps, on dbproc: OpaquePointer, leavesResults: inout Bool
    ) throws -> RawPlan {
        func noting<Value>(_ batch: () throws -> Value) throws -> Value {
            do {
                return try batch()
            } catch let unread as UnreadResults {
                leavesResults = true
                throw unread.reported
            }
        }
        if !steps.binding.isEmpty, let plan = try noting({ try planForValues(steps, on: dbproc) }) { return plan }
        // What the server refused there says nothing about the next request.
        SQLServerErrorBox.shared.clearNotes(dbproc: dbproc)
        var plan = try steps.run(
            command: { batch in try noting { try switchOption(dbproc, batch) } },
            query: { statement in
                try noting { try readPlan(dbproc, statement, binding: steps.binding, format: steps.format) }
            }
        )
        plan.leavesOutValues = !steps.binding.isEmpty
        return plan
    }

    /// The plan for the values of `steps`, which a session that answers with
    /// plans does not give (`SQLServerCall.planned`). Nil when the server
    /// refuses it, mostly because the login lacks VIEW SERVER STATE
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-exec-text-query-plan-transact-sql#permissions).
    /// An error in the statement comes again with the plan for any value.
    private static func planForValues(_ steps: PlanSteps, on dbproc: OpaquePointer) throws -> RawPlan? {
        let mark = UUID().uuidString
        do {
            let (columns, rows) = try readResult(
                dbproc, SQLServerCall.compiled(steps.plan, mark: mark), binding: steps.binding
            )
            guard rows.count == 1, case .text(let xml)? = rows[0].first, isWholePlan(xml),
                  let own = SQLServerCall.ownPlan(in: xml, mark: mark)
            else { return nil }
            return RawPlan(format: steps.format, columns: columns, rows: [[.text(own)]])
        } catch DriverError.queryFailed {
            // Asking again would wait for the same lock.
            if SQLServerErrorBox.shared.takeNote(.lockTimeout, dbproc: dbproc) { throw PlanBlockedByLock() }
            return nil
        }
    }

    /// Runs a `SET` that must not be taken for done when it was not. A
    /// message above severity 0 counts as a failure as well, since a `SET`
    /// that worked sends none.
    private static func switchOption(_ dbproc: OpaquePointer, _ sql: String) throws {
        SQLServerErrorBox.shared.clear(dbproc: dbproc)
        guard try SQLServerCall.send(sql, on: dbproc) == SUCCEED else { throw failure(dbproc) }
        let complaint = SQLServerErrorBox.shared.take(dbproc: dbproc)
        guard drainResults(dbproc) else { throw unreadResults(dbproc) }
        if let complaint { throw complaint.error }
    }

    /// The plan of `statement`, one cell of XML. Anything else is an error:
    /// rows of data would mean that the server ran the statement.
    private static func readPlan(
        _ dbproc: OpaquePointer, _ statement: String, binding: [TypedParameter], format: PlanFormat
    ) throws -> RawPlan {
        let (columns, rows) = try readResult(dbproc, SQLServerCall.planned(statement, declaring: binding))
        guard rows.count == 1, rows[0].count == 1, case .text(let xml) = rows[0][0], isWholePlan(xml) else {
            throw PlanIncomplete()
        }
        return RawPlan(format: format, columns: columns, rows: rows)
    }

    static func isWholePlan(_ xml: String) -> Bool {
        xml.hasPrefix("<ShowPlanXML") && xml.hasSuffix("</ShowPlanXML>")
    }

    // MARK: - Internal query for introspection (synchronous, small results)

    /// With `database` given, only while that is the current database.
    func queryAll(_ sql: String, in database: String? = nil) async throws -> [[BerryValue]] {
        try await inTurn { dbproc in
            try Self.requireDatabase(database, dbproc)
            return try Self.readResult(dbproc, sql, textSize: textSize, cutsValues: mayCutValues).rows
        }
    }

    /// As `queryAll`, for every read of the catalog. Such a read can wait for a
    /// lock without end, and for memory up to 24 hours, until the server gives
    /// up with error 8645
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/mssqlserver-8645-database-engine-error).
    /// A limit of the app would also end a slow read of a large database, so
    /// the read ends on the server when its task is cancelled. Only where that
    /// would undo an open transaction (see `undoesTransactionOnStop`) does it
    /// go on.
    func readCatalog(_ sql: String, in database: String?) async throws -> [[BerryValue]] {
        let statement = StatementTurn()
        return try await withTaskCancellationHandler {
            try await inTurn { dbproc -> [[BerryValue]] in
                try Self.requireDatabase(database, dbproc)
                let mustFinish = try undoesTransactionOnStop(dbproc)
                let stop = mustFinish ? nil : SQLServerStop(turn: statement, endsWhenFull: false)
                if let stop { handle.begin(stop) }
                defer {
                    handle.end()
                    statement.end()
                }
                // Cancelled while it waited for its turn.
                guard statement.begin() else { throw DriverError.cancelled }
                do {
                    return try Self.readResult(dbproc, sql, textSize: textSize, cutsValues: mayCutValues, stop: stop).rows
                } catch let stopped as ReadStopped {
                    handle.end()
                    try Self.end(dbproc, for: stopped.stop)
                    throw DriverError.cancelled
                }
            }
        } onCancel: {
            statement.cancel()
        }
    }

    /// Whether a transaction is open that the server would roll back with a
    /// statement that is stopped. Asked only when XACT_ABORT may be on, and
    /// right before a read of the app, which changes `@@ROWCOUNT` anyway.
    /// An answer that is not two numbers counts as yes.
    private func undoesTransactionOnStop(_ dbproc: OpaquePointer) throws -> Bool {
        guard mayAbortTransaction else { return false }
        let row = try Self.queryAll(dbproc, "SELECT @@TRANCOUNT, @@OPTIONS & 16384").first
        guard let row, let open = row.integer(0), let aborts = row.integer(1) else { return true }
        return open > 0 && aborts != 0
    }

    /// Thrown by `readResult` once `stop` is due. The command still has to be
    /// ended on the server.
    private struct ReadStopped: Error {
        let stop: SQLServerStop
    }

    private static func queryAll(_ dbproc: OpaquePointer, _ sql: String) throws -> [[BerryValue]] {
        try readResult(dbproc, sql).rows
    }

    /// The first result set of `sql`. The others are read past.
    private static func readResult(
        _ dbproc: OpaquePointer, _ sql: String, binding: [TypedParameter] = [], textSize: SQLServerTextSize = .whole,
        cutsValues: Bool = false, stop: SQLServerStop? = nil
    ) throws -> (columns: [ColumnMeta], rows: [[BerryValue]]) {
        // After every call that waits for the server: one that was interrupted
        // can look like the end of the answer.
        func checkStop() throws {
            if let stop, stop.isDue { throw ReadStopped(stop: stop) }
        }
        SQLServerErrorBox.shared.clear(dbproc: dbproc)
        let sent = try SQLServerCall.send(sql, binding: binding, on: dbproc)
        try checkStop()
        guard sent == SUCCEED else { throw failure(dbproc) }
        let result = dbresults(dbproc)
        try checkStop()
        switch result {
        case SUCCEED: break
        case NO_MORE_RESULTS: throw currentError(dbproc)
        default: throw failure(dbproc)
        }

        let columns = Self.columns(dbproc)
        if cutsValues, hasLongColumn(dbproc, count: columns.count) {
            throw abandon(dbproc, throwing: DriverError.valuesMayBeCut)
        }
        var rows: [[BerryValue]] = []
        rowLoop: while true {
            let rowCode = dbnextrow(dbproc)
            try checkStop()
            switch rowCode {
            case Int32(REG_ROW):
                do {
                    rows.append(try readRow(dbproc, columns, textSize).values)
                } catch {
                    throw abandon(dbproc, throwing: error)
                }
            case Int32(NO_MORE_ROWS):
                break rowLoop
            case Int32(FAIL):
                throw UnreadResults(reported: currentError(dbproc))
            default:
                continue rowLoop
            }
        }
        if let error = lateFailure(dbproc) { throw error }
        // DB-Library requires the current command's results to be fully
        // consumed before issuing another.
        let isDrained = drainResults(dbproc)
        try checkStop()
        guard isDrained else { throw unreadResults(dbproc) }
        return (columns, rows)
    }

    /// Reports only a failure of the batch's first statement. Failures later
    /// in the batch are read past; the drain makes sure the next command
    /// starts clean.
    private static func runCommand(_ dbproc: OpaquePointer, _ sql: String) throws {
        SQLServerErrorBox.shared.clear(dbproc: dbproc)
        guard try SQLServerCall.send(sql, on: dbproc) == SUCCEED else { throw failure(dbproc) }
        guard drainResults(dbproc) else { throw unreadResults(dbproc) }
    }

    /// Refuses a server older than `SQLServerVersionGate` allows. A probe
    /// that fails without breaking the connection, or values the gate cannot
    /// read, are logged and the connection goes ahead: refusing on them
    /// would lock out servers that may work.
    /// - Returns: `SQLServerVersionGate.featureVersion`, nil after a failed
    ///   probe.
    private static func checkServerVersion(_ dbproc: OpaquePointer) throws -> Int64? {
        let row: [BerryValue]
        do {
            row = try queryAll(dbproc, SQLServerVersionGate.probeSQL).first ?? []
        } catch let unread as UnreadResults {
            throw unread
        } catch {
            log.notice("SQL Server version probe failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let version = row.first?.displayString
        let edition = row.dropFirst().first?.displayString
        switch SQLServerVersionGate.decide(productVersion: version, engineEdition: edition) {
        case .supported:
            break
        case .unsupported(let message):
            throw DriverError.connectionFailed(message)
        case .undetermined(let reason):
            log.notice("SQL Server version not checked: \(reason, privacy: .public)")
        }
        return SQLServerVersionGate.featureVersion(productVersion: version, engineEdition: edition)
    }

    private static let log = Logger(subsystem: "dev.berrydb", category: "sqlserver")

    private static func queryScalarInt(_ dbproc: OpaquePointer, _ sql: String) throws -> Int32 {
        let rows = try queryAll(dbproc, sql)
        guard case .int(let value)? = rows.first?.first, let number = Int32(exactly: value) else {
            throw DriverError.queryFailed(message: "Expected a scalar integer result from: \(sql)", code: nil)
        }
        return number
    }
}
