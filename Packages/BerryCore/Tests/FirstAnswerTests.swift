import BerryDriverKit
import BerryDriverTestKit
import BerryTunnel
import Foundation
import Testing

@testable import BerryCore

@Suite("Answer within a bound", .timeLimit(.minutes(5)))
struct FirstAnswerTests {
    @Test func aQuickAnswerIsReturned() async {
        #expect(await boundedAnswer(within: .seconds(600)) { 5 } == 5)
    }

    /// The work goes on after its cancellation, as a statement does that the
    /// server does not stop.
    @Test func workPastTheBoundIsCancelledAndNotWaitedFor() async throws {
        let gate = ROGate()
        let cancelled = ROGate()

        let value = await boundedAnswer(within: .milliseconds(20)) {
            await withTaskCancellationHandler {
                await gate.pass()
            } onCancel: {
                Task { await cancelled.open() }
            }
            return 5
        }

        #expect(value == nil)
        await cancelled.pass()
        await gate.open()
    }

    /// The work goes on after its cancellation here as well.
    @Test func aCancelledCallerIsAnsweredAtOnce() async throws {
        let gate = ROGate()
        let caller = Task {
            try await promptAnswer(of: { () async throws -> Int in
                await gate.pass()
                return 5
            })
        }
        await gate.waitUntilReached()
        caller.cancel()
        await #expect(throws: CancellationError.self) { _ = try await within { try await caller.value } }
        await gate.open()
    }

    @Test func theErrorOfTheWorkIsThrown() async {
        await #expect(throws: DriverError.self) { try await promptAnswer(of: { throw DriverError.notConnected }) }
    }

    /// The driver can go on waiting for a server that is out of reach.
    @Test func aDroppedTunnelEndsTheWait() async throws {
        #expect(try await promptAnswer(whileConnected: nil, of: { 1 }) == 1)
        let (statuses, continuation) = AsyncStream<SSHTunnelStatus>.makeStream()
        continuation.yield(SSHTunnelStatus(phase: .connected))
        #expect(try await promptAnswer(whileConnected: statuses, of: { 1 }) == 1)

        let (dropping, drop) = AsyncStream<SSHTunnelStatus>.makeStream()
        drop.yield(SSHTunnelStatus(phase: .connected))
        drop.yield(SSHTunnelStatus(phase: .connecting, problem: .ended(.connectionClosed)))
        let error = await #expect(throws: DriverError.self) {
            try await promptAnswer(whileConnected: dropping, of: { () async throws -> Void in
                try await Task.sleep(for: .seconds(600))
            })
        }
        #expect(error?.localizedDescription == DriverError.interrupted.localizedDescription)
    }
}
