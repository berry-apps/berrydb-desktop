import Foundation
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
/// side on another — so every request to the partner is a genuine
/// cross-loop call. A `NIOLoopBound` made before such a hop fails its
/// precondition (`CrossLoopTransfer` says why), and this topology makes
/// that failure certain instead of leaving it to
/// MultiThreadedEventLoopGroup's thread assignment.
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

        // A write requested of remoteGlue goes OUT through its own (server-side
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
        // a write request to remoteGlue, which must hop onto remoteGroup's
        // thread.
        var buffer = localPeer.allocator.buffer(capacity: 5)
        buffer.writeString("hello")
        try await localPeer.writeAndFlush(buffer).get()

        for _ in 0..<15_000 where received.received != "hello" {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(received.received == "hello")

        // Best-effort: closing localPeer cascades through GlueHandler's
        // channelInactive → a close request to remoteServer's accepted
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
        let closed = await closes(localPeer, within: .seconds(240))
        #expect(closed)
        #expect(received.received == "bye")

        try? await localPeer.close()
        try? await localServer.close()
        try? await remotePeer.close()
        try? await remoteServer.close()
        try await localGroup.shutdownGracefully()
        try await remoteGroup.shutdownGracefully()
    }

    /// The client ends its output first and reads slower than the reply
    /// comes, so writes are still queued on the local connection when the
    /// remote side's end of input arrives; the client's end of input has to
    /// reach the remote peer before it replies at all. NIO turns an output
    /// close after the end of input into a full close, which drops queued
    /// writes (`BaseStreamSocketChannel.close0` in swift-nio 2.101.3).
    /// Closing the local side that way, the client read 5453356 to 7643768
    /// of the 8388608 bytes in three runs. The `EmbeddedChannel` tests in
    /// `GlueHandlerHalfCloseTests` pin the same order down without timing.
    @Test func aReplyQueuedForASlowClientWhoEndedItsOutputArrivesWhole() async throws {
        let localGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let remoteGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        let replySize = 8 << 20
        let accepted = AcceptedChannels()

        // The remote peer answers the client's end of input with the reply
        // and its own end of output, as an echo server ends.
        let remoteServer = try await ServerBootstrap(group: remoteGroup)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                accepted.add(channel)
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(remoteGlue)
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let remotePeer = try await ClientBootstrap(group: remoteGroup)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(ReplyOnEndOfInput(size: replySize))
                }
            }
            .connect(host: "127.0.0.1", port: remoteServer.localAddress!.port!).get()

        let localServer = try await ServerBootstrap(group: localGroup)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                accepted.add(channel)
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(localGlue)
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()

        let received = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result {
                    try Self.halfCloseThenReadSlowly(port: localServer.localAddress!.port!)
                })
            }
        }
        #expect(received == replySize)
        // Both directions have ended on both sides, so neither glued
        // channel is left open.
        let channels = accepted.channels
        #expect(channels.count == 2)
        for channel in channels {
            #expect(await closes(channel, within: .seconds(240)))
        }

        try? await localServer.close()
        try? await remotePeer.close()
        try? await remoteServer.close()
        try await localGroup.shutdownGracefully()
        try await remoteGroup.shutdownGracefully()
    }

    /// `SystemSSHTransport.openChannel` adds the forwarded side's glue in a
    /// `ClientBootstrap` channel initializer, before the socket connects. An
    /// end of input that reaches the local glue before that, with no bytes
    /// before it, still reaches the target once the socket is connected.
    /// NIO shuts a socket down for writing at once when no write is queued
    /// (`BaseStreamSocketChannel.close0` in swift-nio 2.101.3), which on a
    /// socket still connecting sends nothing.
    ///
    /// The local side reads nothing until the forwarded channel is active,
    /// and on Darwin NIO sees a socket's end of input only in a read
    /// (`isEarlyEOFDeliveryWorkingOnThisOS` is false in SelectorGeneric.swift
    /// at 2.101.3), so a client's FIN cannot reach the glue that early here.
    /// Where early EOF delivery works, `BaseSocketChannel.readEOF0` reads up
    /// to the end of input whether a read is pending or not. The test fires
    /// the event on the accepted channel the way that path delivers it.
    @Test func anEndOfInputBeforeTheForwardedSocketConnectsReachesTheTarget() async throws {
        let localGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let remoteGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        let localEnded = EndOfInputBox()
        let targetEnded = EndOfInputBox()
        let accepted = AcceptedChannels()
        let gate = ConnectGate(loop: remoteGroup.next())

        let target = try await ServerBootstrap(group: remoteGroup)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(EndOfInputObserver(box: targetEnded))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let localServer = try await ServerBootstrap(group: localGroup)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                accepted.add(channel)
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers(
                        localGlue, EndOfInputObserver(box: localEnded))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()

        let client = try await ClientBootstrap(group: localGroup)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .connect(host: "127.0.0.1", port: localServer.localAddress!.port!).get()
        let forwarded = ClientBootstrap(group: remoteGroup)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers(remoteGlue, gate)
                }
            }
            .connect(host: "127.0.0.1", port: target.localAddress!.port!)
        try await gate.held.get()

        // The client's connect can complete before the server has accepted.
        for _ in 0..<15_000 where accepted.channels.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let localChannel = try #require(accepted.channels.first)
        localChannel.pipeline.fireUserInboundEventTriggered(ChannelEvent.inputClosed)
        #expect(await localEnded.ends(within: .seconds(240)) == .endOfInput)

        gate.release()
        let forwardedChannel = try await forwarded.get()
        #expect(await targetEnded.ends(within: .seconds(240)) == .endOfInput)

        try? await client.close()
        try? await forwardedChannel.close()
        try? await localServer.close()
        try? await target.close()
        try await localGroup.shutdownGracefully()
        try await remoteGroup.shutdownGracefully()
    }

    /// `SystemSSHTransport.openChannel` adds the forwarded side's glue some
    /// time after the accept, past a `Task` and the bootstrap's register,
    /// and the connect can take as long as ssh takes to accept it. A client
    /// that starts sending at once has nothing read from it in all that
    /// time: the forwarded side's glue reports itself not writable from its
    /// creation, so the local glue holds back even the first read the
    /// channel asks for on becoming active, and no byte is read before the
    /// forwarded socket is connected. Then it all reaches the target.
    @Test func theLocalSideHoldsItsReadsWhileTheForwardedSocketConnects() async throws {
        let localGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let remoteGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        let localRead = ByteCount()
        let targetRead = ByteCount()
        let gate = ConnectGate(loop: remoteGroup.next())
        let sent = 16 << 20

        let target = try await ServerBootstrap(group: remoteGroup)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(ByteCounter(count: targetRead))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let localServer = try await ServerBootstrap(group: localGroup)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers(ByteCounter(count: localRead), localGlue)
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()

        let client = try await ClientBootstrap(group: localGroup)
            .connect(host: "127.0.0.1", port: localServer.localAddress!.port!).get()
        client.writeAndFlush(ByteBuffer(repeating: 0x2A, count: sent), promise: nil)
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(localRead.value == 0, "read \(localRead.value) bytes before the forwarded glue was added")

        let forwarded = ClientBootstrap(group: remoteGroup)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers(remoteGlue, gate)
                }
            }
            .connect(host: "127.0.0.1", port: target.localAddress!.port!)
        try await gate.held.get()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(localRead.value == 0, "read \(localRead.value) bytes before the forwarded socket connected")

        gate.release()
        let forwardedChannel = try await forwarded.get()
        #expect(await targetRead.reaches(sent, within: .seconds(240)), "the target read \(targetRead.value) bytes")

        try? await client.close()
        try? await forwardedChannel.close()
        try? await localServer.close()
        try? await target.close()
        try await localGroup.shutdownGracefully()
        try await remoteGroup.shutdownGracefully()
    }

    /// Connects, shuts the writing side down, waits so the reply piles up
    /// in the tunnel, then counts bytes slowly until the end of input.
    private static func halfCloseThenReadSlowly(port: Int) throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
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
        guard connected == 0 else { throw ChannelError.connectPending }
        shutdown(fd, SHUT_WR)
        usleep(500_000)
        var total = 0
        var buffer = [UInt8](repeating: 0, count: 16 << 10)
        while true {
            // Small reads with a pause keep the reader slower than the
            // reply for the whole transfer, not only at its start.
            usleep(200)
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { return total }
            guard count > 0 else { return total }
            total += count
        }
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

