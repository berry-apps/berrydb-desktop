import BerryDriverKit
import BerryTunnel
import Foundation
import SQLite3

public struct MCPLiveReadRequest: Sendable {
    public let profileID: UUID
    public let dialect: MCPSQLDialect
    public let sql: String
    public let parameters: [SQLParameter]
    /// Rows the caller wants at most; capped by the profile's limit.
    public let rowLimit: Int?

    public init(profileID: UUID, dialect: MCPSQLDialect, sql: String, parameters: [SQLParameter] = [], rowLimit: Int? = nil) {
        self.profileID = profileID
        self.dialect = dialect
        self.sql = sql
        self.parameters = parameters
        self.rowLimit = rowLimit
    }
}

/// A bounded live read. Its JSON stays within the profile's byte ceiling
/// when encoded with sorted keys and unescaped slashes
/// (`[.sortedKeys, .withoutEscapingSlashes]`), the settings
/// `MCPResultLimiter` measures with; escaping `/` as `\/` can exceed it.
public struct MCPLiveReadResult: Encodable, Equatable, Sendable {
    public let columns: [String]
    /// One array per row, aligned with `columns`; nil is SQL NULL.
    public let rows: [[String?]]
    public let rowCount: Int
    /// True when any row, cell or byte was left out.
    public let truncated: Bool
    /// True when the statement had more rows than were read.
    public let hasMoreRows: Bool
    public let truncatedCells: Int
    public let byteLimitReached: Bool
    public let elapsedMs: Int
    public let redactedColumns: [String]
    public let contentNotice = MCPDatabaseText.notice
}

public enum MCPLiveReadError: Error, Equatable, Sendable, CustomStringConvertible {
    case unknownConnection, liveReadNotEnabled, liveReadExpired, noProject, unsupportedDatabase
    case policy(String), readOnlyUnavailable, connectionFailed, sshServerNotTrusted, serverNotRecognised, connectionLost, openTimedOut(seconds: Int)
    case sshSecretNeeded, sshPasswordForAnotherServer, sshCodeNeeded
    case timedOut(seconds: Int), queryFailed(String), rowTooLarge, resultTooLarge, tooManyConcurrentReads(limit: Int), openStillPending(retryAfterSeconds: Int)

    public var description: String {
        switch self {
        case .unknownConnection: "Unknown connection for this project"
        case .liveReadNotEnabled: "Live reads are not turned on for this connection. The user can turn them on in BerryDB Settings → AI Agents."
        case .liveReadExpired: "Live reads on this production connection have expired. The user can renew them in BerryDB Settings → AI Agents."
        case .noProject: "No BerryDB project is selected for this workspace. Call berrydb_status for details."
        case .unsupportedDatabase: "Live reads are available for PostgreSQL, MySQL, MariaDB and SQLite connections only."
        case .policy(let reason): "The query was refused before it ran: \(reason)"
        case .readOnlyUnavailable: "BerryDB could not open a read-only session on this database, so the query did not run."
        case .connectionFailed: "BerryDB could not connect to this database."
        case .serverNotRecognised:
            "BerryDB does not recognise the server of this connection: it is new, its certificate has changed, or it no longer offers encryption. BerryDB sent it nothing about the account. The user can decide by opening the connection in a BerryDB window."
        case .sshServerNotTrusted:
            "The SSH server of this connection is not trusted yet, so BerryDB sent it nothing. The user can approve it by opening the connection in a BerryDB window."
        case .sshSecretNeeded:
            "The SSH sign-in of this connection needs a password or passphrase that is not saved, or the one it has was refused, so the query did not run. The user can save it by editing the connection in BerryDB."
        case .sshPasswordForAnotherServer:
            "BerryDB has no SSH password that is known to be for the server the SSH config file names for this connection, so it sent none and the query did not run. The user can save it by editing the connection in BerryDB."
        case .sshCodeNeeded:
            "The SSH server of this connection asks for something at sign-in that only the user can answer, such as a one-time code, so the query did not run. The user can answer it by opening the connection in a BerryDB window; reads work while it stays open there."
        case .connectionLost: "The connection to the database was lost during the read."
        case .openTimedOut(let seconds): "BerryDB could not open a connection to this database within \(seconds) seconds."
        case .timedOut(let seconds): "The query did not finish within \(seconds) seconds."
        case .queryFailed(let message): MCPDatabaseText.refusal(by: "The database", message)
        case .rowTooLarge:
            "A value or a row of this query holds more than \(MCPConnectionFactories.largestValue >> 20) MB, more than a live read takes. Select fewer columns, without the large one; length() gives the size of a value."
        case .resultTooLarge: "Result too large; narrow the request"
        case .tooManyConcurrentReads(let limit):
            "BerryDB is already running \(limit) live reads for this session; try again when one finishes."
        case .openStillPending(let seconds):
            "An earlier connection to this database has not opened yet, so BerryDB did not open another; try again in \(seconds) \(seconds == 1 ? "second" : "seconds")."
        }
    }
}

