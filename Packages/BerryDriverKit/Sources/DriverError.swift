import Foundation

let driverKitModuleBundle: Bundle = resourceBundle(named: "BerryDB_BerryDriverKit.bundle") ?? .module

/// Driver-layer errors that can be classified — required by the conformance
/// suite: cancel → `.cancelled`, dropped connection → `.connectionLost`.
///
/// Payload strings are technical detail (often straight from the server, in
/// English); the user-facing wrapper below is localized.
public enum DriverError: Error, Sendable {
    case connectionFailed(String)
    case connectionLost(String)
    case queryFailed(message: String, code: Int32?, fields: ServerErrorFields? = nil)
    case cancelled
    case notConnected
    case unsupported(String)
    /// The statement holds the mask history shows in place of a password, so
    /// it was not sent.
    case passwordMasked
    /// The SSH bastion presented a host key different from the one trusted on
 /// first use — a possible man-in-the-middle. The
    /// connection is refused; the UI offers to trust the new key explicitly.
    case sshHostKeyChanged(host: String, port: Int, stored: String, presented: String)
    /// The SSH server showed a host key that nobody has agreed to yet. It was
    /// sent no user name, password, key or signature. The UI shows the key's
    /// type, as `ssh-keygen` names it, and its fingerprint, and asks.
    case sshHostKeyUnknown(host: String, port: Int, keyType: String, fingerprint: String, listed: String?)
    /// The person's own `known_hosts` marks the server's key as revoked.
    /// Nothing in the app overrides that.
    case sshHostKeyRevoked(host: String, port: Int, fingerprint: String)
    /// The SSH server takes the password only together with a new one
    /// (SSH_MSG_USERAUTH_PASSWD_CHANGEREQ, RFC 4252 section 8), which BerryDB
    /// does not send. `server` is "user@host:port".
    case sshPasswordExpired(server: String)
    /// The SSH server at `host:port` shares no algorithm of a family with
    /// the system ssh except outdated ones, which ssh no longer offers by
    /// default, or accepts an RSA key only with a SHA-1 `ssh-rsa`
    /// signature, and the one it needs is not allowed for it yet.
    /// `algorithms` holds that one, which ssh supports. The connection is
    /// refused; the UI asks whether to allow it for this server only. A
    /// server that needs outdated algorithms of several families is asked
    /// about once per algorithm.
    case sshLegacyAlgorithmsRequired(host: String, port: Int, algorithms: [String])
    /// A connection could not run a statement under a read-only mode the
    /// server enforces, so the statement did not run. The payload is the
    /// server's or the driver's own reason.
    case readOnlyUnavailable(String)
    /// The statement was written for objects of `expected`, and the
    /// connection's current database is now `current`, nil when it has none,
    /// so it was not sent.
    case databaseChanged(expected: String, current: String?)
    /// The server answered a statement that asks to commit by rolling the
    /// transaction back, so nothing of it was saved and it is over.
    /// PostgreSQL does that without an error of its own once a statement of
    /// the transaction has failed
    /// (https://www.postgresql.org/docs/current/sql-commit.html).
    case commitRolledBack
    /// COMMIT or ROLLBACK was asked for while changes are still being applied
    /// on the connection, so it was not sent.
    case changeRunning
    /// The transaction that was open when the statement was given to the app
    /// was undone by an error before its turn came. It was not sent, since it
    /// would have been saved outside of that transaction.
    case transactionUndone
    /// The app held the statement back because of a lost connection.
    case notSent(NotSentReason)

    public enum NotSentReason: Sendable, Equatable {
        /// The SSH connection dropped before the statement was sent. It can be
        /// back by the time the person reads this.
        case connectionDown
        /// The transaction that was open went with the lost connection. The
        /// first statement after it is held back, since it may have been
        /// written for that transaction and would now be saved on its own.
        case transactionLost
        /// As `transactionLost`, but the transaction was being committed, and
        /// nobody knows whether it was saved.
        case commitUnanswered
        /// A statement that can change the current database got no answer, so
        /// the new connection can be in another one than the user expects.
        case databaseInDoubt
        /// Temporary tables, prepared statements, locks or the like went with
        /// the lost connection. A write meant for a temporary table would now
        /// reach the permanent one of the same name.
        case temporaryStateLost
        /// These settings went with the lost connection, and they can decide
        /// what a statement changes, as `search_path` does.
        case settingsLost([String])
    }
    /// The connection is in read-only mode, and the statement was not sent.
    case refusedReadOnly(ReadOnlyRefusal)
}

