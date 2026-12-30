import BerryDriverKit
import BerryTunnel
import Foundation

/// What `work` returns, or nil once `bound` passes. `work` is then cancelled
/// and not waited for, since what it waits on may not end with it: the SQL
/// Server driver, for one, does not stop a catalog read. A task group would
/// wait.
package func boundedAnswer<Value: Sendable>(
    within bound: Duration, of work: @escaping @Sendable () async -> Value
) async -> Value? {
    let first = FirstAnswer<Value?>()
    let working = Task { first.give(await work()) }
    let timer = Task {
        do {
            try await sleep(for: bound)
        } catch {
            // Cancelled because the work answered first.
            return
        }
        first.give(nil)
        working.cancel()
    }
    let value = await first.value()
    timer.cancel()
    return value
}

/// Not `Task.sleep(for:)`, which can crash a release build of more than one
/// module (https://github.com/swiftlang/swift/issues/86204).
package func sleep(for duration: Duration) async throws {
    let (seconds, attoseconds) = duration.components
    try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000 + UInt64(attoseconds) / 1_000_000_000)
}

/// `boundedAnswer` for work that can fail, which also ends with its caller.
package func boundedResult<Value: Sendable>(
    within bound: Duration, of work: @escaping @Sendable () async throws -> Value
) async throws -> Value? {
    let working = Task { try await work() }
    let result = await withTaskCancellationHandler {
        await boundedAnswer(within: bound) { await working.result }
    } onCancel: {
        working.cancel()
    }
    guard let result else {
        working.cancel()
        return nil
    }
    return try result.get()
}

/// What `work` answers, or the error of `end` when that throws first. Returns
/// at once when the caller is cancelled. `work` runs in a task of its own,
/// which is then cancelled and not waited for, as in `boundedAnswer`.
package func promptAnswer<Value: Sendable>(
    unless end: (@Sendable () async throws -> Void)? = nil, of work: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let first = FirstAnswer<Result<Value, any Error>>()
    let working = Task {
        do { first.give(.success(try await work())) } catch { first.give(.failure(error)) }
    }
    let ending = Task {
        do { try await end?() } catch { first.give(.failure(error)) }
    }
    defer {
        working.cancel()
        ending.cancel()
    }
    return try await withTaskCancellationHandler {
        try await first.value().get()
    } onCancel: {
        first.give(.failure(CancellationError()))
    }
}

/// What `work` answers, unless the SSH connection drops before: a driver can
/// go on waiting for a server that is out of reach, and a connection that is
/// back later does not have what was being read. `statuses` is nil without a
/// tunnel.
package func promptAnswer<Value: Sendable>(
    whileConnected statuses: AsyncStream<SSHTunnelStatus>?, of work: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    guard let statuses else { return try await promptAnswer(of: work) }
    return try await promptAnswer(unless: {
        for await status in statuses where !status.isConnected { throw DriverError.interrupted }
    }, of: work)
}

/// The first of several answers, for a race whose losers keep running.
package final class FirstAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    /// Kept apart from `answer`, which an optional `Value` may set to nil.
    private var answered = false
    private var answer: Value?
    private var waiter: CheckedContinuation<Value, Never>?

    package init() {}

    /// False when another answer came first; `value` is then dropped, and
    /// whatever it holds stays the giver's to dispose of.
    @discardableResult
    package func give(_ value: Value) -> Bool {
        let given: (first: Bool, waiter: CheckedContinuation<Value, Never>?) = lock.withLock {
            guard !answered else { return (false, nil) }
            answered = true
            answer = value
            defer { self.waiter = nil }
            return (true, self.waiter)
        }
        given.waiter?.resume(returning: value)
        return given.first
    }

    package func value() async -> Value {
        await withCheckedContinuation { (continuation: CheckedContinuation<Value, Never>) in
            let ready: Value? = lock.withLock {
                guard answered else {
                    waiter = continuation
                    return nil
                }
                return answer
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}
