import BerryDriverKit
import CFreeTDS
import Foundation
import os

/// FreeTDS DB-Library is a process-global C API: `dbinit()` runs once per
/// process, and `dberrhandle`/`dbmsghandle` are process-wide function
/// pointers — C has no per-call captured context here, unlike a Swift
/// closure. This actor serializes the two operations that genuinely need
/// process-wide coordination: one-time init, and the login/open sequence.
/// Confirmed via a real spike (not assumed): FreeTDS's error handler can fire
/// with an in-progress DBPROCESS during `dbopen()` even when `dbopen()`
/// ultimately returns NULL, so two connections opening concurrently could
/// misattribute each other's connection error without this actor's
/// serialization. Once a connection is open, its own queries run
/// independently on its own actor (`SQLServerConnection`) — only the
/// init/open sequence itself needs this global lock.
actor SQLServerRuntime {
    static let shared = SQLServerRuntime()
    /// What FreeTDS converts character data to and from on the client side.
    static let clientCharset = "UTF-8"

    /// `dbopen()` blocks its thread for up to 15 seconds at each encryption
    /// level, so it does not run on the threads that all tasks share.
    private nonisolated let queue = DispatchSerialQueue(label: "dev.berrydb.sqlserver.sign-in")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private static let log = Logger(subsystem: "dev.berrydb", category: "sqlserver")
    private var initialized = false

    /// The process-wide set-up, once, before the first login.
    func prepare() throws {
        guard !initialized else { return }
        // First: `dbinit()` puts DB-Library's default error handler back
        // (FreeTDS 1.6.5 `src/dblib/dblib.c`). That one answers INT_EXIT for
        // a dead DBPROCESS, a NULL one and a timeout, and DB-Library then
        // calls exit(): a refused login or a lost connection would end the
        // app without a crash report.
        guard dbinit() == SUCCEED else {
            throw DriverError.connectionFailed("FreeTDS dbinit() failed")
        }
        dberrhandle(sqlServerErrorHandler)
        dbmsghandle(sqlServerMessageHandler)
        // `dbopen()` is a single blocking C call that nothing can stop: an
        // interrupt handler is set on a DBPROCESS, which it only returns.
        // And the whole `open()` sequence is serialized on this
        // actor. Without a bound, a bad host/port that accepts-but-never-
        // responds (or a container still starting) hangs `dbopen()`
        // indefinitely and wedges every subsequent connection attempt for
        // the rest of the app session, not just the one that triggered
        // it. `dbsetlogintime` is process-global (applies to every
        // dbopen() from here on), so one call at init time is enough.
        _ = dbsetlogintime(15)
        // FreeTDS puts these over the login record (`tds_fix_login` in
        // FreeTDS 1.6.6 `src/tds/config.c`). A protocol version below 7.1 has
        // no encryption at all, and the other two name another server.
        for name in ["TDSVER", "TDSHOST", "TDSPORT"] { unsetenv(name) }
        initialized = true
    }

    /// Returns a `SQLServerHandle` (not a raw `OpaquePointer`, which isn't
    /// `Sendable` and can't cross this actor boundary) wrapping the newly
    /// opened `DBPROCESS`. `directory` is where the files of the sign-in are
    /// kept while it lasts.
    func open(
        _ target: SQLServerTarget, username: String, password: String, appName: String,
        directory: URL = FileManager.default.temporaryDirectory
    ) throws -> SQLServerHandle {
        try prepare()
        let login = try Self.makeLogin(username: username, password: password, appName: appName)
        defer { dbloginfree(login) }
        let dbproc = try signIn(to: target, with: login, filesIn: directory)
        SQLServerErrorBox.shared.register(dbproc: dbproc)
        // For a report of garbled text. The client charset is named as set on
        // the login: the Homebrew libsybdb does not export `dbgetcharset`,
        // which would read it back. SQL Server 2022 reported no server charset.
        let reported = dbservcharset(dbproc).map { String(cString: $0) } ?? ""
        let serverCharset = reported.isEmpty ? "not reported" : reported
        Self.log.info("Client charset \(Self.clientCharset, privacy: .public), server charset \(serverCharset, privacy: .public)")
        return SQLServerHandle(dbproc: dbproc)
    }

    /// The settings file is one for the process. It is set, read by `dbopen`
    /// and taken away again without a suspension, so on this actor no other
    /// sign-in can see it.
    private func signIn(
        to target: SQLServerTarget, with login: OpaquePointer, filesIn directory: URL
    ) throws -> OpaquePointer {
        let trustRoots = try target.writeTrustRoots(in: directory)
        defer { if let trustRoots { KeychainTrustRoots.removeFile(trustRoots) } }
        let settings = Data(try target.settings(trustRootsPath: trustRoots?.path).utf8)
        let file = try ToolRunFile.write(settings, kind: SQLServerTarget.fileKind, in: directory)
        defer { ToolRunFile.remove(file) }
        cfreetds_dbsetifile(file.path)
        defer { cfreetds_dbsetifile(nil) }

        var failure: SQLServerErrorBox.LoginFailure?
        for level in target.encryptionLevels {
            // Cancelled while others signed in, or during the level before.
            try Task.checkCancellation()
            guard cfreetds_dbsetlencryption(login, level) == SUCCEED else {
                throw DriverError.connectionFailed("FreeTDS could not set the encryption level \(level)")
            }
            SQLServerErrorBox.shared.clearLogin()
            if let dbproc = dbopen(login, SQLServerTarget.section) { return dbproc }
            failure = SQLServerErrorBox.shared.takeLogin()
            guard SQLServerTarget.goesOn(after: failure) else { break }
        }
        throw DriverError.connectionFailed(target.message(for: failure))
    }

    /// A login record with everything `dbopen` needs but the server and the
    /// encryption level; the caller frees it with `dbloginfree`. `setCharset`
    /// is the shim's wrapper, replaced only by a test.
    static func makeLogin(
        username: String, password: String, appName: String,
        setCharset: (OpaquePointer, String) -> RETCODE = { cfreetds_dbsetlcharset($0, $1) }
    ) throws -> OpaquePointer {
        guard let login = dblogin() else {
            throw DriverError.connectionFailed("FreeTDS dblogin() failed")
        }
        cfreetds_dbsetluser(login, username)
        cfreetds_dbsetlpwd(login, password)
        cfreetds_dbsetlapp(login, appName)
        // The driver hands `dbcmd` Swift strings as UTF-8 and decodes every
        // character column as UTF-8, so FreeTDS must convert between the
        // server and UTF-8. Without a client charset FreeTDS converts to and
        // from ISO-8859-1 (https://www.freetds.org/userguide/freetdsconf.html):
        // observed against SQL Server 2022, each byte of a UTF-8 sequence
        // reached an NVARCHAR column as its own UTF-16 code unit. A charset set
        // on the login takes precedence over freetds.conf and the environment
        // (`tds_read_config_info` in FreeTDS 1.6.5 `src/tds/config.c` applies
        // the login last). FreeTDS 1.6.5 sends UTF-16 rather than UCS-2 unless
        // configured otherwise (`tds_alloc_login` in `src/tds/mem.c` sets
        // `use_utf16`), so characters outside the Basic Multilingual Plane
        // convert too. A failure here would bring the ISO-8859-1 conversion
        // back, so it fails the connection instead.
        guard setCharset(login, clientCharset) == SUCCEED else {
            dbloginfree(login)
            throw DriverError.connectionFailed("FreeTDS could not set the client charset to \(clientCharset)")
        }
        // The protocol of SQL Server 2008 and later. Without it the version
        // FreeTDS was built with counts, and one below 7.1 cannot encrypt.
        guard dbsetlversion(login, BYTE(DBVERSION_73)) == SUCCEED else {
            dbloginfree(login)
            throw DriverError.connectionFailed("FreeTDS could not set the protocol version")
        }
        return login
    }
}

