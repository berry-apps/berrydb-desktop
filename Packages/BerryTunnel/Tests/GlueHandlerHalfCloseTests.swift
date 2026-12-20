import NIOCore
import NIOEmbedded
import Testing

@testable import BerryTunnel

/// Sits at the head of an `EmbeddedChannel`, in front of a `GlueHandler`,
/// and records what the glue asks of its channel. `EmbeddedChannel` closes
/// completely on `close(mode: .output)`, so a half-close is recorded here
/// and goes no further; a full close is recorded and passed on.
private final class ChannelRecorder: ChannelOutboundHandler {
    typealias OutboundIn = ByteBuffer

    enum Event: Equatable, CustomStringConvertible {
        case write(String)
        case closeOutput
        case close
        case read

        var description: String {
            switch self {
            case .write(let text): "write(\(text))"
            case .closeOutput: "closeOutput"
            case .close: "close"
            case .read: "read"
            }
        }
    }

    private(set) var events: [Event] = []
    /// Writes whose promises are held instead of succeeded, as a socket
    /// holds the writes its peer has not read yet.
    var holdsWrites = false
    private var heldWrites: [EventLoopPromise<Void>?] = []
    /// Runs on every read the glue passes on, after it is recorded.
    var onRead: (() -> Void)?
    /// A full close is recorded and succeeds without closing the channel,
    /// so the glue stays in the pipeline and a second close is recorded too.
    var keepsChannelOpen = false

    /// Everything but reads.
    var operations: [Event] { events.filter { $0 != .read } }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        var buffer = unwrapOutboundIn(data)
        events.append(.write(buffer.readString(length: buffer.readableBytes) ?? ""))
        if holdsWrites {
            heldWrites.append(promise)
        } else {
            promise?.succeed(())
        }
    }

    func flush(context: ChannelHandlerContext) {}

    func read(context: ChannelHandlerContext) {
        events.append(.read)
        onRead?()
    }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        switch mode {
        case .output:
            events.append(.closeOutput)
            promise?.succeed(())
        case .all:
            events.append(.close)
            if keepsChannelOpen {
                promise?.succeed(())
            } else {
                context.close(mode: .all, promise: promise)
            }
        case .input:
            promise?.fail(ChannelError.operationUnsupported)
        }
    }

    func releaseHeldWrites() {
        let held = heldWrites
        heldWrites = []
        for promise in held { promise?.succeed(()) }
    }
}

private struct ConnectionReset: Error {}

/// One local connection glued to one forwarded channel, both on
/// `EmbeddedChannel`s, so every forwarded write and close runs at once on
/// the test's thread, in order.
private struct GluedPair {
    let local: EmbeddedChannel
    let remote: EmbeddedChannel
    let localRecorder = ChannelRecorder()
    let remoteRecorder = ChannelRecorder()

    init() {
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        local = Self.connected([localRecorder, localGlue])
        remote = Self.connected([remoteRecorder, remoteGlue])
    }

    /// An `EmbeddedChannel` is inactive until it connects, and a channel
    /// that was never active reports no `channelInactive` when it closes.
    /// The loop is run once after the connect, as a real event loop would
    /// run it, so the glue has published the channel's writability.
    static func connected(_ handlers: [ChannelHandler]) -> EmbeddedChannel {
        let channel = EmbeddedChannel(handlers: handlers)
        try! channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        channel.embeddedEventLoop.run()
        return channel
    }

    /// Bytes arriving on `channel`.
    static func receive(_ text: String, on channel: EmbeddedChannel) {
        channel.pipeline.fireChannelRead(NIOAny(ByteBuffer(string: text)))
        channel.pipeline.fireChannelReadComplete()
    }

    /// The end of input arriving on `channel`: a TCP FIN on a socket with
    /// `allowRemoteHalfClosure`, a CHANNEL_EOF on an SSH child channel.
    static func endOfInput(on channel: EmbeddedChannel) {
        channel.pipeline.fireUserInboundEventTriggered(ChannelEvent.inputClosed)
    }
}

