import NIOCore
import NIOSSH

/// Creates the child channels of one SSH connection, each only while the
/// connection is writable.
///
/// `SSHChildChannel` copies its connection's `isWritable` when it is
/// created, and nothing updates the copy
/// (https://github.com/apple/swift-nio-ssh/issues/251): a channel created
/// while a large upload fills the connection reports itself not writable for
/// good, and `GlueHandler` never reads the local connection behind it.
/// `NIOSSHHandler.createChannel` creates the channel before it returns once
/// the sign-in is over, during a key exchange too, which holds back only the
/// CHANNEL_OPEN message. So the check here and the creation happen in one
/// turn of the event loop, and nothing can fill the connection in between.
///
/// An open that finds the connection not writable waits, behind the ones
/// already waiting, for the event that says it is writable again. A busy
/// upload would keep that event away for as long as it runs: its channel
/// does not see the connection's writability either, and writes until the
/// server's window for it is used up, 2 MiB with OpenSSH, while a socket is
/// writable again only below 32 KiB (`PendingWritesManager.waterMark` in
/// swift-nio 2.101.3). While an open waits, the channels that are open are
/// therefore told to take no more from their local connections
/// (`SSHChannelOpenWaiting`), and the wait lasts only as long as what they
/// have already taken needs to go out. Nothing here runs per byte or per
/// read, and with no open waiting the channels are told nothing.
///
/// Remove this handler, `SSHChannelOpenWaiting` and its use in `GlueHandler`
/// once swift-nio-ssh passes a connection's writability on to its channels,
/// which https://github.com/apple/swift-nio-ssh/pull/252 does.
/// `SwiftNIOSSHBehaviourTests` fails when the pinned revision does.
final class SSHChannelOpenGate: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = Any
    typealias Initializer = (Channel, SSHChannelType) -> EventLoopFuture<Void>
    /// `NIOSSHHandler.createChannel` of the connection.
    typealias CreateChannel = (EventLoopPromise<Channel>?, SSHChannelType, Initializer?) -> Void

    private struct Open {
        let id: Int
        let opened: EventLoopPromise<Channel>
        let type: SSHChannelType
        let initializer: Initializer
        var limit: Scheduled<Void>?
    }

    private let createChannel: CreateChannel
    private var context: ChannelHandlerContext?
    private var waiting = CircularBuffer<Open>()
    private var nextID = 0
    /// The channels open on the connection, which are told when an open
    /// waits.
    private var channels: [ObjectIdentifier: Channel] = [:]
    private var toldToWait = false

    /// The opens waiting for the connection to become writable; readable so
    /// a test can tell that one waits.
    var waitingOpens: Int { waiting.count }

    init(createChannel: @escaping CreateChannel) {
        self.createChannel = createChannel
    }

    /// Creates a channel as `NIOSSHHandler.createChannel` does, at once or
    /// when the connection is writable. `opened` fails with
    /// `SignInConnectTimedOut` if the channel is not created within
    /// `waitLimit`, and with `ChannelError.ioOnClosedChannel` if the
    /// connection ends first. On the connection's event loop only.
    func open(
        _ opened: EventLoopPromise<Channel>, type: SSHChannelType, waitLimit: TimeAmount? = nil,
        initializer: @escaping Initializer
    ) {
        guard let context, context.channel.isActive else {
            opened.fail(ChannelError.ioOnClosedChannel)
            return
        }
        var open = Open(id: nextID, opened: opened, type: type, initializer: initializer)
        nextID += 1
        if waiting.isEmpty, context.channel.isWritable {
            create(open)
            return
        }
        if let waitLimit {
            open.limit = context.eventLoop.assumeIsolated().scheduleTask(in: waitLimit) { [self, id = open.id] in
                giveUp(id)
            }
        }
        tunnelTrace("the SSH connection is not writable; a channel waits to be opened")
        waiting.append(open)
        tellChannels()
    }

    private func create(_ open: Open) {
        createChannel(open.opened, open.type) { [self] channel, type in
            open.initializer(channel, type).assumeIsolated().map { [self] in
                track(channel)
            }.nonisolated()
        }
    }

    private func track(_ channel: Channel) {
        let id = ObjectIdentifier(channel)
        channels[id] = channel
        channel.closeFuture.assumeIsolated().whenComplete { [self] _ in
            channels[id] = nil
        }
        if !waiting.isEmpty {
            channel.pipeline.fireUserInboundEventTriggered(SSHChannelOpenWaiting(isWaiting: true))
        }
    }

    /// Creating a channel writes to the connection, so its writability is
    /// read again before each one. The write can also make the connection
    /// report a change and run this again inside itself, which then goes on
    /// with the next open in line.
    private func createWaiting(on connection: Channel) {
        while connection.isWritable, let next = waiting.popFirst() {
            next.limit?.cancel()
            create(next)
        }
        tellChannels()
    }

    private func giveUp(_ id: Int) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        let open = waiting.remove(at: index)
        tellChannels()
        open.opened.fail(SignInConnectTimedOut())
    }

    private func failWaiting() {
        let failed = waiting
        waiting = CircularBuffer()
        tellChannels()
        for open in failed {
            open.limit?.cancel()
            open.opened.fail(ChannelError.ioOnClosedChannel)
        }
    }

    /// Tells the open channels when the first open starts to wait and when
    /// the last one no longer does, however that wait ended.
    private func tellChannels() {
        guard toldToWait == waiting.isEmpty else { return }
        toldToWait = !waiting.isEmpty
        let event = SSHChannelOpenWaiting(isWaiting: toldToWait)
        for channel in channels.values {
            channel.pipeline.fireUserInboundEventTriggered(event)
        }
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        failWaiting()
    }

    func channelInactive(context: ChannelHandlerContext) {
        failWaiting()
        context.fireChannelInactive()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        createWaiting(on: context.channel)
        context.fireChannelWritabilityChanged()
    }
}

/// Fired by `SSHChannelOpenGate` on every open channel of a connection:
/// whether the open of another channel waits for the connection to send what
/// it holds. `GlueHandler` takes nothing from its local connection
/// meanwhile.
struct SSHChannelOpenWaiting: Sendable, Equatable {
    let isWaiting: Bool
}
