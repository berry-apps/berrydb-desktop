import Foundation
import Synchronization

/// A connection's turn, taken by one statement or transaction at a time.
/// Waiters get it first in, first out; two callers that ask at nearly the
/// same moment may join the queue in either order, because `take()` runs off
/// the caller's actor. A connection carries one conversation with the
/// server, so a statement sent while another statement's transaction is open
/// runs inside that transaction, and that transaction's COMMIT ends both.
public final class ConnectionTurn: @unchecked Sendable {
    private enum Waiter {
        case patient(CheckedContinuation<Void, Never>)
        /// Of `takeWhileWanted()`.
        case leaving(UUID, CheckedContinuation<Void, any Error>)

        func enter() {
            switch self {
            case .patient(let continuation): continuation.resume()
            case .leaving(_, let continuation): continuation.resume()
            }
        }
    }

    private let lock = NSLock()
    private var taken = false
    private var waiters: [Waiter] = []
    /// Set by `endWaits(with:)`.
    private var ending: DriverError?

    public init() {}

    /// Returns once the turn is the caller's; the caller gives it back with
    /// `give()`.
    public func take() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let free = lock.withLock {
                if taken {
                    waiters.append(.patient(continuation))
                    return false
                }
                taken = true
                return true
            }
            if free { continuation.resume() }
        }
    }

    /// As `take()`, but the wait ends with `DriverError.cancelled` when the
    /// task is cancelled and with the error of `endWaits(with:)`. The turn is
    /// not the caller's then. A cancelled task still gets a turn that is free.
    package func takeWhileWanted() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let answer: Result<Void, any Error>? = lock.withLock {
                    if let ending { return .failure(ending) }
                    if !taken {
                        taken = true
                        return .success(())
                    }
                    // A cancel that came before this has found no waiter.
                    if Task.isCancelled { return .failure(DriverError.cancelled) }
                    waiters.append(.leaving(id, continuation))
                    return nil
                }
                if let answer { continuation.resume(with: answer) }
            }
        } onCancel: {
            stopWaits(with: .cancelled) { $0 == id }
        }
    }

    /// Ends each `takeWhileWanted()` that waits, and every later one. Whoever
    /// has the turn keeps it, and a `take()` goes on waiting.
    package func endWaits(with error: DriverError) {
        lock.withLock { ending = ending ?? error }
        stopWaits(with: error) { _ in true }
    }

    private func stopWaits(with error: DriverError, _ isStopped: (UUID) -> Bool) {
        var stopped: [CheckedContinuation<Void, any Error>] = []
        lock.withLock {
            waiters.removeAll {
                guard case .leaving(let id, let continuation) = $0, isStopped(id) else { return false }
                stopped.append(continuation)
                return true
            }
        }
        for continuation in stopped { continuation.resume(throwing: error) }
    }

    /// Hands the turn straight to the next waiter, so nothing can slip in
    /// between.
    public func give() {
        let next: Waiter? = lock.withLock {
            if waiters.isEmpty {
                taken = false
                return nil
            }
            return waiters.removeFirst()
        }
        next?.enter()
    }
}

/// One statement as whoever wants it to end sees it: whether it waits, holds
/// its connection's turn or is over, and whether it was asked to end. Its
/// stream, the driver and the reader share it, each on a thread of its own.
///
/// A server cancels by connection, whatever statement runs there
/// (https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADMIN-SIGNAL,
/// https://dev.mysql.com/doc/refman/8.4/en/kill.html), so a statement that is
/// cancelled while it waits for the turn sends no cancel, which would end the
/// statement ahead of it, and passes the turn on without running once the
/// turn reaches it. Deciding both sides under one lock means a cancel landing
/// at the hand-off either stops the statement or is sent for it, never
/// neither.
public final class StatementTurn: Sendable {
    private struct State {
        var isHeld = false
        var wasHeld = false
        var isTaken = false
        var onCancel: (@Sendable (_ isHeld: Bool) -> Void)?
    }

    /// Tells the statement's cancel from those of others on the connection.
    public let id = UUID()
    private let state = Mutex(State())
    private let cancelled = Atomic(false)
    private let full = Atomic(false)

    public init() {}

    // MARK: Handing over

    /// The turn of whoever asks a connection for a stream now. `execute` and
    /// its like take no such parameter, since most callers never stop a
    /// statement by it.
    @TaskLocal public static var offered: StatementTurn?

