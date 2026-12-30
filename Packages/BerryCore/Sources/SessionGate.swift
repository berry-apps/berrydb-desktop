import BerryDriverKit
import Foundation

/// What a session's connection is busy with, for telling the user what their
/// next action waits for.
public enum SessionWork: Sendable, Equatable {
    /// A statement on its own, such as one from the editor or a grid's read.
    case statement
    case edits
    case schemaChange
    case drop
    case csvImport
    case script
    case explain
    /// The app's BEGIN, COMMIT or ROLLBACK of the user's transaction.
    case transactionControl
}

/// Lets one `TransactionScope` at a time run on a session's connection.
///
/// Savepoints of two scopes that overlap do not nest: rolling back to the
/// older one also undoes what the other scope has reported as saved, and
/// releasing it removes the newer one
/// (https://www.postgresql.org/docs/current/sql-release-savepoint.html), so
/// that the other scope's own release fails and aborts the user's
/// transaction. A plain statement sent while a scope's transaction is open
/// becomes part of it and is undone with it.
///
/// So a scope enters alone and stays until it has ended. Plain statements
/// enter together with each other, since the driver already runs them one
/// after another, and wait while a scope runs. Everything enters in the order
/// it came, also behind a scope that itself still waits. Work inside a scope,
/// a nested scope included, belongs to it and does not wait.
///
/// Nothing enters before its approval was given: a dialog can stay on screen
/// for as long as the user likes.
public final class SessionGate: @unchecked Sendable {
    /// Work the user started and that cannot begin yet.
    public struct Waiting: Sendable, Equatable {
        /// What has to end first.
        public let blocker: SessionWork
        public let count: Int
    }

    /// One turn on the connection, until `leave()`.
    final class Hold: Sendable {
        let work: SessionWork
        let isAlone: Bool
        fileprivate let isQuiet: Bool
        /// Made by `tieRun`.
        fileprivate let isTie: Bool
        private let gate: SessionGate

        fileprivate init(work: SessionWork, isAlone: Bool, isQuiet: Bool, isTie: Bool = false, gate: SessionGate) {
            self.work = work
            self.isAlone = isAlone
            self.isQuiet = isQuiet
            self.isTie = isTie
            self.gate = gate
        }

        /// Lets the next in line enter. A second call does nothing.
        func leave() { gate.leave(self) }

        /// The connection this turn was taken on was lost.
        var isLost: Bool { gate.hasLost(self) }

        /// Throws when it was, see `RunConnection.requirePresent`.
        fileprivate func requirePresent() throws { try gate.requirePresent(self) }
    }

    /// The turns the current task works in, one per session. `Task {}` copies
    /// them to the task it starts, which can outlive a turn, so one counts
    /// only while its gate still has it as the one that is alone.
    @TaskLocal static var held: [Hold] = []

    private struct Waiter {
        let hold: Hold
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var alone: Hold?
    private var together: [ObjectIdentifier: Hold] = [:]
    /// The turns of `enterRun` and `tieRun`. Nobody waits for them.
    private var runs: [ObjectIdentifier: Hold] = [:]
    private var waiters: [Waiter] = []
    private var isClosed = false
    /// Nothing enters any more, while the session may still be open.
    private var refusesWork = false
    /// Why nothing enters for now; nil while the connection stands.
    private var suspension: DriverError?
    /// The turns that were taken on a connection that was lost and have not
    /// ended. What still runs in one was meant for that connection.
    private var lost: [ObjectIdentifier: Hold] = [:]
    /// Why the user's next work is refused, each reason once. They outlive
    /// further losses until somebody has been told.
    private var refusals: [DriverError.NotSentReason] = []
    private var observers: [UUID: AsyncStream<Waiting?>.Continuation] = [:]

    public init() {}

    // MARK: Entering