extension DriverError {
    /// The name `sshLegacyAlgorithmsRequired` and the store give signing in
    /// with an RSA key by a SHA-1 `ssh-rsa` signature (RFC 4253 section
    /// 6.6). `ssh-rsa` alone already names the host key algorithm, and
    /// allowing one does not allow the other.
    public static let sshSHA1SignInAlgorithm = "ssh-rsa sign-in"
}

extension DriverError {
    /// Refuses a BEGIN, COMMIT or ROLLBACK on an engine without
    /// transactions. A driver that accepted one without an effect would let
    /// a ROLLBACK look as if it had undone what is already saved. The detail
    /// is translated, unlike a server's own text, because this library
    /// writes it.
    public static func transactionStatementUnsupported(by engine: String) -> DriverError {
        .unsupported(String(
            localized: "\(engine) has no BEGIN, COMMIT or ROLLBACK. Each statement is saved as it runs and cannot be rolled back.",
            bundle: driverKitModuleBundle
        ))
    }
}

extension DriverError {
    /// The region is a part of the address that a connection to AWS goes to.
    public static func noAWSRegion(_ region: String) -> DriverError {
        .connectionFailed(String(
            localized: "“\(region)” is no AWS region. Write its code, such as eu-west-1: small letters, digits and hyphens. Nothing was sent.",
            bundle: driverKitModuleBundle
        ))
    }
}

extension DriverError {
    /// A libSQL server named `host` for the rest of a transaction, and the
    /// connection is for `own`.
    public static func otherServerNamed(_ host: String, instead own: String) -> DriverError {
        .connectionFailed(String(
            localized: "The server asks to go on with the transaction at another host, \(host). BerryDB sends the statements and the access token of this connection only to \(own), so it did not go there. If that host is yours, connect to it directly, or set SQLD_HTTP_SELF_URL of the server to the address of this connection.",
            bundle: driverKitModuleBundle
        ))
    }
}

extension DriverError {
    /// Stands in for a result whose long values the server may have cut
    /// without saying so. Shown, they would look whole and could be saved
    /// over the real ones.
    public static var valuesMayBeCut: DriverError {
        .queryFailed(message: String(
            localized: "SQL Server may cut the long values of this result without saying so, because of its TEXTSIZE setting, so they are not shown. Changes made by the same statements were not undone. Run only the query again, without SET TEXTSIZE, and use LEFT or SUBSTRING to read a part of a value.",
            bundle: driverKitModuleBundle
        ), code: nil)
    }

    public static func valueTooLong(column: String) -> DriverError {
        .queryFailed(message: String(
            localized: "A value in the column \"\(column)\" is too long to be read whole. Read it in parts with SUBSTRING, or leave the column out.",
            bundle: driverKitModuleBundle
        ), code: nil)
    }

    /// Ends a MySQL or MariaDB result with a row longer than the driver
    /// joins, and one of these or of PostgreSQL with a row longer than the
    /// connection takes (`ConnectionConfig.longestMessage`).
    /// The rows before it may have been shown already.
    public static func rowTooLong(limit: Int) -> DriverError {
        .queryFailed(message: String(
            localized: "A row of this result is longer than \(limit.formatted()) bytes, the most that can be read at once, so the result is not complete. Leave a long column out, or read it in parts with SUBSTRING.",
            bundle: driverKitModuleBundle
        ), code: nil)
    }

    /// An answer of a MySQL or MariaDB server that does not keep to the
    /// protocol. The rows before it may have been shown already.
    public static var unreadableAnswer: DriverError {
        .queryFailed(message: String(
            localized: "A part of the server's answer cannot be read, so the result is not complete. Try again. If this comes back, check the server and any proxy in front of it.",
            bundle: driverKitModuleBundle
        ), code: nil)
    }

    /// An answer that an `HTTPDriverSession` stopped reading.
    static var answerTooLong: DriverError {
        let limit = HTTPDriverSession.longestAnswer.formatted(.byteCount(style: .memory))
        return .queryFailed(message: String(
            localized: "The server's answer is longer than \(limit), the most that is read at once, so it is not shown. Ask for fewer results, or leave out long fields.",
            bundle: driverKitModuleBundle
        ), code: nil)
    }