/// Correlates DB-Library's global error/message callbacks back to a Swift
/// error message. Two slots: one for the login in progress, read by
/// `SQLServerRuntime.open` after a failed `dbopen()`, which is safe because
/// `open()` is actor-serialized, and one per registered DBPROCESS, read by
/// the connection that owns it. DB-Library also reports the errors of a login
/// with a DBPROCESS, but frees that one itself when the login fails, and a
/// later one can have the same address. So a DBPROCESS has a slot only from
/// `register` to `forget`.
final class SQLServerErrorBox: @unchecked Sendable {
    static let shared = SQLServerErrorBox()
    private let lock = NSLock()

    struct Message: Equatable {
        let text: String
        /// Zero for a text of the library.
        var number: Int32 = 0
        var fields: ServerErrorFields?

        var error: DriverError { .queryFailed(message: text, code: number == 0 ? nil : number, fields: fields) }
    }

    private struct Slot {
        var message: Message?
        /// The server refused something, and `message` says what.
        var isServerError = false
        /// See `LoginFailure`.
        var code: Int32 = 0
        var isConsequence = false
    }

    /// Why a login failed.
    struct LoginFailure: Equatable {
        let text: String
        /// The number of an error of the library (`sybdb.h`), zero for one of
        /// the server.
        var code: Int32 = 0
        /// `text` only says that the login failed.
        var isUnexplained = false
    }

    private var login = Slot()
    private var perConnection: [UInt: Slot] = [:]
    /// The registered connections whose session the server said it ends.
    private var ended: Set<UInt> = []
    /// Messages known by their number, since the text depends on the login's
    /// language
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors-0-to-999,
    /// https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors-1000-to-1999).
    enum Note: Int32 {
        /// "%ls permission denied in database '%.*ls'."
        case databasePermissionDenied = 262
        /// "Lock request time out period exceeded."
        case lockTimeout = 1222
    }

