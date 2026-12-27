import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import Testing

@testable import BerryTunnel

/// A connection that forwards nothing and ends when the test says so.
private final class StubTransport: SSHTransport {
    private let state = NIOLockedValueBox((connected: true, closes: 0, probes: 0))
    private let ways = NIOLockedValueBox<(prepared: [SSHForwardTarget], kept: [Set<SSHForwardTarget>])>(([], []))
    /// The target it opens no way to.
    let refused: SSHForwardTarget?
    private let disconnect = DisconnectSignal()
    let onlyTarget: SSHForwardTarget?
    let outdatedAlgorithms: [[String]]

    init(
        onlyTarget: SSHForwardTarget? = nil, outdatedAlgorithms: [[String]] = [], refused: SSHForwardTarget? = nil
    ) {
        self.refused = refused
        self.onlyTarget = onlyTarget
        self.outdatedAlgorithms = outdatedAlgorithms
    }

    var isConnected: Bool { state.withLockedValue { $0.connected } }
    var closes: Int { state.withLockedValue { $0.closes } }
    var probes: Int { state.withLockedValue { $0.probes } }
    var prepared: [SSHForwardTarget] { ways.withLockedValue { $0.prepared } }
    /// The prepared targets that the last call to close the others left.
    var kept: Set<SSHForwardTarget>? { ways.withLockedValue { $0.kept.last } }

    func prepare(for target: SSHForwardTarget) async throws {
        if target == refused { throw DriverError.connectionFailed("refused") }
        ways.withLockedValue { $0.prepared.append(target) }
    }

    func closeWays(unless isUsed: @Sendable (SSHForwardTarget) -> Bool) async {
        let kept = Set(prepared).filter(isUsed)
        ways.withLockedValue { $0.kept.append(kept) }
    }
    var endReason: SSHTunnelEnd { .connectionClosed }
    func probe() { state.withLockedValue { $0.probes += 1 } }
    func onDisconnect(_ handler: @escaping @Sendable () -> Void) { disconnect.observe(handler) }

    func openChannel(
        to target: SSHForwardTarget, initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
    ) async throws {}

    func drop() {
        state.withLockedValue { $0.connected = false }
        disconnect.fire()
    }

    func close() async {
        state.withLockedValue {
            $0.closes += 1
            $0.connected = false
        }
        disconnect.fire()
    }
}

/// A clock that stands still until the test moves it.
private final class ManualClock: Sendable {
    private struct State {
        var now = ContinuousClock.now
        var sleepers: [UUID: (until: ContinuousClock.Instant, wake: CheckedContinuation<Void, Never>)] = [:]
    }

    private let state = NIOLockedValueBox(State())

    var clock: SSHRouteClock {
        SSHRouteClock(now: { self.state.withLockedValue { $0.now } }, sleep: { await self.sleep(until: $0) })
    }

    func advance(by duration: Duration) {
        let due = state.withLockedValue { state in
            state.now += duration
            let due = state.sleepers.filter { $0.value.until <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.wake)
        }
        for wake in due { wake.resume() }
    }

    /// A cancelled sleep goes on until the clock passes it, and the route
    /// must take no notice of it then.
    private func sleep(until: ContinuousClock.Instant) async {
        await withCheckedContinuation { wake in
            let isDue = state.withLockedValue { state in
                if until > state.now { state.sleepers[UUID()] = (until, wake) }
                return until <= state.now
            }
            if isDue { wake.resume() }
        }
    }
}

/// What each sign-in ends in, in order; the last one is kept.
private final class SignIns: Sendable {
    private let outcomes: NIOLockedValueBox<[Result<StubTransport, any Error>]>
    private let started = NIOLockedValueBox<[SSHSignInRequest]>([])

    init(_ outcomes: Result<StubTransport, any Error>...) { self.outcomes = NIOLockedValueBox(outcomes) }