    /// A server that wants more rounds of SCRAM than `SCRAMKeys` calculates.
    static func tooManyIterations(_ count: Int) -> DriverError {
        let limit = SCRAMKeys.maximumIterations.formatted()
        return .queryFailed(message: String(
            localized: "The server asks for \(count.formatted()) rounds of password hashing (SCRAM iterations), more than the \(limit) that BerryDB calculates, so the password was not used. Set a smaller number on the server, then try again.",
            bundle: driverKitModuleBundle
        ), code: nil)
    }

    /// A part of what the server says of itself and its tables is missing: a
    /// row of the catalog has fewer columns than were asked for, a definition
    /// is shorter than its stated length, or the server's version could not be
    /// read.
    public static var incompleteCatalogAnswer: DriverError {
        .queryFailed(message: String(
            localized: "The server's description of its tables is incomplete, so it was not used. Connect again. If this comes back, check the server and any proxy in front of it.",
            bundle: driverKitModuleBundle
        ), code: nil)
    }

    /// A statement, or its bound values, longer than a MySQL or MariaDB
    /// server accepts. It was not sent.
    public static func statementTooLong(bytes: Int, limit: Int) -> DriverError {
        .queryFailed(message: String(
            localized: "This statement needs \(bytes.formatted()) bytes, and the server only accepts fewer than \(limit.formatted()) (max_allowed_packet), so it was not sent. Raise max_allowed_packet on the server and connect again, or write less in one statement.",
            bundle: driverKitModuleBundle
        ), code: nil)
    }
}

/// Something that a server can leave out of a definition it shows.
package enum HiddenPart: Sendable, CaseIterable {
    case engine, autoIncrement, onUpdate, keyBlockSize, dataDirectory, definer

    fileprivate var text: String {
        switch self {
        case .engine: String(localized: "the engine and the character set of a table", bundle: driverKitModuleBundle)
        case .autoIncrement: String(localized: "AUTO_INCREMENT of a column", bundle: driverKitModuleBundle)
        case .onUpdate: String(localized: "ON UPDATE of a column", bundle: driverKitModuleBundle)
        case .keyBlockSize: String(localized: "KEY_BLOCK_SIZE of an index", bundle: driverKitModuleBundle)
        case .dataDirectory: String(localized: "DATA DIRECTORY of a table", bundle: driverKitModuleBundle)
        case .definer: String(localized: "the definer of a view", bundle: driverKitModuleBundle)
        }
    }
}

extension DriverError {
    /// MySQL and MariaDB: that definitions read in these modes can lack
    /// something. One line.
    package static func partsLeftOut(by modes: [String], such example: HiddenPart) -> String {
        let names = modes.joined(separator: ", ")
        return String(
            localized: "In the sql_mode \(names) of this session the server leaves parts out of definitions, such as \(example.text).",
            bundle: driverKitModuleBundle
        )
    }

    /// For a file that has to hold the whole definitions.
    package static func definitionsNotWhole(by modes: [String], such example: HiddenPart) -> DriverError {
        let names = modes.joined(separator: ", ")
        let advice = String(localized: "Take \(names) out of the sql_mode of the session and try again.", bundle: driverKitModuleBundle)
        return .unsupported(partsLeftOut(by: modes, such: example) + " " + advice)
    }

    /// A write whose answer never came. The server may have carried it out,
    /// and sent again it could be there twice, so the user decides.
    public static var writeOutcomeUnknown: DriverError { .connectionLost(writeOutcomeUnknownDetail) }

    private static var writeOutcomeUnknownDetail: String {
        String(
            localized: "The server did not answer, so it is not known whether this was carried out. Check the data before you try again.",
            bundle: driverKitModuleBundle
        )
    }

    /// A statement that changes nothing, cut off by a lost connection.
    public static var interrupted: DriverError {
        .connectionLost(String(
            localized: "This was still running when the connection dropped, so it was stopped. It was not sent again.",
            bundle: driverKitModuleBundle
        ))
    }

