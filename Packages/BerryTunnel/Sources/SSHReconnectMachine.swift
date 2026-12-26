import Foundation

/// How a tunnel is doing, for the person using it.
public struct SSHTunnelStatus: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case connected
        /// Signing in again.
        case connecting
        case waiting(until: ContinuousClock.Instant)
        /// Nothing is tried until the Mac has a network again.
        case noNetwork
        /// Nothing is tried until somebody asks for it, or as `Stop` says.
        case stopped(Stop)
    }

    public enum Stop: Sendable, Equatable {
        case byPerson
        /// A server that did not answer for `SSHReconnectMachine.patience`. A
        /// wake or another network starts the tries anew.
        case unanswered
        /// The cause does not go away by itself, such as a refused sign-in.
        case refused
    }

    public var phase: Phase
    /// What ended the connection or the last try, nil while connected.
    public var problem: SSHTunnelProblem?

    public init(phase: Phase, problem: SSHTunnelProblem? = nil) {
        self.phase = phase
        self.problem = problem
    }

    public var isConnected: Bool { phase == .connected }
}

public enum SSHTunnelProblem: Sendable, Equatable {
    case ended(SSHTunnelEnd)
    case failed(String)
}

/// Decides when a dropped SSH connection is signed in to again. It holds no
/// clock and starts nothing: the caller passes the time of each event and
/// carries out the effect.
///
/// Whoever sits between the Mac and the server can cut the connection as
/// often as they like, and each sign-in offers the credential to a server
/// that proved its key. So a connection that did not last starts no new
/// count of failures, and an event of the system shortens a wait without
/// taking anything off the count. Only after `patience` has run out does such
/// an event start a new count, so at most once in that time.
struct SSHReconnectMachine: Sendable {
    typealias Instant = ContinuousClock.Instant

    enum Event: Equatable {
        case dropped(SSHTunnelProblem)
        case connected
        /// `isTransient`: the same try can succeed later without anybody
        /// changing anything.
        case failed(SSHTunnelProblem, isTransient: Bool)
        case network(Bool)
        case woke
        case timer
        case tryNow
        /// Work that nobody watches needs the connection now.
        case wanted
        case stop
    }

    enum Effect: Equatable {
        /// `byPerson`: somebody asked for this try and can answer for a host
        /// key that was replaced in the store meanwhile.
        case connect(byPerson: Bool)
        /// Ask the server at once whether it is still there.
        case probe
        /// Drop the try that is under way.
        case abandon
    }

    static let longestWait = Duration.seconds(60)
    static let shortestWait = Duration.seconds(1)
    /// A connection up for this long starts the count of failures anew.
    static let steady = Duration.seconds(60)
    /// How long the tries go on without an answer while there is a network.
    static let patience = Duration.seconds(600)
    /// The most one try or one wait adds to `unanswered`: the Mac can sleep
    /// through either.
    private static let longestStep = Duration.seconds(60)

    private(set) var status = SSHTunnelStatus(phase: .connected)
    private var hasNetwork: Bool
    /// When the phase began.
    private var since: Instant
    private var lastTry: Instant?
    private var failures = 0
    private var unanswered = Duration.zero

    init(connectedAt now: Instant, hasNetwork: Bool = true) {
        since = now
        self.hasNetwork = hasNetwork
    }

    mutating func handle(_ event: Event, at now: Instant) -> Effect? {
        switch (event, status.phase) {
        case (.network(let isThere), let phase):
            hasNetwork = isThere
            switch phase {
            case .connected: return isThere ? .probe : nil
            case .waiting, .noNetwork: return isThere ? hurry(at: now) : pauseWithoutNetwork(at: now)
            case .stopped(.unanswered): return isThere ? startAnew(at: now) : nil
            case .connecting, .stopped: return nil
            }
        case (.woke, .connected):
            return hasNetwork ? .probe : nil
        case (.woke, .waiting), (.wanted, .waiting), (.wanted, .noNetwork), (.wanted, .stopped(.unanswered)):
            return hurry(at: now)
        case (.woke, .stopped(.unanswered)):
            return hasNetwork ? startAnew(at: now) : nil
        case (.dropped(let problem), .connected):
            if now - since >= Self.steady { failures = 0 }
            unanswered = .zero
            waitForNextTry(after: problem, at: now)
        case (.timer, .waiting(let until)) where now >= until:
            return connect(byPerson: false, at: now)
        case (.connected, .connecting):
            enter(SSHTunnelStatus(phase: .connected), at: now)
        case (.failed(let problem, let isTransient), .connecting):
            unanswered += min(now - since, Self.longestStep)
            guard isTransient else {
                enter(SSHTunnelStatus(phase: .stopped(.refused), problem: problem), at: now)
                return nil
            }
            guard unanswered < Self.patience else {
                enter(SSHTunnelStatus(phase: .stopped(.unanswered), problem: problem), at: now)
                return nil
            }
            waitForNextTry(after: problem, at: now)
        case (.tryNow, .waiting), (.tryNow, .noNetwork), (.tryNow, .stopped):
            failures = 0
            unanswered = .zero
            return connect(byPerson: true, at: now)
        case (.stop, .connecting):
            stopForPerson(at: now)
            return .abandon
        case (.stop, .waiting), (.stop, .noNetwork):
            stopForPerson(at: now)
        default:
            break
        }
        return nil
    }

    private mutating func enter(_ next: SSHTunnelStatus, at now: Instant) {
        status = next
        since = now
    }

    private mutating func stopForPerson(at now: Instant) {
        enter(SSHTunnelStatus(phase: .stopped(.byPerson), problem: status.problem), at: now)
    }

    private mutating func connect(byPerson: Bool, at now: Instant) -> Effect {
        if case .waiting(let until) = status.phase { unanswered += min(min(now, until) - since, Self.longestStep) }
        lastTry = now
        enter(SSHTunnelStatus(phase: .connecting, problem: status.problem), at: now)
        return .connect(byPerson: byPerson)
    }

    private mutating func waitForNextTry(after problem: SSHTunnelProblem, at now: Instant) {
        failures += 1
        guard hasNetwork else {
            enter(SSHTunnelStatus(phase: .noNetwork, problem: problem), at: now)
            return
        }
        // Six doublings pass the longest wait.
        let delay = min(Self.shortestWait * (1 << min(failures - 1, 6)), Self.longestWait)
        enter(SSHTunnelStatus(phase: .waiting(until: now + delay), problem: problem), at: now)
    }

    private mutating func pauseWithoutNetwork(at now: Instant) -> Effect? {
        guard status.phase != .noNetwork else { return nil }
        enter(SSHTunnelStatus(phase: .noNetwork, problem: status.problem), at: now)
        return nil
    }

    private mutating func startAnew(at now: Instant) -> Effect? {
        failures = 0
        unanswered = .zero
        return hurry(at: now)
    }

    /// Tries now, or as soon as the last try is `shortestWait` ago: a network
    /// that comes and goes must not turn into a burst of sign-ins.
    private mutating func hurry(at now: Instant) -> Effect? {
        guard let earliest = lastTry.map({ $0 + Self.shortestWait }), now < earliest else {
            return connect(byPerson: false, at: now)
        }
        if case .waiting(let until) = status.phase, until <= earliest { return nil }
        enter(SSHTunnelStatus(phase: .waiting(until: earliest), problem: status.problem), at: now)
        return nil
    }
}
