import BerryDriverKit
import Foundation

/// One extra connection per open session for the query plans that
/// `ReadOnlyConnections` cannot make: those of SQL Server and libSQL, which
/// have no read-only connection, and those of a write on MySQL and MariaDB,
/// which refuse `EXPLAIN UPDATE` in a read-only transaction (error 1792,
/// observed on MySQL 8.4 and 9.7 and on MariaDB 11.8). The server does not
/// keep these connections read-only, so only `PlanRouter` hands them out, and
/// only for a request that plans a statement without running it or for a
/// SELECT the app wrote itself.
///
/// The pool of the purpose `reading` has the connections on which
/// `ReadingConnection` reads rows. Those are read-only where the engine has
/// such a mode.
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
        /// When a lease last ended without an error, so that the server had
        /// answered. Nil after one that failed and for a lost connection.
        var answered: ContinuousClock.Instant?
        /// Ends the work of the lease's holder.
        var cancelHolder: (@Sendable () -> Void)?
        /// Returns when that work has.
        var untilHolderEnds: (@Sendable () async -> Void)?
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
    private let purpose: SideConnectionPurpose
    private let now: @Sendable () -> ContinuousClock.Instant
    /// A server that was reached before and says nothing for this long counts
    /// as gone.
    private static let pingLimit: Duration = .seconds(10)
    /// How long the end of a reading is waited for, which is as long as the
    /// drivers wait for a cancel before they close.
    private let closeLimit: Duration
    /// For so long after an answer `prepare(for:)` does not ask for another
    /// one. A reading in parts sends its statements closer together than that,
    /// and the check would add a round trip to each of them.
    private static let answerLasts: Duration = .seconds(30)

    /// For the readings of the whole app, since a session can be shown in more
    /// than one window. `ConnectionManager` closes the connection of a session
    /// with the session.
    ///
    /// A window that closes need not close its session, so the last one of a
    /// session calls `BoundedReader.endAll(of:)`. SQL Server and libSQL have no
    /// limit of their own that would end the statement.
    static let reading = PlanConnections(purpose: .reading, driverType: DriverRegistry.driverType)

    public init() {
        self.init(driverType: DriverRegistry.driverType)
    }

    /// Takes the driver lookup so a test can supply a scripted driver without
    /// replacing a driver in the process-wide registry, the registry of the
    /// app's own sessions so a test can read what was registered, the time so a
    /// test can move it, and the limit so that a busy machine passes none.
    init(
        purpose: SideConnectionPurpose = .plan, ownSessions: OwnServerSessions = .shared, closeLimit: Duration = .seconds(5),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        driverType: @escaping @Sendable (DriverID) -> (any DatabaseDriver.Type)?
    ) {
        self.purpose = purpose
        self.ownSessions = ownSessions
        self.closeLimit = closeLimit
        self.now = now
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
    /// `SideConnectionSpent`, or when the caller was cancelled before the
    /// connection was open or while SQL Server made a plan. The driver does
    /// not end the making of a plan there, so it may go on for a while, and
    /// the next lease gets a new connection at once instead of waiting for it.
    /// The other drivers end the statement and keep the connection: a MySQL
    /// one that closes under a statement can stop the process
    /// (`MySQLDriverConnection.close()`). A `body` that reads rows returns
    /// only once its statement has ended, or throws `SideConnectionSpent`.
    ///
    /// A caller that is cancelled while a connection for reading rows opens
    /// does not wait for it.
    ///
    /// Throws `CancellationError` for a session that was closed, before or
    /// while the caller waited, `PlanConnectionUnavailable` when the
    /// connection could not be opened, and `SideConnectionInUse` when another
    /// lease was out for as long as `bound`. Without one the caller waits
    /// until that lease ends. `onWait` is told true when the caller has to
    /// wait, and false once it has the lease.
    public func withLease<Value: Sendable>(
        for session: Session, waitingAtMost bound: Duration? = nil,
        _ body: @escaping @Sendable (any DriverConnection) async throws -> Value,
        onWait: @Sendable (Bool) -> Void = { _ in }
    ) async throws -> Value {
        let slotID = try await take(session, waitingAtMost: bound, onWait: onWait)
        let lease = UUID()
        slots[slotID]?.lease = lease
        let work = Task {
            let connection = try await promptAnswer(of: { try await self.connection(of: slotID, for: session) })
            try Task.checkCancellation()
            self.slots[slotID]?.isServing = true
            return try await body(connection)
        }
        slots[slotID]?.cancelHolder = { work.cancel() }
        slots[slotID]?.untilHolderEnds = { _ = await work.result }
        if slots[slotID]?.isRetired != false { work.cancel() }
        let outcome = await withTaskCancellationHandler {
            await work.result
        } onCancel: {
            work.cancel()
            Task { await self.giveUp(lease, on: slotID) }
        }
        var mustClose = false
        switch outcome {
        case .success:
            slots[slotID]?.answered = now()
        case .failure(let error):
            slots[slotID]?.answered = nil
            mustClose = error is PlanCleanupFailed || error is SideConnectionSpent
                || (error.isCancellation && closesOnCancel(slotID))
        }
        await release(slotID, mustClose: mustClose)
        return try outcome.get()
    }

    /// Opens the session's connection, or replaces one that no longer
    /// answers, so that a later lease does not wait for a login. Returns at
    /// once while the work of another lease has the connection, since it is
    /// open then, and when the server answered within `answerLasts`. The later
    /// lease checks the connection in any case.
    func prepare(for session: Session, onWait: @Sendable (Bool) -> Void = { _ in }) async throws {
        if let slotID = current[session.id], let slot = slots[slotID],
           slot.isServing || slot.answered.map({ now() - $0 < Self.answerLasts }) == true { return }
        try await withLease(for: session, { _ in }, onWait: onWait)
    }

    /// Ends the work on the session's connection and closes it, once that
    /// work has returned. The session is never connected again.
    ///
    /// A statement of a reading is waited for, up to `closeLimit`: the SSH
    /// tunnel closes next, and a stop that has not reached the server by then
    /// never does. A login is not waited for.
    public func close(sessionID: UUID) async {
        remember(closed: sessionID)
        await closeConnections(of: sessionID)
    }

    /// As `close(sessionID:)`, but the next lease opens another connection.
    func closeConnections(of sessionID: UUID) async {
        await close(slots.filter { $0.value.sessionID == sessionID }.map(\.key))
    }

    /// Closes the session's connection and forgets it, so that the next lease
    /// opens another one. One that is in use closes when its lease ends.
    func discard(sessionID: UUID) async {
        guard let slotID = current[sessionID] else { return }
        await retire(slotID)
    }

    /// Closes every connection, as `close(sessionID:)` does, and opens none
    /// afterwards, for any session.
    public func closeAll() async {
        isShutDown = true
        await close(Array(slots.keys))
    }

    var cachedSessionCount: Int { current.count }
    func isCached(sessionID: UUID) -> Bool { current[sessionID] != nil }
    /// How many callers wait for a lease, so a test can tell that one does.
    var leasesWaiting: Int { slots.values.reduce(0) { $0 + $1.waiters.count } }

    // MARK: - Leases

    private func isOpen(_ session: Session) -> Bool { !isShutDown && !closed.contains(session.id) }

    private func take(
        _ session: Session, waitingAtMost bound: Duration?, onWait: @Sendable (Bool) -> Void
    ) async throws -> UUID {
        var hasWaited = false
        while true {
            try Task.checkCancellation()
            guard isOpen(session) else { throw CancellationError() }
            let slotID = current[session.id] ?? startOpening(session)
            guard slots[slotID]?.isHeld == true else {
                slots[slotID]?.isHeld = true
                if hasWaited { onWait(false) }
                return slotID
            }
            if !hasWaited { onWait(true) }
            hasWaited = true
            if try await waitForLease(on: slotID, atMost: bound) {
                onWait(false)
                return slotID
            }
        }
    }

    private func waitForLease(on slotID: UUID, atMost bound: Duration?) async throws -> Bool {
        let id = UUID()
        let timer: Task<Void, any Error>? = bound.map { bound in
            Task {
                try await sleep(for: bound)
                self.stopWaiting(id, on: slotID, with: SideConnectionInUse())
            }
        }
        defer { timer?.cancel() }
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
            Task { await self.stopWaiting(id, on: slotID, with: CancellationError()) }
        }
    }

    private func stopWaiting(_ id: UUID, on slotID: UUID, with error: any Error) {
        guard let index = slots[slotID]?.waiters.firstIndex(where: { $0.id == id }),
              let waiter = slots[slotID]?.waiters.remove(at: index)
        else { return }
        waiter.continuation.resume(throwing: error)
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
        if await boundedAnswer(within: Self.pingLimit, of: { await connection.ping() }) == true { return connection }
        slots[slotID]?.answered = nil
        // It can wait for what the server does not answer.
        let closing = Task { await connection.close() }
        if purpose != .reading { await closing.value }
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
        return !slot.isServing || (slot.driver == .sqlserver && purpose != .reading)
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
            // The next lease finds out whether the server still answers.
            let left: Void? = await boundedAnswer(within: Self.pingLimit) {
                await Self.leaveDatabase(connection, driver: slot.driver)
            }
            if left == nil { slots[slotID]?.answered = nil }
        }
        guard var slot = slots[slotID] else { return }
        slot.isHeld = false
        slot.lease = nil
        slot.isServing = false
        slot.cancelHolder = nil
        slot.untilHolderEnds = nil
        if slot.isRetired {
            slots[slotID] = nil
            let opening = slot.opening
            let closing = Task { await Self.closeWhenOpened(opening) }
            // It can wait for a server that is out of reach, or for a
            // statement that no reader waits for any more.
            if purpose != .reading { await closing.value }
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
        if !slot.isHeld { await finish(slot) }
    }

    /// Also those that are handed out no more: a statement on one can still be
    /// ending. All at once, so that a server that does not answer holds back no
    /// other connection.
    private func close(_ slotIDs: [UUID]) async {
        await withTaskGroup(of: Void.self) { group in
            for slotID in slotIDs { group.addTask { await self.close(slotID) } }
        }
    }

    private func close(_ slotID: UUID) async {
        let slot = slots[slotID]
        slot?.cancelHolder?()
        await retire(slotID)
        if let slot, slot.isHeld, slot.isServing, purpose == .reading { await finish(slot) }
    }

    /// Closes the connection of a slot that is handed out no more, for a
    /// reading once its statement has ended.
    private func finish(_ slot: Slot) async {
        let opening = slot.opening, untilHolderEnds = slot.untilHolderEnds
        guard purpose == .reading else { return await Self.closeWhenOpened(opening) }
        _ = await boundedAnswer(within: closeLimit) {
            await untilHolderEnds?()
            await Self.closeWhenOpened(opening)
        }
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
    /// A connection that reads rows also asks SQL Server to end its statement
    /// and not that of another session when both wait for each other
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-deadlock-priority-transact-sql).
    ///
    /// - SQL Server: milliseconds, for the rest of the connection
    ///   (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-lock-timeout-transact-sql).
    /// - MySQL and MariaDB: seconds, for metadata locks
    ///   (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_lock_wait_timeout).
    static func setup(for driver: DriverID, purpose: SideConnectionPurpose = .plan) -> [String] {
        switch driver {
        case .sqlserver: ["SET LOCK_TIMEOUT 5000"] + (purpose == .reading ? ["SET DEADLOCK_PRIORITY LOW"] : [])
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
        let purpose = purpose
        return Task {
            var effective = session.effectiveConfig
            effective.isReadOnly = effective.isReadOnly || purpose == .reading
            guard let driver = driverType(effective.driver) else {
                throw DriverError.unsupported("Driver \(effective.driver.rawValue) is not registered")
            }
            let connection = try await OwnConnection.open(
                effective, named: purpose.applicationName, role: purpose.ownRole,
                sessionID: session.id, profileID: session.profileID, driver: driver, ownSessions: ownSessions
            )
            do {
                if purpose == .reading, let readOnly = connection as? any ReadOnlyExecuting {
                    try await readOnly.prepareReadOnly()
                }
                for statement in Self.setup(for: effective.driver, purpose: purpose) {
                    for try await _ in connection.execute(statement) {}
                }
                await Self.leaveDatabase(connection, driver: effective.driver)
            } catch {
                await connection.close()
                throw error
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

/// Thrown by the work of a lease whose connection serves no one after it: a
/// statement did not end when it was stopped, or its session may still answer
/// with plans. `PlanConnections` closes the connection.
struct SideConnectionSpent: Error {
    /// What the caller is told.
    let reason: any Error
}

/// The session's connection of `PlanConnections` was in use for as long as the
/// caller waits. Nothing was sent. For a reading of rows
/// (`TableReading.cost(on:)`) it means that another one is going on.
public struct SideConnectionInUse: Error, Equatable {
    public init() {}
}