extension MCPLiveReadError {
    /// A stable code for the audit log. A `switch` of literals, never the
    /// case's description or a reflection of it: several cases carry database
    /// text that must not reach the log.
    public var auditCode: String {
        switch self {
        case .unknownConnection: "unknown_connection"
        case .liveReadNotEnabled: "live_read_not_enabled"
        case .liveReadExpired: "live_read_expired"
        case .noProject: "no_project"
        case .unsupportedDatabase: "unsupported_database"
        case .policy: "policy"
        case .readOnlyUnavailable: "read_only_unavailable"
        case .connectionFailed: "connection_failed"
        case .sshServerNotTrusted: "ssh_server_not_trusted"
        case .serverNotRecognised: "server_not_recognised"
        case .sshSecretNeeded: "ssh_secret_needed"
        case .sshPasswordForAnotherServer: "ssh_password_for_another_server"
        case .sshCodeNeeded: "ssh_code_needed"
        case .connectionLost: "connection_lost"
        case .openTimedOut: "open_timed_out"
        case .timedOut: "timed_out"
        case .queryFailed: "query_failed"
        case .rowTooLarge: "row_too_large"
        case .resultTooLarge: "result_too_large"
        case .tooManyConcurrentReads: "too_many_concurrent_reads"
        case .openStillPending: "open_still_pending"
        }
    }
}

/// Runs one statement for a coding agent on a fresh session the database
/// itself keeps read-only, and returns at most the profile's limits of it.
public struct MCPLiveReadService: Sendable {
    static let maximumConcurrentReads = 4

    let coordinator: MCPConnectionCoordinator
    let openBudget: Duration
    let slots: MCPLiveReadSlots
    let sleep: MCPRequestDeadline.Sleep

    /// `openBudget` bounds resolving the profile and opening its session,
    /// tunnel included; the statement then has the profile's own limit.
    public init(coordinator: MCPConnectionCoordinator, openBudget: Duration = .seconds(15)) {
        self.init(
            coordinator: coordinator, openBudget: openBudget,
            slots: MCPLiveReadSlots(capacity: Self.maximumConcurrentReads)
        )
    }

    /// `sleep` waits out the request's open budget and whole limit.
    init(
        coordinator: MCPConnectionCoordinator, openBudget: Duration, slots: MCPLiveReadSlots,
        sleep: @escaping MCPRequestDeadline.Sleep = MCPRequestDeadline.realTime
    ) {
        self.coordinator = coordinator
        self.openBudget = openBudget
        self.slots = slots
        self.sleep = sleep
    }

    /// Checks the statement against the read policy, then resolves the
    /// profile, opens a read-only session and reads the statement up to the
    /// profile's limits. A statement the policy refuses never opens a
    /// connection. Throws `MCPLiveReadError`, or `CancellationError` when
    /// the calling task was cancelled; no error carries a host, a user, a
    /// file path or a raw connection error.
    public func run(_ request: MCPLiveReadRequest) async throws -> MCPLiveReadResult {
        let decision: MCPReadDecision
        do {
            decision = try MCPReadPolicy().validate(request.sql, dialect: request.dialect)
        } catch let error as MCPReadPolicyError {
            throw MCPLiveReadError.policy(error.description)
        } catch {
            throw MCPLiveReadError.queryFailed(Self.unexpected)
        }
        let coordinator = self.coordinator
        do {
            return try await MCPLiveReadAdmission.run(
                profileID: request.profileID, slots: slots, openBudget: openBudget,
                statementBudget: MCPResultLimits.liveRead.maximumElapsed, sleep: sleep,
                check: { profile in
                    guard profile.driverID == request.dialect.driverID else {
                        throw MCPLiveReadError.unsupportedDatabase
                    }
                },
                open: { requestID, beforeOpening, operation in
                    try await coordinator.withSQLSession(
                        requestID: requestID, profileID: request.profileID,
                        beforeOpening: beforeOpening, operation: operation
                    )
                },
                operation: { session, opening in
                    try await Self.read(decision, request: request, session: session, opening: opening)
                }
            )
        } catch {
            throw Self.mapped(error)
        }
    }

