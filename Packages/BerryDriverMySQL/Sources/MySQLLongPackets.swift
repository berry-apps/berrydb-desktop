import BerryDriverKit
import MySQLNIO
import NIOCore

/// Joins and splits the payloads that take more than one packet, which
/// MySQLNIO 1.10.0 does not.
///
/// A payload of 0xFFFFFF bytes or more travels as packets of that length and
/// a shorter last one, empty when nothing is left
/// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_basic_packets.html).
/// `MySQLPacketDecoder` hands over each packet as a whole message: a row with
/// a value that long fails, and what is left of it answers the next
/// statement. `MySQLPacketEncoder` writes the low three bytes of any length:
/// the server then reads the middle of a long statement as packets of their
/// own, commands included.
///
/// The handler sits between those two and MySQLNIO's connection handler,
/// where every message is a `MySQLPacket`. The decoder has set the sequence
/// number by then and the encoder numbers each packet it writes, so the
/// numbers stay right.
///
/// https://github.com/vapor/mysql-nio/pull/136 joined received packets in
/// the decoder and was closed without a merge. Remove this file once a
/// mysql-nio release joins the packets it receives and splits those it
/// sends; `MySQLLongPacketTests` tells.
final class MySQLLongPackets: ChannelDuplexHandler {
    typealias InboundIn = MySQLPacket
    typealias InboundOut = MySQLPacket
    typealias OutboundIn = MySQLPacket
    typealias OutboundOut = MySQLPacket

    /// A packet this long is continued by the next one.
    static let longestPacket = 0xFF_FFFF

    /// The longest payload joined, 1 GiB. No single value is longer: that is
    /// the most `max_allowed_packet` can be set to
    /// (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_max_allowed_packet).
    /// A row of several such values can be, and a `ByteBuffer` holds less
    /// than 4 GiB (swift-nio 2.101.3).
    static let longestPayload = 1 << 30

    /// CR_NET_PACKET_TOO_LARGE, from the numbers a client gives its own
    /// errors, so no server sends it
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/client-error-reference.html).
    static let payloadTooLong: MySQLProtocol.ErrorCode = 2020

    private enum State {
        /// The next packet begins a payload.
        case between
        /// The packets of a payload so far.
        case joining(ByteBuffer)
        /// A payload passed the limit. Everything up to the end of the
        /// result is dropped; `midPayload` when the next packet continues
        /// one.
        case dropping(midPayload: Bool)
    }

    private let limit: Int
    private var state = State.between

    private init(limit: Int) {
        self.limit = limit
    }

    /// Adds the handler to a connection that has logged in, or closes the
    /// connection when it cannot: without the handler a long value could
    /// read wrong. One the server has closed already has no pipeline left,
    /// and says so at its first statement. The limit is a parameter so a
    /// test needs no payload of a gigabyte.
    static func install(
        on connection: MySQLConnection, longestPayload limit: Int = longestPayload
    ) -> EventLoopFuture<MySQLConnection> {
        connection.eventLoop.submit {
            guard connection.channel.isActive else { return connection }
            let pipeline = connection.channel.pipeline.syncOperations
            let encoder = try pipeline.handler(type: MessageToByteHandler<MySQLPacketEncoder>.self)
            try pipeline.addHandler(MySQLLongPackets(limit: limit), position: .after(encoder))
            return connection
        }.flatMapError { error in
            // MySQLConnection asserts on deinit that its channel is closed.
            connection.close().recover { _ in }.flatMapThrowing { throw error }
        }
    }

    // MARK: - Received

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let packet = unwrapInboundIn(data)
        let isLast = packet.payload.readableBytes < Self.longestPacket
        switch state {
        case .between where isLast:
            context.fireChannelRead(data)
        case .between:
            join(packet, isLast: isLast, to: context.channel.allocator.buffer(capacity: 2 * Self.longestPacket), context: context)
        case .joining(let payload):
            // Lets go of the state's own reference, so that appending does
            // not copy what is joined already.
            state = .between
            join(packet, isLast: isLast, to: payload, context: context)
        case .dropping(midPayload: true):
            state = .dropping(midPayload: !isLast)
        case .dropping(midPayload: false):
            drop(packet, isLast: isLast, context: context)
        }
    }

    private func join(_ packet: MySQLPacket, isLast: Bool, to joined: ByteBuffer, context: ChannelHandlerContext) {
        guard joined.readableBytes + packet.payload.readableBytes <= limit else {
            state = .dropping(midPayload: !isLast)
            return
        }
        var joined = joined
        joined.writeImmutableBuffer(packet.payload)
        if isLast {
            context.fireChannelRead(wrapInboundOut(MySQLPacket(payload: joined)))
        } else {
            state = .joining(joined)
        }
    }

    /// Drops a packet that begins a payload, unless it ends the result. The
    /// end becomes an error, and MySQLNIO then closes the statement and sends
    /// the next one as after any error of the server's. An error that ends
    /// the result, such as the one a cancel brings, stays as it is.
    private func drop(_ packet: MySQLPacket, isLast: Bool, context: ChannelHandlerContext) {
        if packet.isError {
            state = .between
            context.fireChannelRead(wrapInboundOut(packet))
        } else if packet.endsRows {
            state = .between
            context.fireChannelRead(wrapInboundOut(refusal(context.channel.allocator)))
        } else {
            state = .dropping(midPayload: !isLast)
        }
    }

    /// An ERR packet
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_basic_err_packet.html).
    private func refusal(_ allocator: ByteBufferAllocator) -> MySQLPacket {
        var payload = allocator.buffer(capacity: 64)
        payload.writeInteger(0xFF, as: UInt8.self)
        payload.writeInteger(Self.payloadTooLong.rawValue, endianness: .little)
        payload.writeString("#HY000A row is longer than \(limit) bytes")
        return MySQLPacket(payload: payload)
    }

    // MARK: - Sent

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        var rest = unwrapOutboundIn(data).payload
        guard rest.readableBytes >= Self.longestPacket else {
            context.write(data, promise: promise)
            return
        }
        while let part = rest.readSlice(length: Self.longestPacket) {
            context.write(wrapOutboundOut(MySQLPacket(payload: part)), promise: nil)
        }
        context.write(wrapOutboundOut(MySQLPacket(payload: rest)), promise: promise)
    }

    /// Refuses a payload longer than the server accepts. The server would
    /// answer it by closing the connection, and with it an open transaction
    /// (https://dev.mysql.com/doc/refman/8.4/en/packet-too-large.html). Only
    /// a payload of several packets costs the question; when it is not
    /// answered the payload is sent.
    static func requireAccepted(
        _ sql: String, binds: [MySQLData] = [], on connection: MySQLConnection
    ) async throws {
        // A bound value has its type, 2 bytes, and at most 9 bytes for its
        // length around it, and COM_STMT_EXECUTE begins with 11 bytes and
        // one bit for each value.
        let bound = binds.reduce(11 + binds.count) { $0 + 11 + ($1.buffer?.readableBytes ?? 0) }
        let length = max(1 + sql.utf8.count, bound)
        guard length >= longestPacket else { return }
        let rows = try? await connection.simpleQuery("SELECT @@max_allowed_packet").get()
        guard let answer = rows?.first?.values.first ?? nil,
              let accepted = Int(String(buffer: answer)), length > accepted else { return }
        throw DriverError.statementTooLong(bytes: length, limit: accepted)
    }
}

