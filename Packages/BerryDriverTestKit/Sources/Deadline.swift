import Foundation

/// Thrown by `within(_:_:)` when its body has not answered in time.
struct DeadlinePassed: Error, CustomStringConvertible {
    let limit: Duration
    var description: String { "no answer within \(limit)" }
}

/// How long `within` waits by default. The limit tells a call that hangs
/// from one that answers; it does not measure speed. The body and the timer
/// both wait for threads of the shared cooperative pool, and Swift Testing
/// starts every test of the run at once, so a test's own work can queue
/// behind the start of every other test. On the 3-core macos-15 CI runner,
/// tests that await nothing took up to 90 seconds to finish and the longest
/// process of a run 104 seconds, so waits of 5 and 10 seconds expired before
/// calls that answer in milliseconds were scheduled again. 240 seconds is more
/// than twice that and stays under the 5 minutes without output after which
/// scripts/run-test-suite.sh ends a run, so a real hang still fails the test
/// with its name. Revisit once the CI
/// toolchain includes swift-testing's cap of twice the core count on test
/// cases run in parallel (https://github.com/swiftlang/swift-testing/pull/1390,
/// merged after the Swift 6.1 release that CI uses).
public let hangLimit = Duration.seconds(240)

/// `body`'s result, or `DeadlinePassed` once `limit` passes, so a driver
/// call that never returns fails its test instead of stalling the suite.
/// `body` runs in a task of its own: a call that is never answered need not
/// end when its task is cancelled, and a task group would wait for it.
public func within<T: Sendable>(
    _ limit: Duration = hangLimit, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    let answer = FirstAnswer<T>()
    return try await withCheckedThrowingContinuation { continuation in
        answer.wait(with: continuation)
        Task {
            do { answer.give(.success(try await body())) } catch { answer.give(.failure(error)) }
        }
        Task {
            // Task.sleep(nanoseconds:), not Task.sleep(for:), for the
            // release-build crash `DriverConformance.checkCancel` cites
            // (swiftlang/swift#86204, #84793).
            let (seconds, attoseconds) = limit.components
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000 + UInt64(attoseconds / 1_000_000_000))
            answer.give(.failure(DeadlinePassed(limit: limit)))
        }
    }
}

/// Resumes its continuation with the first answer it is given.
private final class FirstAnswer<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var answer: Result<T, Error>?

    func wait(with continuation: CheckedContinuation<T, Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func give(_ result: Result<T, Error>) {
        let waiting: CheckedContinuation<T, Error>? = lock.withLock {
            guard answer == nil else { return nil }
            answer = result
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: result)
    }
}