    private static let unexpected = "unexpected error"

    private enum SessionFault: Error {
        case missingProfile
    }

    private struct Collected: Sendable {
        let columns: [ColumnMeta]
        let rows: [[BerryValue]]
        let hasMoreRows: Bool
        /// The rows were large, and reading stopped before the row limit.
        let byteLimitReached: Bool
        let elapsed: Duration
    }

    private static func read(
        _ decision: MCPReadDecision, request: MCPLiveReadRequest, session: MCPSQLSession,
        opening: MCPRequestDeadline.Opening
    ) async throws -> MCPLiveReadResult {
        // The profile carries the production label and the redactions;
        // without it neither is known, so nothing runs.
        guard let profile = session.profile else { throw SessionFault.missingProfile }
        let limits: MCPResultLimits = profile.isProduction ? .productionLiveRead : .liveRead
        opening.opened(statementLimit: limits.maximumElapsed)
        let rowLimit = max(0, min(request.rowLimit ?? limits.maximumRows, limits.maximumRows))
        guard let readOnly = session.connection as? any ReadOnlyExecuting else {
            throw MCPLiveReadError.readOnlyUnavailable
        }

        let collected: Collected
        do {
            // SQLite has no server-side bound on a statement. The extra
            // second lets the PostgreSQL and MySQL bound, which the driver
            // sets from `timeout`, end the statement first.
            collected = try await MCPRequestDeadline.run(limits.maximumElapsed + .seconds(1)) {
                try await collectRows(
                    decision.normalizedSQL, parameters: request.parameters, from: readOnly,
                    rowLimit: rowLimit, byteLimit: limits.maximumSerializedBytes * heldPerAnswerByte,
                    timeout: limits.maximumElapsed
                )
            }
        } catch MCPLiveReadError.timedOut {
            throw MCPLiveReadError.timedOut(seconds: MCPRequestDeadline.wholeSeconds(limits.maximumElapsed))
        } catch DriverError.cancelled where !Task.isCancelled {
            // Nothing in this process cancelled the statement, so the server
            // ended it at its time bound: the drivers report PostgreSQL's
            // query_canceled (SQLSTATE 57014,
            // https://www.postgresql.org/docs/current/errcodes-appendix.html),
            // MySQL's interrupted statement (error 3024,
            // https://dev.mysql.com/doc/mysql-errors/8.0/en/server-error-reference.html)
            // and MariaDB's statement past `max_statement_time` (error 1969,
            // ER_STATEMENT_TIMEOUT,
            // https://mariadb.com/kb/en/mariadb-error-code-reference/)
            // as `DriverError.cancelled`.
            throw MCPLiveReadError.timedOut(seconds: MCPRequestDeadline.wholeSeconds(limits.maximumElapsed))
        }

        let names = collected.columns.map(\.name)
        let keys = uniqueKeys(names)
        let redactedNames = Set(profile.redactedColumns.map { $0.lowercased() })
        var redactedKeys = Set(profile.redactedColumns)
        for (key, name) in zip(keys, names) where redactedNames.contains(name.lowercased()) {
            redactedKeys.insert(key)
        }
        // The limiter bounds its own encoding; `columns`, the notice and the
        // remaining fields of the result are reserved out of the same ceiling.
        let reserve = try JSONEncoder().encode(names).count + MCPDatabaseText.notice.utf8.count + 1_024
        guard reserve < limits.maximumSerializedBytes else { throw MCPLiveReadError.resultTooLarge }
        let limiter = MCPResultLimiter(limits: MCPResultLimits(
            maximumRows: rowLimit,
            maximumCellBytes: limits.maximumCellBytes,
            maximumSerializedBytes: limits.maximumSerializedBytes - reserve,
            maximumElapsed: limits.maximumElapsed
        ))
        let keyedRows = collected.rows.map { row in
            var values: [String: String?] = [:]
            values.reserveCapacity(keys.count)
            // A NULL cell stays in the row as a nil value, so the redaction
            // policy replaces a redacted NULL too and NULL-ness never leaks.
            for (key, value) in zip(keys, row) { values.updateValue(value.displayString, forKey: key) }
            return values
        }
        let bounded = try limiter.limit(
            rows: keyedRows, elapsed: collected.elapsed,
            redaction: MCPRedactionPolicy(caseInsensitive: redactedKeys)
        )
        // `displayString` shortens some values before the limiter sees them,
        // to keep files out of the answer. The limiter keeps the first rows.
        var metadata = bounded.metadata
        for row in collected.rows.prefix(bounded.rows.count) {
            metadata.truncatedCells += zip(keys, row)
                .count { key, value in value.isShownShortened && !redactedKeys.contains(key) }
        }
        let nameForKey = Dictionary(zip(keys, names), uniquingKeysWith: { first, _ in first })
        let rows = bounded.rows.map { row in keys.map { row[$0] ?? nil } }
        return MCPLiveReadResult(
            columns: names,
            rows: rows,
            rowCount: rows.count,
            truncated: leftSomethingOut(hasMoreRows: collected.hasMoreRows, metadata),
            hasMoreRows: collected.hasMoreRows,
            truncatedCells: metadata.truncatedCells,
            byteLimitReached: collected.byteLimitReached || bounded.metadata.byteLimitReached,
            elapsedMs: milliseconds(collected.elapsed),
            redactedColumns: Set(bounded.metadata.redactedColumns.compactMap { nameForKey[$0] }).sorted()
        )
    }

