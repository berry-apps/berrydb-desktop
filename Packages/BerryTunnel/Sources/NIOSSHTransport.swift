import BerryDriverKit
import Crypto
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH

/// Connects in this process through SwiftNIO SSH (apple/swift-nio-ssh).
///
/// It signs in with a password or an Ed25519 or ECDSA key. SwiftNIO SSH
/// 0.15.5 has no RSA, neither for user keys nor for host keys, and offers
/// only the curve25519 and NIST ECDH key exchanges and AES-GCM
/// (`SSHKeyExchangeStateMachine.supportedServerHostKeyAlgorithms` and
/// `Constants.bundledTransportProtectionSchemes` at that release). An RSA
/// key therefore never reaches this engine (`SSHTransportPolicy`), and a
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

    func connect(to hop: SSHHop, forwardingTo target: SSHForwardTarget) async throws -> any SSHTransport {
        let offer = try Self.offer(for: hop.credential)
        let validator = TOFUHostKeyValidator(store: hop.knownHosts, host: hop.host, port: hop.port)
        let channel: Channel
        do {
            channel = try await signIn(hop: hop, offer: offer, validator: validator)
        } catch {
            if let mismatch = validator.mismatch {
                throw DriverError.sshHostKeyChanged(
                    host: hop.host, port: hop.port, stored: mismatch.stored, presented: mismatch.presented)
            }
            if (error as? NIOSSHError)?.type == .keyExchangeNegotiationFailure {
                let unsupported = "SSH: \(hop.host) offers no key exchange, host key or cipher algorithm the "
                    + "built-in SSH supports, such as a server with only an RSA host key."
                guard case .privateKey = hop.credential else {
                    throw DriverError.connectionFailed(
                        unsupported + " Sign in with a private key to connect through the system ssh instead.")
                }
                guard let fallback else {
                    throw DriverError.connectionFailed(
                        unsupported + " The system ssh could connect, but this build does not include "
                            + "\(SystemSSHEngine.executableName).")
                }
                tunnelTrace("no algorithm in common with \(hop.host); connecting through the system ssh")
                return try await fallback.connect(to: hop, forwardingTo: target)
            }
            throw Self.connectError(error, hop: hop)
        }
        let transport = NIOSSHTransport(channel: channel, target: target)
        if let keepAlive = hop.keepAlive {
            try await transport.startKeepAlive(keepAlive)
        }
        return transport
    }

    /// The offer the sign-in makes, built before anything connects.
    static func offer(for credential: SSHCredential) throws -> NIOSSHUserAuthenticationOffer.Offer {
        switch credential {
        case .password(let password):
            return .password(.init(password: password))
        case .privateKey(let key):
            return .privateKey(.init(privateKey: try signingKey(key)))
        }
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
                throw DriverError.connectionFailed(
                    "SSH: RSA keys sign in through the system ssh, and this build does not include "
                        + "\(SystemSSHEngine.executableName)")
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
        hop: SSHHop, offer: NIOSSHUserAuthenticationOffer.Offer, validator: TOFUHostKeyValidator
    ) async throws -> Channel {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let username = hop.username
        let loginTimeout = loginTimeout
        let attempts = NIOLockedValueBox([SignInAttempt]())
        let channel = try await ClientBootstrap(group: loop)
            .connectTimeout(connectTimeout)
            .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let signedIn = channel.eventLoop.makePromise(of: Void.self)
                    let configuration = SSHClientConfiguration(
                        userAuthDelegate: SingleOfferAuthentication(username: username, offer: offer),
                        serverAuthDelegate: validator)
                    do {
                        try channel.pipeline.syncOperations.addHandlers([
                            NIOSSHHandler(
                                role: .client(configuration), allocator: channel.allocator,
                                inboundChildChannelInitializer: Self.refuseChannelFromServer),
                            SignInHandler(signedIn: signedIn, timeout: loginTimeout),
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
        case let error as DriverError:
            return error
        case let refused as SSHSignInRefused:
            return DriverError.connectionFailed("SSH: \(refused.message(username: hop.username))")
        case is SignInTimedOut:
            return DriverError.connectionFailed(
                "SSH: \(hop.host):\(hop.port) did not complete the SSH handshake and sign-in in time")
        case is SignInConnectionClosed:
            return closedEarly(hop)
        // A server that closes before reading what this side already
        // wrote, such as its identification line, resets the connection.
        case let error as IOError where error.errnoCode == ECONNRESET || error.errnoCode == EPIPE:
            return closedEarly(hop)
        case ChannelError.connectTimeout:
            return DriverError.connectionFailed("SSH: connecting to \(hop.host):\(hop.port) timed out")
        default:
            return DriverError.connectionFailed("SSH: \(error)")
        }
    }

    private static func closedEarly(_ hop: SSHHop) -> DriverError {
        .connectionFailed("SSH: \(hop.host):\(hop.port) closed the connection before the sign-in completed")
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

    func message(username: String) -> String {
        switch (method, methodWasOffered) {
        case (.password, true): return "the server did not accept the password for \(username)"
        case (.publicKey, true): return "the server did not accept the private key for \(username)"
        case (.password, false): return "the server does not accept password sign-in; use a private key"
        case (.publicKey, false): return "the server does not accept private key sign-in; use a password"
        }
    }
}

struct SignInTimedOut: Error {}
struct SignInConnectionClosed: Error {}
struct ChannelFromServerRefused: Error {}

/// Makes one offer, the configured credential, and fails the sign-in when
/// the server asks for another: the server refused the first.
///
/// `@unchecked Sendable`: SwiftNIO SSH calls the delegate on the
/// connection's event loop only, which is the only place `offered` is
/// read or written.
final class SingleOfferAuthentication: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private let offer: NIOSSHUserAuthenticationOffer.Offer
    private var offered = false

    init(username: String, offer: NIOSSHUserAuthenticationOffer.Offer) {
        self.username = username
        self.offer = offer
    }

    private var method: SSHSignInRefused.Method {
        if case .password = offer { return .password }
        return .publicKey
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        let offeredByServer = availableMethods.contains(method == .password ? .password : .publicKey)
        guard !offered, offeredByServer else {
            nextChallengePromise.fail(SSHSignInRefused(method: method, methodWasOffered: offeredByServer))
            return
        }
        offered = true
        // The service name is not sent: SwiftNIO SSH always asks for
        // ssh-connection (`SSHMessage.UserAuthRequestMessage.init(request:sessionID:)`).
        nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(
            username: username, serviceName: "ssh-connection", offer: offer))
    }
}