    /// A write the server answered with an error after which it may have been
    /// carried out all the same. To whoever sent it that is the same as no
    /// answer, only the connection is not lost.
    public static var writeOutcomeUnknownAfterServerError: DriverError { .connectionLost(serverErrorDetail) }

    private static var serverErrorDetail: String {
        String(
            localized: "The server reported an error of its own, so it is not known whether this was carried out. Check the data before you try again.",
            bundle: driverKitModuleBundle
        )
    }

    /// Whether the message already says that the outcome is unknown.
    public var isWriteOutcomeUnknown: Bool {
        if case .connectionLost(let detail) = self, detail == Self.writeOutcomeUnknownDetail { return true }
        return isAnsweredWithUnknownOutcome
    }

    /// Whether this is `writeOutcomeUnknownAfterServerError`, after which
    /// there is nothing to connect again.
    public var isAnsweredWithUnknownOutcome: Bool {
        if case .connectionLost(let detail) = self { return detail == Self.serverErrorDetail }
        return false
    }
}

extension DriverError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let detail):
            return String(localized: "Connection failed: \(detail)", bundle: driverKitModuleBundle)
        case .connectionLost(let detail):
            if isAnsweredWithUnknownOutcome { return detail }
            return String(localized: "Connection lost: \(detail)", bundle: driverKitModuleBundle)
        case .queryFailed(let message, let code, let fields):
            // Only the code: the detail and the hint can hold values of rows,
            // and this text goes to the history, the assistant and MCP.
            if let code = code.map(String.init) ?? fields?.code {
                return String(localized: "Query failed (\(code)): \(message)", bundle: driverKitModuleBundle)
            }
            return String(localized: "Query failed: \(message)", bundle: driverKitModuleBundle)
        case .cancelled:
            return String(localized: "Query cancelled", bundle: driverKitModuleBundle)
        case .notConnected:
            return String(localized: "Not connected", bundle: driverKitModuleBundle)
        case .unsupported(let detail):
            return String(localized: "Unsupported: \(detail)", bundle: driverKitModuleBundle)
        case .passwordMasked:
            return String(
                localized: "The password in this statement was hidden when it was saved. Type the password, then run the statement again.",
                bundle: driverKitModuleBundle
            )
        case .sshHostKeyChanged(let host, let port, _, _):
            return String(
                localized: "The SSH host key for \(host):\(port) has changed. This could be a man-in-the-middle attack. The connection was refused.",
                bundle: driverKitModuleBundle
            )
        case .sshHostKeyUnknown(let host, let port, let keyType, let fingerprint, let listed):
            if let listed {
                return String(
                    localized: "The SSH server \(host):\(String(port)) showed the key \(keyType) \(fingerprint), and your known_hosts file lists it with \(listed). To connect, compare the key in a BerryDB window and trust the server.",
                    bundle: driverKitModuleBundle
                )
            }
            return String(
                localized: "Nobody has agreed yet to the key of the SSH server \(host):\(String(port)). It is \(keyType) \(fingerprint). To connect, compare the key in a BerryDB window and trust the server.",
                bundle: driverKitModuleBundle
            )
        case .sshHostKeyRevoked(let host, let port, let fingerprint):
            return String(
                localized: "Your known_hosts file marks the key of the SSH server \(host):\(String(port)) as revoked (\(fingerprint)). The connection was refused.",
                bundle: driverKitModuleBundle
            )
        case .sshPasswordExpired(let server):
            return String(
                localized: "The SSH server says that the password for \(server) has expired. Sign in with ssh in Terminal to change it, then connect again with the new password.",
                bundle: driverKitModuleBundle
            )
        case .sshLegacyAlgorithmsRequired(let host, let port, let algorithms)
            where algorithms == [Self.sshSHA1SignInAlgorithm]:
            return String(
                localized: "The SSH server \(host):\(String(port)) accepts only SHA-1 RSA signatures (ssh-rsa), which are outdated, so an RSA key signs in to it only after you allow them for this server.",
                bundle: driverKitModuleBundle
            )
        case .sshLegacyAlgorithmsRequired(let host, let port, let algorithms):
            return String(
                localized: "The SSH server \(host):\(String(port)) only offers an outdated algorithm (\(algorithms.joined(separator: ", "))), which is used only after you allow it for this server.",
                bundle: driverKitModuleBundle
            )
        case .readOnlyUnavailable(let detail):
            return String(localized: "Read-only mode unavailable: \(detail)", bundle: driverKitModuleBundle)
        case .databaseChanged(let expected, let current?):
            return String(
                localized: "This is for the database \"\(expected)\", but the connection is now in \"\(current)\", so it was not run. Open the object again from the list, or switch back with USE.",
                bundle: driverKitModuleBundle
            )
        case .databaseChanged(let expected, nil):
            return String(
                localized: "This is for the database \"\(expected)\", but the connection has no current database now, so it was not run. Switch back with USE.",
                bundle: driverKitModuleBundle
            )
        case .commitRolledBack:
            // The result comes first: the editor's toolbar shows one line.
            return String(
                localized: "Nothing was saved. A statement in this transaction had failed, so the server rolled the transaction back instead of committing it.",
                bundle: driverKitModuleBundle
            )
        case .changeRunning:
            return String(
                localized: "Changes are still being applied on this connection. Commit or roll back once that is done.",
                bundle: driverKitModuleBundle
            )
        case .transactionUndone:
            return String(
                localized: "This was not run. An error undid the open transaction while it was waiting for its turn.",
                bundle: driverKitModuleBundle
            )
        case .notSent(.connectionDown):
            return String(
                localized: "This was not sent, because the SSH connection dropped. Run it again once the connection is back.",
                bundle: driverKitModuleBundle
            )
        case .notSent(.transactionLost):
            return String(
                localized: "This was not run. The connection was lost while a transaction was open. That transaction is gone, and what it had not committed was not saved. Run this again to go on without it.",
                bundle: driverKitModuleBundle
            )
        case .notSent(.commitUnanswered):
            return String(
                localized: "This was not run. The connection was lost while a transaction was being committed, so it is not known whether that transaction was saved. Check the data, then run this again.",
                bundle: driverKitModuleBundle
            )
        case .notSent(.databaseInDoubt):
            return String(
                localized: "This was not run. The connection was lost during a statement that can change the current database, so another database than you expect can be the current one now. Check it or choose it with USE, then run this again.",
                bundle: driverKitModuleBundle
            )
        case .notSent(.temporaryStateLost):
            return String(
                localized: "This was not run. The connection was lost, and with it temporary tables, prepared statements, locks or other state of the session. A name can now stand for a permanent table instead of a temporary one. Create again what you need, or run this again to go on without it.",
                bundle: driverKitModuleBundle
            )
        case .notSent(.settingsLost(let names)):
            return String(
                localized: "This was not run. The connection was lost, and with it these settings: \(names.formatted(.list(type: .and))). They can decide what a statement writes, and where. Set them again, or run this again to go on without them.",
                bundle: driverKitModuleBundle
            )
        case .refusedReadOnly(.change):
            return String(
                localized: "This connection is read-only. This would change something, so it was not sent.",
                bundle: driverKitModuleBundle
            )
        case .refusedReadOnly(.unrecognized):
            return String(
                localized: "This connection is read-only. This is not known to only read, so it was not sent.",
                bundle: driverKitModuleBundle
            )
        case .refusedReadOnly(.endsMode):
            return String(
                localized: "This connection is read-only. This would end the read-only mode, so it was not sent. Turn the mode off in the settings of the connection, then connect again.",
                bundle: driverKitModuleBundle
            )
        case .refusedReadOnly(.file):
            return String(
                localized: "This connection is read-only. Scripts, backups and files of rows cannot be brought in.",
                bundle: driverKitModuleBundle
            )
        case .refusedReadOnly(.planOfWrite):
            return String(
                localized: "This connection is read-only. MySQL and MariaDB make no plan there for a statement that writes, so it was not sent. To see the plan of the SELECT that finds its rows, if it has one, use Explain on the statement instead.",
                bundle: driverKitModuleBundle
            )
        }
    }
}

