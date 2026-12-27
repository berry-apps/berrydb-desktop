import BerryDriverKit
import Crypto
import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// The time a route goes by, which a test moves by hand.
struct SSHRouteClock: Sendable {
    typealias Instant = ContinuousClock.Instant
    var now: @Sendable () -> Instant = { .now }
    var sleep: @Sendable (Instant) async throws -> Void = { try await Task.sleep(until: $0, clock: .continuous) }
}

/// What one sign-in of a route may do, and with what.
struct SSHSignInRequest: Sendable {
    /// Without it, a server without a pin ends the try with
    /// `DriverError.sshHostKeyUnknown`, whatever the connection's setting and
    /// the person's own `known_hosts` say.
    var acceptsNewKeys = true
    /// Nobody asked for the try, so it ends where it would need somebody.
    var isAutomatic = false
    /// What the person typed for it.
    var typed = SSHTypedSecrets()
    /// The target to connect for, nil for the one the route was opened for,
    /// whose tunnel can have closed since.
    var target: SSHForwardTarget?

    /// The same, with `questions` told of each question the person is asked.
    /// A message alone is none: a saved key can still be all that is needed,
    /// and then the connection comes back by itself.
    func noting(_ questions: SSHQuestionsAsked) -> SSHSignInRequest {
        guard let ask = typed.ask else { return self }
        var request = self
        request.typed.ask = { question in
            if question.kind != .message {
                questions.note(question.server, isRemembered: question.kind == .questions)
            }
            return try await ask(question)
        }
        return request
    }
}

/// One signed-in way to an SSH host, through its jump hosts, that several
/// tunnels can use at once. When the connection drops it signs in again as
/// `SSHReconnectMachine` says, and the tunnels go on with the new connection.
final class SSHSharedRoute: Sendable {
    /// Signs in once. The secrets are loaded for each try: an engine wipes
    /// the key it was given once it has signed in.
    typealias Connect = @Sendable (SSHSignInRequest) async throws -> any SSHTransport

    private struct State {
        var machine: SSHReconnectMachine
        var transport: any SSHTransport
        /// The fingerprints pinned for the servers when `transport` signed
        /// in, in the order of the route.
        var pins: [String?]
        /// Counts the tries, so that one that was given up changes nothing.
        var tries = 0
        var attempt: Task<Void, Never>?
        var timer: Task<Void, Never>?
        var lastError: (any Error)?
        var observers: [UUID: (target: SSHForwardTarget?, updates: AsyncStream<SSHTunnelStatus>.Continuation)] = [:]
        var isClosed = false
        /// How many tunnels the registry gave the route to, by target. Empty
        /// for a tunnel with a route of its own.
        var users: [SSHForwardTarget: Int] = [:]

        /// The status as a tunnel to `target` has it. The connection can come
        /// back over the system ssh, which reaches one target, where the
        /// server has changed its algorithms or the key file holds another
        /// kind of key.
        func status(for target: SSHForwardTarget?) -> SSHTunnelStatus {
            let status = machine.status
            guard status.isConnected, let target, let only = transport.onlyTarget, only != target else { return status }
            let problem = SSHTunnelProblem.failed(SSHSharedRoute.servesAnother.localizedDescription)
            return SSHTunnelStatus(phase: .stopped(.refused), problem: problem)
        }
    }

    private let id = UUID()
    private let state: NIOLockedValueBox<State>
    private let connect: Connect
    private let readPins: @Sendable () -> [String?]
    private let readAllowed: @Sendable () -> [[String]]
    private let questions: SSHQuestionsAsked
    private let network: SSHNetwork
    private let clock: SSHRouteClock