    /// The turn for the statement of a new stream: the one that is offered,
    /// for the first stream that asks, or else one of its own. A driver may
    /// send statements of its own from the same task.
    public static func next() -> StatementTurn {
        guard let offered, offered.state.withLock({ state in
            defer { state.isTaken = true }
            return !state.isTaken
        }) else { return StatementTurn() }
        return offered
    }

    /// Whether a driver has the statement and has not sent it.
    public var isUnsent: Bool { state.withLock { $0.isTaken && !$0.wasHeld } }

    /// Whether a driver that heeds a cancel has sent the statement.
    public var wasSent: Bool { state.withLock { $0.wasHeld } }

    // MARK: The driver's side

    /// Marks the statement as running once it has the turn; false when it was
    /// cancelled while it waited, and it must not run. A driver calls this
    /// before it sends anything of the statement.
    public func begin() -> Bool {
        state.withLock {
            $0.isHeld = !isCancelled
            $0.wasHeld = $0.wasHeld || $0.isHeld
            return $0.isHeld
        }
    }

    public func end() { state.withLock { $0.isHeld = false } }

    /// Starts `body`, which runs the statement. A cancel calls `stop` when
    /// the statement holds the turn, to end it on the server, and otherwise
    /// `refuse`, so that its reader need not wait for the turn. Without a
    /// `stop` it cancels the task of `body`. The stream calls what this
    /// returns when its reader has gone.
    public func start(
        refuse: @escaping @Sendable () -> Void, stop: (@Sendable () -> Void)? = nil,
        _ body: @escaping @Sendable () async -> Void
    ) -> @Sendable () -> Void {
        // Under the lock, so that `body` cannot be over before there is
        // something to let go of.
        let (task, isLate) = state.withLock { state in
            let task = Task {
                await body()
                // It holds the stream, and by it this turn.
                _ = takeOnCancel()
            }
            state.onCancel = { isHeld in
                guard isHeld else { return refuse() }
                if let stop { stop() } else { task.cancel() }
            }
            return (task, isCancelled)
        }
        if isLate { cancel() }
        return {
            task.cancel()
            self.cancel()
        }
    }

    /// The stream of a statement that `body` runs, as `start` describes.
    public static func stream(
        stop: (@Sendable (StatementTurn) -> Void)? = nil,
        _ body: @escaping @Sendable (
            StatementTurn, AsyncThrowingStream<ResultEvent, any Error>.Continuation
        ) async -> Void
    ) -> AsyncThrowingStream<ResultEvent, any Error> {
        AsyncThrowingStream { continuation in
            let turn = next()
            let stopThis: (@Sendable () -> Void)? = if let stop { { stop(turn) } } else { nil }
            let leave = turn.start(
                refuse: { continuation.finish(throwing: DriverError.cancelled) }, stop: stopThis
            ) { await body(turn, continuation) }
            continuation.onTermination = { if case .cancelled = $0 { leave() } }
        }
    }

    // MARK: The reader's side

    /// Asks the statement to end. True when it holds the turn, so a cancel
    /// sent to the server reaches it.
    @discardableResult
    public func cancel() -> Bool {
        let (isHeld, wasHeld) = state.withLock { state -> (Bool, Bool) in
            cancelled.store(true, ordering: .sequentiallyConsistent)
            return (state.isHeld, state.wasHeld)
        }
        // Once it is over, its stream ends by itself and says how.
        if isHeld || !wasHeld { takeOnCancel()?(isHeld) }
        return isHeld
    }

    /// Handed out of the lock, since calling it or letting go of it can end
    /// the stream, which comes back here.
    private func takeOnCancel() -> (@Sendable (Bool) -> Void)? {
        state.withLock { state -> (@Sendable (Bool) -> Void)? in
            defer { state.onCancel = nil }
            return state.onCancel
        }
    }

    public var isCancelled: Bool { cancelled.load(ordering: .sequentiallyConsistent) }

    /// Tells that the reader keeps no more rows. A driver that can end the
    /// statement on the server and leave the session and an open transaction
    /// as they are may do so, and completes the stream as if the other rows
    /// had been sent. Not on a server where a cancel ends the transaction, as
    /// on PostgreSQL.
    public func fill() { full.store(true, ordering: .relaxed) }

    public var isFull: Bool { full.load(ordering: .relaxed) }
}