private final class AcceptedChannels: Sendable {
    private let box = NIOLockedValueBox<[Channel]>([])
    var channels: [Channel] { box.withLockedValue { $0 } }
    func add(_ channel: Channel) { box.withLockedValue { $0.append(channel) } }
}

/// Writes `size` bytes once its input ends, then closes. The close waits
/// for the writes: with the input ended, NIO makes an output close a full
/// close, which would drop them.
private final class ReplyOnEndOfInput: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let size: Int

    init(size: Int) {
        self.size = size
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event {
            let chunk = ByteBuffer(repeating: 0x2A, count: 64 << 10)
            for _ in 1..<(size / chunk.readableBytes) {
                context.write(NIOAny(chunk), promise: nil)
            }
            let context = NIOLoopBound(context, eventLoop: context.eventLoop)
            context.value.writeAndFlush(NIOAny(chunk)).whenComplete { _ in
                context.value.close(promise: nil)
            }
        }
        context.fireUserInboundEventTriggered(event)
    }
}

/// How a channel's input ended, as `EndOfInputObserver` saw it first.
private final class EndOfInputBox: Sendable {
    enum End: Equatable {
        case endOfInput
        case closed
    }

    private let box = NIOLockedValueBox<End?>(nil)

    func record(_ end: End) {
        box.withLockedValue { if $0 == nil { $0 = end } }
    }

