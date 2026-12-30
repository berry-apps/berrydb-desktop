import BerryCore
import BerryDriverKit
import BerryTunnel
import Foundation
import Observation

/// Follows the SSH tunnel of the open connection. While it is down the
/// session refuses work, and once it is back the session gets a new
/// connection, so tabs and unsaved edits stay as they are.
@MainActor
@Observable
final class TunnelWatch {
    enum State: Equatable {
        case connected
        /// The tunnel is down, and this is how signing in again goes.
        case down(SSHTunnelStatus)
        /// The tunnel is back and the database is being connected to.
        case reopening
        /// The tunnel is back and the database could not be connected to.
        case failed(String)
    }

    private(set) var state = State.connected
    /// What the session lost. It stays on screen, through further losses too,
    /// until it is dismissed.
    private(set) var loss = SessionLoss()

    let tunnel: SSHTunnel
    @ObservationIgnored private let suspend: @MainActor () -> SessionLoss
    @ObservationIgnored private let reopen: @MainActor () async throws -> Void
    @ObservationIgnored private let forget: @MainActor () -> Void
    @ObservationIgnored private let ask: @MainActor (any Error) -> Bool
    @ObservationIgnored private let answers: @MainActor () -> SSHTypedSecrets
    /// The person asked for the try that goes on, so they are there for its
    /// questions. Nothing asks for a try that began by itself.
    @ObservationIgnored private var asksNext = false
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var reopening: Task<Void, Never>?

    /// - Parameters:
    ///   - suspend: called when the tunnel drops; returns what went with it.
    ///   - reopen: gives the session a connection through the tunnel.
    ///   - forget: called when a try the person asked for ends without a
    ///     question, so that what they typed for it is not kept.
    ///   - ask: asks the person about the error that stopped the tries, and
    ///     returns false for one that leaves nothing to ask.
    ///   - answers: what the person gives to the try they ask for now.
    init(
        _ tunnel: SSHTunnel, suspend: @escaping @MainActor () -> SessionLoss,
        reopen: @escaping @MainActor () async throws -> Void, forget: @escaping @MainActor () -> Void = {},
        ask: @escaping @MainActor (any Error) -> Bool,
        answers: @escaping @MainActor () -> SSHTypedSecrets = { SSHTypedSecrets() }
    ) {
        self.tunnel = tunnel
        self.forget = forget
        self.suspend = suspend
        self.reopen = reopen
        self.ask = ask
        self.answers = answers
        let statuses = tunnel.statuses()
        following = Task { [weak self] in
            for await status in statuses {
                guard !Task.isCancelled else { return }
                await self?.follow(status)
            }
        }
    }

    /// The session is being closed or replaced.
    func end() {
        following?.cancel()
        reopening?.cancel()
    }

    private func follow(_ status: SSHTunnelStatus) async {
        if status.isConnected {
            guard state != .connected else { return }
            await reopenSession(asks: asksNext)
        } else {
            let isNew = switch state {
            case .connected, .reopening, .failed: true
            case .down: false
            }
            // A reopening through the connection that has just dropped.
            reopening?.cancel()
            if isNew { loss = suspend().adding(loss) }
            state = .down(status)
            switch status.phase {
            case .connected, .connecting:
                break
            case .stopped(.refused):
                if asksNext, let error = tunnel.lastError { asksNext = ask(error) }
            case .waiting, .noNetwork, .stopped:
                if asksNext { forget() }
                asksNext = false
            }
        }
    }

    /// `asks` as for `asksNext`: a new question about the server of the
    /// database is asked then, and is said in words otherwise.
    private func reopenSession(asks: Bool) async {
        guard state != .reopening else { return }
        asksNext = false
        state = .reopening
        do {
            try await reopen()
            guard !Task.isCancelled else { return }
            state = .connected
        } catch {
            guard !Task.isCancelled else { return }
            let question = error as? ServerQuestion
            state = .failed(question?.refusal ?? error.localizedDescription)
            if asks, let question { _ = ask(question) }
        }
    }

    // MARK: What the person can do

    /// What **Reconnect** asks about before anything else happens.
    var question: SSHHostKeyQuestion? {
        guard case .down(let status) = state, status.phase == .stopped(.refused), let error = tunnel.lastError else {
            return nil
        }
        return SSHHostKeyQuestion(error: error)
    }

    func tryNow() {
        guard !tunnel.isConnected else {
            guard case .failed = state else { return }
            reopening = Task { [weak self] in await self?.reopenSession(asks: true) }
            return
        }
        if case .down(let status) = state, status.phase == .stopped(.refused), let error = tunnel.lastError, ask(error) { return }
        answered()
    }

    /// Goes on after the person answered what `ask` asked.
    func answered() {
        asksNext = true
        tunnel.tryNow(with: answers())
    }

    func stop() { tunnel.stopTrying() }

    func dismissLoss() { loss = SessionLoss() }
}

extension WorkspaceViewModel {
    /// Watches the tunnel of the SQL session that has just opened.
    func watchTunnel(of session: Session) {
        watchTunnel(session.tunnel, suspend: { session.suspend() }) { [weak self, connectionManager] in
            try await connectionManager.reopen(session)
            guard let self else { return }
            // These went with the tunnel too, and open again when needed.
            for pool in [metadataConnections, monitorConnections, accountConnections, diagramConnections, routineConnections] {
                await pool.abandon(sessionID: session.id)
            }
            // The server has just taken the same sign-in.
            await routineConnections.mayOpenAgain(sessionID: session.id)
            await readOnlyConnections.abandon(sessionID: session.id)
            await planRouter.abandon(sessionID: session.id)
            await objectConnections.abandon(sessionID: session.id)
        }
    }

    /// Watches a tunnel, if there is one. `suspend` and `reopen` are as for
    /// `TunnelWatch`.
    func watchTunnel(
        _ tunnel: SSHTunnel?, suspend: @escaping @MainActor () -> SessionLoss,
        reopen: @escaping @MainActor () async throws -> Void
    ) {
        tunnelWatch?.end()
        forgetTypedSSHSecrets()
        let signedIn: @MainActor () async throws -> Void = { [weak self] in
            self?.forgetTypedSSHSecrets()
            try await reopen()
        }
        tunnelWatch = tunnel.map { tunnel in
            TunnelWatch(
                tunnel, suspend: suspend, reopen: signedIn, forget: { [weak self] in self?.forgetTypedSSHSecrets() },
                ask: { [weak self] in self?.askAboutReconnecting($0) ?? false },
                answers: { [weak self] in self?.sshAnswers() ?? SSHTypedSecrets() })
        }
    }
}
