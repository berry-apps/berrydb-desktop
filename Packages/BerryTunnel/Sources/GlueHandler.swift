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
/// in order and done once that channel is active — this is what lets the
/// listener run with plain autoRead instead of fragile read-gating during
/// setup. Being added is not enough: both engines add the glue before the
/// channel is active, in swift-nio-ssh's child channel initializer or in a
/// `ClientBootstrap` initializer before the socket connects, and NIO shuts
/// a socket that is still connecting down for writing at once without
/// sending anything (`BaseStreamSocketChannel.close0` in swift-nio
/// 2.101.3), so an end of output asked for then would be lost.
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
        /// wait here, in order.
        case waiting([Request])
        case attached(ChannelHandlerContext)
        /// Removed from its channel: requests are dropped.
        case detached
    }

    private var partner: GlueHandler?
    private let attachment = NIOLockedValueBox(Attachment.waiting([]))
    private let writableCache = NIOLockedValueBox(true)
    private let readsBeforeEndingOutput: Bool

    // On this side's own event loop only.
    private var pendingRead = false
    private var inputEnded = false
    private var outputEnded = false
    private var closing = false
    private var lastWrite: EventLoopFuture<Void>?
    private var outputClosed: EventLoopFuture<Void>?

    /// Dev-only label for tracing.
    var label: String = "?"

    private init(readsBeforeEndingOutput: Bool) {
        self.readsBeforeEndingOutput = readsBeforeEndingOutput
    }

    /// Two handlers wired to forward into each other: the first for the
    /// local connection, the second for the forwarded channel.
    static func matchedPair() -> (GlueHandler, GlueHandler) {
        let (local, forwarded) = (
            GlueHandler(readsBeforeEndingOutput: false), GlueHandler(readsBeforeEndingOutput: true)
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
    /// swift-nio-ssh 0.15.5 sends a CHANNEL_EOF only from a channel that has
    /// neither sent one nor received the server's
    /// (`ChildChannelStateMachine.sendChannelEOF`): after the server's EOF
    /// it fails the channel with "Sent EOF out of sequence", and a second
    /// `close(mode: .output)` sends a second EOF
    /// (https://github.com/apple/swift-nio-ssh/issues/262). The output
    /// therefore ends at most once, and never after this side's own end of
    /// input; both directions are then over and the channel closes instead.
    /// The server's EOF reaches the state machine when it arrives but this
    /// handler only when the channel delivers its reads, which it holds
    /// while `pendingRead` holds reads back; the forwarded side reads first
    /// so a held EOF is delivered (`SSHChildChannel.read0` delivers every
    /// held read at once). Remove the read, and end the output after the
    /// end of input, once a swift-nio-ssh release includes
    /// https://github.com/apple/swift-nio-ssh/pull/267.
    private func endOutput(context: ChannelHandlerContext) {
        guard !outputEnded, !closing else { return }
        if readsBeforeEndingOutput, pendingRead {
            pendingRead = false
            context.read()
            guard !closing else { return }
        }
        outputEnded = true
        if inputEnded {
            closeAfterWrites(context: context)
            return
        }
        // NIO shuts the socket down for writing only once the writes
        // already queued have gone out
        // (`PendingStreamWritesManager.closeOutbound` in swift-nio
        // 2.101.3), and swift-nio-ssh queues the CHANNEL_EOF behind them
        // (`SSHChildChannel._actuallyClose0`).
        let closed = context.eventLoop.makePromise(of: Void.self)
        context.close(mode: .output, promise: closed)
        outputClosed = closed.futureResult
    }

    /// Closes this side completely once what was written to it has gone
    /// out. A full close drops writes not sent yet: NIO fails them
    /// (`BaseStreamSocketChannel.cancelWritesOnClose` in swift-nio
    /// 2.101.3), and also escalates an output close after the end of input
    /// to a full close (`BaseStreamSocketChannel.close0`); swift-nio-ssh
    /// sends CHANNEL_CLOSE ahead of data still waiting for window
    /// (https://github.com/apple/swift-nio-ssh/issues/276). Waits as long
    /// as the peer takes to read them, as the kernel does for a socket
    /// closed with data unsent.
    private func closeAfterWrites(context: ChannelHandlerContext) {
        guard !closing else { return }
        closing = true
        guard let written = outputClosed ?? lastWrite else {
            context.close(promise: nil)
            return
        }
        written.assumeIsolated().whenComplete { _ in
            context.close(promise: nil)
        }
    }

    // MARK: ChannelDuplexHandler (all on our own event loop)

    func handlerAdded(context: ChannelHandlerContext) {
        writableCache.withLockedValue { $0 = context.channel.isWritable }
        if context.channel.isActive {
            attach(context: context)
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        attach(context: context)
        context.fireChannelActive()
    }

    /// Does the requests kept while the channel was not active, in order.
    private func attach(context: ChannelHandlerContext) {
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
    }

    func handlerRemoved(context: ChannelHandlerContext) {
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
        let writable = context.channel.isWritable
        writableCache.withLockedValue { $0 = writable }
        if writable {
            partner?.partnerBecameWritable()
        }
        context.fireChannelWritabilityChanged()
    }
}