    /// Waits for a turn. Returns nil inside a scope that has the connection
    /// to itself, whose turn covers the work.
    ///
    /// `quietly` keeps the wait out of `waiting`, for reads the user did not
    /// ask for. `refusingBehindChanges` throws `DriverError.changeRunning`
    /// instead of waiting for a scope.
    ///
    /// Throws `DriverError.cancelled` when the caller is cancelled or
    /// `stopWaiting()` is called before the turn comes, and
    /// `DriverError.notConnected` once the session closes or is about to. The
    /// work must then not be started.
    ///
    /// `followsTransaction` says that the work may have been written for a
    /// transaction the user had open, so that it takes the refusal that
    /// `resume(refusingNext:)` left. `settingAgain` names the settings the
    /// work changes itself: it is not refused for having lost them, if it
    /// sets every one, or if it `onlySets` and so writes nothing.
    func enter(
        _ work: SessionWork, alone isAlone: Bool, quietly: Bool = false, refusingBehindChanges: Bool = false,
        followsTransaction: Bool = false, settingAgain settings: [String] = [], onlySets: Bool = false
    ) async throws -> Hold? {
        let hold = Hold(work: work, isAlone: isAlone, isQuiet: quietly, gate: self)
        let entered = try lock.withLock { () throws -> Bool? in
            if let alone, Self.held.contains(where: { $0 === alone }) { return nil }
            try checkConnection()
            if followsTransaction, let index = refusals.firstIndex(where: {
                !Self.isAnswered($0, by: settings, onlySets: onlySets)
            }) {
                throw DriverError.notSent(refusals.remove(at: index))
            }
            try checkTie()
            if refusingBehindChanges, hasChangeAhead { throw DriverError.changeRunning }
            return admit(hold)
        }
        guard let entered else { return nil }
        if entered { return hold }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(Waiter(hold: hold, continuation: continuation))
            }
        } onCancel: {
            self.stopWaiting(hold)
        }
        // The turn can come in the moment the caller is cancelled.
        guard !Task.isCancelled else {
            hold.leave()
            throw DriverError.cancelled
        }
        return hold
    }

    /// A turn for a run of statements that each take one of their own, so that
    /// others can run between them. It keeps nobody waiting and ties the run
    /// to the present connection: once that is lost, the rest of the run is
    /// refused. Throws what `enter` does for work that `followsTransaction`.
    func enterRun(_ work: SessionWork) throws -> Hold {
        let hold = Hold(work: work, isAlone: false, isQuiet: true, gate: self)
        try lock.withLock {
            try checkConnection()
            if !refusals.isEmpty { throw DriverError.notSent(refusals.removeFirst()) }
            try checkTie()
            runs[ObjectIdentifier(hold)] = hold
        }
        return hold
    }

    /// Ties work that is about to be asked about to the present connection,
    /// or to none while there is none. Like `enterRun` it keeps nobody
    /// waiting, so a question can stay open meanwhile. It throws nothing: the
    /// statements of the run are refused for what was lost, each as it comes.
    func tieRun(_ work: SessionWork) -> Hold {
        let hold = Hold(work: work, isAlone: false, isQuiet: true, isTie: true, gate: self)
        lock.withLock {
            if suspension == nil { runs[ObjectIdentifier(hold)] = hold } else { lost[ObjectIdentifier(hold)] = hold }
        }
        return hold
    }

    /// Throws when the current task's work cannot be sent on the connection
    /// it was started for. Called with the lock held.
    private func checkConnection() throws {
        if refusesWork { throw DriverError.notConnected }
        // The rest of a scope or a run must not go to the new connection,
        // which has neither its transaction nor its settings.
        if Self.held.contains(where: { !$0.isTie && lost[ObjectIdentifier($0)] != nil }) {
            throw DriverError.notSent(.connectionDown)
        }
        if let suspension { throw suspension }
    }

    /// Throws when the current task's run was tied to a connection that was
    /// lost since. Looked at after `refusals`, which say more about what went
    /// with it. They are told once, and another window can have been told.
    /// Called with the lock held.
    private func checkTie() throws {
        if Self.held.contains(where: { $0.isTie && lost[ObjectIdentifier($0)] != nil }) {
            throw DriverError.notSent(.connectionDown)
        }
    }

    /// Called with the lock held.
    private var hasChangeAhead: Bool {
        func isChange(_ hold: Hold) -> Bool {
            hold.isAlone && hold.work != .transactionControl && hold.work != .statement
        }
        if let alone, isChange(alone) { return true }
        return waiters.contains { isChange($0.hold) }
    }

    /// Called with the lock held.
    private func admit(_ hold: Hold) -> Bool {
        guard waiters.isEmpty, canEnter(hold) else { return false }
        take(hold)
        return true
    }

    /// Called with the lock held.
    private func canEnter(_ hold: Hold) -> Bool {
        alone == nil && (!hold.isAlone || together.isEmpty)
    }

    /// Called with the lock held.
    private func take(_ hold: Hold) {
        if hold.isAlone { alone = hold } else { together[ObjectIdentifier(hold)] = hold }
    }

    private func enqueue(_ waiter: Waiter) {
        lock.lock()
        // A cancellation that came before this has found no waiter to stop.
        if refusesWork || suspension != nil || Task.isCancelled {
            let error = refusesWork ? DriverError.notConnected : suspension ?? .cancelled
            lock.unlock()
            waiter.continuation.resume(throwing: error)
            return
        }
        if admit(waiter.hold) {
            lock.unlock()
            waiter.continuation.resume()
            return
        }
        waiters.append(waiter)
        tellObservers()
        lock.unlock()
    }

    private func leave(_ hold: Hold) {
        advance {
            if lost.removeValue(forKey: ObjectIdentifier(hold)) != nil { return }
            runs[ObjectIdentifier(hold)] = nil
            if hold === alone { alone = nil } else { together[ObjectIdentifier(hold)] = nil }
        }
    }

    /// Runs `change` with the lock held, then lets in whoever can enter.
    private func advance(_ change: () -> Void) {
        lock.lock()
        let before = waiters.count
        change()
        var entering: [Waiter] = []
        while let first = waiters.first, canEnter(first.hold) {
            take(first.hold)
            entering.append(waiters.removeFirst())
        }
        if before > 0 { tellObservers() }
        lock.unlock()
        for waiter in entering { waiter.continuation.resume() }
    }

    // MARK: Giving up a wait

    /// Ends every wait with `DriverError.cancelled`. What runs goes on.
    public func stopWaiting() { failWaiting(with: .cancelled) }

    /// Ends every wait with `DriverError.notConnected`, for a session that is
    /// about to close and has its open transaction to roll back first.
    public func endWaits() { failWaiting(with: .notConnected) }

    /// The connection was lost. Ends every wait, and refuses everything with
    /// `error` until `resume(refusingNext:)`.
    func suspend(with error: DriverError) {
        lock.withLock {
            suspension = error
            if let alone { lost[ObjectIdentifier(alone)] = alone }
            for turns in [together, runs] { lost.merge(turns) { _, turn in turn } }
            alone = nil
            together = [:]
            runs = [:]
        }
        failWaiting(with: error)
    }

    /// The session has a new connection. Work that `followsTransaction` gets
    /// each of `reasons` once instead of its turn.
    func resume(refusingNext reasons: [DriverError.NotSentReason]) {
        lock.withLock {
            suspension = nil
            var added = reasons.filter { !refusals.contains($0) }
            // Of the settings the user is told in one go.
            let earlier = Self.lostSettings(in: refusals), later = Self.lostSettings(in: added)
            if !earlier.isEmpty, !later.isEmpty {
                refusals.removeAll { Self.isAboutSettings($0) }
                added.removeAll { Self.isAboutSettings($0) }
                added.append(.settingsLost(earlier + later.filter { !earlier.contains($0) }))
            }
            refusals += added
        }
    }

    /// Whether everything is refused until there is a new connection.
    var isSuspended: Bool { lock.withLock { suspension != nil } }

    /// Whether the user's next work is to be refused because of settings.
    var holdsBackForSettings: Bool { lock.withLock { refusals.contains(where: Self.isAboutSettings) } }

    /// The user has set `settings` again, so nothing is refused for them.
    func settle(settings: [String]) {
        lock.withLock {
            let left = Self.lostSettings(in: refusals).filter { !settings.contains($0) }
            guard let index = refusals.firstIndex(where: Self.isAboutSettings) else { return }
            if left.isEmpty { refusals.remove(at: index) } else { refusals[index] = .settingsLost(left) }
        }
    }

    private static func isAboutSettings(_ reason: DriverError.NotSentReason) -> Bool {
        if case .settingsLost = reason { return true }
        return false
    }

    private static func lostSettings(in reasons: [DriverError.NotSentReason]) -> [String] {
        reasons.flatMap { reason -> [String] in
            guard case .settingsLost(let names) = reason else { return [] }
            return names
        }
    }

    private static func isAnswered(
        _ reason: DriverError.NotSentReason, by settings: [String], onlySets: Bool
    ) -> Bool {
        guard case .settingsLost(let names) = reason else { return false }
        return onlySets || names.allSatisfy(settings.contains)
    }

    /// Throws when the connection of `hold` was lost, for what `refusals` say
    /// of it first.
    fileprivate func requirePresent(_ hold: Hold) throws {
        try lock.withLock {
            guard lost[ObjectIdentifier(hold)] != nil else { return }
            throw DriverError.notSent(refusals.isEmpty ? .connectionDown : refusals.removeFirst())
        }
    }

    private func hasLost(_ hold: Hold) -> Bool { lock.withLock { lost[ObjectIdentifier(hold)] != nil } }

    /// Ends every wait, and every later one, for a session that is about to
    /// close. What reads beside its connection can still end in order:
    /// `requireOpen()` and `untilClosed()` hold until `close()`.
    public func refuseWork() {
        lock.withLock { refusesWork = true }
        failWaiting(with: .notConnected)
    }

    /// As `refuseWork()`, since the connection is going, and ends what reads
    /// beside it.
    public func close() {
        lock.withLock { isClosed = true }
        refuseWork()
        let ending = lock.withLock {
            defer { observers = [:] }
            return Array(observers.values)
        }
        for observer in ending { observer.finish() }
    }

    private func failWaiting(with error: DriverError) {
        var stopped: [Waiter] = []
        advance {
            stopped = waiters
            waiters = []
        }
        for waiter in stopped { waiter.continuation.resume(throwing: error) }
    }

    private func stopWaiting(_ hold: Hold) {
        var stopped: Waiter?
        advance {
            guard let index = waiters.firstIndex(where: { $0.hold === hold }) else { return }
            stopped = waiters.remove(at: index)
        }
        stopped?.continuation.resume(throwing: DriverError.cancelled)
    }

    // MARK: Looking

    /// The scope that has the connection to itself, nil when none does.
    public var running: SessionWork? { lock.withLock { alone?.work } }

    /// Whether a scope could enter now.
    var isFree: Bool { lock.withLock { alone == nil && together.isEmpty && waiters.isEmpty } }

    /// Everything that waits, quiet work included.
    var queuedCount: Int { lock.withLock { waiters.count } }

    public var waiting: Waiting? { lock.withLock { currentWaiting } }

    /// Called with the lock held.
    private var currentWaiting: Waiting? {
        let count = waiters.count(where: { !$0.hold.isQuiet })
        guard count > 0, let blocker = alone ?? together.values.first else { return nil }
        return Waiting(blocker: blocker.work, count: count)
    }

    /// `waiting` now and after each change of the queue, until the reader
    /// stops or the session closes. A slow reader gets only the latest.
    public func waitingChanges() -> AsyncStream<Waiting?> {
        let (stream, continuation) = AsyncStream<Waiting?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.removeObserver(id) }
        let isOver = lock.withLock {
            if !isClosed { observers[id] = continuation }
            continuation.yield(currentWaiting)
            return isClosed
        }
        if isOver { continuation.finish() }
        return stream
    }

    /// Throws `DriverError.notConnected` once the session has closed.
    package func requireOpen() throws {
        if lock.withLock({ isClosed }) { throw DriverError.notConnected }
    }

    /// Returns once the session closes, at once when it has, and when the task
    /// is cancelled.
    package func untilClosed() async {
        for await _ in waitingChanges() {}
    }

    private func removeObserver(_ id: UUID) {
        _ = lock.withLock { observers.removeValue(forKey: id) }
    }

    /// Called with the lock held, so that the states arrive in order.
    private func tellObservers() {
        guard !observers.isEmpty else { return }
        let waiting = currentWaiting
        for observer in observers.values { observer.yield(waiting) }
    }
}