extension MySQLPacket {
    /// Whether the packet ends the rows of a result. `isEOF` looks at the
    /// first byte alone, 0xFE, which also begins a text row whose first
    /// value is 2^24 bytes or longer: it is the marker of an 8-byte length
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_basic_dt_integers.html).
    /// No packet that ends rows is that long.
    var endsRows: Bool {
        isEOF && payload.readableBytes < MySQLLongPackets.longestPacket
    }
}

extension MySQLConnection {
    /// Takes the place of MySQLNIO's `simpleQuery(_:)` for every call in this
    /// module: a method of the class goes before one of a protocol it
    /// conforms to. MySQLNIO's ends the result, without an error, at a row
    /// whose first value is 2^24 bytes or longer; see `MySQLPacket.endsRows`.
    /// It goes with `MySQLLongPackets`, once `isEOF` looks at the length.
    func simpleQuery(_ sql: String) -> EventLoopFuture<[MySQLRow]> {
        let command = MySQLTextRowsCommand(sql: sql)
        return send(command, logger: logger).map { command.rows }
    }
}

/// MySQLNIO's `MySQLSimpleQueryCommand` (1.10.0) with another test for the
/// end of the rows. MySQLNIO calls it on the connection's event loop only,
/// and its rows are read there too.
private final class MySQLTextRowsCommand: MySQLCommand, @unchecked Sendable {
    private enum State {
        case ready
        case columns(count: UInt64)
        case rows
    }

    private let sql: String
    private var state = State.ready
    private var columns: [MySQLProtocol.ColumnDefinition41] = []
    private(set) var rows: [MySQLRow] = []

    init(sql: String) {
        self.sql = sql
    }

    func activate(capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        MySQLCommandState(response: [try .encode(MySQLProtocol.COM_QUERY(query: sql), capabilities: capabilities)])
    }

    func handle(packet: inout MySQLPacket, capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        guard !packet.isError else {
            throw Self.error(try packet.decode(MySQLProtocol.ERR_Packet.self, capabilities: capabilities))
        }
        switch state {
        case .ready:
            if packet.isOK { return MySQLCommandState(done: true) }
            state = .columns(count: try packet.decode(MySQLProtocol.COM_QUERY_Response.self, capabilities: capabilities).columnCount)
        case .columns(let count):
            columns.append(try packet.decode(MySQLProtocol.ColumnDefinition41.self, capabilities: capabilities))
            if columns.count == Int(count) { state = .rows }
        case .rows:
            if packet.endsRows { return MySQLCommandState(done: true) }
            let row = try MySQLProtocol.TextResultSetRow.decode(from: &packet, columnCount: columns.count)
            rows.append(MySQLRow(format: .text, columnDefinitions: columns, values: row.values))
        }
        return MySQLCommandState()
    }

    private static func error(_ packet: MySQLProtocol.ERR_Packet) -> MySQLError {
        switch packet.errorCode {
        case .DUP_ENTRY: .duplicateEntry(packet.errorMessage)
        case .PARSE_ERROR: .invalidSyntax(packet.errorMessage)
        default: .server(packet)
        }
    }
}
