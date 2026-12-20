import Foundation

/// Runs key file decoding on threads of its own, outside Swift's
/// cooperative thread pool.
///
/// An encrypted OpenSSH key runs the bcrypt KDF, whose cost the file sets:
/// about a quarter of a second at the 32 rounds `ssh-keygen` 10.6 writes by
/// default, and hours at the 2^20 rounds OpenSSH accepts at most. The KDF is
/// C code that cannot be interrupted, so it must not run on the cooperative
/// pool, which has one thread per core and would lose one for as long as the
/// KDF runs. Every job gets a thread of its own, so no key load waits for
/// another: an unencrypted key loads while another key's KDF runs.
///
/// A cancelled caller returns at once with `CancellationError`. Its job, if
/// already running, is abandoned: it runs to the end and its result is
/// dropped, which wipes a decoded key's secret buffers. An abandoned key
/// derivation keeps a core busy for as long as it runs, so a new one is
/// refused with `SSHKeyError.keyDerivationsBusy` while `maximumAbandoned`
/// of them are still running. Callers that are still waiting are never
/// refused; their number is bounded by the connection attempts in progress.
/// Reading and parsing a file is short and is never refused.
final class KeyDecodingPool: @unchecked Sendable {
    static let shared = KeyDecodingPool(maximumAbandoned: 2)

    let maximumAbandoned: Int
    /// Runs on a key derivation's own thread just before the derivation.
    /// Tests block in it to cancel a caller while its derivation is
    /// certainly still running, which a real KDF of bounded length cannot
    /// guarantee when the test process waits seconds for a thread.
    private let beforeKeyDerivation: (@Sendable () -> Void)?
    private let lock = NSLock()
    /// Guarded by `lock`, as is every job's `state`.
    private var abandoned = 0

    init(maximumAbandoned: Int, beforeKeyDerivation: (@Sendable () -> Void)? = nil) {
        self.maximumAbandoned = maximumAbandoned
        self.beforeKeyDerivation = beforeKeyDerivation
    }

    var abandonedKeyDerivations: Int {
        lock.withLock { abandoned }
    }

    /// Runs a short step, such as reading and parsing a key file.
    func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await run(isKeyDerivation: false, work)
    }

    /// Runs a key derivation, unless too many abandoned ones are running.
    func runKeyDerivation<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await run(isKeyDerivation: true, work)
    }

    private func run<Value: Sendable>(
        isKeyDerivation: Bool, _ work: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        let job = Job<Value>(isKeyDerivation: isKeyDerivation)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                start(job, continuation: continuation, work: work)
            }
        } onCancel: {
            cancel(job)
        }
    }

    private func start<Value: Sendable>(
        _ job: Job<Value>, continuation: CheckedContinuation<Value, any Error>,
        work: @escaping @Sendable () throws -> Value
    ) {
        lock.lock()
        // Cancellation can arrive before the continuation exists; the
        // caller then returns as soon as it would have started waiting.
        if case .cancelledBeforeStart = job.state {
            job.state = .finished
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        if job.isKeyDerivation, abandoned >= maximumAbandoned {
            job.state = .finished
            lock.unlock()
            continuation.resume(throwing: SSHKeyError.keyDerivationsBusy)
            return
        }
        job.state = .running(continuation)
        lock.unlock()
        let thread = Thread { [self] in
            if job.isKeyDerivation { beforeKeyDerivation?() }
            finish(job, with: Result { try work() })
        }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func finish<Value: Sendable>(_ job: Job<Value>, with result: Result<Value, any Error>) {
        lock.lock()
        switch job.state {
        case .running(let continuation):
            job.state = .finished
            lock.unlock()
            continuation.resume(with: result)
        case .abandoned:
            job.state = .finished
            if job.isKeyDerivation { abandoned -= 1 }
            lock.unlock()
        case .notStarted, .cancelledBeforeStart, .finished:
            lock.unlock()
        }
    }

    private func cancel<Value: Sendable>(_ job: Job<Value>) {
        lock.lock()
        switch job.state {
        case .notStarted:
            job.state = .cancelledBeforeStart
            lock.unlock()
        case .running(let continuation):
            job.state = .abandoned
            if job.isKeyDerivation { abandoned += 1 }
            lock.unlock()
            continuation.resume(throwing: CancellationError())
        case .cancelledBeforeStart, .abandoned, .finished:
            lock.unlock()
        }
    }

    /// One job's handoff to the task waiting for it. Whichever of completion
    /// and cancellation comes first resumes the task; the other is ignored.
    private final class Job<Value: Sendable>: @unchecked Sendable {
        enum State {
            case notStarted
            case cancelledBeforeStart
            case running(CheckedContinuation<Value, any Error>)
            /// Still running on its thread; the caller has returned.
            case abandoned
            case finished
        }

        let isKeyDerivation: Bool
        var state = State.notStarted

        init(isKeyDerivation: Bool) {
            self.isKeyDerivation = isKeyDerivation
        }
    }
}
