import NIOCore

/// Stops a connection's reads while the reader of its result is behind.
/// Rows the driver does not read stay on the server: the socket's buffers
/// fill and the server waits. MySQLNIO 1.10.0 hands rows to a callback
/// that cannot hold back the next one, and its repository has no issue or
/// pull request about it. This can go once a release returns rows as a
/// sequence that stops reading for a slow reader, as PostgresNIO's
/// `PostgresRowSequence` does.
///
/// swift-nio asks for each read with an outbound `read` event, which this
/// handler keeps while the gate is shut and passes on when it opens. It
/// sits next to the socket, before the TLS handler, which asks for reads of
/// its own.
///
/// Everything here runs on the connection's event loop.
final class ReadGate: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = Never

    /// What a server may still send however far its reader is behind: this
    /// many bytes in every `interval`. MySQL and MariaDB end a connection
    /// that takes nothing for `net_write_timeout`, 60 seconds by default
    /// (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_net_write_timeout),
    /// and a reader can stand still that long, on a stalled network volume
    /// for example. The server sees room only once the socket buffers on the
    /// way drain. Within the 60 seconds this lets 6 MB through, more than the
    /// 4 MB a send buffer on Linux grows to by default
    /// (`tcp_wmem`, https://docs.kernel.org/networking/ip-sysctl.html).
    /// Setting the variable for the session instead would cost every connect
    /// a round trip and leave a changed session behind a pooling proxy.
    struct Allowance {
        var bytes = 2 << 20
        var interval = TimeAmount.seconds(20)
    }

    var allowance = Allowance()
    private var context: ChannelHandlerContext?
    private(set) var isShut = false
    private var keptRead = false
    private var staysOpen = false
    /// Bytes to read before the gate may shut again.
    private var owed = 0
    private var timer: RepeatedTask?

    /// Whether the gate has shut since the last `reset()`: the result under
    /// way is larger than its reader has kept up with.
    var hasShut: Bool { timer != nil }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        reset()
    }

    func read(context: ChannelHandlerContext) {
        if isShut { keptRead = true } else { context.read() }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        owed = max(0, owed - unwrapInboundIn(data).readableBytes)
        context.fireChannelRead(data)
    }

    /// Shuts the gate until `open()`. False when it was shut already or may
    /// not shut now.
    func shut() -> Bool {
        guard let context, !isShut, !staysOpen, owed == 0 else { return false }
        isShut = true
        guard timer == nil else { return true }
        timer = context.eventLoop.scheduleRepeatedTask(
            initialDelay: allowance.interval, delay: allowance.interval
        ) { [weak self] _ in
            guard let self else { return }
            self.owed = self.allowance.bytes
            self.open()
        }
        return true
    }

    func open() {
        isShut = false
        guard keptRead else { return }
        keptRead = false
        context?.read()
    }

    /// Opens the gate until `reset()`: the statement was asked to stop, and
    /// the server's answer to that comes after the rows already sent.
    func stayOpen() {
        staysOpen = true
        open()
    }

    /// For the next statement. The answer to it must not wait for the reader
    /// of the last one.
    func reset() {
        timer?.cancel()
        timer = nil
        owed = 0
        staysOpen = false
        open()
    }
}