/// How `GlueHandler` carries each side's end of input to the other side,
/// and when it closes each side completely.
@Suite("GlueHandler half-close")
struct GlueHandlerHalfCloseTests {
    /// The local client ends its output first: the forwarded channel gets
    /// the request and then its end of output (CHANNEL_EOF), and closes once
    /// the target's reply and its end of input have come back.
    @Test func theClientsEndOfInputBecomesTheForwardedChannelsEndOfOutput() throws {
        let pair = GluedPair()
        GluedPair.receive("request", on: pair.local)
        GluedPair.endOfInput(on: pair.local)
        #expect(pair.remoteRecorder.operations == [.write("request"), .closeOutput])
        #expect(pair.local.isActive)
        #expect(pair.remote.isActive)

        GluedPair.receive("reply", on: pair.remote)
        GluedPair.endOfInput(on: pair.remote)
        // The local side's input ended already, so the reply's end is a full
        // close of it, after the reply.
        #expect(pair.localRecorder.operations == [.write("reply"), .close])
        #expect(pair.remoteRecorder.operations == [.write("request"), .closeOutput, .close])
    }

    /// The target ends first. swift-nio-ssh 0.15.5 fails the channel on a
    /// CHANNEL_EOF sent after the server's, so the client's end of input
    /// after that closes the forwarded channel instead, after the bytes
    /// written before it.
    @Test func anEndOfInputAfterThePeersClosesInsteadOfSendingASecondEOF() throws {
        let pair = GluedPair()
        GluedPair.receive("greeting", on: pair.remote)
        GluedPair.endOfInput(on: pair.remote)
        #expect(pair.localRecorder.operations == [.write("greeting"), .closeOutput])

        GluedPair.receive("late request", on: pair.local)
        GluedPair.endOfInput(on: pair.local)
        #expect(pair.remoteRecorder.operations == [.write("late request"), .close])
        #expect(!pair.remoteRecorder.operations.contains(.closeOutput))
        #expect(pair.localRecorder.operations == [.write("greeting"), .closeOutput, .close])
    }

    /// While the glue holds reads back, an SSH child channel can hold a
    /// CHANNEL_EOF it has not passed on yet. The glue reads before ending
    /// the output, so a held EOF is seen and the channel closes instead of
    /// failing on a second EOF.
    @Test func heldBackReadsAreTakenBeforeTheOutputEnds() throws {
        let pair = GluedPair()
        pair.local.isWritable = false
        pair.local.pipeline.fireChannelWritabilityChanged()
        pair.remote.pipeline.read()
        #expect(!pair.remoteRecorder.events.contains(.read))

        pair.remoteRecorder.onRead = { [remote = pair.remote] in
            GluedPair.endOfInput(on: remote)
        }
        GluedPair.endOfInput(on: pair.local)
        #expect(pair.remoteRecorder.events.contains(.read))
        #expect(pair.remoteRecorder.operations == [.close])
    }

    /// Reads can be held back again while the end of output waits for the
    /// last write, and the channel can hold a CHANNEL_EOF behind them. The
    /// glue reads once more when the write has gone, before it ends the
    /// output, so that EOF is seen and the channel closes instead.
    @Test func readsHeldBackWhileTheLastWriteIsPendingAreTakenBeforeTheOutputEnds() throws {
        let pair = GluedPair()
        pair.remoteRecorder.holdsWrites = true
        GluedPair.receive("request", on: pair.local)
        GluedPair.endOfInput(on: pair.local)
        #expect(pair.remoteRecorder.operations == [.write("request")])

        pair.local.isWritable = false
        pair.local.pipeline.fireChannelWritabilityChanged()
        pair.remote.pipeline.read()
        #expect(!pair.remoteRecorder.events.contains(.read))

        pair.remoteRecorder.onRead = { [remote = pair.remote] in
            GluedPair.endOfInput(on: remote)
        }
        pair.remoteRecorder.releaseHeldWrites()
        #expect(pair.remoteRecorder.events.contains(.read))
        #expect(pair.remoteRecorder.operations == [.write("request"), .close])
    }

    @Test func heldBackReadsWithoutAnEOFStillEndTheOutput() throws {
        let pair = GluedPair()
        pair.local.isWritable = false
        pair.local.pipeline.fireChannelWritabilityChanged()
        pair.remote.pipeline.read()

        GluedPair.endOfInput(on: pair.local)
        #expect(pair.remoteRecorder.events.contains(.read))
        #expect(pair.remoteRecorder.operations == [.closeOutput])
        #expect(pair.remote.isActive)
    }

