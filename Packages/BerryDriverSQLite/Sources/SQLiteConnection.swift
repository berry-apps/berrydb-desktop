import BerryDriverKit
import Foundation
import SQLite3
import Synchronization

/// What a statement is ended through, from any thread, while the actor is
/// busy stepping it.
final class SQLiteHandle: @unchecked Sendable {
    let db: OpaquePointer
    /// The statement that is stepped, while no other one is half read.
    private let alone = Mutex<StatementTurn?>(nil)
    /// Whether `close()` has run. SQLite requires that the connection is
    /// not closed before `sqlite3_interrupt` returns
    /// (https://www.sqlite.org/c3ref/interrupt.html), and a cancel comes
    /// from any thread while the connection closes on its actor. So the
    /// close and every interrupt hold this lock, and none is sent after it.
    private let closed = Mutex(false)
    /// The statement that is compiled or stepped. Only the thread that does so
    /// uses it, and `longestWait`.
    var statement: StatementTurn?
    /// How long a statement waits for a lock, in milliseconds.
    private(set) var longestWait: Int32 = 3000

    init(db: OpaquePointer) {
        self.db = db
        handleWaits()
    }

    // MARK: Waiting for a lock

    /// In place of the handler of `sqlite3_busy_timeout`, which goes on when
    /// the statement was stopped. Not retained: the connection holds this
    /// object as long as it calls SQLite, and only such a call calls back.
    private func handleWaits() {
        sqlite3_busy_handler(db, { context, tries in
            guard let context else { return 0 }
            return Unmanaged<SQLiteHandle>.fromOpaque(context).takeUnretainedValue().waitForLock(after: tries) ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    /// Whether SQLite is to try again. A statement that was stopped during the
    /// pause does not get the lock any more.
    func waitForLock(after tries: Int32) -> Bool {
        guard !isStopped, let pause = Self.pause(after: tries, of: longestWait) else { return false }
        sqlite3_sleep(pause)
        return !isStopped
    }

    /// The pauses of SQLite's own handler, in milliseconds, of which the last
    /// one repeats (`sqliteDefaultBusyCallback` in `src/main.c`, the same in
    /// 3.43.2 and 3.54.0). Nil once they add up to `longest`.
    static func pause(after tries: Int32, of longest: Int32) -> Int32? {
        let pauses: [Int32] = [1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100]
        func step(_ number: Int32) -> Int32 { pauses[min(Int(number), pauses.count - 1)] }
        let left = longest - (0..<tries).reduce(0) { $0 + step($1) }
        return left > 0 ? min(step(tries), left) : nil
    }

    /// Whether the statement was cancelled, or everything on the connection
    /// interrupted. The interrupt alone does not tell: SQLite clears it as a
    /// statement starts, and `interrupt(_:)` leaves it out beside another one.
    var isStopped: Bool { statement?.isCancelled == true || sqlite3_is_interrupted(db) != 0 }

    /// Compiles with `body`. SQLite sets `PRAGMA busy_timeout`, and answers
    /// it, while it compiles (`sqlite3Pragma` in `src/pragma.c`), and knows a
    /// time only with its own handler
    /// (https://www.sqlite.org/c3ref/busy_handler.html). So a text that names
    /// the pragma is compiled with that one, and the time it leaves counts
    /// from then on. When that cannot be read, SQLite's handler stays.
    func compile(namingTheWait: Bool, _ body: () -> Int32) -> Int32 {
        guard namingTheWait else { return body() }
        sqlite3_busy_timeout(db, longestWait)
        let status = body()
        // Another statement would replace the error.
        guard status == SQLITE_OK else {
            handleWaits()
            return status
        }
        var pragma: OpaquePointer?
        defer { sqlite3_finalize(pragma) }
        guard sqlite3_prepare_v2(db, "PRAGMA busy_timeout", -1, &pragma, nil) == SQLITE_OK,
              sqlite3_step(pragma) == SQLITE_ROW
        else { return status }
        longestWait = sqlite3_column_int(pragma, 0)
        handleWaits()
        return status
    }

    // MARK: Stopping

    /// Interrupts what the connection runs. False once it has closed.
    @discardableResult
    func interrupt() -> Bool {
        closed.withLock { isClosed in
            if !isClosed { sqlite3_interrupt(db) }
            return !isClosed
        }
    }

    /// The close itself runs after the lock is given back: the last close
    /// of a database in WAL mode writes its checkpoint
    /// (https://www.sqlite.org/wal.html#ckpt), and a cancel from the main
    /// actor would wait for that. An interrupt that found the flag unset
    /// held the lock while it ran, so it has returned by then.
    func close() {
        let isFirst = closed.withLock { isClosed in
            defer { isClosed = true }
            return !isClosed
        }
        if isFirst { sqlite3_close_v2(db) }
    }

    /// Lets a cancel of `statement` end it until `release()`. False when it
    /// was cancelled before its first step, and is not to be stepped.
    /// `sqlite3_interrupt` also ends statements that are half read, and those
    /// that start before these are over
    /// (https://www.sqlite.org/c3ref/interrupt.html), so it is for one that is
    /// alone. The progress handler ends any, but SQLite does not ask it
    /// within one long step, such as the count of a table's rows (verified
    /// against the system SQLite 3.54.0). A cancel between the check here
    /// and the first step is lost to the interrupt, which SQLite clears when
    /// nothing runs, and is left to the handler.
    ///
    /// A statement that was cancelled between two of its steps is ended the
    /// same way and stepped once more. Left as it is, a write would stay:
    /// one with RETURNING has changed every row by its first step
    /// (https://www.sqlite.org/lang_returning.html), and SQLite undoes it
    /// only when it ends the statement itself.
    func hold(_ statement: StatementTurn, stepping stmt: OpaquePointer) -> Bool {
        self.statement = statement
        var other = sqlite3_next_stmt(db, nil)
        while let next = other, next == stmt || sqlite3_stmt_busy(next) == 0 { other = sqlite3_next_stmt(db, next) }
        if other == nil { alone.withLock { $0 = statement } }
        sqlite3_progress_handler(db, 1000, { context in
            guard let context else { return 0 }
            return Unmanaged<StatementTurn>.fromOpaque(context).takeUnretainedValue().isCancelled ? 1 : 0
        }, Unmanaged.passUnretained(statement).toOpaque())
        guard statement.isCancelled else { return true }
        guard sqlite3_stmt_busy(stmt) != 0 else { return false }
        if other == nil { interrupt() }
        return true
    }

    func release() {
        statement = nil
        alone.withLock { $0 = nil }
        sqlite3_progress_handler(db, 0, nil, nil)
    }

    func interrupt(_ statement: StatementTurn) {
        alone.withLock { if $0 === statement { interrupt() } }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public actor SQLiteConnection: DriverConnection, TransactionStateReporting, ParameterBinding {
    public nonisolated let id = UUID()
    nonisolated let handle: SQLiteHandle
    /// SQLite works on the thread that calls it, and sleeps there while it
    /// waits for a lock (https://www.sqlite.org/c3ref/busy_timeout.html). The
    /// cooperative pool that all tasks share has one thread per core, and what
    /// ends a statement is a task as well. So the actor runs on a queue of its
    /// own, which has a thread only while there is something to do.
    private nonisolated let queue = DispatchSerialQueue(label: "dev.berrydb.sqlite.connection")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    /// Registered before the database opens, removed once it is closed.
    private nonisolated let relatedItems: SQLiteRelatedItems?
    private var isClosed = false
    private let isReadOnly: Bool
    /// Set by `limitValues(toBytes:)`.
    private var largestRow: Int?

    /// Batch size pushed to the stream, so a large result is never buffered whole.
    static let batchSize = 500
    /// A batch of large values is handed on before it has that many rows.
    static let batchBytes = 1 << 20

    /// With `isReadOnly` every statement of `execute(_:)` runs while
    /// `PRAGMA query_only` is on. The file is still opened for writing: a
    /// connection opened read-only cannot bring a database in WAL mode, or
    /// one left by a crash, into a state it can read
    /// (https://www.sqlite.org/wal.html#read_only_databases).
    public init(path: String, isReadOnly: Bool = false) throws {
        try self.init(path: path, registrar: .sandboxed, isReadOnly: isReadOnly)
    }

    /// `registrar` nil skips the related-item presenters entirely.
    init(path: String, registrar: SQLiteRelatedItems.Registrar?, isReadOnly: Bool = false) throws {
        self.isReadOnly = isReadOnly
        let relatedItems = registrar.flatMap { SQLiteRelatedItems(databasePath: path, registrar: $0) }
        var db: OpaquePointer?
        // Open read-write (no CREATE — open an existing file); fall back to read-only.
        var rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil)
        if rc != SQLITE_OK {
            sqlite3_close_v2(db)
            db = nil
            rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        }
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open file"
            sqlite3_close_v2(db)
            relatedItems?.remove()
            throw DriverError.connectionFailed(message)
        }
        self.handle = SQLiteHandle(db: db)
        // Finds a damaged page when it is read, before anything follows its
        // contents (https://www.sqlite.org/security.html). Reading a table of
        // 2,000,000 rows took about 3% longer with SQLite 3.54.0. Two other
        // settings listed there are left as the library has them. Without
        // trusted_schema a view over FTS5 or over pragma_table_info() cannot
        // be read. The defensive mode is on already in the SQLite of macOS
        // 27.3 (sqlite3_db_config with SQLITE_DBCONFIG_DEFENSIVE gives 1),
        // and where it is not, query_only refuses the same writes on a
        // read-only connection.
        sqlite3_exec(db, "PRAGMA cell_size_check = ON", nil, nil, nil)
        self.relatedItems = relatedItems
    }

    /// As the init, for a task. In the sandbox that can block its thread until
    /// the deadline of `registrar` has passed.
    static func open(
        path: String, registrar: SQLiteRelatedItems.Registrar? = .sandboxed, isReadOnly: Bool = false
    ) async throws -> SQLiteConnection {
        try await DispatchQueue(label: "dev.berrydb.sqlite.open").answer {
            try SQLiteConnection(path: path, registrar: registrar, isReadOnly: isReadOnly)
        }
    }

    /// A connection dropped without `close()` still unregisters its
    /// presenters: the file coordinator keeps a registered presenter, and so
    /// the related-file access, until it is removed. `relatedItems` is a
    /// nonisolated, Sendable constant and `remove()` is safe to repeat, so
    /// the nonisolated deinit may call it.
    deinit {
        relatedItems?.remove()
    }

 // MARK: - Execute

    public nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        StatementTurn.stream(stop: { self.handle.interrupt($0) }) { statement, continuation in
            await self.run(sql: sql, statement: statement, continuation: continuation)
        }
    }

    public nonisolated func execute(
        _ sql: String, binding: [TypedParameter], in database: String?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        StatementTurn.stream(stop: { self.handle.interrupt($0) }) { statement, continuation in
            await self.run(
                sql: sql, parameters: binding.map(\.value), statement: statement, continuation: continuation
            )
        }
    }

    private func run(
        sql: String, parameters: [SQLParameter] = [], statement: StatementTurn,
        continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async {
        guard !isClosed else {
            continuation.finish(throwing: DriverError.notConnected)
            return
        }
        do { try StatementText.handOver(sql) } catch { return continuation.finish(throwing: error) }
        let clock = ContinuousClock()
        let started = clock.now
        let db = handle.db
        if isReadOnly, let failure = turnOnQueryOnly() {
            continuation.finish(throwing: failure)
            return
        }

        let text = (sql as NSString).utf8String
        var remaining = text
        let namesWait = strcasestr(sql, "busy_timeout") != nil
        // Run each statement in the SQL string in turn (split via the tail pointer).
        defer { statement.end() }
        defer { handle.statement = nil }
        while let cursor = remaining, cursor.pointee != 0 {
            guard statement.begin() else {
                continuation.finish(throwing: DriverError.cancelled)
                return
            }
            var stmt: OpaquePointer?
            var tail: UnsafePointer<CChar>?
            // It can wait for a lock while it is compiled too: SQLite reads
            // the schema then.
            handle.statement = statement
            let rc = handle.compile(namingTheWait: namesWait) { sqlite3_prepare_v2(db, cursor, -1, &stmt, &tail) }
            remaining = tail

            guard rc == SQLITE_OK else {
                continuation.finish(throwing: currentError(db, compiling: strlen(cursor), at: text.map { cursor - $0 } ?? 0))
                return
            }
            guard let stmt else { continue }   // whitespace/comment
            defer { sqlite3_finalize(stmt) }
            if !parameters.isEmpty {
                do {
                    try bind(parameters, to: stmt, db)
                } catch {
                    continuation.finish(throwing: error)
                    return
                }
            }
            guard await step(
                stmt, of: statement, db: db, clock: clock, started: started, continuation: continuation
            ) else { return }
        }
        continuation.finish()
    }

    /// Steps one prepared statement to its end, yielding its columns, its
    /// rows in batches and its statistics. Returns false once it has finished
    /// `continuation` with the statement's error.
    private func step(
        _ stmt: OpaquePointer,
        of statement: StatementTurn,
        db: OpaquePointer,
        clock: ContinuousClock,
        started: ContinuousClock.Instant,
        continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async -> Bool {
        let columnCount = Int(sqlite3_column_count(stmt))
        if columnCount > 0 {
            var metas: [ColumnMeta] = []
            metas.reserveCapacity(columnCount)
            for i in 0..<columnCount {
                let name = sqlite3_column_name(stmt, Int32(i)).map { String(cString: $0) } ?? "col\(i)"
                let type = sqlite3_column_decltype(stmt, Int32(i)).map { String(cString: $0) } ?? ""
                metas.append(ColumnMeta(name: name, declaredType: type))
            }
            continuation.yield(.columns(metas))
        }

        var batch: [[BerryValue]] = []
        batch.reserveCapacity(Self.batchSize)
        var held = 0
        defer { handle.release() }
        guard handle.hold(statement, stepping: stmt) else {
            continuation.finish(throwing: DriverError.cancelled)
            return false
        }
        stepLoop: while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                if let largestRow, heldBytes(stmt, columnCount: columnCount) > largestRow {
                    continuation.finish(throwing: DriverError.queryFailed(message: "row too big", code: SQLITE_TOOBIG))
                    return false
                }
                let row = readRow(stmt, columnCount: columnCount)
                held += row.reduce(0) { $0 + $1.heldBytes }
                batch.append(row)
                if batch.count >= Self.batchSize || held >= Self.batchBytes {
                    continuation.yield(.rows(batch))
                    batch.removeAll(keepingCapacity: true)
                    held = 0
                    // Yield the actor so close or another statement can slip
                    // in between batches, but not behind an interrupt, which
                    // would end that one too.
                    handle.release()
                    if !statement.isCancelled { await Task.yield() }
                    // A close that slipped in leaves the connection to
                    // SQLite until this statement is finalized
                    // (https://www.sqlite.org/c3ref/close.html). The read
                    // ends here: no interrupt is sent to a closed handle,
                    // SQLite 3.54.0 ignores a progress handler set on one,
                    // and the next statement of the text would be prepared
                    // on a connection that the finalize has freed.
                    guard !isClosed else {
                        continuation.finish(throwing: DriverError.notConnected)
                        return false
                    }
                    _ = handle.hold(statement, stepping: stmt)
                }
            case SQLITE_DONE:
                break stepLoop
            default:
                if !batch.isEmpty { continuation.yield(.rows(batch)) }
                continuation.finish(throwing: currentError(db))
                return false
            }
        }
        if !batch.isEmpty { continuation.yield(.rows(batch)) }

        let affected: Int64? = columnCount == 0 ? sqlite3_changes64(db) : nil
        continuation.yield(.complete(QueryStats(
            rowsAffected: affected,
            duration: clock.now - started
        )))
        return true
    }

    /// The size of the texts and blobs of the row, before any is copied. A
    /// number is not asked for its length, which would turn it into a text
    /// (https://www.sqlite.org/c3ref/column_blob.html).
    private func heldBytes(_ stmt: OpaquePointer, columnCount: Int) -> Int {
        (0..<Int32(columnCount)).reduce(0) { held, col in
            let type = sqlite3_column_type(stmt, col)
            guard type == SQLITE_TEXT || type == SQLITE_BLOB else { return held }
            return held + Int(sqlite3_column_bytes(stmt, col))
        }
    }

    private func readRow(_ stmt: OpaquePointer, columnCount: Int) -> [BerryValue] {
        var row: [BerryValue] = []
        row.reserveCapacity(columnCount)
        for i in 0..<columnCount {
            let col = Int32(i)
            switch sqlite3_column_type(stmt, col) {
            case SQLITE_INTEGER:
                row.append(.int(sqlite3_column_int64(stmt, col)))
            case SQLITE_FLOAT:
                row.append(.double(sqlite3_column_double(stmt, col)))
            case SQLITE_TEXT:
                // By its length, since a text can hold a NUL
                // (https://www.sqlite.org/nulinstr.html). That is known in
                // UTF-8 once the text has been asked for.
                let start = sqlite3_column_text(stmt, col)
                let bytes = UnsafeBufferPointer(start: start, count: Int(sqlite3_column_bytes(stmt, col)))
                row.append(.text(String(decoding: bytes, as: UTF8.self)))
            case SQLITE_BLOB:
                let count = Int(sqlite3_column_bytes(stmt, col))
                let data = sqlite3_column_blob(stmt, col).map { Data(bytes: $0, count: count) } ?? Data()
                row.append(.bytes(data))
            default:
                row.append(.null)
            }
        }
        return row
    }

    /// SQLITE_INTERRUPT → `.cancelled` so the conformance suite can classify it.
    /// A wait for a lock that was stopped ends as one that ran out does.
    /// `length` bytes did not compile, `offset` bytes into the text given.
    private func currentError(_ db: OpaquePointer, compiling length: Int? = nil, at offset: Int = 0) -> DriverError {
        let code = sqlite3_errcode(db)
        let message = String(cString: sqlite3_errmsg(db))
        if code == SQLITE_INTERRUPT || code == SQLITE_BUSY && handle.isStopped { return .cancelled }
        var fields = ServerErrorFields()
        fields.code = SQLiteErrorName.name(ofExtendedCode: sqlite3_extended_errcode(db))
        fields.isStop = fields.isSQLiteLock
        if let length { fields.place = Self.place(of: message, inTextOf: length, at: offset, db) }
        return .queryFailed(message: message, code: code, fields: fields)
    }

    /// SQLite knows the place of most errors in a text it could not compile,
    /// but not of a missing table or of a column that is only written to
    /// (https://www.sqlite.org/c3ref/errcode.html). Those it names.
    private static func place(of message: String, inTextOf length: Int, at offset: Int, _ db: OpaquePointer) -> ErrorPlace? {
        let found = sqlite3_error_offset(db)
        if found >= 0 { return .utf8(offset + Int(found)) }
        if message == "incomplete input" { return .utf8(offset + length) }
        return ErrorPlace(sqliteMessage: message)
    }

    // MARK: - Control

    public nonisolated func cancelCurrentQuery() {
        handle.interrupt()
    }

    public func setDatabase(_ name: String) async throws {
        throw DriverError.unsupported("SQLite has a single database per connection")
    }

    public nonisolated var introspector: any Introspector {
        SQLiteIntrospector(connection: self)
    }

    public func ping() async -> Bool { !isClosed }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        handle.close()
        relatedItems?.remove()
    }

    // MARK: - TransactionStateReporting

    /// Read from SQLite's autocommit mode, which BEGIN turns off and a
    /// COMMIT, a ROLLBACK or an error that rolls the transaction back turns
    /// on again (https://www.sqlite.org/c3ref/get_autocommit.html). An
    /// interrupted INSERT, UPDATE or DELETE is such an error
    /// (https://www.sqlite.org/c3ref/interrupt.html).
    public func serverTransactionState() -> ServerTransactionState {
        guard !isClosed else { return .unknown }
        return sqlite3_get_autocommit(handle.db) == 0 ? .open : .none
    }

    // MARK: - Internal query for introspection (synchronous, small results)

    /// - Parameter report: gets the steps of a full scan that an error or an
    ///   interrupt ended. In the scan of one table each step is a row
    ///   (https://www.sqlite.org/c3ref/c_stmtstatus_counter.html).
    func queryAll(
        _ sql: String, binds: [String] = [], reportingScanTo report: (@Sendable (_ rows: Int64, _ isComplete: Bool) -> Void)? = nil
    ) throws -> [[BerryValue]] {
        guard !isClosed else { throw DriverError.notConnected }
        try StatementText.handOver(sql)
        let db = handle.db
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw currentError(db)
        }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in binds.enumerated() {
            sqlite3_bind_text(stmt, Int32(index + 1), value, -1, SQLITE_TRANSIENT)
        }
        let columnCount = Int(sqlite3_column_count(stmt))
        var rows: [[BerryValue]] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: rows.append(readRow(stmt, columnCount: columnCount))
            case SQLITE_DONE: return rows
            default:
                let error = currentError(db)
                let steps = sqlite3_stmt_status(stmt, SQLITE_STMTSTATUS_FULLSCAN_STEP, 0)
                if steps > 0 { report?(Int64(steps), false) }
                throw error
            }
        }
    }

    /// The table and column behind each result column of `sql`, nil for one
    /// that has none. The statement is compiled and never stepped.
    func describe(_ sql: String) throws -> [(table: String, column: String)?] {
        guard !isClosed else { throw DriverError.notConnected }
        try StatementText.handOver(sql)
        let db = handle.db
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw currentError(db) }
        defer { sqlite3_finalize(stmt) }
        return (0..<sqlite3_column_count(stmt)).map { index in
            guard let table = sqlite3_column_table_name(stmt, index), let column = sqlite3_column_origin_name(stmt, index) else { return nil }
            return (String(cString: table), String(cString: column))
        }
    }
}