    /// The noted messages each connection was sent since `clearNotes`.
    private var notes: [UInt: Set<Note>] = [:]

    /// The first error the server sent each registered connection since the
    /// last `clear(dbproc:)`. DB-Library reports a statement that fails after
    /// its column metadata as complete, so this is all that tells such a
    /// result from a whole one. It is also the cause where the last one only
    /// refers to it ("See previous errors", 1750). Not part of `Slot`, which
    /// a later message replaces.
    private var serverErrors: [UInt: Message] = [:]

    func takeServerError(dbproc: OpaquePointer) -> Message? {
        lock.withLock { serverErrors.removeValue(forKey: UInt(bitPattern: dbproc)) }
    }

    func clearLogin() {
        lock.withLock { login = Slot() }
    }

    func takeLogin() -> LoginFailure? {
        lock.withLock {
            defer { login = Slot() }
            let slot = login
            return slot.message.map { LoginFailure(text: $0.text, code: slot.code, isUnexplained: slot.isConsequence) }
        }
    }

    func register(dbproc: OpaquePointer) {
        lock.withLock {
            perConnection[UInt(bitPattern: dbproc)] = Slot()
            notes.removeValue(forKey: UInt(bitPattern: dbproc))
            ended.remove(UInt(bitPattern: dbproc))
            serverErrors.removeValue(forKey: UInt(bitPattern: dbproc))
        }
    }

    /// Called before `dbclose`, which reports nothing (`tds_disconnect` in
    /// FreeTDS 1.6.5 `src/tds`), because the address can be in use again as
    /// soon as it returns.
    func forget(dbproc: OpaquePointer) {
        lock.withLock {
            perConnection.removeValue(forKey: UInt(bitPattern: dbproc))
            notes.removeValue(forKey: UInt(bitPattern: dbproc))
            ended.remove(UInt(bitPattern: dbproc))
            serverErrors.removeValue(forKey: UInt(bitPattern: dbproc))
        }
    }

    /// A message of the server. Above severity 10 it is an error
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-error-severities),
    /// and from 20 on it ends the session in most cases. The server can finish its answer
    /// first and close the connection after it, as SQL Server 2022 and 2025 do
    /// with error 596 for a `KILL` during a statement, so DB-Library finds out
    /// only with the next statement.
    func recordServer(
        dbproc: OpaquePointer?, message text: String, severity: Int32, number: Int32, fields: ServerErrorFields? = nil
    ) {
        // An aggregate left out NULL: no reason for anything that fails later
        // (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-ansi-warnings-transact-sql).
        guard number != 8153 else { return }
        let message = Message(text: text, number: number, fields: fields)
        record(dbproc) { slot in slot = Slot(message: message, isServerError: severity > 10) }
        guard let dbproc else { return }
        lock.withLock {
            guard perConnection[UInt(bitPattern: dbproc)] != nil else { return }
            if severity > 10, serverErrors[UInt(bitPattern: dbproc)] == nil {
                serverErrors[UInt(bitPattern: dbproc)] = message
            }
            if severity >= 20 { ended.insert(UInt(bitPattern: dbproc)) }
            if let note = Note(rawValue: number) { notes[UInt(bitPattern: dbproc), default: []].insert(note) }
        }
    }

    /// Whether the server has said that it ends the session.
    func hasEnded(dbproc: OpaquePointer) -> Bool {
        lock.withLock { ended.contains(UInt(bitPattern: dbproc)) }
    }

    /// An error of the library itself. It does not replace an error of the
    /// server, which is its cause: DB-Library reports "TDS server connection
    /// failed" after a login the server refused with a reason of its own.
    /// `isConsequence` marks a text that only says that an earlier error
    /// ended the login or the connection.
    func recordLibrary(dbproc: OpaquePointer?, message: String, code: Int32 = 0, isConsequence: Bool) {
        record(dbproc) { slot in
            guard !slot.isServerError, !isConsequence || slot.message == nil else { return }
            slot = Slot(message: Message(text: message), code: code, isConsequence: isConsequence)
        }
    }

    private func record(_ dbproc: OpaquePointer?, _ change: (inout Slot) -> Void) {
        lock.withLock {
            if let dbproc, var slot = perConnection[UInt(bitPattern: dbproc)] {
                change(&slot)
                perConnection[UInt(bitPattern: dbproc)] = slot
            } else {
                change(&login)
            }
        }
    }

    /// Whether the server has sent the message since the last call.
    /// `clear(dbproc:)` leaves this as it is, because reading the rest of a
    /// failed batch clears.
    func takeNote(_ note: Note, dbproc: OpaquePointer) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return notes[UInt(bitPattern: dbproc)]?.remove(note) != nil
    }

    func clearNotes(dbproc: OpaquePointer) {
        lock.lock(); notes.removeValue(forKey: UInt(bitPattern: dbproc)); lock.unlock()
    }

    func take(dbproc: OpaquePointer) -> Message? {
        lock.withLock {
            let message = perConnection[UInt(bitPattern: dbproc)]?.message
            if message != nil { perConnection[UInt(bitPattern: dbproc)] = Slot() }
            return message
        }
    }

    func clear(dbproc: OpaquePointer) {
        _ = take(dbproc: dbproc)
        _ = takeServerError(dbproc: dbproc)
    }
}

