import BerryDriverKit
import Crypto
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH

/// Connects in this process through SwiftNIO SSH (apple/swift-nio-ssh).
///
/// It signs in with a key, a password, and what the person answers to the
/// server's questions (`SSHSignInOrder`). BerryDB makes the signature of an
/// RSA key, a key in an agent or one with a certificate
/// (`SSHServerSignIn.sign`). RSA signs with SHA-512 only: a server that takes
/// RSA with SHA-1 alone needs the system ssh.
///
/// SwiftNIO SSH 0.15.5 has no RSA for host keys, and offers only the
/// curve25519 and NIST ECDH key exchanges and AES-GCM
/// (`SSHKeyExchangeStateMachine.supportedServerHostKeyAlgorithms` and
/// `Constants.bundledTransportProtectionSchemes` at that release). A
/// server with which no algorithm is in common is handed to `fallback`.
struct NIOSSHEngine: SSHTransportEngine {
    /// How long the TCP connection to the server may take, as
    /// `ConnectTimeout` of the system engine's configuration.
    var connectTimeout: TimeAmount = .seconds(15)
    /// How long the server may take from the TCP connection to the end of
    /// user authentication: version exchange, key exchange, host key check
    /// and sign-in.
    var loginTimeout: TimeAmount = .seconds(30)
    /// The engine a hop that signs in with a key goes to when the server
    /// shares no key exchange, host key, cipher or MAC algorithm with this
    /// one, the case of servers with only an RSA host key; nil reports the
    /// failure instead.
    var fallback: (any SSHTransportEngine)? = nil
    /// The group the connection to the first server of a route runs on;
    /// each later connection runs over a channel of the one before it, on
    /// the same loop.
    var eventLoopGroup: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton

    /// Ends with a `CancellationError` as soon as the caller is cancelled,
    /// with no connection left open.
    func connect(
        through jumps: [SSHHop], to hop: SSHHop, forwardingTo target: SSHForwardTarget
    ) async throws -> any SSHTransport {
        let first = SSHFirstConnection()
        do {
            return try await withTaskCancellationHandler {
                try await connect(through: jumps, to: hop, forwardingTo: target, over: first)
            } onCancel: {
                first.close()
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private func connect(
        through jumps: [SSHHop], to hop: SSHHop, forwardingTo target: SSHForwardTarget, over first: SSHFirstConnection
    ) async throws -> any SSHTransport {
        let route = jumps + [hop]
        try SSHRoute.refuseZonesBehindJumps(route)
        var offers: [Offer] = []
        for (index, server) in route.enumerated() {
            do {
                offers.append(try Self.offer(for: server.credential))
            } catch {
                throw SSHRoute.naming(error, label: SSHRoute.label(index: index, count: route.count, hop: server))
            }
        }
        // Outermost first: each next connection runs over a channel of the
        // one before it.
        var channels: [Channel] = []
        let ends = SSHConnectionEndRecorder()
        let algorithms = route.map { _ in NIOLockedValueBox<SSHServerAlgorithms?>(nil) }
        for (index, server) in route.enumerated() {
            let label = SSHRoute.label(index: index, count: route.count, hop: server)
            let validator = PinnedHostKeyValidator(store: server.knownHosts, host: server.host, port: server.port)
            do {
                let channel: Channel
                if let previous = channels.last {
                    let previousLabel = SSHRoute.label(index: index - 1, count: route.count, hop: route[index - 1])
                    channel = try await signIn(
                        through: previous, previousLabel: previousLabel ?? "", hop: server, offer: offers[index],
                        validator: validator, algorithms: algorithms[index], state: first.state)
                } else {
                    channel = try await signIn(
                        hop: server, offer: offers[index], validator: validator, algorithms: algorithms[index],
                        over: first)
                }
                channels.append(channel)
                if let keepAlive = server.keepAlive {
                    try await Self.startKeepAlive(keepAlive, on: channel, ends: ends)
                }
            } catch {
                await Self.close(channels)
                if let mismatch = validator.mismatch {
                    throw DriverError.sshHostKeyChanged(
                        host: server.host, port: server.port, stored: mismatch.stored, presented: mismatch.presented)
                }
                if let key = validator.unknownKey {
                    throw DriverError.sshHostKeyUnknown(
                        host: server.host, port: server.port, keyType: key.typeName, fingerprint: key.fingerprint, listed: nil)
                }
                if validator.unreadableKey {
                    throw SSHRoute.naming(DriverError.connectionFailed(
                        "SSH: \(server.host):\(server.port) presented a host key that could not be read, so it "
                            + "was not trusted"), label: label)
                }
                if (error as? NIOSSHError)?.type == .keyExchangeNegotiationFailure {
                    let fallback = try fallbackEngine(route: route, failed: index)
                    tunnelTrace("no algorithm in common with \(server.host); connecting through the system ssh")
                    var marked = route
                    marked[index].sharesNoAlgorithm = true
                    return try await fallback.connect(
                        through: Array(marked.dropLast()), to: marked[marked.count - 1], forwardingTo: target)
                }
                throw SSHRoute.naming(Self.connectError(error, hop: server), label: label)
            }
        }
        let known = algorithms.compactMap { $0.withLockedValue { $0 } }
        let refusedKeys = first.state.withLockedValue { $0.refusedKeys }
        return NIOSSHTransport(
            channels: channels, ends: ends, algorithms: known.count == route.count ? known : [],
            certificates: SSHRoute.certificates(of: route.filter { !refusedKeys.contains($0.address) }))
    }

    /// `fallback`, when the whole route can go to it: the system ssh signs
    /// in with private keys only. Throws otherwise, naming the server at
    /// `failed`.
    private func fallbackEngine(route: [SSHHop], failed: Int) throws -> any SSHTransportEngine {
        let server = route[failed]
        let label = SSHRoute.label(index: failed, count: route.count, hop: server)
        let unsupported = "SSH: \(server.host) offers no key exchange, host key or cipher algorithm the "
            + "built-in SSH supports, such as a server with only an RSA host key."
        if route.count == 1, !server.credential.isKey {
            throw DriverError.connectionFailed(
                unsupported + " Sign in with a private key to connect through the system ssh instead.")
        }
        if let password = route.firstIndex(where: { !$0.credential.isKey }) {
            let passwordLabel = SSHRoute.label(index: password, count: route.count, hop: route[password]) ?? ""
            throw SSHRoute.naming(DriverError.connectionFailed(
                unsupported + " The system ssh signs in with private keys only, and \(passwordLabel) signs in "
                    + "with a password."), label: label)
        }
        guard let fallback else {
            throw SSHRoute.naming(DriverError.connectionFailed(
                unsupported + " The system ssh could connect, but this build does not include "
                    + "\(SystemSSHEngine.executableName)."), label: label)
        }
        return fallback
    }

    /// Starts asking the server of `channel` whether it is there after
    /// every `interval` in which nothing arrived from it, and closes the
    /// connection after `maxMissed` unanswered asks in a row, as
    /// `ServerAliveInterval` and `ServerAliveCountMax` do in ssh
    /// (`server_alive_check` in clientloop.c of OpenSSH 10.6p1). Each
    /// server of a route gets its own, as each ssh of `ssh -J` runs its own.
    /// A connection it ends is recorded in `ends` as
    /// `SSHTunnelEnd.keepAliveUnanswered`.
    static func startKeepAlive(
        _ keepAlive: SSHKeepAlive, on channel: Channel, ends: SSHConnectionEndRecorder
    ) async throws {
        try await channel.eventLoop.submit {
            let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
            let probe = KeepAliveHandler(keepAlive: keepAlive, ends: ends)
            try channel.pipeline.syncOperations.addHandler(probe, position: .before(ssh))
        }.get()
    }

    /// Closes the connections of a route by closing the first one, the TCP
    /// connection all the others run over. That ends every channel over it
    /// at once (`SSHChildChannel.parentChannelInactive` at 0.15.5), where
    /// closing a channel on its own waits for the server's CHANNEL_CLOSE
    /// (RFC 4254 section 5.3), which a jump host that stopped answering
    /// never sends.
    static func close(_ channels: [Channel]) async {
        guard let first = channels.first else { return }
        try? await first.close()
        for channel in channels.dropFirst() {
            try? await channel.closeFuture.get()
        }
    }

    /// What one sign-in offers first.
    typealias Offer = @Sendable (SSHServerSignIn) -> NIOSSHUserAuthenticationOffer.Offer

    /// The offer for `credential`, checked before anything connects.
    static func offer(for credential: SSHCredential) throws -> Offer {
        let offer: NIOSSHUserAuthenticationOffer.Offer
        switch credential {
        case .nothing:
            offer = .none
        case .password(let password):
            offer = .password(.init(password: password))
        case .privateKey(let key):
            if case .rsa = key.material {
                let identity = SSHIdentity(signer: .file(key))
                return { .signed(by: identity, in: $0) }
            }
            offer = .privateKey(.init(privateKey: try signingKey(key)))
        case .identity(let identity):
            return { .signed(by: identity, in: $0) }
        }
        return { _ in offer }
    }

    /// The key in SwiftNIO SSH's type. The components were validated when
    /// the key was decoded, so CryptoKit refusing them is a damaged key.
    static func signingKey(_ key: SSHPrivateKey) throws -> NIOSSHPrivateKey {
        do {
            switch key.material {
            case .ed25519(let seed, _):
                return NIOSSHPrivateKey(ed25519Key: try seed.withUnsafeBytes {
                    try Curve25519.Signing.PrivateKey(rawRepresentation: $0)
                })
            case .ecdsa(.p256, let scalar, _):
                return NIOSSHPrivateKey(p256Key: try scalar.withUnsafeBytes {
                    try P256.Signing.PrivateKey(rawRepresentation: $0)
                })
            case .ecdsa(.p384, let scalar, _):
                return NIOSSHPrivateKey(p384Key: try scalar.withUnsafeBytes {
                    try P384.Signing.PrivateKey(rawRepresentation: $0)
                })
            case .ecdsa(.p521, let scalar, _):
                return NIOSSHPrivateKey(p521Key: try scalar.withUnsafeBytes {
                    try P521.Signing.PrivateKey(rawRepresentation: $0)
                })
            case .rsa:
                // `offer(for:)` has BerryDB sign with it.
                throw DriverError.connectionFailed("SSH: SwiftNIO SSH has no type for an RSA key")
            }
        } catch let error as DriverError {
            throw error
        } catch {
            throw DriverError.connectionFailed("SSH: \(SSHKeyError.malformed.userMessage)")
        }
    }

    /// Opens the TCP connection and runs the SSH handshake up to a
    /// successful sign-in. On any failure the connection is closed before
    /// the error is thrown, so a server that stalls or refuses keeps no
    /// socket open.
    ///
    /// The bootstrap tries each address of the host name in turn (Happy
    /// Eyeballs, `HappyEyeballsConnector` in NIOPosix), runs the channel
    /// initializer once per attempt, and closes every attempt but the one
    /// that connects. Each attempt therefore has its own handlers and its
    /// own sign-in result, and only the result of the connected channel is
    /// awaited.
    private func signIn(
        hop: SSHHop, offer: @escaping Offer, validator: PinnedHostKeyValidator,
        algorithms: NIOLockedValueBox<SSHServerAlgorithms?>, over first: SSHFirstConnection
    ) async throws -> Channel {
        let loop = eventLoopGroup.next()
        let loginTimeout = loginTimeout
        let attempts = NIOLockedValueBox([SignInAttempt]())
        let channel = try await ClientBootstrap(group: loop)
            .connectTimeout(connectTimeout)
            .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try first.isMade(over: channel)
                    let signedIn = channel.eventLoop.makePromise(of: Void.self)
                    let signIn = SSHServerSignIn(hop, route: first.state)
                    let configuration = SSHClientConfiguration(
                        userAuthDelegate: NIOSSHSignInDelegate(hop, offer: offer(signIn), signIn: signIn),
                        serverAuthDelegate: validator)
                    let ssh = NIOSSHHandler(
                        role: .client(configuration), allocator: channel.allocator,
                        inboundChildChannelInitializer: Self.refuseChannelFromServer)
                    do {
                        try channel.pipeline.syncOperations.addHandlers([
                            SSHOfferReader(address: "\(hop.host):\(hop.port)", found: algorithms),
                            ssh,
                            SSHChannelOpenGate(createChannel: ssh.createChannel),
                            SignInHandler(signedIn: signedIn, timeout: loginTimeout, signIn: signIn),
                            CloseOnErrorHandler(),
                        ])
                    } catch {
                        signedIn.fail(error)
                        throw error
                    }
                    attempts.withLockedValue {
                        $0.append(SignInAttempt(channel: channel, signedIn: signedIn.futureResult))
                    }
                }
            }
            .connect(host: hop.host, port: hop.port).get()
        do {
            guard let attempt = attempts.withLockedValue({ $0.first { $0.channel === channel } }) else {
                throw SignInConnectionClosed()
            }
            try await attempt.signedIn.get()
            return channel
        } catch {
            try? await channel.close()
            throw error
        }
    }

    /// Opens a direct-tcpip channel of `parent` to `hop` and runs the SSH
    /// handshake to `hop` over it, up to a successful sign-in, as `ssh -J`
    /// runs the next server's session over `ssh -W` of the one before. The
    /// channel stands in for the TCP connection of `signIn(hop:…)`, so the
    /// same handlers run on it behind `SSHChannelDataCodec`. The server
    /// before connects to `hop` only when asked to open the channel, so the
    /// open has the connect timeout and the sign-in the login timeout.
    ///
    /// The open is not awaited on its own: a failed sign-in, the connect
    /// timeout included, ends the wait for it. Closing the channel cannot
    /// end that wait, since SwiftNIO SSH holds a close back until the
    /// server confirms the open (`SSHChildChannel.close0` buffers it while
    /// the channel awaits activation, at 0.15.5), and sshd confirms only
    /// once its own connect to `hop` completes or fails
    /// (`channel_post_connecting` in channels.c of OpenSSH 10.0p1), which
    /// for a host that drops packets is the kernel's TCP connect timeout.
    /// Reported as https://github.com/apple/swift-nio-ssh/issues/275. Await
    /// the open with the connect timeout and close the channel on timeout
    /// instead once a swift-nio-ssh release lets a close end a pending open.
    private func signIn(
        through parent: Channel, previousLabel: String, hop: SSHHop, offer: @escaping Offer,
        validator: PinnedHostKeyValidator, algorithms: NIOLockedValueBox<SSHServerAlgorithms?>,
        state: NIOLockedValueBox<SSHRouteSignIn>
    ) async throws -> Channel {
        let timeouts = (connect: connectTimeout, login: loginTimeout)
        let signedIn = NIOLockedValueBox<EventLoopFuture<Void>?>(nil)
        let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        let type = SSHChannelType.directTCPIP(.init(
            targetHost: hop.host, targetPort: hop.port, originatorAddress: originator))
        let channel: Channel
        do {
            channel = try await parent.eventLoop.flatSubmit { () -> EventLoopFuture<Channel> in
                let opened = parent.eventLoop.makePromise(of: Channel.self)
                do {
                    let gate = try parent.pipeline.syncOperations.handler(type: SSHChannelOpenGate.self)
                    // `SignInHandler` starts the connect timeout only as the
                    // channel is created, so the wait before that has it too.
                    gate.open(opened, type: type, waitLimit: timeouts.connect) { child, _ in
                        child.eventLoop.makeCompletedFuture {
                            let promise = child.eventLoop.makePromise(of: Void.self)
                            signedIn.withLockedValue { $0 = promise.futureResult }
                            // A promise completes once; the open's own
                            // later result is then ignored.
                            promise.futureResult.whenFailure { opened.fail($0) }
                            let signIn = SSHServerSignIn(hop, route: state)
                            let configuration = SSHClientConfiguration(
                                userAuthDelegate: NIOSSHSignInDelegate(hop, offer: offer(signIn), signIn: signIn),
                                serverAuthDelegate: validator)
                            let ssh = NIOSSHHandler(
                                role: .client(configuration), allocator: child.allocator,
                                inboundChildChannelInitializer: Self.refuseChannelFromServer)
                            do {
                                try child.pipeline.syncOperations.addHandlers([
                                    SSHChannelDataCodec(),
                                    SSHOfferReader(address: "\(hop.host):\(hop.port)", found: algorithms),
                                    ssh,
                                    SSHChannelOpenGate(createChannel: ssh.createChannel),
                                    SignInHandler(
                                        signedIn: promise, timeout: timeouts.login, connectTimeout: timeouts.connect,
                                        signIn: signIn),
                                    CloseOnErrorHandler(),
                                ])
                            } catch {
                                promise.fail(error)
                                throw error
                            }
                        }
                    }
                } catch {
                    opened.fail(error)
                }
                return opened.futureResult
            }.get()
        } catch let error as NIOSSHError where error.type == .channelSetupRejected {
            throw SSHUnreachable(error: DriverError.connectionFailed(
                "SSH: \(previousLabel) could not open a connection to it"))
        } catch {
            // A failed sign-in fails the open with its own error, and a
            // channel that ends before it opens fails the sign-in too; the
            // sign-in result says why.
            if let result = signedIn.withLockedValue({ $0 }) {
                try await result.get()
            }
            throw error
        }
        do {
            guard let result = signedIn.withLockedValue({ $0 }) else { throw SignInConnectionClosed() }
            try await result.get()
            return channel
        } catch {
            // Not awaited: the caller closes the connection this channel
            // runs over, which ends the channel without the server's reply.
            channel.close(promise: nil)
            throw error
        }
    }

    private struct SignInAttempt: Sendable {
        let channel: Channel
        let signedIn: EventLoopFuture<Void>
    }

    /// A tunnel opens channels only toward the server. Without an
    /// initializer SwiftNIO SSH confirms every channel the server opens
    /// (`SSHChildChannel` treats a nil initializer as success at 0.15.5)
    /// and keeps it open with nothing reading it; a failed initializer
    /// answers CHANNEL_OPEN_FAILURE instead, as OpenSSH's client does for
    /// channel types it did not request.
    private static func refuseChannelFromServer(_ channel: Channel, _: SSHChannelType) -> EventLoopFuture<Void> {
        channel.eventLoop.makeFailedFuture(ChannelFromServerRefused())
    }

    static func connectError(_ error: any Error, hop: SSHHop) -> any Error {
        switch error {
        case is DriverError, is SSHUnreachable, is SSHSecretNeeded, is SSHQuestionError, is CancellationError:
            return error
        case let refused as SSHSignInRefused:
            let message = "SSH: \(refused.message(username: hop.username))"
            let wasWrong = refused.method == .password
            guard wasWrong || hop.isUsualKey, refused.passwordWasOffered else {
                let error = DriverError.connectionFailed(message)
                guard !wasWrong, refused.methodWasOffered else { return error }
                let certificate = hop.credential.systemIdentity?.certificate
                return SystemSSHEngine.naming(certificate, username: hop.username, in: error)
            }
            return SSHSecretNeeded(
                kind: .password, wasWrong: wasWrong, server: hop.address, message: message,
                followsKey: !wasWrong || refused.keyWasRefusedToo)
        case let library as NIOSSHError where library.type == .passwordChangeRequired:
            return passwordExpired(hop)
        case is SignInTimedOut:
            return unreachable("\(hop.host):\(hop.port) did not complete the SSH handshake and sign-in in time")
        case is SignInConnectionClosed:
            return closedEarly(hop)
        // A server that closes before reading what this side already
        // wrote, such as its identification line, resets the connection.
        case let error as IOError where error.errnoCode == ECONNRESET || error.errnoCode == EPIPE:
            return closedEarly(hop)
        case is SignInConnectTimedOut, ChannelError.connectTimeout:
            return unreachable("connecting to \(hop.host):\(hop.port) timed out")
        // No address answered, or the name has none right now.
        case is NIOConnectionError, is IOError:
            return unreachable("\(error)")
        default:
            // It can name what the server sent, such as its version.
            return DriverError.connectionFailed("SSH: \(SSHServerQuestion.line("\(error)"))")
        }
    }

    /// Not one that passes by itself: the same password is not sent again.
    static func passwordExpired(_ hop: SSHHop) -> DriverError {
        .sshPasswordExpired(server: SSHSecretNeeded.shown(hop.address))
    }

    private static func closedEarly(_ hop: SSHHop) -> any Error {
        unreachable("\(hop.host):\(hop.port) closed the connection before the sign-in completed")
    }

    private static func unreachable(_ message: String) -> any Error {
        SSHUnreachable(error: DriverError.connectionFailed("SSH: \(message)"))
    }
}

/// Why the server did not let the client in.
struct SSHSignInRefused: Error, Equatable {
    enum Method: Equatable {
        case password, publicKey
    }