    /// `transport` has signed in through `connect`. `allowed` reads the
    /// outdated algorithms that are allowed for each server of the route now.
    /// Without it, no other tunnel joins a connection that uses one.
    init(
        transport: any SSHTransport, pins: @escaping @Sendable () -> [String?],
        allowed: @escaping @Sendable () -> [[String]] = { [] }, questions: SSHQuestionsAsked = SSHQuestionsAsked(),
        network: SSHNetwork = .current, clock: SSHRouteClock = SSHRouteClock(), connect: @escaping Connect
    ) {
        self.connect = connect
        self.questions = questions
        self.network = network
        self.clock = clock
        readPins = pins
        readAllowed = allowed
        let machine = SSHReconnectMachine(connectedAt: clock.now(), hasNetwork: network.hasNetwork)
        state = NIOLockedValueBox(State(machine: machine, transport: transport, pins: pins()))
        network.observe(id) { [weak self] event in
            switch event {
            case .network(let isThere): self?.handle(.network(isThere))
            case .woke: self?.handle(.woke)
            }
        }
        watch(transport)
        questions.observe(id) { [weak self] _ in self?.repeatStatus() }
    }

    /// For whoever waits for the connection and cannot wait for a person.
    private func repeatStatus() {
        state.withLockedValue { state in
            for observer in state.observers.values { observer.updates.yield(state.status(for: observer.target)) }
        }
    }

    // MARK: Using it

    var transport: any SSHTransport { state.withLockedValue { $0.transport } }
    var algorithms: [SSHServerAlgorithms] { liveTransport?.algorithms ?? [] }
    var certificates: [SSHCertificateInUse] { liveTransport?.certificates ?? [] }
    var lastError: (any Error)? { state.withLockedValue { $0.lastError } }
    var status: SSHTunnelStatus { state.withLockedValue { $0.machine.status } }

    func status(for target: SSHForwardTarget) -> SSHTunnelStatus {
        state.withLockedValue { $0.status(for: target) }
    }

    /// Why a tunnel to `target` is down.
    func lastError(for target: SSHForwardTarget) -> (any Error)? {
        if status.isConnected, !reaches(target) { return Self.servesAnother }
        return lastError
    }

    private var liveTransport: (any SSHTransport)? {
        let transport = state.withLockedValue { state in
            state.machine.status.isConnected && !state.isClosed ? state.transport : nil
        }
        return transport?.isConnected == true ? transport : nil
    }

    var isConnected: Bool { liveTransport != nil }

    func openChannel(
        to target: SSHForwardTarget, initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
    ) async throws {
        guard let transport = liveTransport, !isLeft(target) else { throw SSHTunnel.SSHConnectionEnded() }
        do {
            try await transport.openChannel(to: target, initializer: initializer)
        } catch {
            if isLeft(target) { await closeUnusedWays() }
            throw error
        }
        // The last tunnel can have closed meanwhile.
        if isLeft(target) { await closeUnusedWays() }
    }

    // MARK: Its targets

    /// Counts a tunnel to `target`, until `leave`.
    func enter(_ target: SSHForwardTarget) {
        state.withLockedValue { $0.users[target, default: 0] += 1 }
    }

    /// Opens the way to `target`, which a tunnel has entered for.
    func prepare(for target: SSHForwardTarget) async throws {
        try await transport.prepare(for: target)
        await closeUnusedWays()
    }

    /// With the last tunnel to a target, the way there closes too: an open one
    /// is there for other programs of this user as well.
    func leave(_ target: SSHForwardTarget) async {
        state.withLockedValue { state in
            let left = (state.users[target] ?? 1) - 1
            state.users[target] = left > 0 ? left : nil
        }
        await closeUnusedWays()
    }

    /// Whether the last tunnel to `target` has closed. Without any tunnel the
    /// whole route closes, so then it is false.
    private func isLeft(_ target: SSHForwardTarget) -> Bool {
        state.withLockedValue { !$0.users.isEmpty && $0.users[target] == nil }
    }

    private func closeUnusedWays() async {
        await transport.closeWays { !self.isLeft($0) }
    }

    /// Whether another tunnel to `target` can go through this connection.
    func reaches(_ target: SSHForwardTarget) -> Bool {
        let only = transport.onlyTarget
        return only == nil || only == target
    }

