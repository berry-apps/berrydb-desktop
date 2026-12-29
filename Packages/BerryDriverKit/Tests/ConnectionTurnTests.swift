import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverKit

@Suite("Connection turn")
struct ConnectionTurnTests {
    private actor Log {
        var entries: [String] = []
        func append(_ entry: String) { entries.append(entry) }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        var isRaised: Bool { lock.withLock { raised } }
        func raise() { lock.withLock { raised = true } }
    }

    /// Whether `body` finishes within 150 seconds; a stalled machine can take
    /// more than 60. A turn that is never given back leaves its waiters
    /// suspended for good, and a waiting test would hang the run instead of
    /// failing.
    private func finishes(_ body: @escaping @Sendable () async -> Void) async -> Bool {
        let done = Flag()
        Task {
            await body()
            done.raise()
        }
        let deadline = ContinuousClock.now + .seconds(240)
        while !done.isRaised, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return done.isRaised
    }

    /// Takers that arrive together run one at a time: each one's start is
    /// followed by its own end before the next one starts.
    @Test func takersRunOneAtATime() async {
        let turn = ConnectionTurn()
        let log = Log()

        let finished = await finishes {
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<10 {
                    group.addTask {
                        await turn.take()
                        await log.append("start \(index)")
                        try? await Task.sleep(for: .milliseconds(5))
                        await log.append("end \(index)")
                        turn.give()
                    }
                }
            }
        }

        #expect(finished)
        let entries = await log.entries
        #expect(entries.count == 20)
        for pair in stride(from: 0, to: entries.count - 1, by: 2) {
            let started = entries[pair]
            #expect(started.hasPrefix("start "), "\(entries)")
            #expect(entries[pair + 1] == "end " + started.dropFirst("start ".count), "\(entries)")
        }
    }

    /// A turn given back with no one waiting can be taken again at once.
    @Test func aGivenTurnCanBeTakenAgain() async {
        let turn = ConnectionTurn()

        let finished = await finishes {
            await turn.take()
            turn.give()
            await turn.take()
            turn.give()
        }

        #expect(finished)
    }

    /// Each waits behind the one that has the turn.
    @Test func aWaitThatIsNotWantedAnyMoreEnds() async throws {
        let turn = ConnectionTurn()
        await turn.take()
        let cancelled = Task { try await turn.takeWhileWanted() }
        cancelled.cancel()
        #expect(isCancelled(await #expect(throws: DriverError.self) { try await within { try await cancelled.value } }))

        let waiting = Task { try await turn.takeWhileWanted() }
        turn.endWaits(with: .notConnected)
        await #expect(throws: DriverError.self) { try await within { try await waiting.value } }
        await #expect(throws: DriverError.self) { try await turn.takeWhileWanted() }
        // The turn was not given to any of them.
        turn.give()
        #expect(await finishes { await turn.take() })
    }

    @Test func whoeverStillWaitsGetsTheTurn() async throws {
        let turn = ConnectionTurn()
        await turn.take()
        let left = Task { try await turn.takeWhileWanted() }
        let next = Task { try await turn.takeWhileWanted() }
        left.cancel()
        _ = await left.result
        turn.give()
        try await within { try await next.value }
        turn.give()

        // A cancelled task gets a turn that is free, as with `take()`.
        let late = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await turn.takeWhileWanted()
        }
        try await within { try await late.value }
    }

    private func isCancelled(_ error: DriverError?) -> Bool {
        if case .cancelled? = error { return true }
        return false
    }
}

@Suite("Statement turn")
struct StatementTurnTests {
    @Test func aStatementCancelledWhileItWaitsNeverRunsAndSendsNoCancel() {
        let turn = StatementTurn()

        #expect(turn.cancel() == false)
        #expect(turn.begin() == false)
    }

    @Test func aCancelReachesTheStatementHoldingTheTurn() {
        let turn = StatementTurn()

        #expect(turn.begin())
        #expect(turn.cancel())
    }

    @Test func aCancelAfterTheStatementEndedSendsNothing() {
        let turn = StatementTurn()

        #expect(turn.begin())
        turn.end()
        #expect(turn.cancel() == false)
    }

    /// What a driver sends of its own from the same task is not the user's.
    @Test func onlyTheFirstStreamTakesTheOfferedTurn() {
        let offered = StatementTurn()
        #expect(!offered.isUnsent)
        let turns = StatementTurn.$offered.withValue(offered) { [StatementTurn.next(), StatementTurn.next()] }
        #expect(turns[0] === offered)
        #expect(turns[1] !== offered)
        #expect(offered.isUnsent)
        #expect(offered.begin())
        #expect(!offered.isUnsent)
    }

    enum Moment: CaseIterable { case waiting, running, over }

    /// The reader stays and hears it from the stream: at once when the
    /// statement had not started, and otherwise once the driver ends it.
    @Test(arguments: Moment.allCases)
    func aCancelEndsTheStreamOfItsStatement(moment: Moment) async throws {
        let (turn, body, asked) = (StatementTurn(), HeldStatement(), HeldStatement())
        if moment == .over {
            #expect(turn.begin())
            turn.end()
        }
        let stream = StatementTurn.$offered.withValue(turn) {
            StatementTurn.stream(stop: { _ in asked.release() }) { statement, continuation in
                if moment == .running, statement.begin() {
                    await asked.hold("")
                    continuation.finish(throwing: DriverError.notConnected)
                }
                await body.hold("")
                continuation.finish()
            }
        }
        defer { body.release() }
        if moment == .running { try await until { turn.wasSent } }
        turn.cancel()
        if moment == .over { body.release() }
        var ending: String?
        do {
            try await within { for try await _ in stream {} }
        } catch {
            ending = error.localizedDescription
        }
        let expected: DriverError? = switch moment {
        case .waiting: .cancelled
        case .running: .notConnected
        case .over: nil
        }
        #expect(ending == expected?.localizedDescription)
    }
}

@Suite("Driver error detail")
struct DriverErrorDetailTests {
    /// The server's message alone, without the "Query failed" wrapper, so a
    /// read-only refusal does not read "Read-only mode unavailable: Query
    /// failed: …".
    @Test func aFailedQueryGivesTheServersMessage() {
        let error = DriverError.queryFailed(message: "Access denied for user", code: 1045)

        #expect(error.detail == "Access denied for user")
    }

    @Test func anyOtherErrorGivesItsDescription() {
        #expect(DriverError.cancelled.detail == DriverError.cancelled.localizedDescription)
        #expect(DriverError.notConnected.detail == DriverError.notConnected.localizedDescription)
    }
}