    let method: Method
    /// The server accepted the method but not the credential; otherwise it
    /// does not offer the method at all.
    let methodWasOffered: Bool
    let passwordWasOffered: Bool
    /// Set for a password that was sent after a key.
    var keyWasRefusedToo = false

    func message(username: String) -> String {
        switch (method, methodWasOffered) {
        case (.password, true) where keyWasRefusedToo:
            return "the server accepted neither the private key nor the password for \(username)"
        case (.password, true): return "the server did not accept the password for \(username)"
        case (.publicKey, true): return "the server did not accept the private key for \(username)"
        case (.password, false): return "the server does not accept password sign-in; use a private key"
        case (.publicKey, false): return "the server does not accept private key sign-in; use a password"
        }
    }
}

struct SignInTimedOut: Error {}
struct SignInConnectTimedOut: Error {}
struct SignInConnectionClosed: Error {}
struct ChannelFromServerRefused: Error {}

/// The TCP connection to the first server of a route, over which all the
/// others run. Closing it ends a sign-in that was given up at once: the
/// futures the sign-in waits for do not notice that their task is cancelled.
private final class SSHFirstConnection: Sendable {
    let state = NIOLockedValueBox(SSHRouteSignIn())
    private let connections = NIOLockedValueBox((isClosed: false, channels: [Channel]()))

