import BerryDriverKit
import Foundation

/// One extra connection per open session for the query plans that
/// `ReadOnlyConnections` cannot make: those of SQL Server and libSQL, which
/// have no read-only connection, and those of a write on MySQL and MariaDB,
/// which refuse `EXPLAIN UPDATE` in a read-only transaction (error 1792,
/// observed on MySQL 8.4 and 9.7 and on MariaDB 11.8). The server does not
/// keep these connections read-only, so only `PlanRouter` hands them out, and
/// only for a request that plans a statement without running it.
///
/// Like `MetadataConnections`, it reuses the session's configuration and its
/// SSH tunnel's local port, never prompts for a credential or opens a second
/// tunnel, and never opens a connection for a session that was closed.
///
/// A connection serves one caller at a time (`withLease`). On SQL Server the
/// session answers with plans while one is made, and a plan request consists
/// of several batches.
public actor PlanConnections {
    private struct Waiter {
        let id: UUID
        /// Gets true with the lease, false when the connection was retired
        /// and the wait has to start over.
        let continuation: CheckedContinuation<Bool, any Error>
    }

    /// One connection the pool opened, or is opening, for a session.
    private struct Slot {
        let sessionID: UUID
        let driver: DriverID
        var opening: Task<any DriverConnection, any Error>
        var isHeld = false
        /// The connection was opened for the lease that takes it, so it needs
        /// no check that it still answers.
        var isFresh = true
        var waiters: [Waiter] = []
        /// Names the lease that is out, so that a cancel that arrives late
        /// is not taken for one of the next lease.
        var lease: UUID?
        /// The lease's work has the connection, and a statement can run.
        var isServing = false
        /// Ends the work of the lease's holder.
        var cancelHolder: (@Sendable () -> Void)?
        /// Handed out no more; closes when its lease ends.
        var isRetired = false
    }

    private var slots: [UUID: Slot] = [:]
    /// The slot that serves each session's next lease.
    private var current: [UUID: UUID] = [:]
    /// Sessions closed most recently, oldest first; see `MetadataConnections`
    /// for why only the last few are kept.
    private var closed: [UUID] = []
    private static let closedMemory = 64
    /// Set by `closeAll()`: the pool opens nothing after it, for any session.
    private var isShutDown = false
    private let driverType: @Sendable (DriverID) -> (any DatabaseDriver.Type)?
    private let ownSessions: OwnServerSessions

    public init() {
        self.init(driverType: DriverRegistry.driverType)
    }

    /// Takes the driver lookup so a test can supply a scripted driver without
    /// replacing a driver in the process-wide registry, and the registry of
    /// the app's own sessions so a test can read what was registered.
    init(
        ownSessions: OwnServerSessions = .shared,
        driverType: @escaping @Sendable (DriverID) -> (any DatabaseDriver.Type)?
    ) {
        self.ownSessions = ownSessions
        self.driverType = driverType
    }

    /// Starts to open the connection of a SQL Server session, so that the
    /// first plan does not wait for a login. Does not wait for it. A failure
    /// is forgotten, and the first lease tries again. Other engines open on
    /// first use.
    public func openEarly(for session: Session) {
        guard session.config.driver == .sqlserver, session.capabilities.explain, isOpen(session),
              current[session.id] == nil
        else { return }
        let slotID = startOpening(session)
        guard let opening = slots[slotID]?.opening else { return }
        // Hours can pass before the first plan.
        slots[slotID]?.isFresh = false
        Task { [weak self] in
            if case .failure = await opening.result { await self?.dropUnused(slotID) }
        }
    }

    /// Runs `body` with the session's connection, opened on first use, while
    /// no other lease on it is out. A cached connection that no longer
    /// answers is replaced before `body` sees it.
    ///
    /// The connection is closed afterwards when `body` threw
    /// `PlanCleanupFailed`, since its session may still answer with plans, or
    /// when the caller was cancelled before the connection was open or on SQL
    /// Server. FreeTDS cannot end a statement that runs, so a cancelled
    /// caller's plan may go on for a while, and the next lease gets a new
    /// connection at once instead of waiting for it. The other drivers end
    /// the statement and keep the connection: a MySQL one that closes under a
    /// statement can stop the process (`MySQLDriverConnection.close()`).
    ///
    /// Throws `CancellationError` for a session that was closed, before or
    /// while the caller waited, and `PlanConnectionUnavailable` when the
    /// connection could not be opened.
    public func withLease<Value: Sendable>(
        for session: Session, _ body: @escaping @Sendable (any DriverConnection) async throws -> Value
    ) async throws -> Value {
        let slotID = try await take(session)
        let lease = UUID()
        slots[slotID]?.lease = lease
        let work = Task {
            let connection = try await self.connection(of: slotID, for: session)
            try Task.checkCancellation()
            self.slots[slotID]?.isServing = true
            return try await body(connection)
        }
        slots[slotID]?.cancelHolder = { work.cancel() }
        if slots[slotID]?.isRetired != false { work.cancel() }
        let outcome = await withTaskCancellationHandler {
            await work.result
        } onCancel: {
            work.cancel()
            Task { await self.giveUp(lease, on: slotID) }
        }
        var mustClose = false
        if case .failure(let error) = outcome {
            mustClose = error is PlanCleanupFailed || (error.isCancellation && closesOnCancel(slotID))
        }
        await release(slotID, mustClose: mustClose)
        return try outcome.get()
    }

    /// Ends the work on the session's connection and closes it, once that
    /// work has returned. The session is never connected again.
    public func close(sessionID: UUID) async {
        remember(closed: sessionID)
        guard let slotID = current[sessionID] else { return }
        await close(slotID)
    }

    /// Closes every connection, as `close(sessionID:)` does, and opens none
    /// afterwards, for any session.
    public func closeAll() async {
        isShutDown = true
        for slotID in Array(current.values) { await close(slotID) }
    }

    var cachedSessionCount: Int { current.count }
    /// How many callers wait for a lease, so a test can tell that one does.
    var leasesWaiting: Int { slots.values.reduce(0) { $0 + $1.waiters.count } }

    // MARK: - Leases

    private func isOpen(_ session: Session) -> Bool { !isShutDown && !closed.contains(session.id) }

    private func take(_ session: Session) async throws -> UUID {
        while true {
            try Task.checkCancellation()
            guard isOpen(session) else { throw CancellationError() }
            let slotID = current[session.id] ?? startOpening(session)
            guard slots[slotID]?.isHeld == true else {
                slots[slotID]?.isHeld = true
                return slotID
            }
            if try await waitForLease(on: slotID) { return slotID }
        }
    }

    private func waitForLease(on slotID: UUID) async throws -> Bool {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, any Error>) in
                // The cancel handler may have run before this registered.
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                slots[slotID]?.waiters.append(Waiter(id: id, continuation: continuation))
            }
        } onCancel: {
            Task { await self.stopWaiting(id, on: slotID) }
        }
    }

    private func stopWaiting(_ id: UUID, on slotID: UUID) {
        guard let index = slots[slotID]?.waiters.firstIndex(where: { $0.id == id }),
              let waiter = slots[slotID]?.waiters.remove(at: index)
        else { return }
        waiter.continuation.resume(throwing: CancellationError())
    }

    /// The connection of a held slot, replaced when it no longer answers: a
    /// server, a pooler or a tunnel ends an idle one on its own schedule.
    private func connection(of slotID: UUID, for session: Session) async throws -> any DriverConnection {
        guard let slot = slots[slotID] else { throw CancellationError() }
        let connection: any DriverConnection
        do {
            connection = try await slot.opening.value
        } catch {
            await retire(slotID)
            throw PlanConnectionUnavailable(reason: error)
        }
        if slot.isFresh {
            slots[slotID]?.isFresh = false
            return connection
        }
        if await connection.ping() { return connection }
        await connection.close()
        guard slots[slotID]?.isRetired == false else { throw CancellationError() }
        let opening = open(session)
        slots[slotID]?.opening = opening
        do {
            return try await opening.value
        } catch {
            await retire(slotID)
            throw PlanConnectionUnavailable(reason: error)
        }
    }

    private func closesOnCancel(_ slotID: UUID) -> Bool {
        guard let slot = slots[slotID] else { return false }
        return slot.driver == .sqlserver || !slot.isServing
    }

    /// The caller with `lease` was cancelled.
    private func giveUp(_ lease: UUID, on slotID: UUID) async {
        guard slots[slotID]?.lease == lease, closesOnCancel(slotID) else { return }
        await retire(slotID)
    }

    /// Hands the lease to the next caller, or closes the connection.
    private func release(_ slotID: UUID, mustClose: Bool) async {
        if mustClose {
            await retire(slotID)
        } else if let slot = slots[slotID], !slot.isRetired, slot.waiters.isEmpty,
                  let connection = try? await slot.opening.value {
            await Self.leaveDatabase(connection, driver: slot.driver)
        }
        guard var slot = slots[slotID] else { return }
        slot.isHeld = false
        slot.lease = nil
        slot.isServing = false
        slot.cancelHolder = nil
        if slot.isRetired {
            slots[slotID] = nil
            await Self.closeWhenOpened(slot.opening)
            return
        }
        let next = slot.waiters.isEmpty ? nil : slot.waiters.removeFirst()
        slot.isHeld = next != nil
        slots[slotID] = slot
        next?.continuation.resume(returning: true)
    }

    // MARK: - Opening and closing

    private func startOpening(_ session: Session) -> UUID {
        let slotID = UUID()
        slots[slotID] = Slot(sessionID: session.id, driver: session.config.driver, opening: open(session))
        current[session.id] = slotID
        return slotID
    }

    /// Takes the slot out of service: the next lease opens another
    /// connection, and those who waited for this one start over. Closes the
    /// connection unless a lease on it is out, whose end then closes it.
    private func retire(_ slotID: UUID) async {
        guard var slot = slots[slotID], !slot.isRetired else { return }
        slot.isRetired = true
        let waiters = slot.waiters
        slot.waiters = []
        slots[slotID] = slot.isHeld ? slot : nil
        if current[slot.sessionID] == slotID { current[slot.sessionID] = nil }
        for waiter in waiters { waiter.continuation.resume(returning: false) }
        if !slot.isHeld { await Self.closeWhenOpened(slot.opening) }
    }

    private func close(_ slotID: UUID) async {
        slots[slotID]?.cancelHolder?()
        await retire(slotID)
    }

    private func dropUnused(_ slotID: UUID) async {
        guard slots[slotID]?.isHeld == false else { return }
        await retire(slotID)
    }

    private func remember(closed sessionID: UUID) {
        closed.append(sessionID)
        if closed.count > Self.closedMemory { closed.removeFirst(closed.count - Self.closedMemory) }
    }

    /// Sent once to a connection that opened, so that a plan waits at most
    /// five seconds for a lock another session holds, such as that of a DDL
    /// statement not yet committed. The connection is not used without it.
    ///
    /// - SQL Server: milliseconds, for the rest of the connection
    ///   (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-lock-timeout-transact-sql).
    /// - MySQL and MariaDB: seconds, for metadata locks
    ///   (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_lock_wait_timeout).
    static func setup(for driver: DriverID) -> [String] {
        switch driver {
        case .sqlserver: ["SET LOCK_TIMEOUT 5000"]
        case .mysql: ["SET SESSION lock_wait_timeout = 5"]
        default: []
        }
    }

    /// Moves a SQL Server connection to `master` until the next plan. The
    /// server does not drop or restore a database that another session is in
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/drop-database-transact-sql),
    /// and the user may want to do either. Every login may use `master`.
    ///
    /// Azure SQL Database refuses `USE`
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/use-transact-sql).
    /// The connection stays in use where it is then, and one that was lost
    /// is found by the check before the next lease.
    private static func leaveDatabase(_ connection: any DriverConnection, driver: DriverID) async {
        guard driver == .sqlserver,
              (connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase != "master"
        else { return }
        try? await connection.setDatabase("master")
    }

    private func open(_ session: Session) -> Task<any DriverConnection, any Error> {
        let driverType = driverType
        let ownSessions = ownSessions
        return Task {
            let purpose = SideConnectionPurpose.plan
            let effective = session.effectiveConfig.withApplicationName(purpose.applicationName)
            guard let driver = driverType(effective.driver) else {
                throw DriverError.unsupported("Driver \(effective.driver.rawValue) is not registered")
            }
            let connection = try await driver.init().connect(effective)
            do {
                for statement in Self.setup(for: effective.driver) {
                    for try await _ in connection.execute(statement) {}
                }
                await Self.leaveDatabase(connection, driver: effective.driver)
            } catch {
                await connection.close()
                throw error
            }
            if let identifying = connection as? any ServerSessionIdentifying {
                await ownSessions.register(
                    identifying, role: purpose.ownRole, sessionID: session.id, profileID: session.profileID
                )
            }
            return connection
        }
    }

    /// A connect still in flight is awaited so the connection it produces is
    /// closed; a connect that failed has nothing to close.
    private static func closeWhenOpened(_ task: Task<any DriverConnection, any Error>) async {
        if case .success(let connection) = await task.result { await connection.close() }
    }
}
