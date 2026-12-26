import Testing

@testable import BerryTunnel

/// Every time here is a value the test passes in; nothing waits.
@Suite("SSH reconnect machine")
struct SSHReconnectMachineTests {
    private let start = ContinuousClock.now
    private let dropped = SSHTunnelProblem.ended(.connectionClosed)
    private let unanswered = SSHTunnelProblem.failed("timed out")

    private func at(_ seconds: Int) -> ContinuousClock.Instant { start + .seconds(seconds) }

    /// A machine whose connection was up for `seconds` and then dropped.
    private func droppedMachine(after seconds: Int = 0) -> SSHReconnectMachine {
        var machine = SSHReconnectMachine(connectedAt: start)
        #expect(machine.handle(.dropped(dropped), at: at(seconds)) == nil)
        return machine
    }

    /// Fires the timer of `machine` when it is due and fails that try at
    /// once. The wait there was, nil when there was none.
    private func failNextTry(_ machine: inout SSHReconnectMachine, now: inout ContinuousClock.Instant) -> Duration? {
        guard case .waiting(let until) = machine.status.phase else { return nil }
        let wait = until - now
        now = until
        #expect(machine.handle(.timer, at: now) == .connect(byPerson: false))
        #expect(machine.handle(.failed(unanswered, isTransient: true), at: now) == nil)
        return wait
    }

    @Test func theWaitsBetweenFailedTriesGrowUpToAMinute() {
        var machine = droppedMachine()
        var now = start
        var waits: [Duration] = []
        for _ in 0..<9 {
            guard let wait = failNextTry(&machine, now: &now) else { break }
            waits.append(wait)
        }
        #expect(waits == [1, 2, 4, 8, 16, 32, 60, 60, 60].map { Duration.seconds($0) })
    }

    @Test func theTimerOnlyCountsOnceItIsDue() {
        var machine = droppedMachine()
        #expect(machine.handle(.timer, at: start) == nil)
        #expect(machine.status.phase == .waiting(until: at(1)))
        #expect(machine.handle(.timer, at: at(1)) == .connect(byPerson: false))
        #expect(machine.status == SSHTunnelStatus(phase: .connecting, problem: dropped))
        #expect(machine.handle(.connected, at: at(2)) == nil)
        #expect(machine.status == SSHTunnelStatus(phase: .connected))
    }

    /// Cutting each new connection at once must not turn the tries into a
    /// sign-in every second.
    @Test func aConnectionThatDoesNotLastDoesNotShortenTheWaits() {
        var machine = droppedMachine()
        var now = start
        var waits: [Duration] = []
        for _ in 0..<5 {
            guard case .waiting(let until) = machine.status.phase else { break }
            waits.append(until - now)
            now = until
            _ = machine.handle(.timer, at: now)
            _ = machine.handle(.connected, at: now)
            _ = machine.handle(.dropped(dropped), at: now)
        }
        #expect(waits == [1, 2, 4, 8, 16].map { Duration.seconds($0) })

        _ = machine.handle(.tryNow, at: now)
        _ = machine.handle(.connected, at: now)
        _ = machine.handle(.dropped(dropped), at: now + .seconds(60))
        #expect(machine.status.phase == .waiting(until: now + .seconds(61)))
    }

    @Test func tenMinutesWithoutAnAnswerStopTheTries() {
        var machine = droppedMachine()
        var now = start
        while failNextTry(&machine, now: &now) != nil, now < at(3600) {}
        #expect(machine.status == SSHTunnelStatus(phase: .stopped(.unanswered), problem: unanswered))
        #expect(now >= at(600) && now < at(661))
        var offline = machine
        #expect(offline.handle(.network(false), at: now) == nil)
        #expect(offline.handle(.woke, at: now) == nil)
        #expect(offline.status.phase == .stopped(.unanswered))

        // Somebody who asks starts the ten minutes anew.
        #expect(machine.handle(.tryNow, at: now) == .connect(byPerson: true))
        _ = machine.handle(.failed(unanswered, isTransient: true), at: now)
        #expect(machine.status.phase == .waiting(until: now + .seconds(1)))
    }

    /// The server can be reachable from the next network, or after the night.
    @Test(arguments: [SSHReconnectMachine.Event.woke, .network(true)])
    func aWakeOrAReturnedNetworkStartsANewRound(event: SSHReconnectMachine.Event) {
        var machine = droppedMachine()
        var now = start
        while failNextTry(&machine, now: &now) != nil, now < at(3600) {}
        #expect(machine.status.phase == .stopped(.unanswered))
        now += .seconds(30)
        #expect(machine.handle(event, at: now) == .connect(byPerson: false))
        _ = machine.handle(.failed(unanswered, isTransient: true), at: now)
        // Ten more minutes, with the short waits first.
        #expect(machine.status.phase == .waiting(until: now + .seconds(1)))
    }

