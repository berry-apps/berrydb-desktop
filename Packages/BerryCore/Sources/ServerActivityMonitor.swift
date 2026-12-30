import BerryDriverKit
import Foundation

/// One reading of a server's sessions, and the monitor connection that made
/// it.
public struct ServerActivityListing: Sendable, Equatable {
    public let sessions: [SessionSnapshot]
    public let access: ActivityAccess
    /// Who waits for whom. Nil when no listed session waits for a lock.
    public let lockWaits: LockWaits?
    /// When the server was asked who waits for whom: before `readAt` when
    /// the answer was taken over from an earlier list.
    let waitsReadAt: Date
    /// When it was read, by this machine's clock.
    public let readAt: Date
    /// A session is ended only through the connection that listed it. A
    /// server that restarted hands its identifiers out again and drops
    /// every connection, so a list read through an earlier connection may
    /// name sessions that are other sessions now.
    let connectionID: UUID

    init(
        sessions: [SessionSnapshot], access: ActivityAccess = ActivityAccess(), lockWaits: LockWaits? = nil, readAt: Date = Date(),
        waitsReadAt: Date? = nil, connectionID: UUID
    ) {
        self.waitsReadAt = waitsReadAt ?? readAt
        self.sessions = sessions
        self.access = access
        self.lockWaits = lockWaits
        self.readAt = readAt
        self.connectionID = connectionID
    }
}

extension ServerActivityListing {
    /// Who waits for whom, when `sessions`, read at `time`, has the same
    /// ones waiting and the answer is recent enough.
    fileprivate func waits(stillOf sessions: [SessionSnapshot], at time: Date, life: TimeInterval) -> LockWaits? {
        let age = time.timeIntervalSince(waitsReadAt)
        guard let lockWaits, lockWaits.isRead, age >= 0, age < life else { return nil }
        func waiting(_ sessions: [SessionSnapshot]) -> Set<ServerSessionKey> { Set(sessions.filter(\.waitsForLock).map(\.key)) }
        guard waiting(sessions) == waiting(self.sessions) else { return nil }
        return lockWaits.aged(by: .seconds(time.timeIntervalSince(readAt)))
    }
}

public enum SessionActionError: Error, Equatable, Sendable {
    /// A connection of this process holds the session.
    case ownSession
    /// The session is a process of the server's own.
    case serverProcess
    /// An index build, which is ended by dropping the index
    /// (https://www.mongodb.com/docs/manual/core/index-creation/).
    case indexBuild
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
    let connections: MetadataConnections
    private let ownSessions: OwnServerSessions

    /// `connections` is a pool opened for `SideConnectionPurpose.monitor`.
    public init(connections: MetadataConnections, ownSessions: OwnServerSessions = .shared) {
        self.connections = connections
        self.ownSessions = ownSessions
    }

    /// How long the server may take to say who waits for whom. The list is
    /// shown without it after that.
    var lockWaitBound: Duration = .seconds(5)

    /// How long the server may take for the list in all. A connection that
    /// broke without a word, as one does while the Mac sleeps, would keep a
    /// read waiting for good. Longer than any limit the server is given.
    /// Opening the connection may take as long again.
    static let listBound: Duration = .seconds(30)
    var listBound = Self.listBound

    static func noAnswer(within bound: Duration) -> DriverError {
        .connectionLost("no answer within \(Int(bound.seconds)) seconds")
    }

    /// How long the plan of a running statement may take in all.
    var planBound: Duration = .seconds(15)

    /// How long an answer about who waits for whom is good for, while the
    /// same sessions wait. The servers gather it from their lock tables,
    /// which is the costly part of a list that is read every few seconds.
    static let lockWaitLife: TimeInterval = 10
    var lockWaitLife = Self.lockWaitLife

    /// Reads the sessions. `earlier` is the list a refresh follows: what it
    /// found out about the login is not asked for again, nor who waits for
    /// whom within `lockWaitLife`.
    public func listing(for session: Session, following earlier: ServerActivityListing? = nil) async throws -> ServerActivityListing {
        try await listing(for: session, following: earlier, withLockWaits: true)
    }

    func listing(
        for session: Session, following earlier: ServerActivityListing? = nil, withLockWaits: Bool
    ) async throws -> ServerActivityListing {
        let connection = try await connections.connection(for: session, within: listBound)
        guard let listing = try await boundedResult(within: listBound, of: {
            try await read(on: connection, for: session, following: earlier, withLockWaits: withLockWaits)
        }) else {
            await connections.abandon(connection, sessionID: session.id)
            throw Self.noAnswer(within: listBound)
        }
        return listing
    }

