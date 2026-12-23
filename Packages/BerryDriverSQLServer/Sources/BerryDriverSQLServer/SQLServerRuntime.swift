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

    private static let log = Logger(subsystem: "dev.berrydb", category: "sqlserver")
    private var initialized = false

    /// Returns a `SQLServerHandle` (not a raw `OpaquePointer`, which isn't
    /// `Sendable` and can't cross this actor boundary) wrapping the newly
    /// opened `DBPROCESS`.
    func open(host: String, port: Int, username: String, password: String, appName: String) throws -> SQLServerHandle {
        if !initialized {
            dberrhandle(sqlServerErrorHandler)
            dbmsghandle(sqlServerMessageHandler)
            guard dbinit() == SUCCEED else {
                throw DriverError.connectionFailed("FreeTDS dbinit() failed")
            }
            // `dbopen()` below is a single blocking C call with no per-call
            // cancellation (see `SQLServerConnection.cancelCurrentQuery`'s
            // comment on why client-side Task cancellation can't interrupt
            // it), and this whole `open()` sequence is serialized on this
            // actor. Without a bound, a bad host/port that accepts-but-never-
            // responds (or a container still starting) hangs `dbopen()`
            // indefinitely and wedges every subsequent connection attempt for
            // the rest of the app session, not just the one that triggered
            // it. `dbsetlogintime` is process-global (applies to every
            // dbopen() from here on), so one call at init time is enough.
            _ = dbsetlogintime(15)
            initialized = true
        }
        let login = try Self.makeLogin(username: username, password: password, appName: appName)
        defer { dbloginfree(login) }

        SQLServerErrorBox.shared.clearMostRecent()
        guard let dbproc = dbopen(login, "\(host):\(port)") else {
            let message = SQLServerErrorBox.shared.takeMostRecent() ?? "Could not connect to \(host):\(port)"
            throw DriverError.connectionFailed(message)
        }
        // For a report of garbled text. The client charset is named as set on
        // the login: the Homebrew libsybdb does not export `dbgetcharset`,
        // which would read it back. SQL Server 2022 reported no server charset.
        let reported = dbservcharset(dbproc).map { String(cString: $0) } ?? ""
        let serverCharset = reported.isEmpty ? "not reported" : reported
        Self.log.info("Client charset \(Self.clientCharset, privacy: .public), server charset \(serverCharset, privacy: .public)")
        return SQLServerHandle(dbproc: dbproc)
    }

    /// A login record with everything `dbopen` needs; the caller frees it
    /// with `dbloginfree`. `setCharset` is the shim's wrapper, replaced only
    /// by a test.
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
        return login
    }
}

/// Correlates DB-Library's global error/message callbacks back to a Swift
/// error message. Two slots: `mostRecent` (read by `SQLServerRuntime.open`
/// immediately after a failed `dbopen()`, safe because `open()` is
/// actor-serialized so no other open() can be interleaving) and a
/// per-`dbproc`-keyed dictionary (read by an already-open connection's own
/// query methods, safe because a live `DBPROCESS` pointer is a stable,
/// unique key once `dbopen()` has actually returned it).
final class SQLServerErrorBox: @unchecked Sendable {
    static let shared = SQLServerErrorBox()
    private let lock = NSLock()
    private var mostRecent: String?
    private var perConnection: [UInt: String] = [:]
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

    /// The first error the server sent each connection since the last
    /// `clear(dbproc:)`. DB-Library reports a statement that fails after its
    /// column metadata as complete, so this is all that tells such a result
    /// from a whole one.
    private var serverErrors: [UInt: String] = [:]

    func recordServerError(dbproc: OpaquePointer, message: String) {
        lock.lock(); defer { lock.unlock() }
        let key = UInt(bitPattern: dbproc)
        if serverErrors[key] == nil { serverErrors[key] = message }
    }

    func takeServerError(dbproc: OpaquePointer) -> String? {
        lock.lock(); defer { lock.unlock() }
        return serverErrors.removeValue(forKey: UInt(bitPattern: dbproc))
    }

    func clearMostRecent() {
        lock.lock(); mostRecent = nil; lock.unlock()
    }

    func takeMostRecent() -> String? {
        lock.lock(); defer { lock.unlock() }
        let m = mostRecent
        mostRecent = nil
        return m
    }

    func record(dbproc: OpaquePointer?, message: String, number: Int32? = nil) {
        lock.lock()
        mostRecent = message
        if let dbproc {
            perConnection[UInt(bitPattern: dbproc)] = message
            if let note = number.flatMap(Note.init) { notes[UInt(bitPattern: dbproc), default: []].insert(note) }
        }
        lock.unlock()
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

    func take(dbproc: OpaquePointer) -> String? {
        lock.lock(); defer { lock.unlock() }
        return perConnection.removeValue(forKey: UInt(bitPattern: dbproc))
    }

    func clear(dbproc: OpaquePointer) {
        lock.lock(); defer { lock.unlock() }
        perConnection.removeValue(forKey: UInt(bitPattern: dbproc))
        serverErrors.removeValue(forKey: UInt(bitPattern: dbproc))
    }
}

/// Registered once via `dberrhandle` — must be a plain top-level `let`
/// closure capturing no context (C function pointer, not a Swift closure
/// with state). Returning 2 (`INT_CANCEL`) tells DB-Library to abandon the
/// operation and return control to the caller instead of DB-Library's own
/// default retry/prompt behavior, which has no meaning in a non-interactive
/// driver.
private let sqlServerErrorHandler: EHANDLEFUNC = { dbproc, severity, dberr, oserr, dberrstr, oserrstr in
    let message = dberrstr.map { String(cString: $0) } ?? "Unknown FreeTDS error (severity \(severity), dberr \(dberr))"
    SQLServerErrorBox.shared.record(dbproc: dbproc, message: message)
    return 2
}

/// Registered once via `dbmsghandle` — server messages (e.g. `PRINT`, `RAISERROR`)
/// arrive here, not through `dberrhandle`. Severity 0 covers informational
/// messages (e.g. a `USE <database>` confirmation) — not a real error, so
/// only severity > 0 is recorded as the connection's current error.
private let sqlServerMessageHandler: MHANDLEFUNC = { dbproc, msgno, msgstate, severity, msgtext, srvname, procname, line in
    guard severity > 0 else { return 0 }
    let message = msgtext.map { String(cString: $0) } ?? "Unknown FreeTDS message #\(msgno)"
    SQLServerErrorBox.shared.record(dbproc: dbproc, message: message, number: Int32(msgno))
    // Up to 10 a message is a notice or a warning
    // (https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-error-severities).
    if severity > 10, let dbproc {
        SQLServerErrorBox.shared.recordServerError(dbproc: dbproc, message: message)
    }
    return 0
}