    /// swift-nio-ssh 0.15.5 queues a CHANNEL_EOF behind the data still
    /// waiting to go out and checks it against the channel's state only
    /// when it goes. The forwarded side ends its output only once its last
    /// write has gone, so an EOF from the peer that arrives in that time
    /// is seen first and the channel closes instead of failing on an EOF
    /// sent after the peer's.
    @Test func thePeersEOFWhileTheLastWriteIsPendingClosesInsteadOfEndingTheOutput() throws {
        let pair = GluedPair()
        pair.remoteRecorder.holdsWrites = true
        GluedPair.receive("request", on: pair.local)
        GluedPair.endOfInput(on: pair.local)
        #expect(pair.remoteRecorder.operations == [.write("request")])

        GluedPair.endOfInput(on: pair.remote)
        pair.remoteRecorder.releaseHeldWrites()
        #expect(pair.remoteRecorder.operations == [.write("request"), .close])
        #expect(!pair.remote.isActive)
    }

    @Test func theForwardedSideEndsItsOutputOnceTheLastWriteHasGone() throws {
        let pair = GluedPair()
        pair.remoteRecorder.holdsWrites = true
        GluedPair.receive("request", on: pair.local)
        GluedPair.endOfInput(on: pair.local)
        #expect(pair.remoteRecorder.operations == [.write("request")])

        pair.remoteRecorder.releaseHeldWrites()
        #expect(pair.remoteRecorder.operations == [.write("request"), .closeOutput])
        #expect(pair.remote.isActive)
    }

    /// A full close drops writes the channel has not sent yet (NIO's
    /// `cancelWritesOnClose`, and swift-nio-ssh's close sends CHANNEL_CLOSE
    /// ahead of data still waiting for window), so the close waits for them.
    @Test func theFinalCloseWaitsForTheWritesBeforeIt() throws {
        let pair = GluedPair()
        pair.localRecorder.holdsWrites = true
        GluedPair.endOfInput(on: pair.local)
        GluedPair.receive("reply", on: pair.remote)
        GluedPair.endOfInput(on: pair.remote)
        #expect(pair.localRecorder.operations == [.write("reply")])
        #expect(pair.local.isActive)

        pair.localRecorder.releaseHeldWrites()
        #expect(pair.localRecorder.operations == [.write("reply"), .close])
        #expect(!pair.local.isActive)
    }

    /// The forwarded channel closing without an error is the end of what
    /// it sends: the local side closes after the bytes already passed on.
    @Test func aCleanCloseOfOneSideClosesTheOtherAfterItsWrites() throws {
        let pair = GluedPair()
        pair.localRecorder.holdsWrites = true
        GluedPair.receive("last bytes", on: pair.remote)
        try pair.remote.close().wait()
        #expect(pair.localRecorder.operations == [.write("last bytes")])

        pair.localRecorder.releaseHeldWrites()
        #expect(pair.localRecorder.operations == [.write("last bytes"), .close])
        #expect(!pair.local.isActive)
    }

    /// A peer that stops reading would hold a closing side open for good;
    /// the wait for its writes ends after `GlueHandler.closeWaitLimit`.
    @Test func aCloseWaitingOnAStalledPeerEndsAtTheLimit() throws {
        let pair = GluedPair()
        pair.localRecorder.holdsWrites = true
        GluedPair.receive("unread", on: pair.remote)
        try pair.remote.close().wait()
        #expect(pair.localRecorder.operations == [.write("unread")])

        pair.local.embeddedEventLoop.advanceTime(by: GlueHandler.closeWaitLimit - .nanoseconds(1))
        #expect(pair.local.isActive)
        pair.local.embeddedEventLoop.advanceTime(by: .nanoseconds(1))
        #expect(pair.localRecorder.operations == [.write("unread"), .close])
        #expect(!pair.local.isActive)
    }

    /// The same bound applies while the close waits for the end of output
    /// on the forwarded side.
    @Test func theCloseWaitOnTheForwardedSideEndsAtTheLimit() throws {
        let pair = GluedPair()
        pair.remoteRecorder.holdsWrites = true
        GluedPair.receive("request", on: pair.local)
        GluedPair.endOfInput(on: pair.local)
        GluedPair.endOfInput(on: pair.remote)
        #expect(pair.remoteRecorder.operations == [.write("request")])

        pair.remote.embeddedEventLoop.advanceTime(by: GlueHandler.closeWaitLimit)
        #expect(pair.remoteRecorder.operations == [.write("request"), .close])
        #expect(!pair.remote.isActive)
    }