    var count: Int { started.withLockedValue { $0.count } }
    var requests: [SSHSignInRequest] { started.withLockedValue { $0 } }
    /// For each sign-in, whether it could accept new keys.
    var acceptedNewKeys: [Bool] { requests.map(\.acceptsNewKeys) }

    func next(_ request: SSHSignInRequest) throws -> any SSHTransport {
        started.withLockedValue { $0.append(request) }
        return try outcomes.withLockedValue { $0.count > 1 ? $0.removeFirst() : $0[0] }.get()
    }
}

/// Holds whoever waits until the test opens it, a cancelled one too.
private final class Gate: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() { (stream, continuation) = AsyncStream<Void>.makeStream() }

    func open() { continuation.finish() }

    func wait() async {
        // A task of its own, so that a cancelled caller goes on waiting.
        await Task { [stream] in for await _ in stream {} }.value
    }
}

private let refused = DriverError.connectionFailed("SSH: the server refused the sign-in")
private let unreachable = SSHUnreachable(error: DriverError.connectionFailed("SSH: timed out"))

/// The first status that `accepts` takes, nil when the route closed before.
private func status(
    of route: SSHSharedRoute, where accepts: (SSHTunnelStatus.Phase) -> Bool
) async -> SSHTunnelStatus? {
    for await status in route.statuses() where accepts(status.phase) { return status }
    return nil
}

private func isWaiting(_ phase: SSHTunnelStatus.Phase) -> Bool {
    if case .waiting = phase { return true }
    return false
}

@Suite("Shared SSH route", .timeLimit(.minutes(5)))
struct SSHSharedRouteTests {
    private let clock = ManualClock()
    private let network = SSHNetwork(watchingTheSystem: false)

    private func makeRoute(
        _ transport: StubTransport, pins: @escaping @Sendable () -> [String?] = { ["SHA256:one"] },
        allowed: @escaping @Sendable () -> [[String]] = { [] }, _ signIns: SignIns
    ) -> SSHSharedRoute {
        SSHSharedRoute(transport: transport, pins: pins, allowed: allowed, network: network, clock: clock.clock) {
            try signIns.next($0)
        }
    }

    @Test func aDroppedRouteSignsInAgainWhenTheWaitIsOver() async throws {
        let (first, second) = (StubTransport(), StubTransport())
        let signIns = SignIns(.failure(unreachable), .success(second))
        let route = makeRoute(first, signIns)
        #expect(route.isConnected)
        first.drop()
        #expect(!route.isConnected)
        #expect(isWaiting(route.status.phase))
        #expect(signIns.count == 0)

        clock.advance(by: .seconds(1))
        let problem = SSHTunnelProblem.failed(unreachable.error.localizedDescription)
        for await status in route.statuses() where status.problem == problem && isWaiting(status.phase) { break }
        clock.advance(by: .seconds(2))
        _ = await status(of: route) { $0 == .connected }
        // Nobody asked for these two, so neither could pin a key.
        #expect(signIns.acceptedNewKeys == [false, false])
        #expect(route.transport === second)
        #expect(route.isConnected)

        // The connection it lost has nothing more to say.
        await first.close()
        #expect(route.isConnected)
        await route.close()
        #expect(second.closes == 1)
    }

    @Test func aRefusedSignInIsNotRepeated() async throws {
        let first = StubTransport()
        let signIns = SignIns(.failure(refused))
        let route = makeRoute(first, signIns)
        first.drop()
        clock.advance(by: .seconds(1))
        let stopped = await status(of: route) { $0 == .stopped(.refused) }
        #expect(stopped?.problem == .failed(refused.localizedDescription))
        clock.advance(by: .seconds(3600))
        network.report(.woke)
        #expect(signIns.count == 1)
        await route.close()
    }