extension DriverError {
    /// Whether the server stopped the statement on its own, see
    /// `ServerErrorFields.isStop`. `cancelled` is a stop of the app.
    public var isStopByServer: Bool {
        if case .queryFailed(_, _, let fields?) = self { return fields.isStop }
        return false
    }

    /// Whether the server refused the statement for a missing privilege, see
    /// `ServerErrorFields.isRefusal`.
    public var isRefusal: Bool {
        if case .queryFailed(_, _, let fields?) = self { return fields.isRefusal }
        return false
    }

    /// The server's or the driver's own words, without the localized wrapper
    /// `errorDescription` adds, for an error that carries another error's
    /// reason, such as `readOnlyUnavailable`.
    public var detail: String {
        if case .queryFailed(let message, _, _) = self { return message }
        return localizedDescription
    }

    /// What a read-only setup that failed with `mapped`, the driver's own
    /// mapping of the failure, reports. A lost connection and a cancel stay
    /// what they are: neither says the server cannot run read-only, and as
    /// `readOnlyUnavailable` they would send the in-app assistant's statement
    /// to an approval card and make the MCP helper report that no read-only
    /// session could be opened. Every other failure is
    /// `readOnlyUnavailable` with the failure's own words.
    public static func readOnlySetupFailure(_ mapped: DriverError) -> DriverError {
        switch mapped {
        case .connectionLost, .cancelled, .readOnlyUnavailable: mapped
        default: .readOnlyUnavailable(mapped.detail)
        }
    }
}