    /// Whether any row, cell or byte was left out. The limiter's own
    /// `truncated` also counts a read that ran past its time limit, which
    /// leaves nothing out once every row was read.
    static func leftSomethingOut(hasMoreRows: Bool, _ metadata: MCPTruncationMetadata) -> Bool {
        hasMoreRows || metadata.omittedRows > 0 || metadata.truncatedCells > 0 || metadata.byteLimitReached
    }

    /// How much is read for each byte an answer can hold. More than one,
    /// since long cells are cut and redacted ones replaced afterwards.
    private static let heldPerAnswerByte = 4

    /// Keeps at most `rowLimit` rows, and no further row once those kept hold
    /// `byteLimit` bytes. Reads one more only to learn that the statement has
    /// more.
    private static func collectRows(
        _ sql: String, parameters: [SQLParameter], from readOnly: any ReadOnlyExecuting,
        rowLimit: Int, byteLimit: Int, timeout: Duration
    ) async throws -> Collected {
        var columns: [ColumnMeta] = []
        var rows: [[BerryValue]] = []
        var held = 0
        var hasMoreRows = false
        let clock = ContinuousClock()
        let started = clock.now
        collect: for try await event in readOnly.executeReadOnly(sql, parameters: parameters, timeout: timeout) {
            switch event {
            case .columns(let metas):
                columns = metas
            case .rows(let batch):
                for row in batch {
                    guard rows.count < rowLimit, held < byteLimit else {
                        // Leaving the loop ends the stream, which cancels the
                        // statement: a huge result is never read to its end.
                        hasMoreRows = true
                        break collect
                    }
                    held += row.reduce(0) { $0 + $1.heldBytes }
                    rows.append(row)
                }
            case .complete:
                break
            }
        }
        // A stream whose reader is cancelled ends without an error; the rows
        // read until then are not the statement's result.
        try Task.checkCancellation()
        return Collected(
            columns: columns, rows: rows, hasMoreRows: hasMoreRows, byteLimitReached: hasMoreRows && held >= byteLimit,
            elapsed: clock.now - started
        )
    }

    /// Rows are keyed by column name for the limiter and the redaction
    /// policy, so a repeated name, such as `email` from both sides of a
    /// join, gets `#2`, `#3`, … instead of overwriting the first value.
    private static func uniqueKeys(_ names: [String]) -> [String] {
        var used = Set<String>()
        var lastSuffix: [String: Int] = [:]
        return names.map { name in
            var key = name
            var suffix = lastSuffix[name, default: 1]
            while used.contains(key) {
                suffix += 1
                key = "\(name)#\(suffix)"
            }
            lastSuffix[name] = suffix
            used.insert(key)
            return key
        }
    }

    private static let refusalOfALongRow = DriverError.rowTooLong(limit: MCPConnectionFactories.largestValue).errorDescription