extension SQLiteConnection: ValueSizeLimiting {
    /// The limit counts for a value a function makes as well
    /// (https://www.sqlite.org/c3ref/c_limit_attached.html).
    public func limitValues(toBytes bytes: Int) {
        guard !isClosed else { return }
        largestRow = bytes
        sqlite3_limit(handle.db, SQLITE_LIMIT_LENGTH, Int32(clamping: bytes))
    }
}

// MARK: - Read-only statements

/// `PRAGMA query_only` makes SQLite refuse every change to the database file
/// with SQLITE_READONLY (https://www.sqlite.org/pragma.html#pragma_query_only).
extension SQLiteConnection: ReadOnlyExecuting {
    public func prepareReadOnly() async throws {
        do {
            _ = try queryAll("PRAGMA query_only = ON")
            let mode = try queryAll("PRAGMA query_only")
            guard mode == [[.int(1)]] else {
                throw DriverError.readOnlyUnavailable("PRAGMA query_only did not read back as on")
            }
        } catch let error as DriverError {
            if case .readOnlyUnavailable = error { throw error }
            throw DriverError.readOnlyUnavailable(error.localizedDescription)
        }
    }

    /// These take the name of a table or an index and return rows about it
    /// (https://www.sqlite.org/pragma.html). Every other argument counts as
    /// a new value of a setting.
    static let pragmasThatDescribe: Set<String> = [
        "table_info", "table_xinfo", "index_list", "index_info", "index_xinfo", "foreign_key_list",
    ]