    /// Called for each address that is tried. Throws once closed.
    func isMade(over channel: Channel) throws {
        let isClosed = connections.withLockedValue { state in
            if !state.isClosed { state.channels.append(channel) }
            return state.isClosed
        }
        if isClosed { throw CancellationError() }
    }

    func close() {
        let channels = connections.withLockedValue { state in
            state.isClosed = true
            return state.channels
        }
        for channel in channels { channel.close(promise: nil) }
    }
}

/// Completes `signedIn` once: with success on `UserAuthSuccessEvent`, and
/// with the first error, an early close, or the timeout otherwise, closing
/// the connection in those cases. SwiftNIO SSH passes its own errors down
/// the pipeline (`NIOSSHHandler.processInboundMessageResult` at 0.15.5)
/// but does not close the connection for them. Upstream issue
/// https://github.com/apple/swift-nio-ssh/issues/184 reports a failed host
/// key check that left the connection open; the maintainers' answer is a
/// handler added in the channel initializer that reports how connection
/// establishment ended, which this handler is. No upstream change is
/// expected, so this handler stays for as long as SwiftNIO SSH leaves the
/// close to the pipeline.
///
/// A connection the server closes reaches `channelInactive`, which
/// `NIOSSHHandler` passes on at the pinned revision. `handlerRemoved`
/// still completes `signedIn` for a channel that closes without ever
/// becoming active, which gets no `channelInactive`
/// (`SocketChannelLifecycleManager` in swift-nio 2.106.1,
/// `SSHChildChannel.notifyChannelInactive` at 0.15.5): an address the
/// bootstrap gave up on, or a direct-tcpip channel the server refused. A
/// debug build traps on a promise left incomplete
/// (`EventLoopFuture.deinit`).
///
/// The timeout starts at `channelActive`, which `NIOSSHHandler` passes on
/// once it has written its identification line: the handler is added
/// before the TCP connect, which has a timeout of its own. A channel that
/// has none, a direct-tcpip channel to the next server of a route, passes
/// `connectTimeout`, which runs from when the handler is added to
/// `channelActive`. `signIn` stops the timeout once a person is needed, and
/// starts it again once an agent has signed.
final class SignInHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = Any

