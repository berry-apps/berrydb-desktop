import BerryDriverKit
import Foundation
import Testing

@testable import BerryTunnel

/// Key files are decoded on a serial queue of their own, outside Swift's
/// cooperative thread pool: the bcrypt KDF of an encrypted OpenSSH key can
/// run for hours at the highest round count OpenSSH accepts, and cannot be
/// interrupted once it starts.
@Suite("Key decoding off the caller's actor", .serialized)
struct KeyDecodingQueueTests {
    @Test func cancellingTheCallerReturnsWithoutWaitingForTheDecode() async throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let task = Task {
            try await SSHTunnel.decodeOffTheCallersActor { () -> Int in
                started.signal()
                release.wait()
                return 1
            }
        }
        await wait(for: started)
        let clock = ContinuousClock()
        let cancelled = clock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(clock.now - cancelled < .seconds(5))
    }

    @Test func workCancelledWhileQueuedNeverRuns() async throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let blocker = Task {
            try await SSHTunnel.decodeOffTheCallersActor { () -> Int in
                started.signal()
                release.wait()
                return 1
            }
        }
        await wait(for: started)
        let ran = Counter()
        let queued = Task {
            try await SSHTunnel.decodeOffTheCallersActor { () -> Int in
                ran.enter()
                ran.leave()
                return 2
            }
        }
        queued.cancel()
        await #expect(throws: CancellationError.self) { _ = try await queued.value }
        release.signal()
        #expect(try await blocker.value == 1)
        // Runs after the cancelled job's turn on the queue has passed.
        #expect(try await SSHTunnel.decodeOffTheCallersActor { 3 } == 3)
        #expect(ran.total == 0)
    }

    @Test func decodesNeverOverlap() async throws {
        let counter = Counter()
        try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 0..<4 {
                group.addTask {
                    try await SSHTunnel.decodeOffTheCallersActor { () -> Int in
                        counter.enter()
                        usleep(20_000)
                        counter.leave()
                        return index
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(counter.total == 4)
        #expect(counter.maximumConcurrent == 1)
    }

    @Test func keyErrorsBecomeConnectionErrors() async {
        do {
            _ = try await SSHTunnel.decodeOffTheCallersActor { () -> Int in throw SSHKeyError.wrongPassphrase }
            Issue.record("expected an error")
        } catch {
            #expect((error as? DriverError)?.errorDescription?.contains("passphrase is wrong") == true, "\(error)")
        }
    }

    /// Waits for a semaphore without holding a cooperative thread.
    private func wait(for semaphore: DispatchSemaphore) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                semaphore.wait()
                continuation.resume()
            }
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private var entered = 0
    private var maximum = 0

    var total: Int { lock.withLock { entered } }
    var maximumConcurrent: Int { lock.withLock { maximum } }

    func enter() {
        lock.withLock {
            current += 1
            entered += 1
            maximum = max(maximum, current)
        }
    }

    func leave() {
        lock.withLock { current -= 1 }
    }
}