    /// A Mac that slept through the night has not waited ten minutes.
    @Test func aNightAsleepIsNotTenMinutesWithoutAnAnswer() {
        var machine = droppedMachine()
        #expect(machine.handle(.woke, at: at(8 * 3600)) == .connect(byPerson: false))
        _ = machine.handle(.failed(unanswered, isTransient: true), at: at(16 * 3600))
        #expect(machine.status.phase == .waiting(until: at(16 * 3600 + 2)))
    }

    @Test func aFailureThatStaysStopsAtOnce() {
        var machine = droppedMachine()
        _ = machine.handle(.timer, at: at(1))
        let refused = SSHTunnelProblem.failed("sign-in refused")
        #expect(machine.handle(.failed(refused, isTransient: false), at: at(2)) == nil)
        #expect(machine.status == SSHTunnelStatus(phase: .stopped(.refused), problem: refused))
        for event in [SSHReconnectMachine.Event.woke, .network(false), .network(true), .timer] {
            #expect(machine.handle(event, at: at(100)) == nil)
        }
        #expect(machine.status.phase == .stopped(.refused))
    }

    @Test func nothingIsTriedWithoutANetwork() {
        var machine = droppedMachine()
        #expect(machine.handle(.network(false), at: at(0)) == nil)
        #expect(machine.status == SSHTunnelStatus(phase: .noNetwork, problem: dropped))
        #expect(machine.handle(.timer, at: at(3600)) == nil)
        #expect(machine.handle(.woke, at: at(3600)) == nil)
        #expect(machine.status.phase == .noNetwork)
        #expect(machine.handle(.network(true), at: at(3600)) == .connect(byPerson: false))

        // A try that was under way when the network went is not repeated.
        _ = machine.handle(.network(false), at: at(3601))
        _ = machine.handle(.failed(unanswered, isTransient: true), at: at(3602))
        #expect(machine.status.phase == .noNetwork)

        var offline = SSHReconnectMachine(connectedAt: start, hasNetwork: false)
        _ = offline.handle(.dropped(dropped), at: at(1))
        #expect(offline.status.phase == .noNetwork)
    }

    /// Each return of the network tries at once, but no two tries start
    /// within a second, and the count of failures stays.
    @Test func aNetworkThatComesAndGoesDoesNotHurryTheTriesPastOneASecond() {
        var machine = droppedMachine()
        #expect(machine.handle(.network(true), at: start) == .connect(byPerson: false))
        _ = machine.handle(.failed(unanswered, isTransient: true), at: start)
        #expect(machine.status.phase == .waiting(until: at(2)))
        _ = machine.handle(.network(false), at: start)
        #expect(machine.handle(.network(true), at: start) == nil)
        #expect(machine.status.phase == .waiting(until: at(1)))
        #expect(machine.handle(.timer, at: at(1)) == .connect(byPerson: false))
        _ = machine.handle(.failed(unanswered, isTransient: true), at: at(1))
        #expect(machine.status.phase == .waiting(until: at(5)))
    }

    @Test func aConnectionThatStandsIsAskedAfterAWakeOrAChangeOfNetwork() {
        var machine = SSHReconnectMachine(connectedAt: start)
        #expect(machine.handle(.woke, at: at(1)) == .probe)
        #expect(machine.handle(.network(false), at: at(2)) == nil)
        #expect(machine.handle(.woke, at: at(3)) == nil)
        #expect(machine.handle(.network(true), at: at(4)) == .probe)
        #expect(machine.status.isConnected)
        #expect(machine.handle(.tryNow, at: at(5)) == nil)
        #expect(machine.handle(.stop, at: at(5)) == nil)
    }

    /// It shortens a wait, takes nothing off the count of failures, and does
    /// not start what somebody stopped or a server refused.
    @Test func workThatNobodyWatchesTriesAsNobodyDoes() {
        var machine = droppedMachine()
        #expect(machine.handle(.wanted, at: start) == .connect(byPerson: false))
        #expect(machine.handle(.wanted, at: start) == nil)
        _ = machine.handle(.failed(unanswered, isTransient: true), at: at(1))
        _ = machine.handle(.stop, at: at(1))
        #expect(machine.handle(.wanted, at: at(2)) == nil)
        #expect(machine.status.phase == .stopped(.byPerson))
        _ = machine.handle(.tryNow, at: at(3))
        _ = machine.handle(.failed(unanswered, isTransient: false), at: at(4))
        #expect(machine.handle(.wanted, at: at(5)) == nil)
        #expect(machine.status.phase == .stopped(.refused))
    }

    @Test func thePersonCanStopAndTryAgain() {
        var machine = droppedMachine()
        _ = machine.handle(.timer, at: at(1))
        #expect(machine.handle(.stop, at: at(2)) == .abandon)
        #expect(machine.status == SSHTunnelStatus(phase: .stopped(.byPerson), problem: dropped))
        #expect(machine.handle(.tryNow, at: at(3)) == .connect(byPerson: true))
        #expect(machine.handle(.tryNow, at: at(3)) == nil)
        _ = machine.handle(.failed(unanswered, isTransient: true), at: at(4))
        #expect(machine.handle(.stop, at: at(4)) == nil)
        #expect(machine.status.phase == .stopped(.byPerson))
    }
}