    /// The wait's timer is cancelled when the close it bounds goes ahead in
    /// time; the glue here stays in its pipeline after that close, so a timer
    /// left running would close a second time when the limit passes.
    @Test func aCloseInTimeCancelsTheTimer() throws {
        let pair = GluedPair()
        pair.localRecorder.holdsWrites = true
        pair.localRecorder.keepsChannelOpen = true
        GluedPair.receive("reply", on: pair.remote)
        try pair.remote.close().wait()
        pair.localRecorder.releaseHeldWrites()
        #expect(pair.localRecorder.operations == [.write("reply"), .close])

        pair.local.embeddedEventLoop.advanceTime(by: GlueHandler.closeWaitLimit)
        #expect(pair.localRecorder.operations == [.write("reply"), .close])
    }

    /// A channel closed by something else while the glue waits for its
    /// writes removes the glue; the timer goes with it instead of holding
    /// the glue and its context on the event loop until the limit passes.
    @Test func removingTheGlueCancelsTheTimer() throws {
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        let localRecorder = ChannelRecorder()
        localRecorder.holdsWrites = true
        let local = GluedPair.connected([localRecorder, localGlue])
        let remote = GluedPair.connected([ChannelRecorder(), remoteGlue])
        GluedPair.receive("unread", on: remote)
        try remote.close().wait()
        let wait = try #require(localGlue.closeWait)
        var outcome: Result<Void, Error>?
        wait.futureResult.assumeIsolated().whenComplete { outcome = $0 }

        try local.close().wait()
        local.embeddedEventLoop.run()
        #expect(localGlue.closeWait == nil)
        #expect(throws: EventLoopError.cancelled) { try outcome?.get() }
        // Runs a timer left running, so none outlives the test.
        local.embeddedEventLoop.advanceTime(by: GlueHandler.closeWaitLimit)
    }

    @Test func anErrorClosesBothSidesAtOnce() throws {
        let pair = GluedPair()
        pair.localRecorder.holdsWrites = true
        GluedPair.receive("unsent", on: pair.remote)
        pair.remote.pipeline.fireErrorCaught(ConnectionReset())
        #expect(pair.localRecorder.operations == [.write("unsent"), .close])
        #expect(!pair.local.isActive)
        #expect(!pair.remote.isActive)
    }

    /// The forwarded channel opens some milliseconds after the local
    /// connection is accepted. A client that writes and ends its output in
    /// that time still has both reach the target, in order.
    @Test func anEndOfInputBeforeTheForwardedChannelOpensIsKept() throws {
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        let localRecorder = ChannelRecorder()
        let local = GluedPair.connected([localRecorder, localGlue])
        GluedPair.receive("early", on: local)
        GluedPair.endOfInput(on: local)

        let remoteRecorder = ChannelRecorder()
        let remote = GluedPair.connected([remoteRecorder])
        try remote.pipeline.syncOperations.addHandler(remoteGlue)
        #expect(remoteRecorder.operations == [.write("early"), .closeOutput])
        #expect(remote.isActive)
    }

    /// The local side reads nothing from the accept until the forwarded
    /// channel is active: what it would read in that time could only be
    /// kept in memory, with nothing to bound it. A request made in that
    /// time, here bytes that arrive without a read, is kept and done once
    /// the channel is active.
    @Test func theLocalSideStopsReadingUntilTheForwardedChannelIsActive() throws {
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        let localRecorder = ChannelRecorder()
        let local = GluedPair.connected([localRecorder, localGlue])
        local.pipeline.read()
        #expect(localRecorder.events.isEmpty)

        // Both engines add the glue before the channel is active.
        let remoteRecorder = ChannelRecorder()
        let remote = EmbeddedChannel(handlers: [remoteRecorder])
        try remote.pipeline.syncOperations.addHandler(remoteGlue)
        GluedPair.receive("early", on: local)
        local.pipeline.read()
        local.embeddedEventLoop.run()
        #expect(localRecorder.events.isEmpty)
        #expect(remoteRecorder.operations.isEmpty)

        try remote.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        #expect(remoteRecorder.operations == [.write("early")])
        remote.embeddedEventLoop.run()
        local.embeddedEventLoop.run()
        #expect(localRecorder.events == [.read])
    }

