import BerryDriverKit
import Foundation

/// One reading of a server's sessions, and the monitor connection that made
/// it.
public struct ServerActivityListing: Sendable, Equatable {
    public let sessions: [SessionSnapshot]
    public let access: ActivityAccess
    /// Who waits for whom. Nil when no listed session waits for a lock.
    public let lockWaits: LockWaits?
    /// When it was read, by this machine's clock.
    public let readAt: Date
    /// A session is ended only through the connection that listed it. A
    /// server that restarted hands its identifiers out again and drops
    /// every connection, so a list read through an earlier connection may
    /// name sessions that are other sessions now.
    let connectionID: UUID

    init(
        sessions: [SessionSnapshot], access: ActivityAccess = ActivityAccess(), lockWaits: LockWaits? = nil, readAt: Date = Date(),
        connectionID: UUID
    ) {
        self.sessions = sessions
        self.access = access
        self.lockWaits = lockWaits
        self.readAt = readAt
        self.connectionID = connectionID
    }
}

public enum SessionActionError: Error, Equatable, Sendable {
    /// A connection of this process holds the session.
    case ownSession
    /// The session is a process of the server's own.
    case serverProcess
    /// The engine has no statement for the action.
    case unsupported
    /// The session ended, runs another statement, or was listed through a
    /// connection that is gone. Nothing was sent.
    case sessionChanged
    /// The statement was sent and its answer never came.
    case outcomeUnknown
}

public enum SessionActionOutcome: Equatable, Sendable {
    /// The server took the request, which does not yet mean that it is done.
    case sent
    /// The confirmation was declined; nothing was sent.
    case declined
}

/// Reads a server's sessions and acts on one, on the session's monitor
/// connection, so neither waits behind the user's statements nor cancels
/// one. Every statement goes through `QueryService` for the write gate,
/// and none is written to the query history: they are the app's own.
public struct ServerActivityMonitor: Sendable {
    private let connections: MetadataConnections
    private let ownSessions: OwnServerSessions

    /// `connections` is a pool opened for `SideConnectionPurpose.monitor`.
    public init(connections: MetadataConnections, ownSessions: OwnServerSessions = .shared) {
        self.connections = connections
        self.ownSessions = ownSessions
    }

    /// How long the server may take to say who waits for whom. The list is
    /// shown without it after that.
    var lockWaitBound: Duration = .seconds(5)

    public func listing(for session: Session) async throws -> ServerActivityListing {
        try await listing(for: session, withLockWaits: true)
    }

    private func listing(for session: Session, withLockWaits: Bool) async throws -> ServerActivityListing {
        let connection = try await connections.connection(for: session)
        do {
            let querying = MonitorQuerying(session: session, connection: connection)
            let context = ActivityContext(
                querying: querying,
                ownSessions: await ownSessions.roles(sessionID: session.id, profileID: session.profileID),
                ownApplications: OwnServerSessions.helperApplications
            )
            let provider = DialectActivityProvider(dialect: session.dialect)
            let snapshot = try await provider.snapshot(context)
            var lockWaits: LockWaits?
            if withLockWaits, snapshot.sessions.contains(where: \.waitsForLock) {
                lockWaits = await boundedAnswer(within: lockWaitBound) { await provider.lockWaits(querying) }
                    ?? LockWaits(isRead: false)
            }
            return ServerActivityListing(
                sessions: snapshot.sessions, access: snapshot.access, lockWaits: lockWaits, connectionID: connection.id
            )
        } catch {
            // A connection the server dropped would fail every later read;
            // the next one connects again.
            if await !connection.ping() { await connections.discard(sessionID: session.id) }
            throw error
        }
    }

    /// Carries out `action` on `target`, which `listing` showed. Asks first,
    /// through `presenter`; then reads the server's sessions again and sends
    /// the statement only when the session is still the one that was shown,
    /// since the confirmation can stay open for minutes. It is sent once.
    ///
    /// A cancel of the login's own statement loses nothing and is not asked
    /// about, except on production.
    public func send(
        _ action: SessionAction, to target: SessionSnapshot, listedIn listing: ServerActivityListing,
        on session: Session, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async throws -> SessionActionOutcome {
        try Self.check(target)
        guard let sql = DialectActivityProvider(dialect: session.dialect).statement(for: action, on: target) else {
            throw SessionActionError.unsupported
        }
        guard try await connections.connection(for: session).id == listing.connectionID,
              action == .endSession || target.runsStatement else { throw SessionActionError.sessionChanged }
        let isOwnStatement = action == .cancelStatement && listing.access.user == target.user
        guard let authorization = await ProtectionGate.authorize(
            action, on: target, sql: sql, policy: QueryService.policy(for: session),
            target: WriteTarget(session: session), presenter: presenter, asksOffProduction: !isOwnStatement
        ) else { return .declined }
        defer { authorization.finish() }

        let current = try await self.listing(for: session, withLockWaits: false)
        guard current.connectionID == listing.connectionID,
              let now = current.sessions.first(where: { $0.key.id == target.key.id }),
              target.describesSameActivity(as: now), action == .endSession || now.runsStatement
        else { throw SessionActionError.sessionChanged }
        try Self.check(now)
        let connection = try await connections.connection(for: session)
        guard connection.id == current.connectionID else { throw SessionActionError.sessionChanged }
        var answer: BerryValue?
        do {
            let statements = QueryService.execute(
                sql, on: session, autoLimit: nil, recordHistory: false, authorization: authorization,
                via: { connection.execute($0) }
            )
            for try await event in statements {
                if case .rows(let rows) = event, answer == nil { answer = rows.first?.first }
            }
        } catch let error as DriverError {
            // Only an error of the server says that the request had no effect.
            guard case .queryFailed(_, let code, _) = error, !error.isStopByServer else {
                throw SessionActionError.outcomeUnknown
            }
            if let code, Self.noSuchSession.contains(code) { throw SessionActionError.sessionChanged }
            throw error
        } catch {
            throw SessionActionError.outcomeUnknown
        }
        // `pg_terminate_backend` and `pg_cancel_backend` answer false when
        // the pid names no backend any more
        // (https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADMIN-SIGNAL).
        if answer == .bool(false) { throw SessionActionError.sessionChanged }
        return .sent
    }

    /// MySQL's "Unknown thread id"
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html#error_er_no_such_thread)
    /// and SQL Server's "not an active process ID".
    private static let noSuchSession: Set<Int32> = [1094, 6106]

    private static func check(_ session: SessionSnapshot) throws {
        if session.ownRole?.isHeldByThisProcess == true { throw SessionActionError.ownSession }
        if session.state == .background { throw SessionActionError.serverProcess }
    }
}

/// Runs the monitor's statements on the monitor connection.
private struct MonitorQuerying: ActivityQuerying {
    let session: Session
    let connection: any DriverConnection

    func rows(_ statement: String) async throws -> ActivityRows {
        var columns: [String] = []
        var rows: [[BerryValue]] = []
        let connection = connection
        let events = QueryService.execute(
            statement, on: session, autoLimit: nil, recordHistory: false, via: { connection.execute($0) }
        )
        for try await event in events {
            switch event {
            case .columns(let metas): columns = metas.map(\.name)
            case .rows(let batch): rows.append(contentsOf: batch)
            case .complete: break
            }
        }
        return ActivityRows(columns: columns, rows: rows)
    }
}