/// Completes `signedIn` once: with success on `UserAuthSuccessEvent`, and
/// with the first error, an early close, or the timeout otherwise, closing
/// the connection in those cases. SwiftNIO SSH passes its own errors down
/// the pipeline (`NIOSSHHandler.processInboundMessageResult` at 0.15.5)
/// but does not close the connection for them. Nor does it pass
/// `channelInactive` on (`NIOSSHHandler.channelInactive` at 0.15.5), so a
/// connection the server closes is seen here only when the closed pipeline
/// removes this handler.
///
/// The timeout starts at `channelActive`, which `NIOSSHHandler` passes on
/// once it has written its identification line: the handler is added
/// before the TCP connect, which has a timeout of its own.
final class SignInHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = Any

    private let signedIn: EventLoopPromise<Void>
    private let timeout: TimeAmount
    private var timer: Scheduled<Void>?
    private var completed = false

    init(signedIn: EventLoopPromise<Void>, timeout: TimeAmount) {
        self.signedIn = signedIn
        self.timeout = timeout
    }

    func channelActive(context: ChannelHandlerContext) {
        if !completed {
            let loopBoundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
            timer = context.eventLoop.assumeIsolated().scheduleTask(in: timeout) { [self] in
                fail(SignInTimedOut(), context: loopBoundContext.value)
            }
        }
        context.fireChannelActive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent, !completed {
            completed = true
            timer?.cancel()
            signedIn.succeed(())
            context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
            return
        }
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
        signedIn.fail(SignInConnectionClosed())
    }

    private func fail(_ error: any Error, context: ChannelHandlerContext) {
        guard !completed else { return }
        completed = true
        timer?.cancel()
        signedIn.fail(error)
        context.close(promise: nil)
    }
}

