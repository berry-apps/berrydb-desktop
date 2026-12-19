import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import Testing

@testable import BerryTunnel

private final class ReceivedBox: @unchecked Sendable {
    private let box = NIOLockedValueBox("")
    var received: String { box.withLockedValue { $0 } }
    func append(_ s: String) { box.withLockedValue { $0 += s } }
}

private final class CaptureHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let box: ReceivedBox
    init(box: ReceivedBox) { self.box = box }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        box.append(buffer.readString(length: buffer.readableBytes) ?? "")
    }
}

/// GlueHandler pumps bytes between two channels that "usually live on
/// DIFFERENT event loops" (GlueHandler.swift's own doc comment). This wires
/// exactly that topology — local side on one single-threaded group, remote
/// side on another — so every partner* hop is a genuine cross-loop call,
/// reproducing's `NIOLoopBound` precondition crash deterministically
/// rather than depending on MultiThreadedEventLoopGroup's thread assignment.
@Suite("GlueHandler cross-event-loop pump")
struct GlueHandlerTests {
    @Test func forwardsDataWhenTheTwoSidesLiveOnDifferentEventLoops() async throws {
        let localGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let remoteGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        let received = ReceivedBox()

        let remoteServer = try await ServerBootstrap(group: remoteGroup)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(remoteGlue)
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()

        // remoteGlue.partnerWrite() writes OUT through its own (server-side
        // accepted) channel, over the socket, to whatever's on the other
        // end — so the observer belongs on remotePeer, not remoteServer's
        // child channel.
        let remotePeer = try await ClientBootstrap(group: remoteGroup)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(CaptureHandler(box: received))
                }
            }
            .connect(host: "127.0.0.1", port: remoteServer.localAddress!.port!).get()

        let localServer = try await ServerBootstrap(group: localGroup)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(localGlue)
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()

        let localPeer = try await ClientBootstrap(group: localGroup)
            .connect(host: "127.0.0.1", port: localServer.localAddress!.port!).get()

        // Written on localGroup's thread; localGlue.channelRead forwards via
        // remoteGlue.partnerWrite, which must hop onto remoteGroup's thread.
        var buffer = localPeer.allocator.buffer(capacity: 5)
        buffer.writeString("hello")
        try await localPeer.writeAndFlush(buffer).get()

        for _ in 0..<200 where received.received != "hello" {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(received.received == "hello")

        // Best-effort: closing localPeer cascades through GlueHandler's
        // channelInactive → partnerCloseFull to remoteServer's accepted
        // child, which in turn closes remotePeer over the wire — so these
        // may already be closed by the time we get here.
        try? await localPeer.close()
        try? await localServer.close()
        try? await remotePeer.close()
        try? await remoteServer.close()
        try await localGroup.shutdownGracefully()
        try await remoteGroup.shutdownGracefully()
    }

    /// The in-process engine's direct-tcpip channels set
    /// `allowRemoteHalfClosure` (`NIOSSHTransport.openChannel`), so
    /// swift-nio-ssh reports the bastion's CHANNEL_EOF as
    /// `ChannelEvent.inputClosed` and keeps the channel active
    /// (`SSHChildChannel.handleInboundChannelEOF`). OpenSSH sends that EOF
    /// when the target closes its socket, and sends CHANNEL_CLOSE only once
    /// this side has closed too. The remote child here sets the same option
    /// and its peer shuts down only its output, which is that EOF and
    /// nothing more.
    @Test func remoteEndOfInputReachesTheLocalClientAfterTheBytesBeforeIt() async throws {
        let localGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let remoteGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        let received = ReceivedBox()

        let remoteServer = try await ServerBootstrap(group: remoteGroup)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(remoteGlue)
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let remotePeer = try await ClientBootstrap(group: remoteGroup)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .connect(host: "127.0.0.1", port: remoteServer.localAddress!.port!).get()

        let localServer = try await ServerBootstrap(group: localGroup)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(localGlue)
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let localPeer = try await ClientBootstrap(group: localGroup)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(CaptureHandler(box: received))
                }
            }
            .connect(host: "127.0.0.1", port: localServer.localAddress!.port!).get()

        var buffer = remotePeer.allocator.buffer(capacity: 3)
        buffer.writeString("bye")
        try await remotePeer.writeAndFlush(buffer).get()
        try await remotePeer.close(mode: .output).get()

        // Without the end of input passed on, the local client waits for
        // bytes that never come; a bound keeps that a failure, not a hang.
        let closed = await closes(localPeer, within: .seconds(5))
        #expect(closed)
        #expect(received.received == "bye")

        try? await localPeer.close()
        try? await localServer.close()
        try? await remotePeer.close()
        try? await remoteServer.close()
        try await localGroup.shutdownGracefully()
        try await remoteGroup.shutdownGracefully()
    }

    /// Whether `channel` closes on its own within `limit`. Waiting on
    /// `closeFuture` ignores task cancellation, so on timeout the channel is
    /// closed here to end that wait.
    private func closes(_ channel: Channel, within limit: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                try? await channel.closeFuture.get()
                return true
            }
            group.addTask {
                // Task.sleep(nanoseconds:), as in BerryDriverTestKit's
                // `within`, which cites a release-build crash in
                // Task.sleep(for:) (swiftlang/swift#86204, #84793).
                let (seconds, attoseconds) = limit.components
                try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000 + UInt64(attoseconds / 1_000_000_000))
                return false
            }
            let first = await group.next() ?? false
            if !first { try? await channel.close() }
            group.cancelAll()
            return first
        }
    }
}
