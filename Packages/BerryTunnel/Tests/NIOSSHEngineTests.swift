import BerryDriverKit
import BerryDriverTestKit
import Crypto
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSH
import Testing

@testable import BerryTunnel

/// Records the hops handed to it and fails, standing in for the system ssh
/// behind the in-process engine.
private struct RecordingFallback: SSHTransportEngine {
    let hops = NIOLockedValueBox([String]())

    struct Reached: Error {}

    func connect(
        through jumps: [SSHHop], to hop: SSHHop, forwardingTo target: SSHForwardTarget
    ) async throws -> any SSHTransport {
        hops.withLockedValue { $0 += (jumps + [hop]).map { "\($0.host):\($0.port)" } }
        throw Reached()
    }
}

/// A TCP server on 127.0.0.1 that sends `bytes` to each client and then
/// only reads, and counts the connections that closed.
private final class ScriptedServer: Sendable {
    let port: Int
    private let channel: Channel
    private let closedConnections = NIOLockedValueBox(0)

    private final class Handler: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        let bytes: [UInt8]
        let closesAfterSending: Bool
        let closed: NIOLockedValueBox<Int>

        init(bytes: [UInt8], closesAfterSending: Bool, closed: NIOLockedValueBox<Int>) {
            self.bytes = bytes
            self.closesAfterSending = closesAfterSending
            self.closed = closed
        }

        func channelActive(context: ChannelHandlerContext) {
            if !bytes.isEmpty {
                context.writeAndFlush(NIOAny(ByteBuffer(bytes: bytes)), promise: nil)
            }
            if closesAfterSending {
                context.close(promise: nil)
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            closed.withLockedValue { $0 += 1 }
        }
    }

    /// `thenClose` closes each connection once `bytes` are sent.
    init(sending bytes: [UInt8], thenClose: Bool = false) async throws {
        let closed = closedConnections
        channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { child in
                child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(
                        Handler(bytes: bytes, closesAfterSending: thenClose, closed: closed))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        port = channel.localAddress!.port!
    }

    var closed: Int { closedConnections.withLockedValue { $0 } }

    func close() async {
        try? await channel.close()
    }

    /// The identification line and the KEXINIT of a server whose only host
    /// key algorithm is `ssh-rsa` (RFC 4253 sections 4.2 and 7.1), in an
    /// unencrypted binary packet (section 6).
    static func rsaOnlyHandshake() -> [UInt8] {
        func nameList(_ names: String) -> [UInt8] { SSHWire.string(Array(names.utf8)) }
        var payload: [UInt8] = [20] + [UInt8](repeating: 7, count: 16)
        payload += nameList("curve25519-sha256")
        payload += nameList("ssh-rsa")
        payload += nameList("aes128-gcm@openssh.com") + nameList("aes128-gcm@openssh.com")
        payload += nameList("hmac-sha2-256") + nameList("hmac-sha2-256")
        payload += nameList("none") + nameList("none")
        payload += nameList("") + nameList("")
        payload += [0, 0, 0, 0, 0]
        var padding = 8 - (5 + payload.count) % 8
        if padding < 4 { padding += 8 }
        let packet = SSHWire.uint32(1 + payload.count + padding) + [UInt8(padding)] + payload
            + [UInt8](repeating: 0, count: padding)
        return Array("SSH-2.0-OpenSSH_6.0\r\n".utf8) + packet
    }
}

/// Connects to `port`, reads until the other side ends its output, then
/// writes `reply` and closes. Returns what was read.
private func readToEndThenReply(port: Int, reply: String) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(with: Result {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                defer { close(fd) }
                // A tunnel that closed its side fails the reply with EPIPE
                // instead of raising SIGPIPE in the test process. Set before
                // connect: setsockopt(2) refuses it with EINVAL once the
                // connection has been reset (observed on macOS 27.3).
                var on: Int32 = 1
                guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                    throw DriverError.connectionFailed("SO_NOSIGPIPE errno \(errno)")
                }
                var timeout = timeval(tv_sec: 120, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                var address = sockaddr_in()
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = in_port_t(UInt16(port)).bigEndian
                address.sin_addr.s_addr = inet_addr("127.0.0.1")
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard connected == 0 else { throw DriverError.connectionFailed("connect errno \(errno)") }
                var received: [UInt8] = []
                var buffer = [UInt8](repeating: 0, count: 1024)
                while true {
                    let count = read(fd, &buffer, buffer.count)
                    if count == 0 { break }
                    guard count > 0 else { throw DriverError.connectionFailed("read errno \(errno)") }
                    received += buffer[0..<count]
                }
                let bytes = Array(reply.utf8)
                var sent = 0
                while sent < bytes.count {
                    let count = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                    guard count > 0 else { throw DriverError.connectionFailed("write errno \(errno)") }
                    sent += count
                }
                return String(decoding: received, as: UTF8.self)
            })
        }
    }
}

/// A blocking client of the tunnel's port that reads nothing until it is
/// told to.
private final class HeldBackClient: Sendable {
    private let fd: Int32

    init(port: Int) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DriverError.connectionFailed("socket errno \(errno)") }
        var timeout = timeval(tv_sec: 120, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port)).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            throw DriverError.connectionFailed("connect errno \(errno)")
        }
    }

    deinit {
        close(fd)
    }

    func shutDownWriting() throws {
        guard shutdown(fd, SHUT_WR) == 0 else {
            throw DriverError.connectionFailed("shutdown errno \(errno)")
        }
    }

    /// Everything read up to the end of input; fails on an error, a reset
    /// included, or when nothing arrives for 10 seconds. The reading starts
    /// on a Dispatch thread before this returns, so it does not wait for a
    /// thread of the cooperative pool, which on a 3-vCPU CI runner can take
    /// 40 s or more.
    func readToEnd() -> EventLoopFuture<[UInt8]> {
        let fd = fd
        let done = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: [UInt8].self)
        DispatchQueue.global().async {
            done.completeWith(Result {
                var received: [UInt8] = []
                var buffer = [UInt8](repeating: 0, count: 64 << 10)
                while true {
                    let count = read(fd, &buffer, buffer.count)
                    if count == 0 { return received }
                    guard count > 0 else {
                        throw DriverError.connectionFailed("read errno \(errno) after \(received.count) bytes")
                    }
                    received += buffer[0..<count]
                }
            })
        }
        return done.futureResult
    }
}

/// Holds back every read of a channel until the channel's output ends, and
/// passes the held read on right behind the end of output.
private final class ReadsHeldUntilOutputEnds: ChannelOutboundHandler {
    typealias OutboundIn = Any

    private var heldRead = false
    private var outputEnded = false

    func read(context: ChannelHandlerContext) {
        if outputEnded {
            context.read()
        } else {
            heldRead = true
        }
    }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        context.close(mode: mode, promise: promise)
        guard mode == .output, !outputEnded else { return }
        outputEnded = true
        if heldRead {
            heldRead = false
            context.read()
        }
    }
}

/// Reports the close of a channel as done only once `meanwhile` has
/// returned. The channel itself closes at once.
private final class CloseReportedLate: ChannelOutboundHandler {
    typealias OutboundIn = Any

    private let meanwhile: @Sendable () async -> Void