/// Registered once via `dberrhandle` — must be a plain top-level `let`
/// closure capturing no context (C function pointer, not a Swift closure
/// with state). INT_CANCEL makes DB-Library abandon the operation and return
/// to the caller. It is the right answer to a timeout as well, which is the
/// bound on the login: no settings file with a query timeout is read.
/// INT_CANCEL then closes the connection (`tds_goodread` in FreeTDS 1.6.5
/// `src/tds/net.c`), INT_CONTINUE and INT_TIMEOUT wait on. For anything but a
/// timeout those two end the process, as INT_EXIT always does
/// (`_dblib_report_error` in `src/dblib/dblib.c`).
///
/// An interrupt is reported as a timeout too. INT_TIMEOUT then sends the
/// attention first (`tdserror` in `src/tds/util.c`).
let sqlServerErrorHandler: EHANDLEFUNC = { dbproc, severity, dberr, oserr, dberrstr, oserrstr in
    // Sent after every server message above severity 10, once the message
    // handler has had the message itself (`_dblib_handle_info_message` in
    // `src/dblib/dbutil.c`): "Check messages from the SQL Server".
    if dberr == SYBESMSG { return INT_CANCEL }
    if dberr == SYBETIME, SQLServerHandle.interrupts(dbproc) { return INT_TIMEOUT }
    let message = dberrstr.map { String(cString: $0) } ?? "Unknown FreeTDS error (severity \(severity), dberr \(dberr))"
    SQLServerErrorBox.shared.recordLibrary(
        dbproc: dbproc, message: message, code: dberr, isConsequence: dberr == SYBEFCON || dberr == SYBEDDNE
    )
    return INT_CANCEL
}

/// Registered once via `dbmsghandle` — server messages (e.g. `PRINT`, `RAISERROR`)
/// arrive here, not through `dberrhandle`. Severity 0 covers informational
/// messages (e.g. a `USE <database>` confirmation) — not a real error, so
/// only severity > 0 is recorded as the connection's current error.
let sqlServerMessageHandler: MHANDLEFUNC = { dbproc, msgno, msgstate, severity, msgtext, srvname, procname, line in
    guard severity > 0 else { return 0 }
    let message = msgtext.map { String(cString: $0) } ?? "Unknown FreeTDS message #\(msgno)"
    var fields = ServerErrorFields()
    fields.severity = Int(severity)
    fields.state = Int(msgstate)
    fields.isStop = msgno == SQLServerErrorBox.Note.lockTimeout.rawValue
    fields.isRefusal = sqlServerRefusals.contains(Int32(msgno))
    let procedure = procname.map { String(cString: $0) } ?? ""
    if procedure.isEmpty {
        fields.place = sqlServerPlace(of: Int32(msgno), in: message, line: Int(line))
    } else {
        fields.procedure = procedure
        fields.procedureLine = Int(line)
    }
    SQLServerErrorBox.shared.recordServer(
        dbproc: dbproc, message: message, severity: severity, number: Int32(msgno), fields: fields
    )
    return 0
}

/// Permission denied on an object (229), a column (230), for a statement
/// (262), for an action of the server (297), on a database or server scope
/// (300), and a login that may not enter a database (916)
/// (https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors-0-to-999).
let sqlServerRefusals: Set<Int32> = [229, 230, 262, 297, 300, 916]

/// The server names a line, and in quotes what is wrong there: the token for
/// a syntax error (102, 156), the name for a column (207) or an object (208)
/// that does not exist
/// (https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors-0-to-999).
func sqlServerPlace(of number: Int32, in message: String, line: Int) -> ErrorPlace? {
    guard line > 0 else { return nil }
    let quoted = message.firstIndex(of: "'").flatMap { open -> String? in
        let rest = message[message.index(after: open)...]
        return rest.lastIndex(of: "'").map { String(rest[..<$0]) }
    }
    return switch (number, quoted) {
    case (102, let token?), (156, let token?): .word(token, line: line)
    case (207, let name?), (208, let name?): .name(name, line: line)
    default: .word("", line: line)
    }
}
