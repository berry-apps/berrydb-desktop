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

/// What the tunnel relies on in swift-nio-ssh at the pinned revision, each
/// a fix 0.15.5 does not have, and one defect the tunnel works around. The
/// tests of the fixes fail against 0.15.5, so a change of the pin that loses
/// one of them fails here before the tunnel code that no longer works around
/// it misbehaves. The test of the defect is a known issue, which fails once
/// the pinned revision no longer has it and names the workaround to remove.
@Suite("swift-nio-ssh behaviour the tunnel relies on", .timeLimit(.minutes(1)))
struct SwiftNIOSSHBehaviourTests {
    /// A CHANNEL_EOF sent after the server's own is accepted, so
    /// `GlueHandler` can end a channel's output without first taking the
    /// reads that may hold the server's EOF. 0.15.5 fails the close with
    /// "Sent EOF out of sequence" and the channel with it.
    @Test func anEOFAfterTheServersIsAccepted() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(to: hop(port: server.port), forwardingTo: target)
        let outputClosed = NIOLockedValueBox<Result<Void, any Error>?>(nil)
        let failures = NIOLockedValueBox([String]())
        // The stand-in target sends its greeting and its CHANNEL_EOF as the
        // channel opens; the client's own EOF follows the server's.
        try await transport.openChannel(to: target) { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(
                    EOFAfterThePeers(outputClosed: outputClosed, failures: failures))
            }
        }
        try await waitUntil { outputClosed.withLockedValue { $0 } != nil }
        let result = try #require(outputClosed.withLockedValue { $0 })
        #expect(throws: Never.self) { try result.get() }
        #expect(failures.withLockedValue { $0 }.isEmpty)
        await transport.close()
    }

    /// `NIOSSHHandler` passes `channelInactive` on, so a handler behind it,
    /// such as `SignInHandler`, sees the connection end as it ends. 0.15.5
    /// does not pass it on.
    @Test func channelInactivePassesThroughTheSSHHandler() throws {
        let inactive = InactiveRecorder()
        let configuration = SSHClientConfiguration(
            userAuthDelegate: SingleOfferAuthentication(
                username: LoopbackSSHServer.username, offer: .password(.init(password: LoopbackSSHServer.password))),
            serverAuthDelegate: PinnedHostKeyValidator(store: makeIsolatedKnownHosts(), host: "bastion", port: 22))
        let channel = EmbeddedChannel()
        try channel.pipeline.syncOperations.addHandlers([
            NIOSSHHandler(role: .client(configuration), allocator: channel.allocator, inboundChildChannelInitializer: nil),
            inactive,
        ])
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 22)).wait()
        try channel.close().wait()
        #expect(inactive.count == 1)
    }

    /// A write queued on a channel when it closes fails, the close
    /// completes once the server answers, and a second close completes with
    /// it. 0.15.5 sends the queued write after CHANNEL_CLOSE, which errors
    /// the channel and leaves the second close pending for good. The
    /// sequence is the one a sign-in over a jump host's channel runs into
    /// when its key exchange fails: `NIOSSHHandler` writes its KEXINIT in
    /// `channelRead`, `CloseOnErrorHandler` closes the channel on the error
    /// from the same read, and `channelReadComplete` flushes the write.
    @Test func aCloseWithAWriteQueuedCompletesAndSoDoesTheNextOne() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(to: hop(port: server.port), forwardingTo: target)
        let child = NIOLockedValueBox<Channel?>(nil)
        try await transport.openChannel(to: target) { channel in
            child.withLockedValue { $0 = channel }
            return channel.eventLoop.makeSucceededVoidFuture()
        }
        let channel = try #require(child.withLockedValue { $0 })
        let outcomes = Outcomes()
        try await channel.eventLoop.submit {
            outcomes.track("write", channel.write(ByteBuffer(string: "queued")))
            outcomes.track("first close", channel.close())
            channel.flush()
            outcomes.track("second close", channel.close())
        }.get()

        try await waitUntil { outcomes.count == 3 }
        #expect(outcomes.count == 3, "\(outcomes.all)")
        #expect(outcomes["write"]?.failed == true, "\(outcomes.all)")
        #expect(outcomes["first close"]?.failed == false, "\(outcomes.all)")
        #expect(outcomes["second close"] != nil, "\(outcomes.all)")
        await transport.close()
    }

    /// A channel created while its connection is not writable stays not
    /// writable once the connection is writable again: `SSHChildChannel`
    /// copies the connection's writability when it is created, and nothing
    /// updates the copy (https://github.com/apple/swift-nio-ssh/issues/251).
    /// Once this known issue no longer occurs, the pinned revision has
    /// https://github.com/apple/swift-nio-ssh/pull/252 or another fix, and
    /// `SSHChannelOpenGate` can go.
    @Test func aChannelCreatedWhileTheConnectionIsNotWritableNeverBecomesWritable() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(to: hop(port: server.port), forwardingTo: target)
        let first = NIOLockedValueBox<Channel?>(nil)
        try await transport.openChannel(to: target) { channel in
            first.withLockedValue { $0 = channel }
            return channel.eventLoop.makeSucceededVoidFuture()
        }
        let uploading = try #require(first.withLockedValue { $0 })
        let connection = try #require(uploading.parent)

        // The server reads nothing, so most of a whole channel window, 8 MiB
        // for this server, stays queued in the client.
        await server.stopResponding()
        uploading.writeAndFlush(ByteBuffer(repeating: 0x30, count: 8 << 20), promise: nil)
        try await waitUntil { !connection.isWritable }
        try #require(!connection.isWritable)
        let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        let second = try await connection.eventLoop.submit { () -> EventLoopFuture<Channel> in
            let opened = connection.eventLoop.makePromise(of: Channel.self)
            let ssh = try connection.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
            let type = SSHChannelType.directTCPIP(.init(
                targetHost: target.host, targetPort: target.port, originatorAddress: originator))
            ssh.createChannel(opened, channelType: type) { channel, _ in
                channel.eventLoop.makeSucceededVoidFuture()
            }
            return opened.futureResult
        }.get()

        await server.resumeResponding()
        let created = try await second.get()
        try await waitUntil { connection.isWritable }
        // On the event loop, behind the turn that made the connection
        // writable and would have told its channels.
        let writable = try await connection.eventLoop.submit { (connection.isWritable, created.isWritable) }.get()
        #expect(writable.0)
        withKnownIssue("a channel keeps the writability its connection had at its creation") {
            #expect(writable.1)
        }
        await transport.close()
    }
}