    /// Whether another tunnel may use this connection without a question:
    /// every server still has the host key pinned that it signed in with, and
    /// every outdated algorithm in use is still allowed. A server taken off
    /// the list and an algorithm revoked are asked about again, so the open
    /// connection must not stand in for the answer.
    var isStillTrusted: Bool {
        guard hasSamePins else { return false }
        let used = transport.outdatedAlgorithms
        if used.allSatisfy(\.isEmpty) { return true }
        let allowed = readAllowed()
        guard allowed.count == used.count else { return false }
        return zip(used, allowed).allSatisfy { Set($0).isSubset(of: $1) }
    }

    /// A server without a pin counts as another one: it was taken off the
    /// list while the route signed in.
    private var hasSamePins: Bool {
        let pins = state.withLockedValue { $0.pins }
        return !pins.contains(nil) && pins == readPins()
    }

    /// Whether another key than the one the route signed in with is pinned
    /// for one of its servers, or the SSH config file now leads through more
    /// or fewer of them. Two servers with the same host key, such as copies of
    /// one image, count as one: a file that names the other is followed.
    private var hasReplacedPin: Bool {
        let before = state.withLockedValue { $0.pins }
        let now = readPins()
        guard before.count == now.count else { return true }
        return zip(before, now).contains { old, new in new != nil && new != old }
    }

    private static let pinReplaced = DriverError.connectionFailed(
        "SSH: the servers on the way, or the host key accepted for one of them, changed meanwhile")

    private static let servesAnother = DriverError.connectionFailed(
        "SSH: the connection to the server is back through the ssh of this Mac, which reaches one database for each "
            + "sign-in, and it serves another one. Close this connection and open it again")

    private static let stoppedByPerson = DriverError.connectionFailed(
        "SSH: the connection ended, and signing in again was stopped in a window")