    private let signedIn: EventLoopPromise<Void>
    private let timeout: TimeAmount
    private let connectTimeout: TimeAmount?
    private let signIn: SSHServerSignIn?
    private var timer: Scheduled<Void>?
    private var completed = false

    init(
        signedIn: EventLoopPromise<Void>, timeout: TimeAmount, connectTimeout: TimeAmount? = nil,
        signIn: SSHServerSignIn? = nil
    ) {
        self.signedIn = signedIn
        self.timeout = timeout
        self.connectTimeout = connectTimeout
        self.signIn = signIn
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let loopBoundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
        signIn?.begin(
            on: context.eventLoop,
            startLimit: { [weak self] in
                guard let self else { return }
                schedule(SignInTimedOut(), in: timeout, context: loopBoundContext.value)
            },
            stopLimit: { [weak self] in self?.timer?.cancel() },
            fail: { [weak self] in self?.fail($0, context: loopBoundContext.value) })
        if let connectTimeout, !context.channel.isActive {
            schedule(SignInConnectTimedOut(), in: connectTimeout, context: context)
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        if !completed {
            timer?.cancel()
            schedule(SignInTimedOut(), in: timeout, context: context)
        }
        context.fireChannelActive()
    }

    private func schedule(_ error: any Error & Sendable, in delay: TimeAmount, context: ChannelHandlerContext) {
        let loopBoundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
        timer = context.eventLoop.assumeIsolated().scheduleTask(in: delay) { [self] in
            fail(error, context: loopBoundContext.value)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent, !completed {
            completed = true
            timer?.cancel()
            signIn?.end()
            signedIn.succeed(())
            context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
            return
        }
        if let banner = event as? NIOUserAuthBannerEvent { signIn?.received(banner: banner.message) }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        fail(error, context: context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(SignInConnectionClosed(), context: context)
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        timer?.cancel()
        guard !completed else { return }
        completed = true
        complete(with: SignInConnectionClosed())
    }

    private func complete(with error: any Error) {
        let reason = signIn?.reason(for: error) ?? error
        signIn?.end()
        signedIn.fail(reason)
    }

    private func fail(_ error: any Error, context: ChannelHandlerContext) {
        guard !completed else { return }
        completed = true
        timer?.cancel()
        complete(with: error)
        context.close(promise: nil)
    }
}

/// Closes the connection on any error that reaches the end of the
/// pipeline once the sign-in is over. SwiftNIO SSH reports a broken
/// stream, a failed key exchange, such as a host key check that fails in a
/// key exchange the server starts after the sign-in, and a failed write of
/// its own key exchange or connection messages by passing the error down
/// the pipeline, and leaves closing the connection to it
/// (`NIOSSHHandler.channelRead` at 0.15.5). Left open, such a connection
/// stays active with nothing parsed any more, and the keepalive, which
/// counts the raw bytes the server sends, would not end it. Channel writes
/// made during a key exchange wait in `NIOSSHHandler` until this side's
/// NEWKEYS, at the pinned revision, and fail only when the connection
/// closes, so after a failed key exchange this close is also
/// what ends those writes. A refused write from a channel never reaches
/// this handler: it only fails that write's promise
/// (`NIOSSHHandler.writeFromChildChannel` at 0.15.5).
final class CloseOnErrorHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = Any

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        tunnelTrace("closing the SSH connection after an error: \(error)")
        context.close(promise: nil)
    }
}

/// A signed-in SwiftNIO SSH connection, the last of a route's connections
/// when it has jump hosts.
final class NIOSSHTransport: SSHTransport {
    /// Outermost first; the last one carries the forwarded channels.
    private let channels: [Channel]
    private let ends: SSHConnectionEndRecorder
    let algorithms: [SSHServerAlgorithms]
    let certificates: [SSHCertificateInUse]
    private let disconnect = DisconnectSignal()