    init(_ meanwhile: @escaping @Sendable () async -> Void) { self.meanwhile = meanwhile }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        context.close(mode: mode, promise: nil)
        let meanwhile = meanwhile
        Task {
            await meanwhile()
            promise?.succeed(())
        }
    }
}

/// The in-process engine with `ReadsHeldUntilOutputEnds` ahead of the
/// tunnel's glue on every forwarded channel.
private struct ReadsHeldUntilOutputEndsEngine: SSHTransportEngine {
    func connect(
        through jumps: [SSHHop], to hop: SSHHop, forwardingTo target: SSHForwardTarget
    ) async throws -> any SSHTransport {
        Transport(base: try await AgreeingEngine(NIOSSHEngine()).connect(through: jumps, to: hop, forwardingTo: target))
    }

    private final class Transport: SSHTransport {
        let base: any SSHTransport

        init(base: any SSHTransport) {
            self.base = base
        }

        func openChannel(
            to target: SSHForwardTarget, initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
        ) async throws {
            try await base.openChannel(to: target) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(ReadsHeldUntilOutputEnds())
                }.flatMap {
                    initializer(channel)
                }
            }
        }

        var isConnected: Bool { base.isConnected }
        var onlyTarget: SSHForwardTarget? { base.onlyTarget }
        func probe() { base.probe() }

        func onDisconnect(_ handler: @escaping @Sendable () -> Void) {
            base.onDisconnect(handler)
        }

        var endReason: SSHTunnelEnd { base.endReason }

        func close() async {
            await base.close()
        }
    }
}

private func decodedKey(_ type: String) throws -> SSHPrivateKey {
    guard case .decoded(let key) = try SSHPrivateKey.prepare(
        fileContents: try OpenSSHKeyFixtures.unencrypted(type), passphrase: nil)
    else { throw SSHKeyError.malformed }
    return key
}

private func hop(
    host: String = "127.0.0.1", port: Int, credential: SSHCredential = .password(LoopbackSSHServer.password),
    knownHosts: KnownHostsStore = makeIsolatedKnownHosts(), keepAlive: SSHKeepAlive? = nil
) -> SSHHop {
    SSHHop(host: host, port: port, username: LoopbackSSHServer.username, credential: credential,
           knownHosts: knownHosts, keepAlive: keepAlive)
}

private func connectionFailure(_ body: () async throws -> Void) async -> String? {
    do {
        try await body()
        return nil
    } catch {
        let reason = SSHUnreachable.reason(of: error)
        if let needed = reason as? SSHSecretNeeded { return needed.message }
        guard case DriverError.connectionFailed(let message) = reason else { return "\(reason)" }
        return message
    }
}

/// Polls `condition` until it holds or `timeout` has passed. The timeout
/// only ends a wait that would otherwise never end: on a 3-vCPU CI runner,
/// with the whole suite in one process, the work a condition waits for can
/// itself wait 40 s or more for a thread of the cooperative pool.
private func waitUntil(timeout: Duration = .seconds(240), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
}

private let target = SSHForwardTarget(host: "db.internal", port: 5432)

/// The in-process engine against an SSH server run by SwiftNIO SSH in the
/// test process (`LoopbackSSHServer`), and against raw TCP servers for the
/// handshakes that server cannot produce.
///
/// The time limit only catches a hang. On a 3-vCPU CI runner, with the
/// whole suite in one process, a test here has waited about 48 s for
/// threads of the cooperative pool before doing any work of its own.
@Suite("SwiftNIO SSH engine", .timeLimit(.minutes(5)))
struct NIOSSHEngineTests {
    @Test func aPasswordSignInForwardsBothWaysThroughThePortAndTheSocket() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let tunnel = try await SSHTunnel.open(
            hop: hop(port: server.port), targetHost: target.host, targetPort: target.port, engine: AgreeingEngine(NIOSSHEngine()))