    private static func namesWhatToRead(pragma name: UnsafePointer<CChar>?) -> Bool {
        guard let name else { return false }
        return pragmasThatDescribe.contains(String(cString: name).lowercased())
    }

    private func turnOnQueryOnly() -> DriverError? {
        sqlite3_exec(handle.db, "PRAGMA query_only = ON", nil, nil, nil) == SQLITE_OK
            ? nil : .readOnlyUnavailable(String(cString: sqlite3_errmsg(handle.db)))
    }

    /// SQLite has no per-statement time limit; `timeout` is left to the
    /// caller, who cancels.
    public nonisolated func executeReadOnly(_ sql: String, timeout: Duration) -> AsyncThrowingStream<ResultEvent, Error> {
        executeReadOnly(sql, parameters: [], timeout: timeout)
    }

    public nonisolated func executeReadOnly(
        _ sql: String,
        parameters: [SQLParameter],
        timeout: Duration
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        StatementTurn.stream(stop: { self.handle.interrupt($0) }) { statement, continuation in
            guard statement.begin() else { return continuation.finish(throwing: DriverError.cancelled) }
            defer { statement.end() }
            await self.runReadOnly(sql: sql, parameters: parameters, statement: statement, continuation: continuation)
        }
    }

    /// A text the allowlist refuses (`ReadOnlyAllowlist.sqlite`) never
    /// reaches the database: `PRAGMA query_only = OFF` would turn the mode
    /// off, and ATTACH runs while the mode is on.
    private func runReadOnly(
        sql: String, parameters: [SQLParameter], statement: StatementTurn,
        continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async {
        if let refusal = ReadOnlyAllowlist.sqlite.refusal(of: sql) {
            continuation.finish(throwing: refusal)
            return
        }
        guard !isClosed else {
            continuation.finish(throwing: DriverError.notConnected)
            return
        }
        do { try StatementText.handOver(sql) } catch { return continuation.finish(throwing: error) }
        let db = handle.db
        // Set again before every statement: `execute` can have turned the
        // mode off on this connection since.
        if let failure = turnOnQueryOnly() {
            continuation.finish(throwing: failure)
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        // Asked while a text is compiled, when some settings already change,
        // also behind EXPLAIN. Statements that SQLite compiles for itself
        // later, as pragma_table_info() does with its argument, are not asked
        // about. For a PRAGMA the names are its own and its argument
        // (https://www.sqlite.org/c3ref/c_alter_table.html).
        sqlite3_set_authorizer(db, { _, action, name, argument, _, _ in
            let isSetting = action == SQLITE_PRAGMA && argument != nil && !SQLiteConnection.namesWhatToRead(pragma: name)
            return isSetting || action == SQLITE_ATTACH || action == SQLITE_DETACH ? SQLITE_DENY : SQLITE_OK
        }, nil)
        handle.statement = statement
        defer { handle.statement = nil }
        let (stmt, hasMore, rc) = Self.compileWithCurrentSchema(sql, in: db)
        sqlite3_set_authorizer(db, nil, nil)
        defer { sqlite3_finalize(stmt) }
        guard rc != SQLITE_AUTH else {
            continuation.finish(throwing: DriverError.queryFailed(
                message: "The read-only connection attaches no database and changes no setting.", code: nil
            ))
            return
        }
        guard rc == SQLITE_OK else {
            continuation.finish(throwing: currentError(db, compiling: sql.utf8.count))
            return
        }
        guard !hasMore else {
            continuation.finish(throwing: DriverError.queryFailed(
                message: "The read-only connection runs one statement at a time, and this text holds more than one.",
                code: nil
            ))
            return
        }
        guard let stmt else {
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: clock.now - started)))
            continuation.finish()
            return
        }
        do {
            try bind(parameters, to: stmt, db)
        } catch {
            continuation.finish(throwing: error)
            return
        }
        guard await step(
            stmt, of: statement, db: db, clock: clock, started: started, continuation: continuation
        ) else { return }
        continuation.finish()
    }

    private func bind(_ parameters: [SQLParameter], to stmt: OpaquePointer, _ db: OpaquePointer) throws {
        if let refusal = Self.placeholderRefusal(stmt) { throw refusal }
        // An unbound placeholder reads as NULL (https://www.sqlite.org/c3ref/bind_blob.html),
        // so a count that does not match is refused instead of run.
        let placeholders = Int(sqlite3_bind_parameter_count(stmt))
        guard placeholders == parameters.count else {
            throw DriverError.placeholderCountMismatch(placeholders: placeholders, parameters: parameters.count)
        }
        for (offset, parameter) in parameters.enumerated() {
            let index = Int32(offset + 1)
            // SQLite has no boolean type (https://www.sqlite.org/datatype3.html#boolean_datatype), hence 0/1.
            let rc: Int32 = switch parameter {
            case .null: sqlite3_bind_null(stmt, index)
            case .bool(let value): sqlite3_bind_int64(stmt, index, value ? 1 : 0)
            case .int(let value): sqlite3_bind_int64(stmt, index, value)
            case .double(let value): sqlite3_bind_double(stmt, index, value)
            // With its byte length, so a NUL inside the text does not end it.
            case .text(let value):
                sqlite3_bind_text64(stmt, index, value, sqlite3_uint64(value.utf8.count), SQLITE_TRANSIENT, UInt8(SQLITE_UTF8))
            }
            guard rc == SQLITE_OK else { throw currentError(db) }
        }
    }

    /// `compile`, a request for a plan against the schema the file has now.
    /// SQLite compiles against the schema it holds in memory, and compares
    /// that with the file each time a statement runs
    /// (https://www.sqlite.org/pragma.html#pragma_schema_version). An EXPLAIN
    /// does not read the file, so after a CREATE INDEX on the session's
    /// connection this one would go on planning without the index. A read
    /// runs first then; the read of the pragma itself does not compare
    /// (verified against SQLite 3.54.0). Where another connection locks the
    /// file, the read fails and the plan follows the schema in memory.
    private static func compileWithCurrentSchema(
        _ sql: String, in db: OpaquePointer
    ) -> (stmt: OpaquePointer?, hasMore: Bool, rc: Int32) {
        let compiled = compile(sql, in: db)
        guard let stmt = compiled.stmt, sqlite3_stmt_isexplain(stmt) != 0 else { return compiled }
        sqlite3_finalize(stmt)
        sqlite3_exec(db, "SELECT 1 FROM sqlite_master LIMIT 1", nil, nil, nil)
        return compile(sql, in: db)
    }

    /// The first statement of `sql`, and whether another one follows it.
    private static func compile(
        _ sql: String, in db: OpaquePointer
    ) -> (stmt: OpaquePointer?, hasMore: Bool, rc: Int32) {
        // The tail pointer points into the text, so the text must stay alive
        // while the rest is checked.
        sql.withCString { text in
            var stmt: OpaquePointer?
            var tail: UnsafePointer<CChar>?
            let rc = sqlite3_prepare_v2(db, text, -1, &stmt, &tail)
            return (stmt, rc == SQLITE_OK && hasStatement(after: tail, in: db), rc)
        }
    }

    /// Nil when the parameters bind by position: every placeholder is a
    /// bare `?`, or every number up to the highest is used as `?NNN`.
    /// SQLite numbers `:name`, `@name` and `$name` by where each first
    /// appears, so in `SELECT $2, $1` the first value would go to `$2`, and
    /// `?2` alone makes two parameters, the first of which binds to nothing
    /// (https://www.sqlite.org/c3ref/bind_blob.html). A bare `?` takes the
    /// number after the largest one before it
    /// (https://www.sqlite.org/lang_expr.html#parameters); when no `?NNN`
    /// names that number it has no name, like an unused number
    /// (https://www.sqlite.org/c3ref/bind_parameter_name.html), and is
    /// refused with the gap it cannot be told from, while `SELECT ?, ?1`
    /// binds its one value to both.
    private static func placeholderRefusal(_ stmt: OpaquePointer) -> DriverError? {
        let count = sqlite3_bind_parameter_count(stmt)
        guard count > 0 else { return nil }
        var numbered: Int32 = 0
        for index in 1...count {
            guard let name = sqlite3_bind_parameter_name(stmt, index) else { continue }
            let bytes = String(cString: name).utf8
            guard bytes.first == UInt8(ascii: "?"), bytes.dropFirst().allSatisfy({ (0x30...0x39).contains($0) }) else {
                return .queryFailed(message: "Values are bound only to ? and ?NNN placeholders on SQLite.", code: nil)
            }
            numbered += 1
        }
        guard numbered == 0 || numbered == count else {
            return .queryFailed(
                message: "On SQLite, ?NNN placeholders must use every number from 1 to the highest, without a bare ?.",
                code: nil
            )
        }
        return nil
    }

    /// Whether `tail`, the text after the first statement, holds another
    /// statement. `sqlite3_prepare_v2` compiles only the first statement and
    /// points past it (https://www.sqlite.org/c3ref/prepare.html).
    /// Compiling is not free of effects: compiling a flag pragma such as
    /// `PRAGMA query_only = OFF` sets the flag on the connection then and
    /// there (verified against the system libsqlite3 3.51.0), which is why
    /// `runReadOnly` refuses a setting while it compiles. Whitespace and comments compile to no
    /// statement, and text that does not compile counts as a statement, so
    /// it is refused rather than skipped.
    static func hasStatement(after tail: UnsafePointer<CChar>?, in db: OpaquePointer) -> Bool {
        var cursor = tail
        while let current = cursor, current.pointee != 0 {
            var next: OpaquePointer?
            var rest: UnsafePointer<CChar>?
            let rc = sqlite3_prepare_v2(db, current, -1, &next, &rest)
            if let next {
                sqlite3_finalize(next)
                return true
            }
            if rc != SQLITE_OK { return true }
            guard let rest, rest != current else { return false }
            cursor = rest
        }
        return false
    }
}