    private var channel: Channel { channels[channels.count - 1] }

    /// A jump host's connection that ends closes every channel of it, and
    /// with them the connections behind it, so the last connection ends
    /// whichever one goes first; once it does, the jump hosts' connections
    /// are closed too.
    init(
        channels: [Channel], ends: SSHConnectionEndRecorder, algorithms: [SSHServerAlgorithms] = [],
        certificates: [SSHCertificateInUse] = []
    ) {
        precondition(!channels.isEmpty)
        self.channels = channels
        self.ends = ends
        self.algorithms = algorithms
        self.certificates = certificates
        let disconnect = disconnect
        channels[channels.count - 1].closeFuture.whenComplete { _ in
            for jump in channels.dropLast() { jump.close(promise: nil) }
            disconnect.fire()
        }
    }

    var isConnected: Bool { channel.isActive }

    var onlyTarget: SSHForwardTarget? { nil }

    /// Each server of the route is asked: any of them can be the one that
    /// is gone.
    func probe() {
        for channel in channels {
            channel.eventLoop.execute {
                guard let context = try? channel.pipeline.syncOperations.context(handlerType: KeepAliveHandler.self)
                else { return }
                (context.handler as? KeepAliveHandler)?.probe(context: context)
            }
        }
    }

    func onDisconnect(_ handler: @escaping @Sendable () -> Void) {
        disconnect.observe(handler)
    }