        // The target speaks first and ends its output; what the client
        // writes after that still reaches it.
        let greeting = try await readToEndThenReply(port: tunnel.localPort, reply: "ack")
        #expect(greeting == LoopbackSSHServer.greeting(host: "db.internal", port: 5432))
        try await waitUntil { server.receivedData == "ack" }
        #expect(server.receivedData == "ack")
        #expect(server.requestedTargets == ["db.internal:5432"])
        #expect(tunnel.transport.isConnected)
        await tunnel.close()
    }

    /// The target sends a megabyte and ends its output, and the client
    /// shuts down its writing side while every one of those bytes, with the
    /// target's CHANNEL_EOF behind them, still waits in the forwarded
    /// channel. The channel stays open: the target gets the end of the
    /// client's output, and the client gets every byte and the end of
    /// input. At swift-nio-ssh 0.15.5 a CHANNEL_EOF sent after the server's
    /// failed the channel ("Sent EOF out of sequence"), which closed the
    /// local connection with the bytes still held.
    ///
    /// `ReadsHeldUntilOutputEnds` keeps the bytes in the channel, as a local
    /// client that reads nothing makes the glue do. Relying on that client
    /// alone failed on a 3-vCPU CI runner: swift-nio-ssh hands every read a
    /// channel holds, its CHANNEL_EOF included, to a single read call
    /// (`SSHChildChannel.deliverPendingReads` at the pinned revision), and
    /// the glue learns that the local socket is full only after a hop to
    /// that socket's event loop, so the glue could take the CHANNEL_EOF
    /// before the client's end of output. It then closes the channel
    /// instead of ending its output (`anEndOfInputAfterThePeersClosesTheChannel`
    /// in GlueHandlerHalfCloseTests), the target saw no end of input, and
    /// the client, still waiting for one before reading, lost every byte
    /// not yet read once `GlueHandler.closeWaitLimit` had passed. Letting
    /// the glue read past a full local socket gives that failure every time.
    ///
    /// The server opens a channel toward the client after its CHANNEL_EOF,
    /// on the same connection, so the client's refusal shows the client has
    /// received that CHANNEL_EOF before it ends its own output. The payload
    /// fits in one channel window, 64 packets of 128 KiB, so the target's
    /// CHANNEL_EOF goes out while the client reads nothing.
    @Test func theClientEndsItsOutputAfterTheTargetWhileTheTunnelHoldsItsBytes() async throws {
        let payload = 1 << 20
        let server = try await LoopbackSSHServer.start(targetPayload: payload)
        defer { Task { await server.close() } }
        let tunnel = try await SSHTunnel.open(
            hop: hop(port: server.port), targetHost: target.host, targetPort: target.port,
            engine: ReadsHeldUntilOutputEndsEngine())
        let greeting = Array(LoopbackSSHServer.greeting(host: target.host, port: target.port).utf8)

        let client = try HeldBackClient(port: tunnel.localPort)
        try await waitUntil { server.targetsThatEndedTheirOutput == 1 }
        #expect(server.targetsThatEndedTheirOutput == 1)
        await #expect(throws: NIOSSHError.self) {
            try await server.openSessionChannelTowardClient()
        }
        try client.shutDownWriting()
        // Read from now on: once the target has the end of input it closes
        // the channel, and the local connection then waits at most
        // `GlueHandler.closeWaitLimit` for its bytes to be read.
        let received = try await client.readToEnd().get()
        try await waitUntil { server.targetsThatReachedTheEndOfInput == 1 }
        #expect(
            server.targetsThatReachedTheEndOfInput == 1,
            "the client's end of output was lost while the tunnel held the target's bytes")

        #expect(received.count == greeting.count + payload)
        #expect(received.prefix(greeting.count).elementsEqual(greeting))
        #expect(received.dropFirst(greeting.count).enumerated().allSatisfy {
            $0.element == LoopbackSSHServer.payloadByte(at: $0.offset)
        })
        #expect(tunnel.transport.isConnected)
        await tunnel.close()
    }

    /// One SSH connection serves both databases, and the second one hears
    /// what the server answered for it.
    @Test func aDatabaseTheServerDoesNotReachIsNamed() async throws {
        let server = try await LoopbackSSHServer.start(unansweredRoutes: ["gone.internal:5432": .zero])
        defer { Task { await server.close() } }
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(to: hop(port: server.port), forwardingTo: target)
        let gone = SSHForwardTarget(host: "gone.internal", port: 5432)
        let message = await connectionFailure {
            try await transport.openChannel(to: gone) { $0.eventLoop.makeSucceededVoidFuture() }
        }
        #expect(message == "SSH: the server could not connect to gone.internal:5432")
        try await transport.openChannel(to: target) { $0.eventLoop.makeSucceededVoidFuture() }
        #expect(transport.isConnected)
        await transport.close()
    }

    /// Several megabytes are far more than one SSH channel window (64
    /// packets of 128 KiB in swift-nio-ssh 0.15.5), so they cross only if
    /// the window is replenished and the glue waits while it is full.
    @Test func megabytesReachTheTargetIntact() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let tunnel = try await SSHTunnel.open(
            hop: hop(port: server.port), targetHost: target.host, targetPort: target.port, engine: AgreeingEngine(NIOSSHEngine()))
        let payload = String(repeating: "0123456789abcdef", count: 512 * 1024)
        _ = try await readToEndThenReply(port: tunnel.localPort, reply: payload)
        try await waitUntil { server.receivedData.utf8.count == payload.utf8.count }
        #expect(server.receivedData == payload)
        await tunnel.close()
    }

    @Test(arguments: ["ed25519", "ecdsa-p256", "ecdsa-p384", "ecdsa-p521"])
    func aKeySignsIn(type: String) async throws {
        let key = try decodedKey(type)
        let server = try await LoopbackSSHServer.start(
            authorizedKeys: [try NIOSSHEngine.signingKey(key).publicKey])
        defer { Task { await server.close() } }
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(
            to: hop(port: server.port, credential: .privateKey(key)), forwardingTo: target)
        #expect(transport.isConnected)
        await transport.close()
    }

    @Test func aWrongPasswordIsReportedAsSuch() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let message = await connectionFailure {
            _ = try await AgreeingEngine(NIOSSHEngine()).connect(
                to: hop(port: server.port, credential: .password("wrong")), forwardingTo: target)
        }
        #expect(message == "SSH: the server did not accept the password for tester")
    }

    @Test func aKeyTheServerDoesNotAuthorizeIsReportedAsSuch() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let message = await connectionFailure {
            _ = try await AgreeingEngine(NIOSSHEngine()).connect(
                to: hop(port: server.port, credential: .privateKey(try decodedKey("ed25519"))), forwardingTo: target)
        }
        #expect(message == "SSH: the server did not accept the private key for tester")
    }

    /// The first key is recorded with its full blob; a server presenting
    /// another key later is refused as a changed host key, and that is
    /// never handed to the system ssh.
    @Test func aChangedHostKeyIsRefusedAndNeverRetriedElsewhere() async throws {
        let knownHosts = makeIsolatedKnownHosts()
        let first = try await LoopbackSSHServer.start()
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(
            to: hop(port: first.port, knownHosts: knownHosts), forwardingTo: target)
        await transport.close()
        let recorded = try #require(knownHosts.storedKey(host: "127.0.0.1", port: first.port))
        #expect(recorded == SSHHostPublicKey(first.hostKey.publicKey))
        await first.close()

        let other = try await LoopbackSSHServer.start()
        defer { Task { await other.close() } }
        let fallback = RecordingFallback()
        // The pin of the first server, moved to the second server's port.
        knownHosts.trust(host: "127.0.0.1", port: other.port, fingerprint: recorded.fingerprint)
        do {
            _ = try await AgreeingEngine(NIOSSHEngine(fallback: fallback)).connect(
                to: hop(port: other.port, credential: .privateKey(try decodedKey("ed25519")), knownHosts: knownHosts),
                forwardingTo: target)
            Issue.record("connected to a server with a changed host key")
        } catch let DriverError.sshHostKeyChanged(host, changedPort, stored, presented) {
            #expect(host == "127.0.0.1" && changedPort == other.port)
            #expect(stored == recorded.fingerprint)
            #expect(presented == KnownHostsStore.fingerprint(of: other.hostKey.publicKey))
        }
        #expect(fallback.hops.withLockedValue { $0 }.isEmpty)
    }

    /// A server with no host key algorithm in common is handed to the
    /// system ssh when the hop signs in with a key, before any host key is
    /// seen, so nothing is recorded.
    @Test func aServerWithNoAlgorithmInCommonGoesToTheFallbackWithAKey() async throws {
        let server = try await ScriptedServer(sending: ScriptedServer.rsaOnlyHandshake())
        defer { Task { await server.close() } }
        let fallback = RecordingFallback()
        let knownHosts = makeIsolatedKnownHosts()
        await #expect(throws: RecordingFallback.Reached.self) {
            _ = try await AgreeingEngine(NIOSSHEngine(fallback: fallback)).connect(
                to: hop(port: server.port, credential: .privateKey(try decodedKey("ed25519")), knownHosts: knownHosts),
                forwardingTo: target)
        }
        #expect(fallback.hops.withLockedValue { $0 } == ["127.0.0.1:\(server.port)"])
        #expect(knownHosts.storedFingerprint(host: "127.0.0.1", port: server.port) == nil)
        try await waitUntil { server.closed == 1 }
        #expect(server.closed == 1, "the failed handshake's connection stays open")
    }

    @Test func aServerWithNoAlgorithmInCommonFailsAKeySignInWithoutTheSystemSSHSayingSo() async throws {
        let server = try await ScriptedServer(sending: ScriptedServer.rsaOnlyHandshake())
        defer { Task { await server.close() } }
        let message = await connectionFailure {
            _ = try await AgreeingEngine(NIOSSHEngine()).connect(
                to: hop(port: server.port, credential: .privateKey(try decodedKey("ed25519"))), forwardingTo: target)
        }
        #expect(message?.hasSuffix("this build does not include berrydb-ssh-supervisor.") == true,
                "got \(String(describing: message))")
    }

    @Test func aServerWithNoAlgorithmInCommonFailsAPasswordSignInSayingWhy() async throws {
        let server = try await ScriptedServer(sending: ScriptedServer.rsaOnlyHandshake())
        defer { Task { await server.close() } }
        let fallback = RecordingFallback()
        let message = await connectionFailure {
            _ = try await AgreeingEngine(NIOSSHEngine(fallback: fallback)).connect(to: hop(port: server.port), forwardingTo: target)
        }
        #expect(message?.hasPrefix(
            "SSH: 127.0.0.1 offers no key exchange, host key or cipher algorithm the built-in SSH supports") == true,
            "got \(String(describing: message))")
        #expect(message?.hasSuffix("Sign in with a private key to connect through the system ssh instead.") == true)
        #expect(fallback.hops.withLockedValue { $0 }.isEmpty)
    }

    /// A server that accepts the connection and never speaks is given up
    /// on after the login timeout, and the connection is closed.
    @Test func aSilentServerTimesOutAndItsConnectionIsClosed() async throws {
        let server = try await ScriptedServer(sending: [])
        defer { Task { await server.close() } }
        let message = await connectionFailure {
            _ = try await AgreeingEngine(NIOSSHEngine(loginTimeout: .milliseconds(300))).connect(
                to: hop(port: server.port), forwardingTo: target)
        }
        #expect(message == "SSH: 127.0.0.1:\(server.port) did not complete the SSH handshake and sign-in in time")
        try await waitUntil { server.closed == 1 }
        #expect(server.closed == 1)
    }

    /// SwiftNIO SSH does not pass `channelInactive` on, so a server that
    /// closes during the handshake must still end the sign-in, with an
    /// error saying so, not at the login timeout or never. The message
    /// shows which: the login timeout reports that the sign-in did not
    /// complete in time, and a sign-in that never ends trips the suite's
    /// time limit. No wall-clock bound is checked, because each await here
    /// can wait 40 s or more for a thread of the cooperative pool when the
    /// whole suite runs in one process on a 3-vCPU CI runner.
    @Test(arguments: [[UInt8](), Array("SSH-2.0-OpenSSH_9.9\r\n".utf8)])
    func aServerThatClosesDuringTheHandshakeIsReported(sending bytes: [UInt8]) async throws {
        let server = try await ScriptedServer(sending: bytes, thenClose: true)
        defer { Task { await server.close() } }
        let message = await connectionFailure {
            _ = try await AgreeingEngine(NIOSSHEngine(loginTimeout: .minutes(10))).connect(
                to: hop(port: server.port), forwardingTo: target)
        }
        #expect(message == "SSH: 127.0.0.1:\(server.port) closed the connection before the sign-in completed")
    }

    @Test func aRefusedConnectionIsAConnectionFailure() async throws {
        let server = try await ScriptedServer(sending: [])
        let port = server.port
        await server.close()
        let message = await connectionFailure {
            _ = try await AgreeingEngine(NIOSSHEngine()).connect(to: hop(port: port), forwardingTo: target)
        }
        #expect(message?.hasPrefix("SSH: ") == true, "got \(String(describing: message))")
    }

    /// Keepalives go out while the server is idle and are answered; once
    /// the server stops answering, the connection ends after the allowed
    /// number of missed replies and says so through `onDisconnect`, with
    /// the missed keepalives as the reason.
    ///
    /// Ten keepalives may go unanswered, so the connection survives the
    /// server's event loop pausing for up to a second: with two, a run of
    /// the BerryTunnel suites next to the Docker test servers ended the
    /// live connection after a pause of a few hundred milliseconds. The
    /// server runs on an event loop of its own, so no other test's work on
    /// a shared loop can pause it (`aSilentJumpHostEndsTheTunnelThroughItsKeepalives`).
    @Test func keepalivesKeepAnIdleConnectionAndEndADeadOne() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let server = try await LoopbackSSHServer.start(group: group)
        defer {
            Task {
                await server.close()
                try? await group.shutdownGracefully()
            }
        }
        let keepAlive = SSHKeepAlive(interval: .milliseconds(100), maxMissed: 10)
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(
            to: hop(port: server.port, keepAlive: keepAlive), forwardingTo: target)
        let ended = NIOLockedValueBox(0)
        transport.onDisconnect { ended.withLockedValue { $0 += 1 } }

        try await waitUntil { server.cancelForwardRequests >= 2 }
        #expect(server.cancelForwardRequests >= 2)
        #expect(transport.isConnected)
        #expect(ended.withLockedValue { $0 } == 0)

        await server.stopResponding()
        try await waitUntil { ended.withLockedValue { $0 } == 1 }
        #expect(ended.withLockedValue { $0 } == 1)
        #expect(!transport.isConnected)
        #expect(transport.endReason == .keepAliveUnanswered)
        await transport.close()
        #expect(ended.withLockedValue { $0 } == 1)
    }

    /// A probe does not wait for the keepalives, here an hour apart: a
    /// server that answers keeps its connection, and one that does not loses
    /// it within the probe's limit.
    @Test func aProbeEndsOnlyAConnectionWhoseServerIsGone() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let server = try await LoopbackSSHServer.start(group: group)
        defer {
            Task {
                await server.close()
                try? await group.shutdownGracefully()
            }
        }
        let keepAlive = SSHKeepAlive(interval: .seconds(3600), maxMissed: 3, probeLimit: .seconds(2))
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(
            to: hop(port: server.port, keepAlive: keepAlive), forwardingTo: target)
        transport.probe()
        try await waitUntil { server.cancelForwardRequests == 1 }
        #expect(server.cancelForwardRequests == 1)
        #expect(transport.isConnected)

        await server.stopResponding()
        // The answer to the first probe can still arrive after the next one,
        // so ask again, but not before that one has had its time.
        var asked = ContinuousClock.now
        transport.probe()
        try await waitUntil {
            if ContinuousClock.now - asked > .seconds(4) {
                asked = .now
                transport.probe()
            }
            return !transport.isConnected
        }
        #expect(!transport.isConnected)
        #expect(transport.endReason == .keepAliveUnanswered)
        await transport.close()
    }

    /// Whoever takes over the server's address while the tunnel is down gets
    /// no sign-in: the host key is checked first, and the tries stop there.
    @Test func aServerWithAnotherKeyAfterADropGetsNoSignIn() async throws {
        let server = try await LoopbackSSHServer.start()
        let knownHosts = makeIsolatedKnownHosts()
        let ssh = SSHConfig(
            host: "127.0.0.1", port: server.port, username: LoopbackSSHServer.username,
            password: LoopbackSSHServer.password, acceptsNewHostKeys: true)
        let tunnel = try await SSHTunnel.open(
            ssh, targetHost: target.host, targetPort: target.port, knownHosts: knownHosts)
        let pinned = knownHosts.storedFingerprint(host: "127.0.0.1", port: server.port)
        await server.close()
        let impostor = try await LoopbackSSHServer.start(port: server.port)
        defer { Task { await impostor.close() } }

        var last = tunnel.status
        for await status in tunnel.statuses() {
            last = status
            if status.phase == .stopped(.refused) { break }
        }
        #expect(last.phase == .stopped(.refused))
        #expect(impostor.signInRequests == 0)
        #expect(knownHosts.storedFingerprint(host: "127.0.0.1", port: server.port) == pinned)
        await tunnel.close()
    }

    /// A tunnel that signs in again while the server is still closing its
    /// connections finds the port closed. Otherwise it would stay connected
    /// to a server that has closed.
    @Test func aServerThatClosesKeepsNoConnectionMadeMeanwhile() async throws {
        let server = try await LoopbackSSHServer.start()
        let ssh = SSHConfig(
            host: "127.0.0.1", port: server.port, username: LoopbackSSHServer.username,
            password: LoopbackSSHServer.password, acceptsNewHostKeys: true)
        let tunnel = try await SSHTunnel.open(
            ssh, targetHost: target.host, targetPort: target.port, knownHosts: makeIsolatedKnownHosts())
        let triedAgain = NIOLockedValueBox(false)
        try await server.withSSHHandler { _, connection in
            try connection.pipeline.syncOperations.addHandler(CloseReportedLate {
                try? await waitUntil { !tunnel.status.isConnected }
                tunnel.tryNow()
                try? await waitUntil { tunnel.status.phase != .connecting }
                triedAgain.withLockedValue { $0 = true }
            })
            return connection.eventLoop.makeSucceededVoidFuture()
        }

        await server.close()
        #expect(triedAgain.withLockedValue { $0 })
        #expect(!tunnel.isConnected)
        #expect(server.openConnections == 0)
        await tunnel.close()
    }

    /// Two databases behind one SSH server share its connection, which ends
    /// with the last of them.
    @Test func aSecondTunnelToTheSameServerNeedsNoSignIn() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let ssh = SSHConfig(
            host: "127.0.0.1", port: server.port, username: LoopbackSSHServer.username,
            password: LoopbackSSHServer.password, acceptsNewHostKeys: true)
        let first = try await SSHTunnel.open(ssh, targetHost: "one.internal", targetPort: 1, knownHosts: knownHosts)
        let signIns = server.signInRequests
        let second = try await SSHTunnel.open(ssh, targetHost: "two.internal", targetPort: 2, knownHosts: knownHosts)
        #expect(server.signInRequests == signIns)
        #expect(server.openConnections == 1)

        await first.close()
        #expect(second.isConnected)
        await second.close()
        try await waitUntil { server.openConnections == 0 }
        #expect(server.openConnections == 0)
    }

    /// `localhost` names ::1 and 127.0.0.1, and the server listens on IPv4
    /// only. The bootstrap's Happy Eyeballs runs the channel initializer for
    /// each address it tries (`HappyEyeballsConnector` in NIOPosix), so the
    /// refused IPv6 attempt closes a pipeline of its own; the sign-in of the
    /// IPv4 connection that wins must not end with it.
    @Test func aNameWithAnAddressNobodyListensOnSignsInThroughTheOther() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(
            to: hop(host: "localhost", port: server.port), forwardingTo: target)
        #expect(transport.isConnected)
        await transport.close()
    }

    /// The login timeout counts from the TCP connection: the handler is in
    /// the pipeline before the connect starts, and a slow connect has a
    /// timeout of its own.
    @Test func theLoginTimeoutStartsOnceTheConnectionIsUp() throws {
        let channel = EmbeddedChannel()
        let signedIn = channel.eventLoop.makePromise(of: Void.self)
        let failure = NIOLockedValueBox<(any Error)?>(nil)
        signedIn.futureResult.whenFailure { error in failure.withLockedValue { $0 = error } }
        try channel.pipeline.syncOperations.addHandler(SignInHandler(signedIn: signedIn, timeout: .seconds(30)))

        channel.embeddedEventLoop.advanceTime(by: .seconds(40))
        #expect(failure.withLockedValue { $0 } == nil)

        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 22)).wait()
        channel.embeddedEventLoop.advanceTime(by: .seconds(29))
        #expect(failure.withLockedValue { $0 } == nil)
        channel.embeddedEventLoop.advanceTime(by: .seconds(1))
        #expect(failure.withLockedValue { $0 } is SignInTimedOut)
        #expect(!channel.isActive)
    }

    /// The connect timeout of a channel to the next server runs from when
    /// the handler is added to the unopened channel, on the loop's clock.
    @Test func theConnectTimeoutEndsAChannelThatNeverOpens() throws {
        let channel = EmbeddedChannel()
        let signedIn = channel.eventLoop.makePromise(of: Void.self)
        let failure = NIOLockedValueBox<(any Error)?>(nil)
        signedIn.futureResult.whenFailure { error in failure.withLockedValue { $0 = error } }
        try channel.pipeline.syncOperations.addHandler(
            SignInHandler(signedIn: signedIn, timeout: .seconds(30), connectTimeout: .milliseconds(200)))

        channel.embeddedEventLoop.advanceTime(by: .milliseconds(199))
        #expect(failure.withLockedValue { $0 } == nil)
        channel.embeddedEventLoop.advanceTime(by: .milliseconds(1))
        #expect(failure.withLockedValue { $0 } is SignInConnectTimedOut)
    }

    /// An open answered within the connect timeout ends it, and the login
    /// timeout runs from then.
    @Test func anOpenAnsweredInTimeIsHeldToTheLoginTimeoutInstead() throws {
        let channel = EmbeddedChannel()
        let signedIn = channel.eventLoop.makePromise(of: Void.self)
        let failure = NIOLockedValueBox<(any Error)?>(nil)
        signedIn.futureResult.whenFailure { error in failure.withLockedValue { $0 = error } }
        try channel.pipeline.syncOperations.addHandler(
            SignInHandler(signedIn: signedIn, timeout: .seconds(30), connectTimeout: .milliseconds(200)))

        channel.embeddedEventLoop.advanceTime(by: .milliseconds(150))
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 22)).wait()
        // 30.05 s after the handler was added, so a login timeout counted
        // from there would already have fired.
        channel.embeddedEventLoop.advanceTime(by: .milliseconds(29_900))
        #expect(failure.withLockedValue { $0 } == nil)
        channel.embeddedEventLoop.advanceTime(by: .milliseconds(100))
        #expect(failure.withLockedValue { $0 } is SignInTimedOut)
    }

    /// SwiftNIO SSH stops parsing after a transport error and leaves the
    /// close to the pipeline (`NIOSSHHandler.channelRead` at 0.15.5). The
    /// length field of 0xFFFFFFFF exceeds its largest encrypted packet, so
    /// the first block already fails.
    @Test func aBrokenStreamAfterSignInEndsTheConnection() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(to: hop(port: server.port), forwardingTo: target)
        let ended = NIOLockedValueBox(0)
        transport.onDisconnect { ended.withLockedValue { $0 += 1 } }

        try await server.sendBeneathSSH([UInt8](repeating: 0xFF, count: 16))
        try await waitUntil { ended.withLockedValue { $0 } == 1 }
        #expect(ended.withLockedValue { $0 } == 1)
        #expect(!transport.isConnected)
        #expect(transport.endReason == .connectionClosed)
        await transport.close()
    }

    /// A tunnel only opens channels toward the server, so one the server
    /// opens toward it is refused, as OpenSSH's client refuses channel
    /// types it did not ask for, and the connection stays up.
    @Test func aChannelTheServerOpensIsRefused() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(to: hop(port: server.port), forwardingTo: target)
        await #expect(throws: NIOSSHError.self) {
            try await server.openSessionChannelTowardClient()
        }
        #expect(transport.isConnected)
        await transport.close()
    }

    @Test func closeEndsTheConnectionAndSignalsOnce() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(to: hop(port: server.port), forwardingTo: target)
        let ended = NIOLockedValueBox(0)
        transport.onDisconnect { ended.withLockedValue { $0 += 1 } }
        await transport.close()
        try await waitUntil { ended.withLockedValue { $0 } == 1 }
        #expect(!transport.isConnected)
        #expect(ended.withLockedValue { $0 } == 1)
    }
}

