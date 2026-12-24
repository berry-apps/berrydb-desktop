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
        private let gate: SessionGate

        fileprivate init(work: SessionWork, isAlone: Bool, isQuiet: Bool, gate: SessionGate) {
            self.work = work
            self.isAlone = isAlone
            self.isQuiet = isQuiet
            self.gate = gate
        }

        /// Lets the next in line enter. A second call does nothing.
        func leave() { gate.leave(self) }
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
    private var waiters: [Waiter] = []
    private var isClosed = false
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
    /// `DriverError.notConnected` once the session closes. The work must then
    /// not be started.
    func enter(
        _ work: SessionWork, alone isAlone: Bool, quietly: Bool = false, refusingBehindChanges: Bool = false
    ) async throws -> Hold? {
        let hold = Hold(work: work, isAlone: isAlone, isQuiet: quietly, gate: self)
        let entered = try lock.withLock { () throws -> Bool? in
            if let alone, Self.held.contains(where: { $0 === alone }) { return nil }
            if isClosed { throw DriverError.notConnected }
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
        if isClosed || Task.isCancelled {
            let error = isClosed ? DriverError.notConnected : .cancelled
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

    /// Ends every wait, and every later one, since the connection is going.
    public func close() {
        lock.withLock { isClosed = true }
        failWaiting(with: .notConnected)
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
    /// stops. A slow reader gets only the latest.
    public func waitingChanges() -> AsyncStream<Waiting?> {
        let (stream, continuation) = AsyncStream<Waiting?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.removeObserver(id) }
        lock.withLock {
            observers[id] = continuation
            continuation.yield(currentWaiting)
        }
        return stream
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

extension Session {
    /// A turn on the session's own connection, see `SessionGate.enter`. Nil
    /// also when the engine has no transactions: its statements stand alone,
    /// and an engine such as DynamoDB runs them at the same time.
    ///
    /// Throws `DriverError.transactionUndone` when the user's transaction was
    /// open at the call and an error undid it before the turn came: run now,
    /// the work would be saved outside of it.
    func enter(
        _ work: SessionWork, alone: Bool, quietly: Bool = false, refusingBehindChanges: Bool = false
    ) async throws -> SessionGate.Hold? {
        guard supportsTransactions else { return nil }
        let tracker = SessionStateTracker.shared
        let undone = tracker.undoneCount(for: id)
        let holdsUsersTransaction = switch tracker.openTransactionOrigin(for: id) {
        case .statement, .manual: true
        case .scope, nil: false
        }
        guard let hold = try await gate.enter(
            work, alone: alone, quietly: quietly, refusingBehindChanges: refusingBehindChanges
        ) else { return nil }
        if holdsUsersTransaction, tracker.undoneCount(for: id) != undone {
            hold.leave()
            throw DriverError.transactionUndone
        }
        return hold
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