    /// The keepalive records why it closed the connection before closing
    /// it; any other end is the server, the network, or a broken stream or
    /// failed key exchange (`CloseOnErrorHandler`).
    var endReason: SSHTunnelEnd { ends.recorded ?? .connectionClosed }

    /// While the connection holds more than it can send, the open waits for
    /// it (`SSHChannelOpenGate`), with no limit of its own: the wait ends
    /// once what the other channels already took has gone out, and a server
    /// that reads nothing any more is one the keepalive ends the connection
    /// for, which fails the open. A local connection that closes meanwhile
    /// does not withdraw it: the channel opens, delivers what the client
    /// wrote before it left, and closes, as when the client leaves during
    /// any other open.
    func openChannel(
        to target: SSHForwardTarget, initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
    ) async throws {
        let channel = channel
        let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        let child = channel.eventLoop.flatSubmit { () -> EventLoopFuture<Channel> in
            let opened = channel.eventLoop.makePromise(of: Channel.self)
            do {
                let gate = try channel.pipeline.syncOperations.handler(type: SSHChannelOpenGate.self)
                let type = SSHChannelType.directTCPIP(.init(
                    targetHost: target.host, targetPort: target.port, originatorAddress: originator))
                gate.open(opened, type: type) { child, _ in
                    // Without the option the child channel closes completely
                    // at the server's CHANNEL_EOF instead of reporting
                    // `ChannelEvent.inputClosed`, and what the local client
                    // still writes would never reach the target
                    // (`SSHChildChannel.handleInboundChannelEOF` at 0.15.5).
                    child.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).flatMap {
                        child.eventLoop.makeCompletedFuture {
                            try child.pipeline.syncOperations.addHandler(SSHChannelDataCodec())
                        }
                    }.flatMap {
                        initializer(child)
                    }
                }
            } catch {
                opened.fail(error)
            }
            return opened.futureResult
        }
        do {
            _ = try await child.get()
        } catch let error as NIOSSHError where error.type == .channelSetupRejected {
            throw Self.refusal(of: target, error)
        }
    }