/// Three in-process servers in a row: `edge` is reached over TCP, routes
/// `middle.internal:22` to `middle`, which routes `final.internal:22` to
/// `final`, whose direct-tcpip channels stand in for the target.
private struct Chain {
    let edge: LoopbackSSHServer
    let middle: LoopbackSSHServer
    let final: LoopbackSSHServer

    static func start(
        authorizedKeys: [NIOSSHPublicKey] = [], middlePort: Int? = nil,
        group: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    ) async throws -> Chain {
        let final = try await LoopbackSSHServer.start(authorizedKeys: authorizedKeys, group: group)
        let middle = try await LoopbackSSHServer.start(
            authorizedKeys: authorizedKeys, routes: ["final.internal:22": final.port], group: group)
        let edge = try await LoopbackSSHServer.start(
            authorizedKeys: authorizedKeys, routes: ["middle.internal:22": middlePort ?? middle.port], group: group)
        return Chain(edge: edge, middle: middle, final: final)
    }

    func close() async {
        await edge.close()
        await middle.close()
        await final.close()
    }
}

/// The in-process engine through jump hosts: each next server's SSH
/// session runs over a direct-tcpip channel of the server before it.
///
/// The time limit only catches a hang. On a 3-vCPU CI runner, with the
/// whole suite in one process, a test here has waited about 48 s for
/// threads of the cooperative pool before doing any work of its own.
@Suite("SwiftNIO SSH engine through jump hosts", .timeLimit(.minutes(5)))
struct NIOSSHJumpHostTests {
    private func jumps(
        _ chain: Chain, credential: SSHCredential = .password(LoopbackSSHServer.password),
        knownHosts: KnownHostsStore
    ) -> [SSHHop] {
        [
            hop(port: chain.edge.port, credential: credential, knownHosts: knownHosts),
            hop(host: "middle.internal", port: 22, credential: credential, knownHosts: knownHosts),
        ]
    }

