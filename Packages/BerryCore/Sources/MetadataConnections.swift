import BerryDriverKit
import Foundation

/// One extra connection per open session and purpose: catalog metadata, so
/// a harvest never queues behind the user's own statements, or the server's
/// session list, so reading it neither waits for those statements nor runs
/// inside a harvest's transaction. Reuses the session's configuration and,
/// when present, its SSH tunnel's local port; never prompts for a credential
/// or opens a second tunnel.
public actor MetadataConnections {
    /// Upper bound for one metadata statement on engines that can enforce it;
    /// see `applyTimeout(on:driver:purpose:)`.
    public static let statementTimeout: Duration = .seconds(15)

    private struct Opened: Sendable {
        let connection: any DriverConnection
        let timeoutApplied: Bool
    }

    private struct Opening {
        let task: Task<Opened, any Error>
        /// Known once a caller got the connection.
        var connectionID: UUID?
    }

    /// The open, or still opening, connection of each session. Callers await
    /// the one task, so a close that arrives mid-connect can wait for the
    /// connection to exist and close it, instead of leaving it open.
    private var opening: [UUID: Opening] = [:]
    /// Sessions closed most recently, oldest first. A pass or a statistics
    /// refresh can still ask for a session's connection after the session
    /// closed; opening one then would hold a connection nothing closes until
    /// the app quits. Session ids are never reused, so only the last few
    /// closes need remembering, and the list stays bounded.
    private var closed: [UUID] = []
    private static let closedMemory = 64
    private let driverType: @Sendable (DriverID) -> (any DatabaseDriver.Type)?
    private let purpose: SideConnectionPurpose
    private let ownSessions: OwnServerSessions
    private let isReadOnly: Bool

    public init(purpose: SideConnectionPurpose = .metadata) {
        self.init(purpose: purpose, driverType: DriverRegistry.driverType)
    }

    /// `isReadOnly` opens each connection in read-only mode, whatever the mode
    /// of its session is. The engines without one are those that
    /// `DriverID.enforcesReadOnlyMode` leaves out.
    package init(isReadOnly: Bool) {
        self.init(isReadOnly: isReadOnly, driverType: DriverRegistry.driverType)
    }

    /// Takes the driver lookup so a test can supply a scripted driver without
    /// replacing a driver in the process-wide registry, and the registry of
    /// the app's own sessions so a test can read what was registered.
    init(
        purpose: SideConnectionPurpose = .metadata, isReadOnly: Bool = false, ownSessions: OwnServerSessions = .shared,
        driverType: @escaping @Sendable (DriverID) -> (any DatabaseDriver.Type)?
    ) {
        self.purpose = purpose
        self.isReadOnly = isReadOnly
        self.ownSessions = ownSessions
        self.driverType = driverType
    }

    /// The session's metadata connection, opened on first use and kept until
    /// `close(sessionID:)` or `closeAll()`. Throws `CancellationError` when
    /// the session was closed, before or while the connection was opening.
    ///
    /// An opening that takes longer than `bound` is given up: the next call
    /// opens another connection, and this one is closed if it still comes.
    /// A tunnel or a pooler can accept a connection and never answer on it.
    public func connection(for session: Session, within bound: Duration? = nil) async throws -> any DriverConnection {
        guard !closed.contains(session.id) else { throw CancellationError() }
        let task: Task<Opened, any Error>
        if let existing = opening[session.id] {
            task = existing.task
        } else {
            task = Task { try await self.open(session) }
            opening[session.id] = Opening(task: task)
        }
        let opened: Opened
        do {
            if let bound {
                guard let answer = try await boundedResult(within: bound, of: { try await task.value }) else {
                    if opening[session.id]?.task == task { abandon(sessionID: session.id) }
                    throw ServerActivityMonitor.noAnswer(within: bound)
                }
                opened = answer
            } else {
                opened = try await task.value
            }
        } catch {
            if opening[session.id]?.task == task { opening[session.id] = nil }
            throw error
        }
        guard opening[session.id]?.task == task else { throw CancellationError() }
        opening[session.id]?.connectionID = opened.connection.id
        return opened.connection
    }

    public func close(sessionID: UUID) async {
        remember(closed: sessionID)
        guard let task = opening.removeValue(forKey: sessionID)?.task else { return }
        await Self.closeWhenOpened(task)
    }

    /// Closes the session's connection, waiting for one still opening, and
    /// forgets it, so the next `connection(for:)` connects again. For a
    /// connection a pass found dead: unlike `close(sessionID:)`, the session
    /// stays open. A session already closed has nothing left to discard.
    public func discard(sessionID: UUID) async {
        guard let task = opening.removeValue(forKey: sessionID)?.task else { return }
        await Self.closeWhenOpened(task)
    }

    /// The same for `connection` alone. A read that was given up can find out
    /// late that its connection is dead, when the session has another one.
    func discard(_ connection: any DriverConnection, sessionID: UUID) async {
        guard opening[sessionID]?.connectionID == connection.id else { return }
        await discard(sessionID: sessionID)
    }

    /// Forgets the session's connection before it returns and closes it in the
    /// background, so the next `connection(for:)` opens another one at once.
    /// For a connection whose statement was given up: closing waits for the
    /// statement on a driver that cannot cancel it, as SQL Server's cannot
    /// for a catalog read.
    public func abandon(sessionID: UUID) {
        guard let task = opening.removeValue(forKey: sessionID)?.task else { return }
        Task { await Self.closeWhenOpened(task) }
    }

    /// The same for `connection` alone.
    func abandon(_ connection: any DriverConnection, sessionID: UUID) {
        guard opening[sessionID]?.connectionID == connection.id else { return }
        abandon(sessionID: sessionID)
    }

    public func closeAll() async {
        for sessionID in opening.keys { remember(closed: sessionID) }
        let tasks = opening.values.map(\.task)
        opening.removeAll()
        for task in tasks {
            await Self.closeWhenOpened(task)
        }
    }

    var cachedSessionCount: Int { opening.count }

    private func remember(closed sessionID: UUID) {
        closed.append(sessionID)
        if closed.count > Self.closedMemory { closed.removeFirst(closed.count - Self.closedMemory) }
    }

    /// Whether the session's metadata connection bounds its statements, each
    /// on its own or through a session setting. Waits for a connection that is
    /// still opening.
    func timeoutApplied(sessionID: UUID) async -> Bool {
        guard let task = opening[sessionID]?.task, let opened = try? await task.value else { return false }
        return opened.timeoutApplied
    }

    private func open(_ session: Session) async throws -> Opened {
        var effective = session.effectiveConfig
        effective.isReadOnly = effective.isReadOnly || isReadOnly
        guard let driverType = driverType(effective.driver) else {
            throw DriverError.unsupported("Driver \(effective.driver.rawValue) is not registered")
        }
        let connection = try await OwnConnection.open(
            effective, named: purpose.applicationName, role: purpose.ownRole,
            sessionID: session.id, profileID: session.profileID, driver: driverType, ownSessions: ownSessions
        )
        let applied = await Self.applyTimeout(on: connection, driver: effective.driver, purpose: purpose)
        await Self.boundLockWait(on: connection, driver: effective.driver)
        return Opened(connection: connection, timeoutApplied: applied)
    }

    /// A connect still in flight is awaited so the connection it produces is
    /// closed; a connect that failed has nothing to close.
    private static func closeWhenOpened(_ task: Task<Opened, any Error>) async {
        if case .success(let opened) = await task.result {
            await opened.connection.close()
        }
    }

    /// Bounds the catalog reads of a connection that is not kept here as
    /// those of a session's metadata connection are bounded.
    package static func boundReads(on connection: any DriverConnection, driver: DriverID) async {
        _ = await applyTimeout(on: connection, driver: driver, purpose: .metadata)
        await boundLockWait(on: connection, driver: driver)
    }

    /// Bounds the statements of a connection that can do so on its own,
    /// which leaves nothing on the server session: on MySQL and MariaDB each
    /// statement, on PostgreSQL the statements of each pass or statistics
    /// refresh, which read in one transaction. Otherwise tries the driver's
    /// session statements in order and stops at the first one the server
    /// accepts. A session setting is a fallback with a known limit: a
    /// connection pooler in transaction mode gives the server session to other
    /// clients between transactions, so the setting can follow the session
    /// away from this connection and reach another client
    /// (https://www.pgbouncer.org/features.html lists SET as never supported
    /// in transaction pooling). The timeout is a safeguard, not a requirement:
    /// a server that rejects every alternative keeps its connection, which
    /// then runs without a bound. Nothing is logged, because a rejection
    /// message can carry details of the server.
    private static func applyTimeout(
        on connection: any DriverConnection, driver: DriverID, purpose: SideConnectionPurpose
    ) async -> Bool {
        // PostgreSQL bounds a statement on its own only inside a catalog
        // read scope (`StatementBoundingConnection`), and the monitor's
        // statements open none, so its session gets the setting instead.
        let scopedOnly = driver == .postgres && purpose == .monitor
        if !scopedOnly, let bounding = connection as? any StatementBoundingConnection,
           await bounding.boundEachStatement(by: statementTimeout) {
            return true
        }
        for statement in timeoutStatementAlternatives(for: driver, purpose: purpose) {
            do {
                for try await _ in connection.execute(statement) {}
                return true
            } catch {
                // A server without this variable rejects the statement.
            }
        }
        return false
    }

    /// Makes a SQL Server connection give up on a lock after
    /// `statementTimeout`. By default it waits without limit, and the locks
    /// of another session's uncommitted DDL are on the catalog's own rows:
    /// on SQL Server 2022 a harvest waited until that session ended its
    /// transaction. The setting is in milliseconds and lasts for the
    /// connection
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-lock-timeout-transact-sql).
    ///
    /// It bounds each wait for a lock and not how long a statement runs, so
    /// it does not count for `timeoutApplied(sessionID:)`. A server that
    /// refuses it keeps its connection, as one that refuses a timeout does.
    private static func boundLockWait(on connection: any DriverConnection, driver: DriverID) async {
        guard driver == .sqlserver else { return }
        let milliseconds = statementTimeout.components.seconds * 1000
        do {
            for try await _ in connection.execute("SET LOCK_TIMEOUT \(milliseconds)") {}
        } catch {
            // The reads then wait for a lock as they do without the setting.
        }
    }

    /// The session statements that bound a metadata query on a connection that
    /// cannot bound each statement on its own, in the order they are tried.
    /// For catalog reads PostgreSQL always can, so only MySQL is listed: a
    /// MySQL server before 8.0.3, a MariaDB server before 10.1.2, or one
    /// whose version the driver cannot read. Statements on engines not listed
    /// may run without limit; on SQL Server only their waits for locks are
    /// bounded, see `boundLockWait(on:driver:)`.
    ///
    /// - PostgreSQL, monitor connection only: `statement_timeout` ends any
    ///   statement that runs longer.
    ///   https://www.postgresql.org/docs/current/runtime-config-client.html#GUC-STATEMENT-TIMEOUT
    /// - MySQL: `max_execution_time` is in milliseconds and bounds read-only
    ///   `SELECT` statements only, so a `SHOW` statement is not covered.
    ///   https://dev.mysql.com/doc/refman/8.0/en/server-system-variables.html#sysvar_max_execution_time
    /// - A server that rejects the MySQL variable gets the second MySQL
    ///   alternative. MariaDB documents `max_statement_time` for that purpose:
    ///   seconds, global or session scope, every query.
    ///   https://mariadb.com/kb/en/server-system-variables/#max_statement_time
    static func timeoutStatementAlternatives(
        for driver: DriverID, purpose: SideConnectionPurpose = .metadata
    ) -> [String] {
        let seconds = statementTimeout.components.seconds
        switch driver {
        case .mysql:
            return [
                "SET SESSION max_execution_time = \(seconds * 1000)",
                "SET SESSION max_statement_time = \(seconds)",
            ]
        case .postgres where purpose == .monitor:
            return ["SET statement_timeout = '\(seconds * 1000)ms'"]
        default: return []
        }
    }
}