    /// The agent-facing error for `error`. An unrecognized error raised while
    /// resolving or opening becomes `connectionFailed`, because a driver's or
    /// a tunnel's connect error can name the host, the user or a file path;
    /// a statement's own error is forwarded as one sanitized line.
    private static func mapped(_ error: Error) -> Error {
        // A cancelled caller gets cancellation whatever its request ended
        // with; it is never turned into a tool error.
        if Task.isCancelled { return CancellationError() }
        let readFailure = error as? MCPLiveReadAdmission.ReadFailure
        let underlying = readFailure?.underlying ?? error
        let wasRead = readFailure != nil
        var isCancel = underlying is CancellationError
        if case .cancelled? = underlying as? DriverError { isCancel = true }
        if isCancel {
            // The calling task is not cancelled, so the cancel came from the
            // coordinator shutting down.
            return MCPLiveReadError.queryFailed(unexpected)
        }
        switch underlying {
        case let error as MCPLiveReadError:
            return error
        // Its message names the server.
        case let needed as SSHSecretNeeded:
            return needed.withheldPassword == nil
                ? MCPLiveReadError.sshSecretNeeded : MCPLiveReadError.sshPasswordForAnotherServer
        case is SSHQuestionError:
            return MCPLiveReadError.sshCodeNeeded
        case let error as MCPProjectResolutionError:
            switch error {
            case .unauthorizedProfile, .missingProfile: return MCPLiveReadError.unknownConnection
            case .liveReadNotEnabled: return MCPLiveReadError.liveReadNotEnabled
            case .liveReadExpired: return MCPLiveReadError.liveReadExpired
            case .projectNotFound, .projectDisabled: return MCPLiveReadError.noProject
            case .unsupportedDriver, .tunnelUnsupported: return MCPLiveReadError.unsupportedDatabase
            }
        case let error as MCPConnectionCoordinatorError:
            switch error {
            case .wrongDriverFamily, .sqlReadOnlyEnforcementUnavailable, .partitionQueryUnavailable: return MCPLiveReadError.unsupportedDatabase
            case .duplicateRequestID, .shuttingDown: return MCPLiveReadError.queryFailed(unexpected)
            }
        case let error as MCPResultLimiterError where error == .metadataExceedsByteLimit:
            return MCPLiveReadError.resultTooLarge
        case is ServerQuestion:
            return MCPLiveReadError.serverNotRecognised
        case let error as DriverError:
            switch error {
            case .readOnlyUnavailable:
                return MCPLiveReadError.readOnlyUnavailable
            // Raised once the session was open, a lost connection dropped
            // during the read, so the database was reached; raised while
            // opening, it is a connection that could not be opened.
            case .connectionLost where wasRead:
                return MCPLiveReadError.connectionLost
            case .sshHostKeyUnknown:
                return MCPLiveReadError.sshServerNotTrusted
            case .connectionFailed, .connectionLost, .notConnected, .sshHostKeyChanged, .sshHostKeyRevoked,
                 .sshPasswordExpired, .sshLegacyAlgorithmsRequired:
                return MCPLiveReadError.connectionFailed
            // What SQLite says of its limit names no way on. On PostgreSQL
            // and MySQL the driver refuses the row, not the database, and in
            // the language of the app.
            case .queryFailed(_, let code, _)
                where wasRead && (code == SQLITE_TOOBIG || error.errorDescription == refusalOfALongRow):
                return MCPLiveReadError.rowTooLarge
            case .queryFailed(let message, _, _) where wasRead:
                return MCPLiveReadError.queryFailed(sanitized(message))
            case .unsupported(let message) where wasRead:
                return MCPLiveReadError.queryFailed(sanitized(message))
            default:
                break
            }
        default:
            break
        }
        return wasRead ? MCPLiveReadError.queryFailed(unexpected) : MCPLiveReadError.connectionFailed
    }

    /// One line of at most 500 characters: a server message can span lines
    /// and quote the whole statement back. MySQL and MariaDB name an account
    /// as `'user'@'host'` (https://dev.mysql.com/doc/refman/8.4/en/account-names.html),
    /// for example in error 1142, "SELECT command denied to user …"; every
    /// such pair is masked before the cut, so neither the user name nor the
    /// client host reaches the agent, even in part. `[^']*` cannot match a
    /// quote, so no attempt scans past the next quote and masking stays
    /// linear in the message.
    private static func sanitized(_ message: String) -> String {
        let masked = message.replacing(#/'[^']*'@'[^']*'/#, with: "'…'@'…'")
        let line = masked.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > 500 else { return line }
        return String(line.prefix(499)) + "…"
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1_000 + Int(attoseconds / 1_000_000_000_000_000)
    }
}