/// Ends the channel's output once the server's CHANNEL_EOF has arrived, and
/// records how that went.
private final class EOFAfterThePeers: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer

    private let outputClosed: NIOLockedValueBox<Result<Void, any Error>?>
    private let failures: NIOLockedValueBox<[String]>

    init(outputClosed: NIOLockedValueBox<Result<Void, any Error>?>, failures: NIOLockedValueBox<[String]>) {
        self.outputClosed = outputClosed
        self.failures = failures
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event {
            let outputClosed = outputClosed
            context.close(mode: .output).whenComplete { result in
                outputClosed.withLockedValue { $0 = result }
            }
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        failures.withLockedValue { $0.append("\(error)") }
        context.fireErrorCaught(error)
    }
}

private final class InactiveRecorder: ChannelInboundHandler {
    typealias InboundIn = Any

    private(set) var count = 0

    func channelInactive(context: ChannelHandlerContext) {
        count += 1
        context.fireChannelInactive()
    }
}

/// The results of named futures, as they complete.
private final class Outcomes: Sendable {
    struct Outcome: CustomStringConvertible {
        let failed: Bool
        let description: String
    }

    private let box = NIOLockedValueBox([String: Outcome]())

    func track(_ name: String, _ future: EventLoopFuture<Void>) {
        future.whenComplete { [box] result in
            let outcome: Outcome
            switch result {
            case .success: outcome = Outcome(failed: false, description: "success")
            case .failure(let error): outcome = Outcome(failed: true, description: "\(error)")
            }
            box.withLockedValue { $0[name] = outcome }
        }
    }

    var count: Int { box.withLockedValue { $0.count } }
    var all: [String: Outcome] { box.withLockedValue { $0 } }
    subscript(name: String) -> Outcome? { box.withLockedValue { $0[name] } }
}

private let target = SSHForwardTarget(host: "db.internal", port: 5432)

private func hop(port: Int, knownHosts: KnownHostsStore = makeIsolatedKnownHosts()) -> SSHHop {
    SSHHop(
        host: "127.0.0.1", port: port, username: LoopbackSSHServer.username,
        credential: .password(LoopbackSSHServer.password), knownHosts: knownHosts)
}

/// Polls `condition` until it holds or `timeout` has passed. The timeout
/// only ends a wait that would otherwise never end: on a 3-vCPU CI runner,
/// with the whole suite in one process, the work a condition waits for can
/// itself wait 40 s or more for a thread of the cooperative pool.
private func waitUntil(timeout: Duration = .seconds(150), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
}