    /// A key that was replaced in the store meanwhile is not what the route
    /// signed in with; only somebody who asks can go on with it.
    @Test func aHostKeyThatChangedInTheStoreStopsTheTriesBeforeAnySignIn() async throws {
        let first = StubTransport()
        let pin = NIOLockedValueBox("SHA256:one")
        let signIns = SignIns(.success(StubTransport()))
        let route = makeRoute(first, pins: { [pin.withLockedValue { $0 }] }, signIns)
        pin.withLockedValue { $0 = "SHA256:two" }
        #expect(!route.isStillTrusted)
        first.drop()
        clock.advance(by: .seconds(1))
        _ = await status(of: route) { $0 == .stopped(.refused) }
        #expect(signIns.count == 0)

        route.tryNow()
        _ = await status(of: route) { $0 == .connected }
        #expect(signIns.count == 1)
        #expect(route.isStillTrusted)
        await route.close()
    }

    /// The SSH config file is read again for each try and can lead another way
    /// by then. Nobody has agreed to that way.
    @Test(arguments: [["SHA256:one"], ["SHA256:one", "SHA256:two", "SHA256:three"]])
    func anotherNumberOfServersStopsTheTriesBeforeAnySignIn(now: [String]) async throws {
        let first = StubTransport()
        let pins = NIOLockedValueBox(["SHA256:one", "SHA256:two"])
        let signIns = SignIns(.success(StubTransport()))
        let route = makeRoute(first, pins: { pins.withLockedValue { $0 } }, signIns)
        pins.withLockedValue { $0 = now }
        first.drop()
        clock.advance(by: .seconds(1))
        _ = await status(of: route) { $0 == .stopped(.refused) }
        #expect(signIns.count == 0)
        route.tryNow()
        _ = await status(of: route) { $0 == .connected }
        #expect(signIns.count == 1)
        await route.close()
    }

    /// What was typed serves the try it was typed for. A try that nobody
    /// asked for has nothing of it and is told that nobody is there.
    @Test func onlyATryOfThePersonHasWhatTheyTyped() async throws {
        let needed = SSHSecretNeeded(kind: .password, wasWrong: false, server: "ops@bastion:22", message: "SSH: missing")
        let (first, second) = (StubTransport(), StubTransport())
        let signIns = SignIns(.failure(needed), .success(second), .failure(needed))
        let route = makeRoute(first, signIns)
        first.drop()
        clock.advance(by: .seconds(1))
        _ = await status(of: route) { $0 == .stopped(.refused) }
        #expect(route.lastError is SSHSecretNeeded)
        #expect(route.lastError?.localizedDescription.contains("ops@bastion:22 again needs the password") == true)

        var typed = SSHTypedSecrets()
        typed.set("typed", for: needed)
        route.tryNow(with: typed)
        _ = await status(of: route) { $0 == .connected }
        second.drop()
        clock.advance(by: .seconds(1))
        _ = await status(of: route) { $0 == .stopped(.refused) }
        #expect(signIns.requests.map(\.isAutomatic) == [true, false, true])
        #expect(signIns.requests.map(\.typed.isEmpty) == [true, false, true])
        #expect(signIns.acceptedNewKeys == [false, true, false])
        await route.close()
    }

    /// Otherwise the next try would send it, whoever asks for that one.
    @Test func whatWasTypedForNoTryIsNotKept() async throws {
        let needed = SSHSecretNeeded(kind: .password, wasWrong: false, server: "ops@bastion:22", message: "SSH: missing")
        var typed = SSHTypedSecrets()
        typed.set("typed", for: needed)
        let first = StubTransport()
        let signIns = SignIns(.success(StubTransport()))
        let route = makeRoute(first, signIns)
        // The connection stands, so this starts no try.
        route.tryNow(with: typed)
        first.drop()
        route.tryNow()
        _ = await status(of: route) { $0 == .connected }
        #expect(signIns.requests.map(\.typed.isEmpty) == [true])
        await route.close()
    }