/// The connection that a session had when the person started a run. What the
/// person confirms later was meant for that connection, with its transaction
/// and its settings, so the run is refused on another one.
package final class RunConnection: Sendable {
    private let hold: SessionGate.Hold

    fileprivate init(_ hold: SessionGate.Hold) { self.hold = hold }

    package var isLost: Bool { hold.isLost }

    /// Starts work of the run, which takes its turns in the tasks that `body`
    /// makes.
    package func start<Value>(_ body: () throws -> Value) rethrows -> Value {
        try SessionGate.$held.withValue(SessionGate.held + [hold], operation: body)
    }

    /// As `start`, for work that `body` waits for.
    package func run<Value: Sendable>(
        isolation: isolated (any Actor)? = #isolation, _ body: () async -> Value
    ) async -> Value {
        await SessionGate.$held.withValue(SessionGate.held + [hold]) {
            _ = isolation
            return await body()
        }
    }

    /// Throws when the connection was lost. For a run that takes its turn as
    /// soon as it is confirmed, and is refused from then on by that turn.
    package func requirePresent() throws { try hold.requirePresent() }

    /// Must be called once the run has ended, also when nothing was sent.
    package func end() { hold.leave() }
}

extension Session {
    /// Ties a run to the present connection, see `SessionGate.tieRun`. To be
    /// called before the person is asked about the run.
    package func tieRun() -> RunConnection { RunConnection(gate.tieRun(.script)) }

