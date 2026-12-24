import BerryDriverKit
import Foundation

/// One reading of a server's sessions, and the monitor connection that made
/// it.
public struct ServerActivityListing: Sendable, Equatable {
    public let sessions: [SessionSnapshot]
    /// A session is ended only through the connection that listed it. A
    /// server that restarted hands its identifiers out again and drops
    /// every connection, so a list read through an earlier connection may
    /// name sessions that are other sessions now.
    let connectionID: UUID
}

public enum SessionTerminationError: Error, Equatable, Sendable {
    /// A connection of this process holds the session.
    case ownSession
    /// The engine has no statement that ends the session.
    case unsupported
    /// The session ended, runs another statement, or was listed through a
    /// connection that is gone.
    case sessionChanged
}

public enum SessionTerminationOutcome: Equatable, Sendable {
    case terminated
    /// The confirmation was declined; nothing was sent.
    case declined
}

/// Reads a server's sessions and ends one, on the session's monitor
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

    public func listing(for session: Session) async throws -> ServerActivityListing {
        let connection = try await connections.connection(for: session)
        do {
            let context = ActivityContext(
                querying: MonitorQuerying(session: session, connection: connection),
                ownSessions: await ownSessions.roles(sessionID: session.id, profileID: session.profileID),
                ownApplications: OwnServerSessions.helperApplications
            )
            let snapshot = try await DialectActivityProvider(dialect: session.dialect).snapshot(context)
            return ServerActivityListing(sessions: snapshot.sessions, connectionID: connection.id)
        } catch {
            // A connection the server dropped would fail every later read;
            // the next one connects again.
            if await !connection.ping() { await connections.discard(sessionID: session.id) }
            // The app's own limit, which is a setting of this session
            // (`MetadataConnections`), so the driver takes it for the server's.
            if case DriverError.queryFailed(_, _, let fields?) = error, fields.code == "57014" { throw DriverError.cancelled }
            throw error
        }
    }

    /// Ends `target`, which `listing` showed. Asks first, through
    /// `presenter`; then reads the server's sessions again and sends the
    /// statement only when the session is still the one that was shown,
    /// since the confirmation can stay open for minutes.
    public func terminate(
        _ target: SessionSnapshot, listedIn listing: ServerActivityListing, on session: Session,
        presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async throws -> SessionTerminationOutcome {
        guard target.ownRole?.isHeldByThisProcess != true else { throw SessionTerminationError.ownSession }
        let provider = DialectActivityProvider(dialect: session.dialect)
        guard let sql = provider.terminationPlan(for: target)?.sql else { throw SessionTerminationError.unsupported }
        guard try await connections.connection(for: session).id == listing.connectionID else {
            throw SessionTerminationError.sessionChanged
        }
        let request = WriteRequest.serverSession(target, terminationSQL: sql, target: WriteTarget(session: session))
        guard let authorization = await ProtectionGate.authorize(
            request, policy: QueryService.policy(for: session), presenter: presenter
        ) else { return .declined }
        defer { authorization.finish() }

        let current = try await self.listing(for: session)
        guard current.connectionID == listing.connectionID,
              let now = current.sessions.first(where: { $0.key.id == target.key.id }),
              target.describesSameActivity(as: now)
        else { throw SessionTerminationError.sessionChanged }
        guard now.ownRole?.isHeldByThisProcess != true else { throw SessionTerminationError.ownSession }
        let connection = try await connections.connection(for: session)
        guard connection.id == current.connectionID else { throw SessionTerminationError.sessionChanged }
        var answer: BerryValue?
        let statements = QueryService.execute(
            sql, on: session, autoLimit: nil, recordHistory: false, authorization: authorization,
            via: { connection.execute($0) }
        )
        for try await event in statements {
            if case .rows(let rows) = event, answer == nil { answer = rows.first?.first }
        }
        // `pg_terminate_backend` answers false when the pid names no
        // backend any more
        // (https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADMIN-SIGNAL).
        if answer == .bool(false) { throw SessionTerminationError.sessionChanged }
        return .terminated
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