    private func read(
        on connection: any DriverConnection, for session: Session, following earlier: ServerActivityListing?, withLockWaits: Bool
    ) async throws -> ServerActivityListing {
        let earlier = earlier?.connectionID == connection.id ? earlier : nil
        do {
            let querying = MonitorQuerying(session: session, connection: connection)
            let context = ActivityContext(
                querying: querying,
                ownSessions: await ownSessions.roles(sessionID: session.id, profileID: session.profileID),
                ownApplications: OwnServerSessions.helperApplications, knownAccess: earlier?.access
            )
            let provider = DialectActivityProvider(dialect: session.dialect)
            let snapshot = try await provider.snapshot(context)
            let readAt = Date()
            var lockWaits: LockWaits?
            var waitsReadAt = readAt
            if withLockWaits, snapshot.sessions.contains(where: \.waitsForLock) {
                if let earlier, let known = earlier.waits(stillOf: snapshot.sessions, at: readAt, life: lockWaitLife) {
                    lockWaits = known
                    waitsReadAt = earlier.waitsReadAt
                } else {
                    lockWaits = await boundedAnswer(within: lockWaitBound) { await provider.lockWaits(querying) }
                        ?? LockWaits(isRead: false)
                }
            }
            return ServerActivityListing(
                sessions: snapshot.sessions, access: snapshot.access, lockWaits: lockWaits, readAt: readAt,
                waitsReadAt: waitsReadAt, connectionID: connection.id
            )
        } catch {
            // A connection the server dropped would fail every later read;
            // the next one connects again.
            if await !connection.ping() { await connections.discard(connection, sessionID: session.id) }
            throw error
        }
    }

    /// Carries out `action` on `target`, which `listing` showed. Asks first,
    /// through `presenter`; then reads the server's sessions again and sends
    /// the statement only when the session is still the one that was shown,
    /// since the confirmation can stay open for minutes. It is sent once.
    ///
    /// A session under the app's own login is asked about like any other:
    /// an application and the people who look after it often share one.
    public func send(
        _ action: SessionAction, to target: SessionSnapshot, listedIn listing: ServerActivityListing,
        on session: Session, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async throws -> SessionActionOutcome {
        try Self.check(target)
        guard let sql = DialectActivityProvider(dialect: session.dialect).statement(for: action, on: target) else {
            throw SessionActionError.unsupported
        }
        guard let authorization = try await Self.approval(
            for: action, on: target, by: sql, listedIn: listing, policy: QueryService.policy(for: session),
            at: WriteTarget(session: session), presenter: presenter,
            connectionID: { try await connections.connection(for: session, within: listBound).id },
            relist: { try await self.listing(for: session, withLockWaits: false) }
        ) else { return .declined }
        defer { authorization.finish() }

        let connection = try await connections.connection(for: session, within: listBound)
        guard connection.id == listing.connectionID else { throw SessionActionError.sessionChanged }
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

    /// Asks for approval to carry out `action` on `target` with `statement`,
    /// then reads the list again and makes sure that the server still shows
    /// what was asked about, through the same connection. Nil when declined.
    static func approval(
        for action: SessionAction, on target: SessionSnapshot, by statement: String, listedIn listing: ServerActivityListing,
        policy: ProtectionPolicy, at place: WriteTarget, presenter: (any WritePrompter)?,
        connectionID: @Sendable () async throws -> UUID, relist: @Sendable () async throws -> ServerActivityListing
    ) async throws -> WriteAuthorization? {
        guard try await connectionID() == listing.connectionID, action == .endSession || target.runsStatement else {
            throw SessionActionError.sessionChanged
        }
        guard let authorization = await ProtectionGate.authorize(
            action, on: target, sql: statement, policy: policy, target: place, presenter: presenter
        ) else { return nil }
        do {
            let current = try await relist()
            guard current.connectionID == listing.connectionID,
                  let now = current.sessions.first(where: { $0.key.id == target.key.id }),
                  target.describesSameActivity(as: now), action == .endSession || now.runsStatement
            else { throw SessionActionError.sessionChanged }
            try check(now)
            return authorization
        } catch {
            authorization.finish()
            throw error
        }
    }

    /// MySQL's "Unknown thread id"
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html#error_er_no_such_thread)
    /// and SQL Server's "not an active process ID".
    private static let noSuchSession: Set<Int32> = [1094, 6106]

    static func check(_ session: SessionSnapshot) throws {
        if session.ownRole?.isHeldByThisProcess == true { throw SessionActionError.ownSession }
        if session.state == .background { throw SessionActionError.serverProcess }
        if session.operation?.isIndexBuild == true { throw SessionActionError.indexBuild }
    }
}

/// Runs statements that only read on a side connection of `session`.
struct MonitorQuerying: ActivityQuerying {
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

    func rows(_ statement: String, within limit: Duration) async throws -> ActivityRows? {
        try await boundedResult(within: limit) { try await rows(statement) }
    }
}