    /// Whoever takes a server off the list wants to be asked about it, so
    /// the try ends with the question, and no try accepts the key by itself.
    @Test func aServerTakenOffTheListIsAskedAboutAgain() async throws {
        let first = StubTransport()
        let pin = NIOLockedValueBox<String?>("SHA256:one")
        let unknown = DriverError.sshHostKeyUnknown(
            host: "bastion.example", port: 22, keyType: "ED25519", fingerprint: "SHA256:one", listed: nil)
        let signIns = SignIns(.failure(unknown), .success(StubTransport()))
        let route = makeRoute(first, pins: { [pin.withLockedValue { $0 }] }, signIns)
        pin.withLockedValue { $0 = nil }
        first.drop()
        clock.advance(by: .seconds(1))
        _ = await status(of: route) { $0 == .stopped(.refused) }
        guard case .sshHostKeyUnknown? = route.lastError as? DriverError else {
            Issue.record("The try ended in \(String(describing: route.lastError))")
            return await route.close()
        }

        // Agreed to, and signed in with the key as before.
        pin.withLockedValue { $0 = "SHA256:one" }
        route.tryNow()
        _ = await status(of: route) { $0 == .connected }
        #expect(signIns.acceptedNewKeys == [false, true])
        await route.close()
    }

    @Test func aRouteWithoutANetworkWaitsForIt() async throws {
        let first = StubTransport()
        let signIns = SignIns(.success(StubTransport()))
        let route = makeRoute(first, signIns)
        network.report(.network(false))
        first.drop()
        #expect(route.status.phase == .noNetwork)
        clock.advance(by: .seconds(3600))
        #expect(route.status.phase == .noNetwork)
        #expect(signIns.count == 0)
        network.report(.network(true))
        _ = await status(of: route) { $0 == .connected }
        #expect(signIns.count == 1)
        network.report(.woke)
        #expect((route.transport as? StubTransport)?.probes == 1)
        // Said again, for whoever could not reach the database behind it.
        var statuses = route.statuses().makeAsyncIterator()
        #expect(await statuses.next()?.phase == .connected)
        network.report(.network(true))
        #expect(await statuses.next()?.phase == .connected)
        await route.close()
    }

    /// A sign-in that ends after it was given up closes what it opened.
    @Test func aTryThatWasStoppedChangesNothing() async throws {
        let (first, late) = (StubTransport(), StubTransport())
        let gate = Gate()
        let route = SSHSharedRoute(
            transport: first, pins: { [] }, network: network, clock: clock.clock
        ) { _ in
            await gate.wait()
            return late
        }
        first.drop()
        route.tryNow()
        #expect(route.status.phase == .connecting)
        route.stop()
        #expect(route.status.phase == .stopped(.byPerson))
        gate.open()
        let lateEnd = AsyncStream<Void> { continuation in late.onDisconnect { continuation.finish() } }
        for await _ in lateEnd {}
        #expect(late.closes == 1)
        #expect(route.status.phase == .stopped(.byPerson))
        #expect(!route.isConnected)
        await route.close()
    }

    /// The new connection can be one of the system ssh, which reaches one
    /// target. A tunnel to another one says so instead of being connected.
    @Test func aTunnelTheNewConnectionDoesNotReachStopsWithAReason() async throws {
        let first = StubTransport()
        let route = makeRoute(first, SignIns(.success(StubTransport(onlyTarget: one))))
        let toOne = try await SSHTunnel.listen(for: one, through: route) {}
        let toTwo = try await SSHTunnel.listen(for: two, through: route) { await route.close() }
        #expect(toOne.isConnected && toTwo.isConnected)
        let statuses = toTwo.statuses()
        first.drop()
        route.tryNow()
        var told: SSHTunnelStatus?
        for await status in statuses where status.phase == .stopped(.refused) {
            told = status
            break
        }
        let reason = try #require(toTwo.lastError?.localizedDescription)
        #expect(reason.contains("open it again"))
        #expect(told?.problem == .failed(reason))
        #expect(toTwo.status == told)
        #expect(!toTwo.isConnected)
        #expect(toOne.isConnected)
        #expect(toOne.status.phase == .connected)
        #expect(toOne.lastError == nil)
        await toOne.close()
        await toTwo.close()
    }

    // MARK: Registry