    /// A turn on the session's own connection, see `SessionGate.enter`. Nil
    /// also when the engine has no transactions: its statements stand alone,
    /// and an engine such as DynamoDB runs them at the same time.
    ///
    /// Throws `DriverError.transactionUndone` when the user's transaction was
    /// open at the call and an error undid it before the turn came: run now,
    /// the work would be saved outside of it. Throws `DriverError.notSent`
    /// while the session's SSH connection is down.
    ///
    /// `followsTransaction`, `settingAgain` and `onlySets` are as for
    /// `SessionGate.enter`; nil for the first takes a scope that the user
    /// started.
    func enter(
        _ work: SessionWork, alone: Bool, quietly: Bool = false, refusingBehindChanges: Bool = false,
        followsTransaction: Bool? = nil, settingAgain settings: [String] = [], onlySets: Bool = false
    ) async throws -> SessionGate.Hold? {
        try tunnel.requireConnected()
        guard supportsTransactions else { return nil }
        let tracker = SessionStateTracker.shared
        let undone = tracker.undoneCount(for: id)
        let holdsUsersTransaction = switch tracker.openTransactionOrigin(for: id) {
        case .statement, .manual: true
        case .scope, nil: false
        }
        guard let hold = try await gate.enter(
            work, alone: alone, quietly: quietly, refusingBehindChanges: refusingBehindChanges,
            followsTransaction: followsTransaction ?? (alone && !quietly), settingAgain: settings, onlySets: onlySets
        ) else { return nil }
        if holdsUsersTransaction, tracker.undoneCount(for: id) != undone {
            hold.leave()
            throw DriverError.transactionUndone
        }
        return hold
    }

    /// A turn for a run of statements, see `SessionGate.enterRun`.
    func startRun(_ work: SessionWork) throws -> SessionGate.Hold {
        try tunnel.requireConnected()
        return try gate.enterRun(work)
    }

    /// Runs `body` with the session's own connection to itself.
    func alone<Value: Sendable>(
        for work: SessionWork, quietly: Bool = false, refusingBehindChanges: Bool = false,
        isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> Value
    ) async throws -> Value {
        let hold = try await enter(
            work, alone: true, quietly: quietly, refusingBehindChanges: refusingBehindChanges
        )
        defer { hold?.leave() }
        return try await SessionGate.$held.withValue(SessionGate.held + [hold].compactMap(\.self)) {
            _ = isolation
            return try await body()
        }
    }
}