    /// The status now and after each change, until the route closes, as a
    /// tunnel to `target` has it.
    func statuses(for target: SSHForwardTarget? = nil) -> AsyncStream<SSHTunnelStatus> {
        let (stream, continuation) = AsyncStream<SSHTunnelStatus>.makeStream()
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLockedValue { $0.observers.removeValue(forKey: id) }
        }
        let isClosed = state.withLockedValue { state in
            continuation.yield(state.status(for: target))
            if !state.isClosed { state.observers[id] = (target, continuation) }
            return state.isClosed
        }
        if isClosed { continuation.finish() }
        return stream
    }

    func tryNow(with secrets: SSHTypedSecrets = SSHTypedSecrets()) {
        handle(.tryNow, typed: secrets)
    }

    func stop() { handle(.stop) }

    /// Returns once the route is up, trying at once if it is not. Throws what
    /// that try ended in. Work without a window does not start again what a
    /// person stopped, nor send a password again that was refused. A try it
    /// starts asks for nothing, as one after a drop, and it does not wait for
    /// a person who is being asked.
    func waitUntilConnected(isAttended: Bool = true, with secrets: SSHTypedSecrets = SSHTypedSecrets()) async throws {
        if isConnected { return }
        if isAttended { tryNow(with: secrets) } else { handle(.wanted) }
        for await status in statuses() {
            switch status.phase {
            case .connected: return
            case .connecting:
                if secrets.ask == nil, let server = questions.server {
                    throw SSHQuestionError(.nobodyThere, server: server)
                }
            case .stopped(.byPerson) where !isAttended: throw Self.stoppedByPerson
            case .waiting, .noNetwork, .stopped:
                throw state.withLockedValue { $0.lastError } ?? SSHTunnel.SSHConnectionEnded()
            }
        }
        try Task.checkCancellation()
        throw SSHTunnel.SSHConnectionEnded()
    }

    func close() async {
        network.removeObserver(id)
        questions.removeObserver(id)
        let (transport, observers) = state.withLockedValue { state in
            state.isClosed = true
            state.tries += 1
            state.attempt?.cancel()
            state.timer?.cancel()
            defer { state.observers = [:] }
            return (state.transport, Array(state.observers.values))
        }
        for observer in observers { observer.updates.finish() }
        await transport.close()
    }

    // MARK: Coming back

    /// Passes `event` to the machine and carries out what it asks for. False
    /// when it came from a try that was given up, or the route has closed.
    /// `typed` goes to the try that `event` starts, and is kept nowhere else.
    @discardableResult
    private func handle(
        _ event: SSHReconnectMachine.Event, from attempt: Int? = nil, typed: SSHTypedSecrets = SSHTypedSecrets(),
        _ change: (inout State) -> Void = { _ in }
    ) -> Bool {
        let (isCurrent, probed) = state.withLockedValue { state -> (Bool, (any SSHTransport)?) in
            guard !state.isClosed, attempt == nil || attempt == state.tries else { return (false, nil) }
            change(&state)
            let before = state.machine.status
            let effect = state.machine.handle(event, at: clock.now())
            let status = state.machine.status
            // Said again after a wake or a change of network, for whoever
            // could not reach the server behind a connection that stands.
            if status != before || (effect == .probe && status.isConnected) {
                // With the lock held, so that every reader gets them in order.
                for observer in state.observers.values { observer.updates.yield(state.status(for: observer.target)) }
            }
            state.timer?.cancel()
            state.timer = nil
            if case .waiting(let until) = status.phase {
                state.timer = Task { [weak self, clock] in
                    try? await clock.sleep(until)
                    guard !Task.isCancelled else { return }
                    self?.handle(.timer)
                }
            }
            switch effect {
            case .connect(let byPerson):
                state.tries += 1
                let number = state.tries
                state.attempt = Task { await self.signInAgain(number, byPerson: byPerson, typed: typed) }
            case .abandon:
                state.tries += 1
                state.attempt?.cancel()
            case .probe:
                return (true, state.transport)
            case nil:
                break
            }
            return (true, nil)
        }
        probed?.probe()
        return isCurrent
    }

    private func watch(_ transport: any SSHTransport) {
        transport.onDisconnect { [weak self, weak transport] in
            guard let self, let transport, self.transport === transport else { return }
            tunnelTrace("SSH connection ended: \(transport.endReason)")
            handle(.dropped(.ended(transport.endReason)))
        }
    }

    /// A try nobody asked for accepts only the host keys the route signed in
    /// with, whatever the store says by now. A server that was taken off the
    /// list meanwhile ends any try with the question about its key, also
    /// where the connection accepts new servers: whoever removed it wants to
    /// be asked.
    private func signInAgain(_ number: Int, byPerson: Bool, typed: SSHTypedSecrets) async {
        let users = state.withLockedValue { Array($0.users.keys) }
        let target = users.min { ($0.host, $0.port) < ($1.host, $1.port) }
        var request = SSHSignInRequest(
            acceptsNewKeys: false, isAutomatic: !byPerson, typed: typed, target: target)
        do {
            if !byPerson, hasReplacedPin { throw Self.pinReplaced }
            request.acceptsNewKeys = byPerson && hasSamePins
            let transport = try await connect(request)
            // Pinned again meanwhile, with another key.
            if !byPerson, hasReplacedPin {
                await transport.close()
                throw Self.pinReplaced
            }
            let pins = readPins()
            guard handle(.connected, from: number, {
                $0.transport = transport
                $0.pins = pins
                $0.lastError = nil
            }) else { return await transport.close() }
            watch(transport)
            await closeUnusedWays()
        } catch is CancellationError {
            // The person was asked something and gave up.
            handle(.stop, from: number)
        } catch {
            var reason = SSHUnreachable.reason(of: error)
            if !byPerson, let needed = reason as? SSHSecretNeeded { reason = needed.whileNobodyWasAsked }
            tunnelTrace("signing in again failed: \(reason)")
            handle(
                .failed(.failed(reason.localizedDescription), isTransient: error is SSHUnreachable), from: number
            ) { [reason] in $0.lastError = reason }
        }
    }
}

/// A failure that can pass by itself: the server could not be reached, or
/// left before it answered. Every other failure needs somebody to change
/// something first, so only an error known to be of this kind is one.
struct SSHUnreachable: Error {
    let error: any Error