    /// What ended the input within `limit`, or nil if nothing did.
    func ends(within limit: Duration) async -> End? {
        let (seconds, _) = limit.components
        for _ in 0..<(seconds * 100) {
            if let end = box.withLockedValue({ $0 }) { return end }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return box.withLockedValue { $0 }
    }
}

private final class EndOfInputObserver: ChannelInboundHandler {
    typealias InboundIn = NIOAny
    private let box: EndOfInputBox

    init(box: EndOfInputBox) {
        self.box = box
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event { box.record(.endOfInput) }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        box.record(.closed)
        context.fireChannelInactive()
    }
}

/// Bytes a `ByteCounter` has seen.
private final class ByteCount: Sendable {
    private let box = NIOLockedValueBox(0)
    var value: Int { box.withLockedValue { $0 } }
    func add(_ count: Int) { box.withLockedValue { $0 += count } }

    /// Whether the count reaches `total` within `limit`.
    func reaches(_ total: Int, within limit: Duration) async -> Bool {
        let (seconds, _) = limit.components
        for _ in 0..<(seconds * 100) {
            if value >= total { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return value >= total
    }
}

/// Counts the bytes its channel reads and passes them on.
private final class ByteCounter: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let count: ByteCount

    init(count: ByteCount) {
        self.count = count
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        count.add(unwrapInboundIn(data).readableBytes)
        context.fireChannelRead(data)
    }
}

/// Holds its channel's connect until `release()`, as a forwarded socket
/// waits while ssh accepts it.
private final class ConnectGate: ChannelOutboundHandler, Sendable {
    typealias OutboundIn = NIOAny
    private let heldPromise: EventLoopPromise<Void>
    private let releasePromise: EventLoopPromise<Void>

    /// Succeeds once the connect is held, after the handlers are added.
    var held: EventLoopFuture<Void> { heldPromise.futureResult }

    init(loop: EventLoop) {
        heldPromise = loop.makePromise()
        releasePromise = loop.makePromise()
    }

    func connect(context: ChannelHandlerContext, to address: SocketAddress, promise: EventLoopPromise<Void>?) {
        let context = NIOLoopBound(context, eventLoop: context.eventLoop)
        releasePromise.futureResult.hop(to: context.value.eventLoop).whenComplete { _ in
            context.value.connect(to: address, promise: promise)
        }
        heldPromise.succeed(())
    }

    func release() {
        releasePromise.succeed(())
    }
}