/// Closes the connection on any error that reaches the end of the
/// pipeline once the sign-in is over. SwiftNIO SSH reports a broken
/// stream, a failed key exchange (a rekey included, where the host key is
/// checked against the pin again) and a failed write by passing the error
/// down the pipeline, and leaves closing the connection to it
/// (`NIOSSHHandler.channelRead` at 0.15.5). Left open, such a connection
/// stays active with nothing parsed any more, and the keepalive, which
/// counts the raw bytes the server sends, would not end it.
final class CloseOnErrorHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = Any

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        tunnelTrace("closing the SSH connection after an error: \(error)")
        context.close(promise: nil)
    }
}

/// A signed-in SwiftNIO SSH connection.
final class NIOSSHTransport: SSHTransport {
    private let channel: Channel
    private let target: SSHForwardTarget
    private let disconnect = DisconnectSignal()

    init(channel: Channel, target: SSHForwardTarget) {
        self.channel = channel
        self.target = target
        let disconnect = disconnect
        channel.closeFuture.whenComplete { _ in disconnect.fire() }
    }

    var isConnected: Bool { channel.isActive }

    func onDisconnect(_ handler: @escaping @Sendable () -> Void) {
        disconnect.observe(handler)
    }

    /// Starts asking the server whether it is there after every `interval`
    /// in which nothing arrived from it, and closes the connection after
    /// `maxMissed` unanswered asks in a row, as `ServerAliveInterval` and
    /// `ServerAliveCountMax` do in ssh (`server_alive_check` in clientloop.c
    /// of OpenSSH).
    func startKeepAlive(_ keepAlive: SSHKeepAlive) async throws {
        let channel = channel
        try await channel.eventLoop.submit {
            let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
            let probe = KeepAliveHandler(keepAlive: keepAlive)
            try channel.pipeline.syncOperations.addHandler(probe, position: .before(ssh))
        }.get()
    }

    func openChannel(initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) async throws {
        let channel = channel
        let target = target
        let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        _ = try await channel.eventLoop.flatSubmit { () -> EventLoopFuture<Channel> in
            let opened = channel.eventLoop.makePromise(of: Channel.self)
            do {
                let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                let type = SSHChannelType.directTCPIP(.init(
                    targetHost: target.host, targetPort: target.port, originatorAddress: originator))
                ssh.createChannel(opened, channelType: type) { child, _ in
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
        }.get()
    }

    func close() async {
        try? await channel.close()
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
/// (`server_input_global_request` in serverloop.c), as RFC 4254 section 4
/// requires of any server, and the reply is the proof of life. Send
/// `keepalive@openssh.com` instead once a release of swift-nio-ssh includes
/// that pull request.
final class KeepAliveHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let keepAlive: SSHKeepAlive
    private var heardSinceLastCheck = false
    private var missed = 0
    private var timer: Scheduled<Void>?

    init(keepAlive: SSHKeepAlive) {
        self.keepAlive = keepAlive
    }

    private var interval: TimeAmount {
        let (seconds, attoseconds) = keepAlive.interval.components
        return .nanoseconds(seconds * 1_000_000_000 + attoseconds / 1_000_000_000)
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

    private func schedule(context: ChannelHandlerContext) {
        let loopBoundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
        timer = context.eventLoop.assumeIsolated().scheduleTask(in: interval) { [self] in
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
            context.close(promise: nil)
            return
        } else {
            missed += 1
            guard let ssh = try? context.pipeline.syncOperations.handler(type: NIOSSHHandler.self) else { return }
            ssh.sendTCPForwardingRequest(.cancel(host: "", port: 0))
        }
        schedule(context: context)
    }
}