extension PlanRequestRefused: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unsupported(.estimated):
            String(localized: "This database gives no query plans.", bundle: driverKitModuleBundle)
        case .unsupported(.actual):
            String(localized: "This database gives no plan that runs the statement.", bundle: driverKitModuleBundle)
        case .notOneStatement:
            String(
                localized: "Only one statement can be explained at a time. Select one statement, then explain it.",
                bundle: driverKitModuleBundle
            )
        case .hasNoPlan:
            String(
                localized: "This statement has no query plan. Explain a SELECT, INSERT, UPDATE or DELETE.",
                bundle: driverKitModuleBundle
            )
        case .readsAnotherServer:
            String(
                localized: "Not explained. The statement calls another server, which may act on it while the plan is made.",
                bundle: driverKitModuleBundle
            )
        case .wouldRunTheStatement:
            String(
                localized: "Not explained. This plan runs the statement, which is allowed only on a read-only connection.",
                bundle: driverKitModuleBundle
            )
        case .onlyWrites:
            String(
                localized: "Not explained. On a read-only connection, MySQL and MariaDB make plans only for queries, and BerryDB cannot tell which query finds the rows of this statement. An INSERT of values has none.",
                bundle: driverKitModuleBundle
            )
        case .needsReconnect:
            String(
                localized: "Not explained. This connection was opened before its read-only mode was turned on, so the server would not refuse a change. Reconnect, then explain again.",
                bundle: driverKitModuleBundle
            )
        }
    }
}

extension PlanRefusedOnSessionState: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .openTransaction:
            String(localized: "Commit or roll back first, then explain.", bundle: driverKitModuleBundle)
        case .implicitTransactions:
            String(
                localized: "Run SET IMPLICIT_TRANSACTIONS OFF first, then explain.", bundle: driverKitModuleBundle
            )
        case .sessionLocalState:
            String(
                localized: "Not explained. This connection holds a temporary table, a cursor or a session setting that could be lost. Connect again, then explain.",
                bundle: driverKitModuleBundle
            )
        }
    }
}

extension PlanSetupFailed: LocalizedError {
    public var errorDescription: String? {
        String(
            localized: "The server did not switch to showing plans, so the statement was not sent: \(message)",
            bundle: driverKitModuleBundle
        )
    }
}

extension PlanCleanupFailed: LocalizedError {
    public var errorDescription: String? {
        String(
            localized: "This connection can no longer be used, because it may still show plans instead of running statements. Connect again. \(message)",
            bundle: driverKitModuleBundle
        )
    }
}

extension PlanIncomplete: LocalizedError {
    public var errorDescription: String? {
        String(localized: "The server sent no complete plan.", bundle: driverKitModuleBundle)
    }
}

extension PlanBlockedByLock: LocalizedError {
    public var errorDescription: String? {
        String(localized: "Plan is blocked by a lock; try again", bundle: driverKitModuleBundle)
    }
}

extension PlanPermissionMissing: LocalizedError {
    public var errorDescription: String? {
        String(
            localized: "A plan needs the SHOWPLAN permission on this database. The statement was not run.",
            bundle: driverKitModuleBundle
        )
    }
}