    /// The error to show for `error`.
    static func reason(of error: any Error) -> any Error { (error as? SSHUnreachable)?.error ?? error }
}

/// The open routes, so that a second tunnel through the same servers needs no
/// sign-in of its own.
final class SSHRouteRegistry: Sendable {
    static let shared = SSHRouteRegistry()

    /// Everything a sign-in depends on, as a digest under a key of this
    /// process, so the passwords in it are not kept. A connection with
    /// another password therefore signs in itself and is refused itself.
    struct Key: Hashable, Sendable {
        private static let processKey = SymmetricKey(size: .bits256)
        private let digest: Data
        /// Set for a route that reaches one target only.
        fileprivate var onlyTarget: SSHForwardTarget?

        init(_ ssh: SSHConfig, knownHosts: KnownHostsStore) {
            var code = HMAC<SHA256>(key: Self.processKey)
            func add(_ field: String?) {
                // The length first, so that no two lists of fields read alike.
                code.update(data: Data("\(field?.utf8.count ?? -1):".utf8))
                code.update(data: Data((field ?? "").utf8))
            }
            add(knownHosts.path)
            add("\(ssh.acceptsNewHostKeys)")
            for hop in ssh.jumpHosts {
                for field in [hop.host, "\(hop.port)", hop.username] { add(field) }
                for field in [hop.password, hop.privateKeyPath, hop.keyPassphrase] { add(field) }
                for field in [hop.agentKey, hop.agentSocket] { add(field) }
                for field in ["\(hop.certificatePaths.count)"] + hop.certificatePaths { add(field) }
            }
            for field in [ssh.host, "\(ssh.port)", ssh.username] { add(field) }
            for field in [ssh.password, ssh.privateKeyPath, ssh.keyPassphrase] { add(field) }
            // A linked route follows its name when it signs in again, so it is
            // shared only by connections linked to the same name.
            for field in [ssh.configHost, ssh.agentKey, ssh.agentSocket] { add(field) }
            for field in ssh.certificatePaths { add(field) }
            digest = Data(code.finalize())
        }
    }

    private final class Entry: Sendable {
        let opening: Task<SSHSharedRoute, any Error>
        /// Whether whoever opens it can be asked something.
        let isAttended: Bool
        /// Whether a server can ask them something too, and what it asked.
        let canAsk: Bool
        let questions: SSHQuestionsAsked
        /// Changed with the registry's lock held.
        let users = NIOLockedValueBox(1)
        init(
            _ opening: Task<SSHSharedRoute, any Error>, isAttended: Bool, canAsk: Bool, questions: SSHQuestionsAsked
        ) {
            self.opening = opening
            self.isAttended = isAttended
            self.canAsk = canAsk
            self.questions = questions
        }
    }

    private let entries = NIOLockedValueBox<[Key: Entry]>([:])

    /// A tunnel's share of a route.
    struct Lease: Sendable {
        let route: SSHSharedRoute
        /// Closes the route when no other tunnel uses it. Called once.
        let release: @Sendable () async -> Void
    }