    /// The reason is in the description alone, as "Reason: <code> <text>"
    /// (NIOSSHError.swift at 0.15.5). Code 1 is
    /// SSH_OPEN_ADMINISTRATIVELY_PROHIBITED (RFC 4254, section 5.1). The text
    /// is the server's own.
    private static func refusal(of target: SSHForwardTarget, _ error: NIOSSHError) -> DriverError {
        let answer = error.description.components(separatedBy: "Reason: ").dropFirst().joined(separator: "Reason: ")
        let parts = answer.split(separator: " ", maxSplits: 1)
        let isForbidden = parts.first == "1"
        let address = "\(target.host):\(target.port)"
        var message = isForbidden
            ? "SSH: the server does not allow a connection to \(address)"
            : "SSH: the server could not connect to \(address)"
        if parts.count == 2, let said = SSHServerQuestion.quoted(String(parts[1])) { message += " and said \(said)" }
        return DriverError.connectionFailed(message)
    }

    func close() async {
        await NIOSSHEngine.close(channels)
    }
}

/// Turns the data of an SSH channel into the raw `ByteBuffer`s the tunnel's
/// `GlueHandler` moves, and back. A direct-tcpip channel carries no
/// extended data (RFC 4254 section 7.2 defines none for it), so any that
/// arrives is dropped.
final class SSHChannelDataCodec: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard case .channel = data.type, case .byteBuffer(let bytes) = data.data else { return }
        context.fireChannelRead(wrapInboundOut(bytes))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let bytes = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(bytes))), promise: promise)
    }
}

/// Sits between the socket and `NIOSSHHandler`, so it sees every byte the
/// server sends, and asks the server for a reply after each interval in
/// which none arrived.
///
/// OpenSSH asks with a `keepalive@openssh.com` global request, which any
/// server answers, if only with a failure. SwiftNIO SSH 0.15.5 can send no
/// global request but tcpip-forward and cancel-tcpip-forward
/// (`sendGlobalRequestMessage` is internal; making it public is
/// https://github.com/apple/swift-nio-ssh/pull/254, open). This handler
/// therefore sends a cancel-tcpip-forward for a forward that was never
/// requested, with a reply wanted: OpenSSH answers it with a failure
/// (`server_input_global_request` in serverloop.c of OpenSSH 10.6p1), as
/// RFC 4254 section 4 requires of any server, and the reply is the proof
/// of life. Send `keepalive@openssh.com` instead once a release of
/// swift-nio-ssh includes that pull request.
final class KeepAliveHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let keepAlive: SSHKeepAlive
    private let ends: SSHConnectionEndRecorder
    private var heardSinceLastCheck = false
    private var missed = 0
    private var timer: Scheduled<Void>?

    init(keepAlive: SSHKeepAlive, ends: SSHConnectionEndRecorder) {
        self.keepAlive = keepAlive
        self.ends = ends
    }

    func handlerAdded(context: ChannelHandlerContext) {
        schedule(context: context)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        timer?.cancel()
        timer = nil
    }

    func channelInactive(context: ChannelHandlerContext) {
        timer?.cancel()
        timer = nil
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        heardSinceLastCheck = true
        context.fireChannelRead(data)
    }

    /// Asks now, and ends the connection unless something arrives in time. A
    /// second probe starts that time anew: the network has only just come
    /// back. The answer waits behind what is being sent, but anything the
    /// server sends counts, and OpenSSH reports what it has read of a channel
    /// after every 96 KiB (`channel_check_window` in channels.c of OpenSSH
    /// 10.0p1), so only an upload slower than that loses its connection.
    func probe(context: ChannelHandlerContext) {
        guard context.channel.isActive else { return }
        timer?.cancel()
        heardSinceLastCheck = false
        missed = keepAlive.maxMissed
        ask(context: context)
        schedule(in: keepAlive.probeLimit, context: context)
    }

    private func ask(context: ChannelHandlerContext) {
        guard let ssh = try? context.pipeline.syncOperations.handler(type: NIOSSHHandler.self) else { return }
        ssh.sendTCPForwardingRequest(.cancel(host: "", port: 0))
    }

    private func schedule(in delay: Duration? = nil, context: ChannelHandlerContext) {
        let (seconds, attoseconds) = (delay ?? keepAlive.interval).components
        let amount = TimeAmount.nanoseconds(seconds * 1_000_000_000 + attoseconds / 1_000_000_000)
        let loopBoundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
        timer = context.eventLoop.assumeIsolated().scheduleTask(in: amount) { [self] in
            check(context: loopBoundContext.value)
        }
    }

    private func check(context: ChannelHandlerContext) {
        guard context.channel.isActive else { return }
        if heardSinceLastCheck {
            heardSinceLastCheck = false
            missed = 0
        } else if missed >= keepAlive.maxMissed {
            tunnelTrace("no reply to \(missed) keepalives; closing the SSH connection")
            ends.record(.keepAliveUnanswered)
            context.close(promise: nil)
            return
        } else {
            missed += 1
            ask(context: context)
        }
        schedule(context: context)
    }
}