    /// NIO shuts a socket that is still connecting down for writing at
    /// once, sending nothing (`BaseStreamSocketChannel.close0` in swift-nio
    /// 2.101.3). An end of input that reaches the local glue while the
    /// forwarded glue is added but its channel is not active yet waits for
    /// the channel, behind the bytes before it.
    @Test func anEndOfInputBeforeTheForwardedChannelIsActiveWaitsForIt() throws {
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        let local = GluedPair.connected([ChannelRecorder(), localGlue])
        let remoteRecorder = ChannelRecorder()
        let remote = EmbeddedChannel(handlers: [remoteRecorder])
        try remote.pipeline.syncOperations.addHandler(remoteGlue)

        GluedPair.receive("early", on: local)
        GluedPair.endOfInput(on: local)
        #expect(remoteRecorder.operations.isEmpty)

        try remote.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        #expect(remoteRecorder.operations == [.write("early"), .closeOutput])
    }

    /// swift-nio-ssh 0.15.5 makes a child channel active while it still
    /// reports itself writable, and only then reports that it is not:
    /// `SSHChildChannel.performActivation` calls `notifyChannelActive()`
    /// and then `changeWritability(to: false)` (SSHChildChannel.swift lines
    /// 476-479). The local side resumes its reads only for the writability
    /// the channel has once both have run.
    @Test func aForwardedChannelNotWritableRightAfterItIsActiveResumesNoRead() throws {
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        let localRecorder = ChannelRecorder()
        let local = GluedPair.connected([localRecorder, localGlue])
        let remote = EmbeddedChannel(handlers: [ChannelRecorder()])
        try remote.pipeline.syncOperations.addHandler(remoteGlue)
        local.pipeline.read()

        try remote.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        remote.isWritable = false
        remote.pipeline.fireChannelWritabilityChanged()
        remote.embeddedEventLoop.run()
        local.embeddedEventLoop.run()
        #expect(!localRecorder.events.contains(.read))

        remote.isWritable = true
        remote.pipeline.fireChannelWritabilityChanged()
        local.embeddedEventLoop.run()
        #expect(localRecorder.events == [.read])
    }

    /// A forwarded channel that becomes active while it is not writable
    /// resumes the local side's reads only once it is, and a writability
    /// change it reports before it is active resumes nothing.
    @Test func theLocalSideReadsOnceTheActiveForwardedChannelIsWritable() throws {
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        let localRecorder = ChannelRecorder()
        let local = GluedPair.connected([localRecorder, localGlue])

        let remote = EmbeddedChannel(handlers: [ChannelRecorder()])
        try remote.pipeline.syncOperations.addHandler(remoteGlue)
        local.pipeline.read()
        remote.isWritable = false
        remote.pipeline.fireChannelWritabilityChanged()
        remote.isWritable = true
        remote.pipeline.fireChannelWritabilityChanged()
        local.embeddedEventLoop.run()
        #expect(!localRecorder.events.contains(.read))

        remote.isWritable = false
        try remote.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        local.embeddedEventLoop.run()
        #expect(!localRecorder.events.contains(.read))

        remote.isWritable = true
        remote.pipeline.fireChannelWritabilityChanged()
        local.embeddedEventLoop.run()
        #expect(localRecorder.events == [.read])
    }

    /// A client that closes before the forwarded channel opens leaves no
    /// forwarded channel behind.
    @Test func aCloseBeforeTheForwardedChannelOpensClosesIt() throws {
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        let local = GluedPair.connected([ChannelRecorder(), localGlue])
        GluedPair.receive("early", on: local)
        try local.close().wait()

        let remoteRecorder = ChannelRecorder()
        let remote = GluedPair.connected([remoteRecorder])
        try remote.pipeline.syncOperations.addHandler(remoteGlue)
        #expect(remoteRecorder.operations == [.write("early"), .close])
        #expect(!remote.isActive)
    }

    /// Bytes for a side that has closed go nowhere and are not kept.
    @Test func nothingIsForwardedToAClosedSide() throws {
        let pair = GluedPair()
        try pair.local.close().wait()
        #expect(pair.remoteRecorder.operations == [.close])
        GluedPair.receive("too late", on: pair.remote)
        #expect(pair.localRecorder.operations == [.close])
    }
}