    private func finalHop(
        credential: SSHCredential = .password(LoopbackSSHServer.password), knownHosts: KnownHostsStore
    ) -> SSHHop {
        hop(host: "final.internal", port: 22, credential: credential, knownHosts: knownHosts)
    }

    /// Each new server of a route is asked about by its own name, and
    /// nothing is signed in to beyond the servers agreed to.
    @Test func eachNewServerOfARouteIsAskedAboutInTurn() async throws {
        let chain = try await Chain.start()
        defer { Task { await chain.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let servers = [chain.edge, chain.middle, chain.final]
        for (index, expected) in ["127.0.0.1:\(chain.edge.port)", "middle.internal:22", "final.internal:22"].enumerated() {
            do {
                _ = try await NIOSSHEngine().connect(
                    through: jumps(chain, knownHosts: knownHosts), to: finalHop(knownHosts: knownHosts),
                    forwardingTo: target)
                Issue.record("connected through a server nobody agreed to")
            } catch let DriverError.sshHostKeyUnknown(host, port, _, fingerprint, _) {
                #expect("\(host):\(port)" == expected)
                #expect(fingerprint == KnownHostsStore.fingerprint(of: servers[index].hostKey.publicKey))
                #expect(servers[index...].allSatisfy { $0.signInRequests == 0 })
                knownHosts.trust(host: host, port: port, fingerprint: fingerprint)
            }
        }
        let transport = try await NIOSSHEngine().connect(
            through: jumps(chain, knownHosts: knownHosts), to: finalHop(knownHosts: knownHosts), forwardingTo: target)
        #expect(transport.algorithms.map(\.server)
            == ["127.0.0.1:\(chain.edge.port)", "middle.internal:22", "final.internal:22"])
        await transport.close()
    }

    @Test func twoJumpHostsReachTheTargetAndEachHostKeyIsPinnedOnItsOwn() async throws {
        let chain = try await Chain.start()
        defer { Task { await chain.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        // Agreed to beforehand, so that one connect opens each channel once.
        for (host, port, server) in [
            ("127.0.0.1", chain.edge.port, chain.edge), ("middle.internal", 22, chain.middle),
            ("final.internal", 22, chain.final),
        ] {
            let fingerprint = try #require(KnownHostsStore.fingerprint(of: server.hostKey.publicKey))
            knownHosts.trust(host: host, port: port, fingerprint: fingerprint)
        }
        let tunnel = try await SSHTunnel.open(
            jumps: jumps(chain, knownHosts: knownHosts), hop: finalHop(knownHosts: knownHosts),
            targetHost: target.host, targetPort: target.port, engine: NIOSSHEngine())

        let greeting = try await readToEndThenReply(port: tunnel.localPort, reply: "ack")
        #expect(greeting == LoopbackSSHServer.greeting(host: "db.internal", port: 5432))
        try await waitUntil { chain.final.receivedData == "ack" }
        #expect(chain.final.receivedData == "ack")
        #expect(chain.edge.requestedTargets == ["middle.internal:22"])
        #expect(chain.middle.requestedTargets == ["final.internal:22"])
        #expect(chain.final.requestedTargets == ["db.internal:5432"])
        #expect(knownHosts.storedKey(host: "127.0.0.1", port: chain.edge.port)
            == SSHHostPublicKey(chain.edge.hostKey.publicKey))
        #expect(knownHosts.storedKey(host: "middle.internal", port: 22)
            == SSHHostPublicKey(chain.middle.hostKey.publicKey))
        #expect(knownHosts.storedKey(host: "final.internal", port: 22)
            == SSHHostPublicKey(chain.final.hostKey.publicKey))
        await tunnel.close()
    }

