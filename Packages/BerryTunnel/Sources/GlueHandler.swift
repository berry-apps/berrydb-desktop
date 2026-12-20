import NIOConcurrencyHelpers
import NIOCore

/// Carries a non-`Sendable` value across a `context.eventLoop.execute` hop
/// to a foreign loop. `NIOLoopBound` can't do this: it asserts on
/// construction (not just on access) that the current thread is already on
/// the target loop, which by definition isn't true at the point we're
/// hopping FROM. The safety proof here instead comes from `execute`
/// guaranteeing its closure runs on `eventLoop` — `.value` is only ever
/// read there.
private struct CrossLoopTransfer<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// Bidirectional byte pump between two channels (local socket ↔ SSH
/// direct-tcpip channel), with backpressure in both directions.
///
/// The two sides attach at DIFFERENT times: the local side is installed
/// synchronously on accept, while the SSH side only exists after the
/// direct-tcpip channel opens (~ms later). What the local side asks of the
/// SSH side before then (writes, the end of its output, a close) is kept
/// in order and done once that channel is active. Being added is not
/// enough: both engines add the glue before the channel is active, in
/// swift-nio-ssh's child channel initializer, which runs before the
/// CHANNEL_OPEN is sent (`SSHChildChannel.configure` in 0.15.5), or in a
/// `ClientBootstrap` initializer before the socket connects, and NIO shuts
/// a socket that is still connecting down for writing at once without
/// sending anything (`BaseStreamSocketChannel.close0` in swift-nio
/// 2.101.3), so an end of output asked for then would be lost.
///
/// The SSH side's glue reports itself not writable from its creation until
/// its channel is active, so the local side reads nothing from the accept
/// until then, however fast the client sends. What is kept is only what
/// arrives without a read: where NIO delivers a socket's end of input
/// early, `BaseSocketChannel.readEOF0` reads the bytes before it and the
/// end of input whether a read is pending or not. On Darwin it does not
/// (`isEarlyEOFDeliveryWorkingOnThisOS` is false in swift-nio 2.101.3).
///
/// The channels usually live on DIFFERENT event loops: all cross-channel
/// state lives in lock-protected boxes and every channel operation hops onto
/// that channel's own loop.
///
/// TCP half-close passes through, as `ssh -L` passes it
/// (https://www.rfc-editor.org/rfc/rfc4254#section-5.3): each side's end of
/// input, `ChannelEvent.inputClosed`, ends the other side's output, and a
/// side closes completely once both of its directions have ended, once the
/// other side has closed, or on an error. Both channels set
/// `allowRemoteHalfClosure`, or NIO and swift-nio-ssh would close them
/// completely at the end of input instead of reporting it.
///
/// A local client's close therefore cannot be told from a shutdown of its
/// writing side: both arrive as the end of input and reach the target as
/// a CHANNEL_EOF, and the forwarded channel stays open until the target
/// ends its side too. `ssh -L` keeps a forwarded connection the same way:
/// OpenSSH 10.3p1 sends CHANNEL_EOF once a read from the local socket
/// returns 0 (`channel_handle_rfd` in channels.c, `chan_read_failed` and
/// `chan_ibuf_empty` in nchan.c) and closes the channel only when both
/// directions are closed (`chan_is_dead` in nchan.c). PostgreSQL ends the
/// connection at that end of input, handling it as the client's Terminate
/// message (`PostgresMain` in src/backend/tcop/postgres.c at REL_16_6,
/// `case EOF`). A target that does not close at the end of input keeps the
/// forwarded channel open until it does, as with `ssh -L`.
final class GlueHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    /// What the partner asks of this side's channel.
    private enum Request {
        case write(NIOAny)
        /// The partner's input ended.
        case endOutput
        /// The partner's channel closed without an error.
        case close
        /// The partner's channel failed.
        case closeNow
    }

    private enum Attachment {
        /// Not added yet, or added to a channel not active yet: requests
        /// wait here, in order. The partner holds its reads meanwhile, so
        /// only what reaches it without a read is kept.
        case waiting([Request])
        case attached(ChannelHandlerContext)
        /// Removed from its channel: requests are dropped.
        case detached
    }

    /// How long a closing side waits for its writes, or its end of output,
    /// to go out before it closes anyway. It is a deadline counted from the
    /// start of the close, not an idle timeout: whatever has not gone out
    /// by then is dropped, even to a peer that is still reading, slowly.
    /// What is left at the start of the close is bounded: the glue stops
    /// reading one side while the other is not writable, so a closing side
    /// holds its write buffer and what the other side had read before it
    /// ended, which for an SSH channel that closes is every read it held,
    /// at most its receive window (`SSHChildChannel.closedCleanly` delivers
    /// them all at once). Without a deadline, a peer that has stopped
    /// reading would hold the local connection, and on the SSH side the
    /// forwarded channel, open for as long as the tunnel runs.
    static let closeWaitLimit: TimeAmount = .seconds(30)

    private var partner: GlueHandler?
    private let attachment = NIOLockedValueBox(Attachment.waiting([]))
    /// Whether the partner may read: this side is attached and its channel
    /// writable. Requests made before then are kept in memory with nothing
    /// else to bound them, so it starts false on the forwarded side, whose
    /// glue is created at the accept but added only after a `Task` hop and
    /// the engine's channel setup, and `handlerAdded` clears it on either
    /// side for a channel not active yet. Once attached, the channel's
    /// writability sets it and a change to true resumes the partner's
    /// reads; a writability change before then counts for nothing.
    private let writableCache: NIOLockedValueBox<Bool>
    /// The forwarded side: an SSH child channel on the in-process engine, a
    /// socket on the system ssh. `endOutput` keeps the swift-nio-ssh EOF
    /// order on both; on a socket it changes nothing, as NIO also shuts the
    /// socket down only after the writes queued before.
    private let isForwarded: Bool

    // On this side's own event loop only.
    private var pendingRead = false
    private var inputEnded = false
    private var outputEnded = false
    private var closing = false
    private var lastWrite: EventLoopFuture<Void>?
    private var outputClosed: EventLoopFuture<Void>?
    /// The timer that bounds a close's wait; readable so a test can see it
    /// cancelled.
    private(set) var closeWait: Scheduled<Void>?

    /// Dev-only label for tracing.
    var label: String = "?"

    private init(isForwarded: Bool) {
        self.isForwarded = isForwarded
        writableCache = NIOLockedValueBox(!isForwarded)
    }

    /// Two handlers wired to forward into each other: the first for the
    /// local connection, the second for the forwarded channel.
    static func matchedPair() -> (GlueHandler, GlueHandler) {
        let (local, forwarded) = (
            GlueHandler(isForwarded: false), GlueHandler(isForwarded: true)
        )
        local.partner = forwarded
        forwarded.partner = local
        return (local, forwarded)
    }

    // MARK: Partner-facing operations (thread-safe; hop to our own loop)

    private func request(_ request: Request) {
        let context = attachment.withLockedValue { state -> ChannelHandlerContext? in
            switch state {
            case .waiting(var queue):
                // Released first, so the append does not copy the queue.
                state = .detached
                queue.append(request)
                state = .waiting(queue)
                return nil
            case .attached(let context):
                return context
            case .detached:
                return nil
            }
        }
        guard let context else { return }
        if context.eventLoop.inEventLoop {
            perform(request, context: context)
        } else {
            // NIOLoopBound/`.loopBound` assert on CONSTRUCTION that we're
            // already on the target loop — the opposite of true here, since
            // we're in this branch precisely because we're on a different
            // one. CrossLoopTransfer defers that proof to where it's
            // actually true: inside the `execute` closure, once hopped.
            let transfer = CrossLoopTransfer((context, request))
            context.eventLoop.execute { [self] in
                let (context, request) = transfer.value
                perform(request, context: context)
            }
        }
    }

    private func partnerBecameWritable() {
        guard case .attached(let context) = attachment.withLockedValue({ $0 }) else { return }
        let transfer = CrossLoopTransfer(context)
        context.eventLoop.execute { [self] in
            if pendingRead {
                pendingRead = false
                transfer.value.read()
            }
        }
    }

    /// Safe to call from any thread — backed by the cache, not the channel.
    private var isWritableCached: Bool {
        writableCache.withLockedValue { $0 }
    }

    // MARK: Requests (on our own event loop)

    private func perform(_ request: Request, context: ChannelHandlerContext) {
        guard case .attached = attachment.withLockedValue({ $0 }) else { return }
        switch request {
        case .write(let data):
            guard !closing else { return }
            // The promise marks how far the writes have gone, for a full
            // close that must not drop them. One per forwarded read, which
            // carries a socket read or an SSH packet of bytes.
            let written = context.eventLoop.makePromise(of: Void.self)
            context.writeAndFlush(data, promise: written)
            lastWrite = written.futureResult
        case .endOutput:
            endOutput(context: context)
        case .close:
            closeAfterWrites(context: context)
        case .closeNow:
            closing = true
            context.close(promise: nil)
        }
    }

    /// Ends this side's output after the bytes written before, or closes
    /// this side completely when its input has ended too.
    ///
    /// swift-nio-ssh 0.15.5 accepts a local EOF only from `active` or
    /// `halfClosedLocal`; from `halfClosedLocal` it sends a second EOF; from
    /// `halfClosedRemote` it fails the channel with "Sent EOF out of
    /// sequence" (`ChildChannelStateMachine.sendChannelEOF`,
    /// ChildChannelStateMachine.swift lines 431-449;
    /// https://github.com/apple/swift-nio-ssh/issues/262). The output
    /// therefore ends at most once, and never after this side's own end of
    /// input; both directions are then over and the channel closes instead.
    ///
    /// The state machine takes the server's EOF when it arrives
    /// (`handleInboundChannelEOF`, SSHChildChannel.swift lines 804-811),
    /// but this handler sees it only once the channel delivers its reads
    /// (`tryToRead`, lines 627-647), and the channel checks a local EOF
    /// against the state only when the EOF leaves its write queue
    /// (`_actuallyClose0` queues it behind the data, lines 359-365;
    /// `handleOutboundChannelEOF` checks it, lines 971-975). Two steps keep
    /// the two in step on the forwarded side:
    /// - Held reads are taken first: while `pendingRead` holds reads back
    ///   the channel holds a server EOF too, and `SSHChildChannel.read0`
    ///   delivers every held read at once. They are taken again once the
    ///   last write has gone, in `shutDownOutput`: the local side can stop
    ///   being writable while that write waits, holding back reads, and
    ///   with them a server EOF, anew.
    /// - The output ends only once the last write has gone. Its promise
    ///   completes when the parent channel writes the data, and
    ///   `NIOSSHHandler` flushes child channel writes during a read only
    ///   from `channelReadComplete`, after it has delivered the reads the
    ///   child channels held (NIOSSHHandler.swift lines 202-208 and
    ///   574-579), so a server EOF that came first has reached this handler
    ///   by then. Its other flushes within a read do not apply here: one
    ///   answers a key exchange whose host key check succeeded (lines
    ///   244-253), which on the tunnel's connections happens only for the
    ///   key exchange of the sign-in, before any channel opens
    ///   (`InitialKeyExchangeOnly` fails every later one); the others
    ///   answer a `tcpip-forward` request (lines 431-455), which goes from
    ///   a client to the server, never the other way
    ///   (https://www.rfc-editor.org/rfc/rfc4254#section-7.1).
    ///
    /// The known race that remains: `deliverPendingWrites` sends nothing,
    /// the zero-length EOF included, while the server's window is zero
    /// (SSHChildChannel.swift line 699). When the last write uses up the
    /// window exactly, the EOF waits for the next CHANNEL_WINDOW_ADJUST,
    /// and a server EOF that arrives before that adjustment fails the
    /// channel when the EOF goes. It takes a client that ends its output
    /// right after filling the window, while the target ends its own. The
    /// channel's error then closes both sides at once.
    ///
    /// Remove both steps, and end the output after the end of input, once a
    /// swift-nio-ssh release includes
    /// https://github.com/apple/swift-nio-ssh/pull/267 or another fix that
    /// lets a local EOF follow the server's.
    private func endOutput(context: ChannelHandlerContext) {
        guard !outputEnded, !closing else { return }
        takeHeldReads(context: context)
        guard !closing else { return }
        outputEnded = true
        if inputEnded {
            closeAfterWrites(context: context)
            return
        }
        let closed = context.eventLoop.makePromise(of: Void.self)
        outputClosed = closed.futureResult
        if isForwarded, let lastWrite {
            lastWrite.assumeIsolated().whenComplete { [self] _ in
                shutDownOutput(context: context, promise: closed)
            }
        } else {
            shutDownOutput(context: context, promise: closed)
        }
    }

    /// Sends the end of output, unless the input ended or a close began in
    /// the meantime. Either way the close waits on `promise`, as
    /// `outputClosed`, and runs once it completes.
    private func shutDownOutput(context: ChannelHandlerContext, promise: EventLoopPromise<Void>) {
        if !closing {
            takeHeldReads(context: context)
        }
        if closing || inputEnded {
            promise.succeed(())
            return
        }
        // NIO shuts the socket down for writing only once the writes
        // already queued have gone out
        // (`PendingStreamWritesManager.closeOutbound` in swift-nio
        // 2.101.3), and swift-nio-ssh queues the CHANNEL_EOF behind them
        // (`SSHChildChannel._actuallyClose0`).
        context.close(mode: .output, promise: promise)
    }

    /// On the forwarded side, delivers what the channel holds while
    /// `pendingRead` holds reads back, a server EOF included.
    private func takeHeldReads(context: ChannelHandlerContext) {
        guard isForwarded, pendingRead else { return }
        pendingRead = false
        context.read()
    }

    /// Closes this side completely once what was written to it has gone
    /// out. A full close drops writes not sent yet: NIO fails them
    /// (`BaseStreamSocketChannel.cancelWritesOnClose` in swift-nio
    /// 2.101.3), and also escalates an output close after the end of input
    /// to a full close (`BaseStreamSocketChannel.close0`); swift-nio-ssh
    /// sends CHANNEL_CLOSE ahead of data still waiting for window
    /// (https://github.com/apple/swift-nio-ssh/issues/276). Waits at most
    /// `closeWaitLimit`.
    private func closeAfterWrites(context: ChannelHandlerContext) {
        guard !closing else { return }
        closing = true
        guard let written = outputClosed ?? lastWrite else {
            context.close(promise: nil)
            return
        }
        let label = label
        let limit = context.eventLoop.assumeIsolated().scheduleTask(in: Self.closeWaitLimit) {
            tunnelTrace("glue[\(label)] closing with writes still pending after \(Self.closeWaitLimit)")
            context.close(promise: nil)
        }
        closeWait = limit
        written.assumeIsolated().whenComplete { _ in
            limit.cancel()
            context.close(promise: nil)
        }
    }

    // MARK: ChannelDuplexHandler (all on our own event loop)

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive {
            attach(context: context)
        } else {
            writableCache.withLockedValue { $0 = false }
        }
    }

    /// The writability is published on the next turn of the event loop, not
    /// here: swift-nio-ssh 0.15.5 makes a child channel active while it
    /// still reports itself writable and only afterwards, in the same call,
    /// reports that it is not (`SSHChildChannel.performActivation` calls
    /// `notifyChannelActive()` and then `changeWritability(to: false)`,
    /// SSHChildChannel.swift lines 476-479). Published here, the stale true
    /// would let the partner, on its own loop, take one read the channel
    /// cannot take yet.
    func channelActive(context: ChannelHandlerContext) {
        attach(context: context, publishingWritability: false)
        context.eventLoop.assumeIsolated().execute { [self] in
            guard case .attached = attachment.withLockedValue({ $0 }) else { return }
            updateWritability(context: context)
        }
        context.fireChannelActive()
    }

    /// Does the requests kept while the channel was not active, in order.
    private func attach(context: ChannelHandlerContext, publishingWritability: Bool = true) {
        let queued = attachment.withLockedValue { state -> [Request] in
            guard case .waiting(let queue) = state else { return [] }
            state = .attached(context)
            return queue
        }
        if !queued.isEmpty {
            tunnelTrace("glue[\(label)] doing \(queued.count) request(s) made before the channel opened")
        }
        for request in queued {
            perform(request, context: context)
        }
        if publishingWritability {
            updateWritability(context: context)
        }
    }

    /// Publishes the channel's writability to the partner, and resumes the
    /// partner's reads when it is writable.
    private func updateWritability(context: ChannelHandlerContext) {
        let writable = context.channel.isWritable
        writableCache.withLockedValue { $0 = writable }
        if writable {
            partner?.partnerBecameWritable()
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        closeWait?.cancel()
        closeWait = nil
        attachment.withLockedValue { $0 = .detached }
        partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        tunnelTrace("glue[\(label)] read → forward")
        partner?.request(.write(data))
    }

    /// The in-process engine sets `allowRemoteHalfClosure` on its
    /// direct-tcpip channels (`NIOSSHTransport.openChannel`), so
    /// swift-nio-ssh reports the bastion's CHANNEL_EOF as
    /// `ChannelEvent.inputClosed` and keeps the channel open
    /// (`SSHChildChannel.handleInboundChannelEOF` in swift-nio-ssh 0.15.5).
    /// The tunnel's listeners set it on the local connections, so a
    /// client's shutdown of its writing side arrives the same way. Either
    /// is passed on as the end of the other side's output. Observed with
    /// OpenSSH 10.3p1 as the bastion and a mongod 7.0 without TLS as the
    /// target: mongod dropped a TLS handshake, the SSH side saw
    /// `inputClosed` and no `channelInactive`, and a local client waiting
    /// for the server's reply waited until it gave up itself.
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event {
            inputEnded = true
            partner?.request(.endOutput)
            if outputEnded {
                closeAfterWrites(context: context)
            }
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        closing = true
        attachment.withLockedValue { $0 = .detached }
        partner?.request(.close)
        partner = nil
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        partner?.request(.closeNow)
        closing = true
        context.close(promise: nil)
    }

    func read(context: ChannelHandlerContext) {
        // Backpressure: only keep reading while the partner can absorb writes.
        if let partner, partner.isWritableCached == false {
            pendingRead = true
        } else {
            context.read()
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if case .attached = attachment.withLockedValue({ $0 }) {
            updateWritability(context: context)
        }
        context.fireChannelWritabilityChanged()
    }
}