    /// The route for `key` to `target`, signed in to through `open` unless
    /// one is up or on its way. The lock is never held over a sign-in, so a
    /// server that does not answer keeps nobody else waiting. `isAttended` is
    /// as for `SSHSharedRoute.waitUntilConnected`. `questions` hears of what
    /// a server asks while `open` runs.
    func lease(
        _ key: Key, to target: SSHForwardTarget, isAttended: Bool = true, typed: SSHTypedSecrets = SSHTypedSecrets(),
        questions: SSHQuestionsAsked = SSHQuestionsAsked(), open: @escaping @Sendable () async throws -> SSHSharedRoute
    ) async throws -> Lease {
        let canAsk = typed.ask != nil
        var key = key
        while true {
            let (entry, isOwn) = join(key) {
                Entry(Task { try await open() }, isAttended: isAttended, canAsk: canAsk, questions: questions)
            }
            let joined = key
            let route: SSHSharedRoute
            do {
                route = try await Self.result(of: entry, waitsForPerson: canAsk || isOwn)
            } catch {
                let isUnanswered = (error as? SSHQuestionError)?.reason == .nobodyThere
                // One that was only given up here serves the others.
                await leave(entry, key: key, isUsable: Task.isCancelled || (isUnanswered && entry.canAsk))
                // Its person gave up, or nobody was there to be asked.
                if !isOwn, !Task.isCancelled, error is CancellationError || (isUnanswered && canAsk) { continue }
                // One for work without a window fails where it would need
                // somebody, who is here now. A missing or refused secret is
                // asked for before another try.
                if isAttended, !entry.isAttended, !Task.isCancelled, !(error is SSHSecretNeeded) { continue }
                throw error
            }
            route.enter(target)
            do {
                try Task.checkCancellation()
                if !isOwn {
                    guard route.reaches(target) else {
                        await route.leave(target)
                        await leave(entry, key: key)
                        key.onlyTarget = target
                        continue
                    }
                    guard route.isStillTrusted else {
                        await route.leave(target)
                        await leave(entry, key: key, isUsable: false)
                        continue
                    }
                    try await route.waitUntilConnected(isAttended: isAttended, with: typed)
                    // It can have come back as one to a single target.
                    guard route.reaches(target) else {
                        await route.leave(target)
                        await leave(entry, key: key)
                        continue
                    }
                }
                do {
                    try await route.prepare(for: target)
                } catch where key.onlyTarget == nil && !Task.isCancelled {
                    tunnelTrace("signing in once more: \(error)")
                    await route.leave(target)
                    await leave(entry, key: key)
                    key.onlyTarget = target
                    continue
                }
            } catch {
                await route.leave(target)
                await leave(entry, key: key)
                throw error
            }
            return Lease(route: route) {
                await route.leave(target)
                await self.leave(entry, key: joined)
            }
        }
    }

    /// How many tunnels use the route for `key` or wait for it.
    func waiting(for key: Key) -> Int {
        entries.withLockedValue { $0[key]?.users.withLockedValue { $0 } ?? 0 }
    }

    private func join(
        _ key: Key, orOpen makeEntry: () -> Entry
    ) -> (entry: Entry, isOwn: Bool) {
        entries.withLockedValue { entries in
            if let entry = entries[key] {
                entry.users.withLockedValue { $0 += 1 }
                return (entry, false)
            }
            let entry = makeEntry()
            entries[key] = entry
            return (entry, true)
        }
    }

    /// What the opening of `entry` ends in, or a `CancellationError` as soon
    /// as the caller is cancelled: others can go on waiting for the same
    /// sign-in. Without `waitsForPerson` it ends once a server asks something.
    private static func result(of entry: Entry, waitsForPerson: Bool) async throws -> SSHSharedRoute {
        let (results, continuation) = AsyncStream<Result<SSHSharedRoute, any Error>>.makeStream()
        Task {
            continuation.yield(await entry.opening.result)
            continuation.finish()
        }
        let id = UUID()
        defer { entry.questions.removeObserver(id) }
        if !waitsForPerson {
            entry.questions.observe(id) { server in
                continuation.yield(.failure(SSHQuestionError(.nobodyThere, server: server)))
            }
        }
        for await result in results { return try result.get() }
        throw CancellationError()
    }

    /// `isUsable` is false for a route that nobody may join any more; those
    /// who use it keep it. A sign-in that nobody waits for any longer is
    /// given up.
    private func leave(_ entry: Entry, key: Key, isUsable: Bool = true) async {
        let isLast = entries.withLockedValue { entries in
            let left = entry.users.withLockedValue { users in
                users -= 1
                return users
            }
            if left == 0 || !isUsable, entries[key] === entry { entries[key] = nil }
            return left == 0
        }
        guard isLast else { return }
        entry.opening.cancel()
        if let route = try? await entry.opening.value { await route.close() }
    }
}
