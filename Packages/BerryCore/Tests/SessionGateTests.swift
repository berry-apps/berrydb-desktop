import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Who enters a `SessionGate`, in which order, and how a wait ends early.
@Suite("Session gate")
struct SessionGateTests {
    /// The order in which work got its turn.
    private final class Order: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func add(_ name: String) { lock.withLock { names.append(name) } }
        var all: [String] { lock.withLock { names } }
    }

    /// Starts work that takes a turn, notes it and leaves again.
    private func turn(
        _ name: String, alone: Bool, at gate: SessionGate, noting order: Order
    ) -> Task<Void, any Error> {
        Task {
            let hold = try await gate.enter(alone ? .edits : .statement, alone: alone)
            order.add(name)
            hold?.leave()
        }
    }

    private func isCancelled(_ error: (any Error)?) -> Bool {
        if case DriverError.cancelled? = error as? DriverError { true } else { false }
    }

    private func isNotConnected(_ error: (any Error)?) -> Bool {
        if case DriverError.notConnected? = error as? DriverError { true } else { false }
    }

    @Test func everythingEntersInTheOrderItCame() async throws {
        let gate = SessionGate()
        let order = Order()
        let first = try await gate.enter(.csvImport, alone: true)
        var turns: [Task<Void, any Error>] = []
        for (index, isAlone) in [true, false, false, true, false].enumerated() {
            turns.append(turn("\(index)", alone: isAlone, at: gate, noting: order))
            try await gate.untilQueued(index + 1)
        }
        #expect(order.all.isEmpty)

        first?.leave()
        for turn in turns { try await turn.value }

        // The two statements in the middle enter together, in either order.
        #expect(order.all.first == "0")
        #expect(Set(order.all[1...2]) == ["1", "2"])
        #expect(Array(order.all[3...]) == ["3", "4"])
        #expect(gate.isFree)
    }

    @Test func statementsEnterTogetherAndAScopeWaitsForAll() async throws {
        let gate = SessionGate()
        let one = try await gate.enter(.statement, alone: false)
        let two = try await gate.enter(.statement, alone: false)
        let order = Order()
        let scope = turn("scope", alone: true, at: gate, noting: order)
        try await gate.untilQueued(1)
        #expect(gate.waiting == .init(blocker: .statement, count: 1))
        // A statement that comes now does not overtake the scope.
        let late = turn("late", alone: false, at: gate, noting: order)
        try await gate.untilQueued(2)

        one?.leave()
        one?.leave()
        #expect(gate.queuedCount == 2)
        two?.leave()
        try await scope.value
        try await late.value
        #expect(order.all == ["scope", "late"])
    }

    @Test func aCancelledWaiterLeavesTheQueue() async throws {
        let gate = SessionGate()
        let order = Order()
        let statement = try await gate.enter(.statement, alone: false)
        let scope = turn("scope", alone: true, at: gate, noting: order)
        try await gate.untilQueued(1)
        let late = turn("late", alone: false, at: gate, noting: order)
        try await gate.untilQueued(2)

        scope.cancel()
        let error = await #expect(throws: DriverError.self) { try await scope.value }
        #expect(isCancelled(error))
        // Only the scope held the statement back.
        try await late.value
        #expect(order.all == ["late"])
        statement?.leave()
        #expect(gate.isFree)
    }

    /// The turn and the cancellation come at the same time, in either order.
    /// Whichever wins, the connection is free afterwards.
    @Test func aTurnThatMeetsACancellationIsNotLost() async throws {
        for _ in 0..<200 {
            let gate = SessionGate()
            let first = try await gate.enter(.edits, alone: true)
            let second = turn("second", alone: true, at: gate, noting: Order())
            try await gate.untilQueued(1)
            async let cancelling: Void = { second.cancel() }()
            first?.leave()
            await cancelling
            _ = await second.result
            #expect(gate.isFree)
        }
    }

    @Test func aCallerCancelledBeforeItWaitsDoesNotWait() async throws {
        let gate = SessionGate()
        let first = try await gate.enter(.edits, alone: true)
        let waiter = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await gate.enter(.edits, alone: true)
        }
        let error = await #expect(throws: DriverError.self) { try await waiter.value }
        #expect(isCancelled(error))
        first?.leave()
        #expect(gate.isFree)
    }

    @Test func stopWaitingEndsEveryWaitAndLeavesWhatRuns() async throws {
        let gate = SessionGate()
        let first = try await gate.enter(.csvImport, alone: true)
        let order = Order()
        let waiters = [turn("a", alone: true, at: gate, noting: order), turn("b", alone: false, at: gate, noting: order)]
        try await gate.untilQueued(2)

        gate.stopWaiting()
        for waiter in waiters {
            let error = await #expect(throws: DriverError.self) { try await waiter.value }
            #expect(isCancelled(error))
        }
        #expect(order.all.isEmpty)
        #expect(gate.running == .csvImport)
        first?.leave()
        #expect(gate.isFree)
    }

    @Test func aClosedSessionLetsNothingIn() async throws {
        let gate = SessionGate()
        let first = try await gate.enter(.edits, alone: true)
        let waiter = turn("waiter", alone: true, at: gate, noting: Order())
        try await gate.untilQueued(1)

        gate.close()
        #expect(isNotConnected(await #expect(throws: DriverError.self) { try await waiter.value }))
        #expect(isNotConnected(await #expect(throws: DriverError.self) {
            _ = try await gate.enter(.statement, alone: false)
        }))
        first?.leave()
        #expect(gate.isFree)
    }

    /// What reads beside the connection still ends in order.
    @Test func aSessionThatIsAboutToCloseLetsNothingInAndIsOpen() async throws {
        let gate = SessionGate()
        let first = try await gate.enter(.edits, alone: true)
        let waiter = turn("waiter", alone: true, at: gate, noting: Order())
        try await gate.untilQueued(1)

        gate.refuseWork()
        #expect(isNotConnected(await #expect(throws: DriverError.self) { try await waiter.value }))
        #expect(isNotConnected(await #expect(throws: DriverError.self) {
            _ = try await gate.enter(.statement, alone: false)
        }))
        first?.leave()
        try gate.requireOpen()
        let end = Task { await gate.untilClosed() }
        gate.close()
        try await within { await end.value }
        #expect(isNotConnected(#expect(throws: DriverError.self) { try gate.requireOpen() }))
    }

    /// Those who wait for the end hear of it, also when they come later.
    @Test func theEndOfASessionIsTold() async throws {
        let gate = SessionGate()
        let changes = gate.waitingChanges()
        let end = Task { for await _ in changes {} }
        try gate.requireOpen()
        gate.close()
        try await within { await end.value }
        #expect(isNotConnected(#expect(throws: DriverError.self) { try gate.requireOpen() }))
        try await within { await gate.untilClosed() }

        let open = SessionGate()
        let left = Task { await open.untilClosed() }
        left.cancel()
        try await within { await left.value }
    }

    @Test func refusesBehindAChangeThatRunsOrWaits() async throws {
        let gate = SessionGate()
        func isRefused() async -> Bool {
            do {
                try await gate.enter(.transactionControl, alone: true, refusingBehindChanges: true)?.leave()
                return false
            } catch DriverError.changeRunning {
                return true
            } catch {
                return false
            }
        }
        #expect(await !isRefused())

        let scope = try await gate.enter(.edits, alone: true)
        #expect(await isRefused())
        scope?.leave()

        let statement = try await gate.enter(.statement, alone: false)
        let waiter = turn("waiter", alone: true, at: gate, noting: Order())
        try await gate.untilQueued(1)
        #expect(await isRefused())
        statement?.leave()
        try await waiter.value
        #expect(await !isRefused())
    }

    @Test func waitingLeavesQuietWorkOut() async throws {
        let gate = SessionGate()
        let first = try await gate.enter(.script, alone: true)
        let quiet = Task { try await gate.enter(.statement, alone: false, quietly: true)?.leave() }
        try await gate.untilQueued(1)
        #expect(gate.waiting == nil)

        var changes = gate.waitingChanges().makeAsyncIterator()
        #expect(await changes.next() == .some(nil))
        let loud = turn("loud", alone: false, at: gate, noting: Order())
        #expect(await changes.next() == SessionGate.Waiting(blocker: .script, count: 1))
        first?.leave()
        #expect(await changes.next() == .some(nil))
        try await quiet.value
        try await loud.value
    }
}
