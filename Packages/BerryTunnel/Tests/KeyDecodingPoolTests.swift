import BerryDriverKit
import Foundation
import Testing

@testable import BerryTunnel

/// Key files are decoded on threads of their own, outside Swift's
/// cooperative thread pool: the bcrypt KDF of an encrypted OpenSSH key can
/// run for hours at the highest round count OpenSSH accepts, and cannot be
/// interrupted once it starts.
///
/// Every test that blocks a job also releases it from a watchdog, so a
/// regression fails the test late instead of leaving it waiting forever.
/// The watchdogs and waits allow `loadAllowance`, far longer than any of
/// these tests needs on its own: in a full test run on a 3-core runner, a
/// task waited more than 30 seconds for a cooperative thread, and a
/// 10-second watchdog released a job before the test cancelled its caller.
/// No test asserts wall-clock latency for the same reason; a caller that
/// returns while its job is still blocked proves it did not wait for it.
@Suite("Key decoding pool")
struct KeyDecodingPoolTests {
    @Test func cancellingTheCallerReturnsWithoutWaitingForTheJob() async throws {
        let pool = KeyDecodingPool(maximumAbandoned: 1)
        let blocked = BlockedJob()
        let task = Task { try await pool.runKeyDerivation { blocked.run(returning: 1) } }
        await blocked.waitUntilStarted()
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(!blocked.hasReturned)
        #expect(pool.abandonedKeyDerivations == 1)

        blocked.release()
        await waitUntil { pool.abandonedKeyDerivations == 0 }
        #expect(pool.abandonedKeyDerivations == 0)
    }

    /// The task is cancelled before it asks for the job, so the job's
    /// thread must never start.
    @Test func jobsCancelledBeforeTheyStartNeverRun() async throws {
        let pool = KeyDecodingPool(maximumAbandoned: 1)
        let ran = Counter()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await pool.runKeyDerivation { () -> Int in
                ran.enter()
                ran.leave()
                return 1
            }
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ran.total == 0)
        #expect(pool.abandonedKeyDerivations == 0)
    }

    @Test func aSlowKeyDerivationDelaysNoOtherJob() async throws {
        let pool = KeyDecodingPool(maximumAbandoned: 1)
        let blocked = BlockedJob()
        let slow = Task { try await pool.runKeyDerivation { blocked.run(returning: 1) } }
        await blocked.waitUntilStarted()

        #expect(try await pool.runKeyDerivation { 2 } == 2)
        #expect(try await pool.run { 3 } == 3)
        #expect(!blocked.hasReturned)

        blocked.release()
        #expect(try await slow.value == 1)
    }

    @Test func keyDerivationsAreRefusedWhileTooManyAbandonedOnesRun() async throws {
        let pool = KeyDecodingPool(maximumAbandoned: 1)
        let blocked = BlockedJob()
        let abandoned = Task { try await pool.runKeyDerivation { blocked.run(returning: 1) } }
        await blocked.waitUntilStarted()
        abandoned.cancel()
        _ = try? await abandoned.value

        await #expect(throws: SSHKeyError.keyDerivationsBusy) { try await pool.runKeyDerivation { 2 } }
        // Reading and parsing a key file is never refused.
        #expect(try await pool.run { 3 } == 3)

        blocked.release()
        await waitUntil { pool.abandonedKeyDerivations == 0 }
        #expect(try await pool.runKeyDerivation { 4 } == 4)
    }

    /// Only abandoned key derivations count: any number of callers still
    /// waiting for theirs are admitted.
    @Test func waitingCallersAreNeverRefused() async throws {
        let pool = KeyDecodingPool(maximumAbandoned: 1)
        let counter = Counter()
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + loadAllowance) {
            for _ in 0..<4 { release.signal() }
        }
        try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 0..<4 {
                group.addTask {
                    try await pool.runKeyDerivation { () -> Int in
                        counter.enter()
                        if counter.current == 4 {
                            for _ in 0..<4 { release.signal() }
                        }
                        release.wait()
                        counter.leave()
                        return index
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(counter.total == 4)
        #expect(counter.maximumConcurrent == 4)
    }

    /// Polls `condition` for up to `loadAllowance` without holding a thread.
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(loadAllowance)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// How long a watchdog or a wait in these tests allows before giving up. In a
/// full test run on a 3-core runner, one of them took 143 seconds.
let loadAllowance: Double = 600

/// A job that blocks its thread until released, and is released anyway
/// after `loadAllowance`.
final class BlockedJob: @unchecked Sendable {
    private let started = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var returned = false

    init() {
        let released = released
        DispatchQueue.global().asyncAfter(deadline: .now() + loadAllowance) { released.signal() }
    }

    /// Whether `run` has returned, by release or by the watchdog.
    var hasReturned: Bool { lock.withLock { returned } }

    func run<Value>(returning value: Value) -> Value {
        started.signal()
        released.wait()
        lock.withLock { returned = true }
        return value
    }

    func release() {
        released.signal()
    }

    /// Waits up to `loadAllowance` for the job to start, without holding a
    /// cooperative thread.
    func waitUntilStarted() async {
        let started = started
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                _ = started.wait(timeout: .now() + loadAllowance)
                continuation.resume()
            }
        }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0
    private var entered = 0
    private var maximum = 0

    var current: Int { lock.withLock { running } }
    var total: Int { lock.withLock { entered } }
    var maximumConcurrent: Int { lock.withLock { maximum } }

    func enter() {
        lock.withLock {
            running += 1
            entered += 1
            maximum = max(maximum, running)
        }
    }

    func leave() {
        lock.withLock { running -= 1 }
    }
}