    private let one = SSHForwardTarget(host: "one.internal", port: 1)
    private let two = SSHForwardTarget(host: "two.internal", port: 2)
    private let knownHosts = makeIsolatedKnownHosts()

    private func key(password: String = "a", host: String = "bastion.example") -> SSHRouteRegistry.Key {
        SSHRouteRegistry.Key(
            SSHConfig(host: host, port: 22, username: "deploy", password: password), knownHosts: knownHosts)
    }

    @Test func theKeyDependsOnEverythingASignInDoes() {
        #expect(key() == key())
        #expect(key() != key(password: "b"))
        #expect(key() != key(host: "bastion.exampl"))
        let config = SSHConfig(host: "bastion.example", port: 22, username: "deploy", password: "a")
        #expect(key() != SSHRouteRegistry.Key(config, knownHosts: makeIsolatedKnownHosts()))
        let accepting = SSHConfig(
            host: "bastion.example", port: 22, username: "deploy", password: "a", acceptsNewHostKeys: true)
        #expect(key() != SSHRouteRegistry.Key(accepting, knownHosts: knownHosts))
        let behindAJump = SSHConfig(
            host: "bastion.example", port: 22, username: "deploy", password: "a",
            jumpHosts: [SSHJumpHost(host: "edge.example", port: 22, username: "ops", password: "a")])
        #expect(key() != SSHRouteRegistry.Key(behindAJump, knownHosts: knownHosts))
    }

    @Test func aRouteIsSharedUntilTheLastTunnelLeaves() async throws {
        let registry = SSHRouteRegistry()
        let transport = StubTransport()
        let signIns = SignIns(.success(StubTransport()))
        let first = try await registry.lease(key(), to: one) { self.makeRoute(transport, signIns) }
        let second = try await registry.lease(key(), to: two) {
            Issue.record("signed in a second time")
            return self.makeRoute(StubTransport(), signIns)
        }
        #expect(first.route === second.route)
        await first.release()
        #expect(transport.closes == 0)
        await second.release()
        #expect(transport.closes == 1)

        let next = try await registry.lease(key(), to: one) { self.makeRoute(StubTransport(), signIns) }
        #expect(next.route !== first.route)
        await next.release()
    }

    /// A route that reaches one target cannot serve another, but serves a
    /// second tunnel to its own.
    @Test func aRouteToOneTargetIsNotUsedForAnother() async throws {
        let registry = SSHRouteRegistry()
        let signIns = SignIns(.success(StubTransport()))
        let (one, two) = (one, two)
        let toOne = try await registry.lease(key(), to: one) { self.makeRoute(StubTransport(onlyTarget: one), signIns) }
        let toTwo = try await registry.lease(key(), to: two) { self.makeRoute(StubTransport(onlyTarget: two), signIns) }
        #expect(toOne.route !== toTwo.route)
        let again = try await registry.lease(key(), to: two) { self.makeRoute(StubTransport(onlyTarget: two), signIns) }
        #expect(again.route === toTwo.route)
        for lease in [toOne, toTwo, again] { await lease.release() }
    }