    /// Each hop's channel window is replenished on its own, so megabytes
    /// cross only if every nested window keeps moving.
    @Test func megabytesCrossTwoJumpHostsIntact() async throws {
        let chain = try await Chain.start()
        defer { Task { await chain.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let tunnel = try await SSHTunnel.open(
            jumps: jumps(chain, knownHosts: knownHosts), hop: finalHop(knownHosts: knownHosts),
            targetHost: target.host, targetPort: target.port, engine: AgreeingEngine(NIOSSHEngine()))
        let payload = String(repeating: "0123456789abcdef", count: 512 * 1024)
        _ = try await readToEndThenReply(port: tunnel.localPort, reply: payload)
        try await waitUntil { chain.final.receivedData.utf8.count == payload.utf8.count }
        #expect(chain.final.receivedData == payload)
        await tunnel.close()
    }

    @Test func aKeySignsInToEveryHop() async throws {
        let key = try decodedKey("ed25519")
        let chain = try await Chain.start(authorizedKeys: [try NIOSSHEngine.signingKey(key).publicKey])
        defer { Task { await chain.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(
            through: jumps(chain, credential: .privateKey(key), knownHosts: knownHosts),
            to: finalHop(credential: .privateKey(key), knownHosts: knownHosts), forwardingTo: target)
        #expect(transport.isConnected)
        await transport.close()
    }

    @Test func aRefusedSignInNamesTheHostAndClosesTheHopsBeforeIt() async throws {
        let chain = try await Chain.start()
        defer { Task { await chain.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let message = await connectionFailure {
            _ = try await AgreeingEngine(NIOSSHEngine()).connect(
                through: jumps(chain, knownHosts: knownHosts),
                to: finalHop(credential: .password("wrong"), knownHosts: knownHosts), forwardingTo: target)
        }
        #expect(message == "SSH, SSH host (final.internal:22): the server did not accept the password for tester")
        try await waitUntil { chain.edge.openConnections == 0 }
        #expect(chain.edge.openConnections == 0)
    }

    @Test func aHostTheJumpHostCannotReachIsNamed() async throws {
        let unused = try await ScriptedServer(sending: [])
        let closedPort = unused.port
        await unused.close()
        let chain = try await Chain.start(middlePort: closedPort)
        defer { Task { await chain.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let message = await connectionFailure {
            _ = try await AgreeingEngine(NIOSSHEngine()).connect(
                through: jumps(chain, knownHosts: knownHosts), to: finalHop(knownHosts: knownHosts),
                forwardingTo: target)
        }
        #expect(message == "SSH, jump host 2 (middle.internal:22): jump host 1 (127.0.0.1:\(chain.edge.port)) "
            + "could not open a connection to it")
        try await waitUntil { chain.edge.openConnections == 0 }
        #expect(chain.edge.openConnections == 0)
    }

    /// A jump host that has not answered the open of the channel to the
    /// next server, as sshd does not until its own connect completes, is
    /// held to the connect timeout like a TCP connect, whether that next
    /// server is another jump host or the SSH host.
    ///
    /// The edge refuses the open 5 s after it arrives, so the message tells
    /// which fired first: the connect timeout's own, which nothing else
    /// raises for a hop reached through a channel, or the refusal's. A
    /// connect timeout of 5 s or more, the 15 s default included, or none at
    /// all ends with the refusal's message. Both timers run on event loops,
    /// so no wait for a thread of Swift's cooperative pool changes which
    /// fires first; a time taken here would include those waits, and the
    /// cooperative pool is starved for 40-55 s in the combined CI test
    /// process, where 3.8 to 4.1 s were measured for a 200 ms timeout.
    /// The timeout is 2 s rather than 200 ms: with 200 ms, a run of the
    /// tunnel suites timed out before the edge had recorded the open, as
    /// an event loop paused for longer than that. The login timeout is far
    /// beyond the refusal, so it cannot end the attempt first.
    @Test(arguments: [true, false])
    func aJumpHostThatNeverAnswersTheOpenTimesOut(nextIsAJumpHost: Bool) async throws {
        let edge = try await LoopbackSSHServer.start(unansweredRoutes: ["middle.internal:22": .seconds(5)])
        defer { Task { await edge.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let engine = AgreeingEngine(NIOSSHEngine(connectTimeout: .seconds(2), loginTimeout: .minutes(10)))
        let first = hop(port: edge.port, knownHosts: knownHosts)
        let middle = hop(host: "middle.internal", port: 22, knownHosts: knownHosts)
        let message = await connectionFailure {
            if nextIsAJumpHost {
                _ = try await engine.connect(
                    through: [first, middle], to: finalHop(knownHosts: knownHosts), forwardingTo: target)
            } else {
                _ = try await engine.connect(through: [first], to: middle, forwardingTo: target)
            }
        }
        let label = nextIsAJumpHost ? "jump host 2" : "SSH host"
        #expect(message == "SSH, \(label) (middle.internal:22): connecting to middle.internal:22 timed out")
        try await waitUntil { edge.requestedTargets == ["middle.internal:22"] }
        #expect(edge.requestedTargets == ["middle.internal:22"])
        try await waitUntil { edge.openConnections == 0 }
        #expect(edge.openConnections == 0)
    }

    /// The jump host opens the connection to the next server, so an
    /// interface zone of this Mac on that server's address is refused
    /// before anything connects: the jump host here does not even listen.
    @Test func aZoneBehindAJumpHostIsRefusedBeforeAnythingConnects() async throws {
        let unused = try await ScriptedServer(sending: [])
        let closedPort = unused.port
        await unused.close()
        let knownHosts = makeIsolatedKnownHosts()
        let message = await connectionFailure {
            _ = try await AgreeingEngine(NIOSSHEngine()).connect(
                through: [hop(port: closedPort, knownHosts: knownHosts)],
                to: hop(host: "fe80::1%en0", port: 22, knownHosts: knownHosts), forwardingTo: target)
        }
        #expect(message == "SSH, SSH host (fe80::1%en0:22): the interface zone %en0 means something only on "
            + "this Mac, and jump host 1 (127.0.0.1:\(closedPort)) connects to this address; remove the zone")
    }

    /// The pin of each hop is its own: a changed key behind the first jump
    /// host reports that host, and the first host's pin is kept.
    @Test func aChangedKeyBehindAJumpHostNamesThatHost() async throws {
        let chain = try await Chain.start()
        defer { Task { await chain.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let other = try #require(KnownHostsStore.fingerprint(of: NIOSSHPrivateKey(ed25519Key: .init()).publicKey))
        knownHosts.trust(host: "middle.internal", port: 22, fingerprint: other)
        do {
            _ = try await AgreeingEngine(NIOSSHEngine()).connect(
                through: jumps(chain, knownHosts: knownHosts), to: finalHop(knownHosts: knownHosts),
                forwardingTo: target)
            Issue.record("connected through a changed host key")
        } catch let DriverError.sshHostKeyChanged(host, port, stored, presented) {
            #expect(host == "middle.internal" && port == 22)
            #expect(stored == other)
            #expect(presented == KnownHostsStore.fingerprint(of: chain.middle.hostKey.publicKey))
        }
        #expect(knownHosts.storedKey(host: "127.0.0.1", port: chain.edge.port)
            == SSHHostPublicKey(chain.edge.hostKey.publicKey))
        #expect(knownHosts.storedFingerprint(host: "middle.internal", port: 22) == other)
        try await waitUntil { chain.edge.openConnections == 0 }
        #expect(chain.edge.openConnections == 0)
    }

    /// A server in the middle of the route with no algorithm in common
    /// sends the whole route to the system ssh, which connects every hop
    /// again itself.
    @Test func aHopWithNoAlgorithmInCommonSendsTheWholeRouteToTheFallback() async throws {
        let key = try decodedKey("ed25519")
        let legacy = try await ScriptedServer(sending: ScriptedServer.rsaOnlyHandshake())
        defer { Task { await legacy.close() } }
        let edge = try await LoopbackSSHServer.start(
            authorizedKeys: [try NIOSSHEngine.signingKey(key).publicKey], routes: ["legacy.internal:22": legacy.port])
        defer { Task { await edge.close() } }
        let fallback = RecordingFallback()
        let knownHosts = makeIsolatedKnownHosts()
        await #expect(throws: RecordingFallback.Reached.self) {
            _ = try await AgreeingEngine(NIOSSHEngine(fallback: fallback)).connect(
                through: [hop(port: edge.port, credential: .privateKey(key), knownHosts: knownHosts)],
                to: hop(host: "legacy.internal", port: 22, credential: .privateKey(key), knownHosts: knownHosts),
                forwardingTo: target)
        }
        #expect(fallback.hops.withLockedValue { $0 } == ["127.0.0.1:\(edge.port)", "legacy.internal:22"])
        try await waitUntil { edge.openConnections == 0 }
        #expect(edge.openConnections == 0)
    }

    /// The system ssh never signs in with a password, so a route with one
    /// stays on the in-process engine and says which host needs a key.
    @Test func aHopWithNoAlgorithmInCommonOnARouteWithAPasswordSaysWhichHost() async throws {
        let key = try decodedKey("ed25519")
        let legacy = try await ScriptedServer(sending: ScriptedServer.rsaOnlyHandshake())
        defer { Task { await legacy.close() } }
        let edge = try await LoopbackSSHServer.start(routes: ["legacy.internal:22": legacy.port])
        defer { Task { await edge.close() } }
        let fallback = RecordingFallback()
        let knownHosts = makeIsolatedKnownHosts()
        let message = await connectionFailure {
            _ = try await AgreeingEngine(NIOSSHEngine(fallback: fallback)).connect(
                through: [hop(port: edge.port, knownHosts: knownHosts)],
                to: hop(host: "legacy.internal", port: 22, credential: .privateKey(key), knownHosts: knownHosts),
                forwardingTo: target)
        }
        #expect(message?.hasPrefix("SSH, SSH host (legacy.internal:22): legacy.internal offers no key exchange") == true,
                "got \(String(describing: message))")
        #expect(message?.hasSuffix(
            "The system ssh signs in with private keys only, and jump host 1 (127.0.0.1:\(edge.port)) signs in with a password.")
            == true, "got \(String(describing: message))")
        #expect(fallback.hops.withLockedValue { $0 }.isEmpty)
    }

    @Test func closingEndsEveryHopAndSignalsOnce() async throws {
        let chain = try await Chain.start()
        defer { Task { await chain.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(
            through: jumps(chain, knownHosts: knownHosts), to: finalHop(knownHosts: knownHosts), forwardingTo: target)
        let ended = NIOLockedValueBox(0)
        transport.onDisconnect { ended.withLockedValue { $0 += 1 } }
        #expect(chain.edge.openConnections == 1)
        await transport.close()
        try await waitUntil { ended.withLockedValue { $0 } == 1 && chain.edge.openConnections == 0 }
        #expect(ended.withLockedValue { $0 } == 1)
        #expect(chain.edge.openConnections == 0)
        #expect(!transport.isConnected)
    }

    /// The last server dropping its connection ends the tunnel, and the
    /// jump hosts' connections with it.
    @Test func theLastServerDroppingEndsTheJumpConnectionsToo() async throws {
        let chain = try await Chain.start()
        defer { Task { await chain.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(
            through: jumps(chain, knownHosts: knownHosts), to: finalHop(knownHosts: knownHosts), forwardingTo: target)
        let ended = NIOLockedValueBox(0)
        transport.onDisconnect { ended.withLockedValue { $0 += 1 } }
        await chain.final.close()
        try await waitUntil { ended.withLockedValue { $0 } == 1 && chain.edge.openConnections == 0 }
        #expect(ended.withLockedValue { $0 } == 1)
        #expect(chain.edge.openConnections == 0)
        #expect(!transport.isConnected)
    }

    /// The first jump host dropping ends the tunnel as well.
    @Test func theFirstJumpHostDroppingEndsTheTunnel() async throws {
        let chain = try await Chain.start()
        defer { Task { await chain.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(
            through: jumps(chain, knownHosts: knownHosts), to: finalHop(knownHosts: knownHosts), forwardingTo: target)
        let ended = NIOLockedValueBox(0)
        transport.onDisconnect { ended.withLockedValue { $0 += 1 } }
        await chain.edge.close()
        try await waitUntil { ended.withLockedValue { $0 } == 1 }
        #expect(ended.withLockedValue { $0 } == 1)
        #expect(!transport.isConnected)
    }

    /// Keepalives run on every hop: a jump host that stops answering ends
    /// the tunnel even while the servers behind it are still there.
    /// Keepalives may go unanswered for five seconds on every hop, so a hop
    /// survives its server pausing for about that long.
    ///
    /// The servers run on an event loop of their own. On the shared loops,
    /// a 3-vCPU CI runner reported `NIOSSHError.tcpShutdown` for jump host
    /// 2 or for the last server. The likely cause, measured locally but not
    /// on the runner: the stand-in target of another test held a loop for
    /// seconds while it built its payload, a server of this chain on that
    /// loop answered no keepalive meanwhile, and the hop before ended while
    /// the next one signed in over it. Holding the edge's loop for 2.3 s
    /// against a budget of one second gives the same errors. A client loop
    /// held up costs at most one missed keepalive: `KeepAliveHandler`
    /// schedules its next check only when a check has run, so the check
    /// that falls due during the hold runs once, and the loop reads the
    /// reply before the next one. Holding every shared loop twice for
    /// 2.3 s, during and after the sign-in, against a budget of one second,
    /// left the route up.
    @Test func aSilentJumpHostEndsTheTunnelThroughItsKeepalives() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let chain = try await Chain.start(group: group)
        defer {
            Task {
                await chain.close()
                try? await group.shutdownGracefully()
            }
        }
        let knownHosts = makeIsolatedKnownHosts()
        // A hop asks only after an interval in which nothing arrived on its
        // connection, and the edge's connection carries the inner hops'
        // keepalives and replies too. With 200 ms on every hop that traffic
        // kept the edge from asking in its first two intervals on each of
        // twelve measured runs, and one full run saw no ask from it within
        // a wait of 60 s. The inner hops ask less often than the edge, so the
        // edge's connection has quiet intervals.
        let edgeKeepAlive = SSHKeepAlive(interval: .milliseconds(200), maxMissed: 25)
        let innerKeepAlive = SSHKeepAlive(interval: .seconds(1), maxMissed: 5)
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(
            through: [
                hop(port: chain.edge.port, knownHosts: knownHosts, keepAlive: edgeKeepAlive),
                hop(host: "middle.internal", port: 22, knownHosts: knownHosts, keepAlive: innerKeepAlive),
            ],
            to: hop(host: "final.internal", port: 22, knownHosts: knownHosts, keepAlive: innerKeepAlive),
            forwardingTo: target)
        let ended = NIOLockedValueBox(0)
        transport.onDisconnect { ended.withLockedValue { $0 += 1 } }
        try await waitUntil {
            chain.edge.cancelForwardRequests >= 1 && chain.final.cancelForwardRequests >= 1
        }
        #expect(chain.edge.cancelForwardRequests >= 1)
        #expect(chain.final.cancelForwardRequests >= 1)
        #expect(transport.isConnected)

        await chain.edge.stopResponding()
        try await waitUntil { ended.withLockedValue { $0 } == 1 }
        #expect(ended.withLockedValue { $0 } == 1)
        await transport.close()
    }
}
