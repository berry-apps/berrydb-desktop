import BerryDriverKit
import NIOCore
import NIOSSL
import PostgresNIO

/// Ends a connection at the first message that is longer than
/// `ConnectionConfig.longestMessage`, once its length is read. PostgresNIO
/// 1.33.0 reads every message whole, which for a row can be a gigabyte, and
/// has no limit to set.
///
/// It stands before PostgresNIO's handlers from the start, so the first byte
/// it sees begins a message. Where PostgresNIO opens TLS itself, the server
/// first answers the request for it with one byte
/// (https://www.postgresql.org/docs/current/protocol-flow.html#PROTOCOL-FLOW-SSL).
/// PostgresNIO adds the TLS handler while it reads that byte, behind this
/// one, and another of this kind then takes the place behind TLS.
final class PostgresMessageLimit: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer

    private let limit: Int
    /// Whether the answer about TLS can still come.
    private var isFirst: Bool
    private var headers = PostgresMessageHeaders()
    private var hasEnded = false
    /// What the connection ends with, until PostgresNIO has it.
    private var refusal: DriverError?

    private init(_ limit: Int, isFirst: Bool) {
        (self.limit, self.isFirst) = (limit, isFirst)
    }

    /// To be called before PostgresNIO is given the channel. `asksForTLS`
    /// says whether PostgresNIO will ask the server for it.
    static func install(on channel: any Channel, _ limit: Int, asksForTLS: Bool) async throws {
        try await channel.eventLoop.submit {
            try channel.pipeline.syncOperations.addHandler(PostgresMessageLimit(limit, isFirst: asksForTLS))
        }.get()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // Over TLS the channel stays open until the server has answered.
        guard !hasEnded else { return }
        var bytes = unwrapInboundIn(data)
        if isFirst, let answer = bytes.getInteger(at: bytes.readerIndex, as: UInt8.self) {
            isFirst = false
            if answer == UInt8(ascii: "S") {
                context.fireChannelRead(data)
                return moveBehindTLS(context)
            }
            if answer == UInt8(ascii: "N") { bytes.moveReaderIndex(forwardBy: 1) }
        }
        if bytes.withUnsafeReadableBytes({ headers.beginsMessage(longerThan: limit, in: $0) }) {
            end(context)
        } else {
            context.fireChannelRead(data)
        }
    }

    private func moveBehindTLS(_ context: ChannelHandlerContext) {
        let pipeline = context.pipeline.syncOperations
        do {
            let tls = try pipeline.handler(type: NIOSSLClientHandler.self)
            try pipeline.addHandler(PostgresMessageLimit(limit, isFirst: false), position: .after(tls))
            pipeline.removeHandler(self, promise: nil)
        } catch {
            // Without TLS here PostgresNIO has ended the connection.
            context.close(promise: nil)
        }
    }

    /// Closes before the statement fails: a statement sent on a channel that
    /// closes just then would never end (`requireOpenConnection`). PostgresNIO
    /// fails the statement with what reaches it first, so it hears of the
    /// refusal before it hears that the channel is closed, which without TLS
    /// is during `close`.
    private func end(_ context: ChannelHandlerContext) {
        hasEnded = true
        refusal = .rowTooLong(limit: limit)
        context.close(promise: nil)
        giveRefusal(context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        giveRefusal(context)
        context.fireChannelInactive()
    }

    private func giveRefusal(_ context: ChannelHandlerContext) {
        guard let refusal else { return }
        self.refusal = nil
        context.fireErrorCaught(refusal)
    }
}

/// Follows the messages of a server by their headers: a byte for the kind,
/// and the length in four bytes, which counts itself
/// (https://www.postgresql.org/docs/current/protocol-message-formats.html).
struct PostgresMessageHeaders {
    /// Bytes of the current message still to come.
    private var rest = 0
    /// The first bytes of a header that the end of a read cut, and how many.
    private var header: UInt64 = 0
    private var headerBytes = 0

    /// Whether a message with a length over `limit` begins in `bytes`, which
    /// go on where those of the last call ended. After true the headers are
    /// not followed any further.
    mutating func beginsMessage(longerThan limit: Int, in bytes: UnsafeRawBufferPointer) -> Bool {
        var index = 0
        while index < bytes.count {
            if rest > 0 {
                let step = min(rest, bytes.count - index)
                rest -= step
                index += step
                continue
            }
            header = header << 8 | UInt64(bytes[index])
            headerBytes += 1
            index += 1
            guard headerBytes == 5 else { continue }
            let length = Int(header & 0xFFFF_FFFF)
            if length > limit { return true }
            rest = max(length - 4, 0)
            header = 0
            headerBytes = 0
        }
        return false
    }
}