    /// A way stays open for the tunnels to its target only, whichever of them
    /// opened the route, and a tunnel that was left opens none.
    @Test func theWayToATargetClosesWithItsLastTunnel() async throws {
        let registry = SSHRouteRegistry()
        let transport = StubTransport()
        let signIns = SignIns(.success(StubTransport()))
        let first = try await registry.lease(key(), to: one) { self.makeRoute(transport, signIns) }
        let second = try await registry.lease(key(), to: two) { throw CancellationError() }
        let third = try await registry.lease(key(), to: two) { throw CancellationError() }
        #expect(transport.prepared == [one, two, two])
        #expect(transport.kept == [one, two])
        await third.release()
        #expect(transport.kept == [one, two])
        await first.release()
        #expect(transport.kept == [two])
        await #expect(throws: SSHTunnel.SSHConnectionEnded.self) {
            try await second.route.openChannel(to: self.one) { $0.eventLoop.makeSucceededVoidFuture() }
        }
        await second.release()
        #expect(transport.closes == 1)
    }

    /// The database that opened the route can be closed by the time it signs
    /// in again. The new connection is made for one that is open.
    @Test func signingInAgainIsForATargetInUse() async throws {
        let registry = SSHRouteRegistry()
        let transport = StubTransport()
        let again = StubTransport()
        let signIns = SignIns(.success(again))
        let first = try await registry.lease(key(), to: one) { self.makeRoute(transport, signIns) }
        let second = try await registry.lease(key(), to: two) { throw CancellationError() }
        await first.release()
        transport.drop()
        try await second.route.waitUntilConnected()
        #expect(signIns.requests.map(\.target) == [two])
        await second.release()
    }

    /// Where the open connection cannot take another database, that one signs
    /// in by itself and the others go on.
    @Test func aTargetTheConnectionRefusesSignsInByItself() async throws {
        let registry = SSHRouteRegistry()
        let transport = StubTransport(refused: two)
        let signIns = SignIns(.success(StubTransport()))
        let first = try await registry.lease(key(), to: one) { self.makeRoute(transport, signIns) }
        let own = StubTransport()
        let second = try await registry.lease(key(), to: two) { self.makeRoute(own, signIns) }
        #expect(second.route.transport === own)
        #expect(first.route.isConnected)
        #expect(transport.kept == [one])
        // One that fails there too is an error, not another try.
        await second.release()
        await #expect(throws: DriverError.self) {
            _ = try await registry.lease(self.key(), to: self.two) {
                self.makeRoute(StubTransport(refused: self.two), signIns)
            }
        }
        await first.release()
    }

    /// One server that never answers keeps nobody else waiting, and giving
    /// up on it lets the next open start afresh.
    @Test func aStuckRouteHoldsUpNoOther() async throws {
        let registry = SSHRouteRegistry()
        let signIns = SignIns(.success(StubTransport()))
        let (started, continuation) = AsyncStream<Void>.makeStream()
        let stuckKey = key(host: "stuck.example")
        let stuck = Task {
            try await registry.lease(stuckKey, to: self.one) {
                continuation.finish()
                try await Task.sleep(for: .seconds(3600))
                return self.makeRoute(StubTransport(), signIns)
            }
        }
        for await _ in started {}
        let other = try await registry.lease(key(), to: one) { self.makeRoute(StubTransport(), signIns) }
        #expect(other.route.isConnected)

        stuck.cancel()
        await #expect(throws: (any Error).self) { _ = try await stuck.value }
        let next = try await registry.lease(stuckKey, to: one) { self.makeRoute(StubTransport(), signIns) }
        #expect(next.route.isConnected)
        await other.release()
        await next.release()
    }

    /// Whoever gives up is free at once, the others go on waiting, and the
    /// sign-in ends with the last of them.
    @Test func aSharedSignInCanBeGivenUpByEachWhoWaits() async throws {
        let registry = SSHRouteRegistry()
        let signIns = SignIns(.success(StubTransport()))
        let (started, continuation) = AsyncStream<Void>.makeStream()
        let ended = NIOLockedValueBox(false)
        let stuckKey = key(host: "stuck.example")
        let first = Task {
            try await registry.lease(stuckKey, to: self.one) {
                continuation.finish()
                defer { ended.withLockedValue { $0 = true } }
                try await Task.sleep(for: .seconds(3600))
                return self.makeRoute(StubTransport(), signIns)
            }
        }
        for await _ in started {}
        let others = [one, two].map { target in
            Task { try await registry.lease(stuckKey, to: target) { throw refused } }
        }
        try await until { registry.waiting(for: stuckKey) == 3 }
        for waiter in [first, others[0]] {
            waiter.cancel()
            await #expect(throws: CancellationError.self) { _ = try await waiter.value }
            #expect(!ended.withLockedValue { $0 })
        }
        others[1].cancel()
        await #expect(throws: CancellationError.self) { _ = try await others[1].value }
        #expect(ended.withLockedValue { $0 })
        #expect(registry.waiting(for: stuckKey) == 0)
    }

    @Test func aServerTakenOffTheListIsSignedInToAnew() async throws {
        let registry = SSHRouteRegistry()
        let signIns = SignIns(.success(StubTransport()))
        let pin = NIOLockedValueBox<String?>("SHA256:one")
        let pins: @Sendable () -> [String?] = { [pin.withLockedValue { $0 }] }
        let first = try await registry.lease(key(), to: one) { self.makeRoute(StubTransport(), pins: pins, signIns) }
        pin.withLockedValue { $0 = nil }
        let second = try await registry.lease(key(), to: two) { self.makeRoute(StubTransport(), pins: pins, signIns) }
        #expect(second.route !== first.route)
        #expect(first.route.isConnected)
        await first.release()
        await second.release()
    }

    /// The pin can go while the first tunnel is still signing in.
    @Test func aRouteWithoutAPinIsNotJoined() async throws {
        let registry = SSHRouteRegistry()
        let signIns = SignIns(.success(StubTransport()))
        let pins: @Sendable () -> [String?] = { [nil] }
        let first = try await registry.lease(key(), to: one) { self.makeRoute(StubTransport(), pins: pins, signIns) }
        let second = try await registry.lease(key(), to: two) { self.makeRoute(StubTransport(), pins: pins, signIns) }
        #expect(second.route !== first.route)
        await first.release()
        await second.release()
    }

    /// A revoked algorithm is asked about again, so whoever connects next
    /// signs in anew. Allowing more of them changes nothing for the others.
    @Test func aRouteWithARevokedAlgorithmIsNotJoined() async throws {
        let registry = SSHRouteRegistry()
        let signIns = SignIns(.success(StubTransport()))
        let allowed = NIOLockedValueBox([["ssh-rsa"], []])
        let read: @Sendable () -> [[String]] = { allowed.withLockedValue { $0 } }
        let first = try await registry.lease(key(), to: one) {
            self.makeRoute(StubTransport(outdatedAlgorithms: [["ssh-rsa"], []]), allowed: read, signIns)
        }
        allowed.withLockedValue { $0 = [["ssh-rsa", "aes128-cbc"], ["ssh-rsa"]] }
        let second = try await registry.lease(key(), to: two) { throw refused }
        #expect(second.route === first.route)

        allowed.withLockedValue { $0 = [["aes128-cbc"], ["ssh-rsa"]] }
        let third = try await registry.lease(key(), to: two) { self.makeRoute(StubTransport(), allowed: read, signIns) }
        #expect(third.route !== first.route)
        #expect(first.route.isConnected)
        // One that uses none does not depend on what is allowed.
        allowed.withLockedValue { $0 = [[], []] }
        let fourth = try await registry.lease(key(), to: one) { throw refused }
        #expect(fourth.route === third.route)
        for lease in [first, second, third, fourth] { await lease.release() }
    }

    @Test func aFailedOpenIsNotKept() async throws {
        let registry = SSHRouteRegistry()
        let signIns = SignIns(.success(StubTransport()))
        await #expect(throws: DriverError.self) { _ = try await registry.lease(self.key(), to: self.one) { throw refused } }
        let next = try await registry.lease(key(), to: one) { self.makeRoute(StubTransport(), signIns) }
        #expect(next.route.isConnected)
        await next.release()
    }

    /// A second database asked for while the shared connection is down gets
    /// it back, or hears why not.
    @Test func joiningADroppedRouteTriesItAtOnce() async throws {
        let registry = SSHRouteRegistry()
        let transport = StubTransport()
        let signIns = SignIns(.failure(refused), .success(StubTransport()))
        let first = try await registry.lease(key(), to: one) { self.makeRoute(transport, signIns) }
        transport.drop()
        await #expect(throws: DriverError.self) {
            _ = try await registry.lease(self.key(), to: self.two) { throw CancellationError() }
        }
        let second = try await registry.lease(key(), to: two) { throw CancellationError() }
        #expect(second.route === first.route)
        #expect(first.route.isConnected)
        await first.release()
        await second.release()
    }

    /// The connection that the second database brings back can be one to the
    /// first database only. The second one then signs in by itself.
    @Test func joiningARouteThatComesBackToAnotherTargetSignsInAnew() async throws {
        let registry = SSHRouteRegistry()
        let transport = StubTransport()
        let signIns = SignIns(.success(StubTransport(onlyTarget: one)))
        let first = try await registry.lease(key(), to: one) { self.makeRoute(transport, signIns) }
        transport.drop()
        let toTwo = StubTransport(onlyTarget: two)
        let second = try await registry.lease(key(), to: two) { self.makeRoute(toTwo, signIns) }
        #expect(first.route.isConnected)
        #expect(second.route !== first.route)
        #expect(second.route.transport === toTwo)
        await first.release()
        await second.release()
    }

    /// A coding agent connects without a window, where nobody has asked for
    /// another try.
    @Test(arguments: [true, false])
    func workWithoutAWindowDoesNotRestartWhatHasStopped(byPerson: Bool) async throws {
        let registry = SSHRouteRegistry()
        let transport = StubTransport()
        let signIns = byPerson
            ? SignIns(.success(StubTransport())) : SignIns(.failure(refused), .success(StubTransport()))
        let first = try await registry.lease(key(), to: one) { self.makeRoute(transport, signIns) }
        transport.drop()
        let stopped: SSHTunnelStatus.Phase = byPerson ? .stopped(.byPerson) : .stopped(.refused)
        if byPerson { first.route.stop() } else { first.route.tryNow() }
        let reached = await status(of: first.route) { $0 == stopped }
        #expect(reached != nil)
        let tries = signIns.count
        await #expect(throws: (any Error).self) {
            _ = try await registry.lease(self.key(), to: self.two, isAttended: false) { throw CancellationError() }
        }
        #expect(signIns.count == tries)
        #expect(first.route.status.phase == stopped)
        // Somebody in a window who connects has asked.
        let second = try await registry.lease(key(), to: two) { throw CancellationError() }
        #expect(first.route.isConnected)
        await first.release()
        await second.release()
    }

    /// A coding agent that needs a connection between two tries does not make
    /// the person's SSH agent ask, and pins no key.
    @Test func workWithoutAWindowTriesAsNobodyDoes() async throws {
        let registry = SSHRouteRegistry()
        let transport = StubTransport()
        let signIns = SignIns(.success(StubTransport()))
        let first = try await registry.lease(key(), to: one) { self.makeRoute(transport, signIns) }
        transport.drop()
        #expect(isWaiting(first.route.status.phase))
        let second = try await registry.lease(key(), to: two, isAttended: false) { throw CancellationError() }
        #expect(signIns.requests.map(\.isAutomatic) == [true])
        #expect(signIns.acceptedNewKeys == [false])
        await first.release()
        await second.release()
    }

    /// Who connects in a window can answer what the other could not.
    @Test func thePersonDoesNotShareTheFailureOfWorkWithoutAWindow() async throws {
        let registry = SSHRouteRegistry()
        let gate = Gate()
        let transport = StubTransport()
        let signIns = SignIns(.success(StubTransport()))
        let unattended = Task {
            try await registry.lease(self.key(), to: self.one, isAttended: false) {
                await gate.wait()
                throw refused
            }
        }
        try await until { registry.waiting(for: self.key()) == 1 }
        let person = Task {
            try await registry.lease(self.key(), to: self.two) { self.makeRoute(transport, signIns) }
        }
        try await until { registry.waiting(for: self.key()) == 2 }
        gate.open()
        await #expect(throws: DriverError.self) { _ = try await unattended.value }
        let lease = try await person.value
        #expect(lease.route.isConnected)
        await lease.release()
    }
}
