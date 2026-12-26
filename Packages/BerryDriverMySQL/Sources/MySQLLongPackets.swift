import BerryDriverKit
import MySQLNIO
import NIOCore

/// Joins and splits the payloads that take more than one packet, which
/// MySQLNIO 1.10.0 does not.
///
/// A payload of 0xFFFFFF bytes or more travels as packets of that length and
/// a shorter last one, empty when nothing is left
/// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_basic_packets.html).
/// `MySQLPacketDecoder` hands over each packet as a whole message, and
/// `MySQLPacketEncoder` writes the low three bytes of any length. Observed in
/// a release build with MySQL 8.4.13 and MariaDB 11.8.10: a prepared
/// statement with such a row fails with "Unknown protocol error", a text
/// result loses the row without an error when its first value is that long,
/// and the next statement gets what is left of the row as its answer. Of a
/// statement of 17 MB the server ran the first part and took the rest for
/// further packets.
///
/// Every message is a `MySQLPacket` between those two and MySQLNIO's
/// connection handler, so that is where payloads are joined and split. The
/// decoder has set the sequence number by then and the encoder numbers each
/// packet it writes, so the numbers stay right.
///
/// https://github.com/vapor/mysql-nio/pull/136 joined received packets in
/// the decoder and was closed without a merge. Remove this file once a
/// mysql-nio release joins the packets it receives and splits those it
/// sends; `MySQLLongPacketTests` tells.
enum MySQLLongPackets {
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

    /// Sets up a connection that has logged in, or closes it when that
    /// fails: a long value could read wrong. One the server has closed
    /// already has no pipeline left, and says so at its first statement. The
    /// limit is a parameter so a test needs no payload of a gigabyte.
    static func install(
        on connection: MySQLConnection, longestPayload limit: Int = longestPayload
    ) -> EventLoopFuture<MySQLConnection> {
        connection.eventLoop.submit {
            guard connection.channel.isActive else { return connection }
            let pipeline = connection.channel.pipeline.syncOperations
            let decoder = try pipeline.handler(type: ByteToMessageHandler<MySQLPacketDecoder>.self)
            let encoder = try pipeline.handler(type: MessageToByteHandler<MySQLPacketEncoder>.self)
            try pipeline.addHandler(MySQLPacketSplitter(), position: .after(encoder))
            try pipeline.addHandler(MySQLLongPacketWatch(decoder: decoder, limit: limit), position: .before(decoder))
            return connection
        }.flatMapError { error in
            // MySQLConnection asserts on deinit that its channel is closed.
            connection.close().recover { _ in }.flatMapThrowing { _ -> MySQLConnection in throw error }
        }
    }

    /// Refuses a payload the server does not accept. The server would answer
    /// it by closing the connection, and with it an open transaction
    /// (https://dev.mysql.com/doc/refman/8.4/en/packet-too-large.html). It
    /// has to be shorter than `max_allowed_packet`: MySQL 8.4.13 and MariaDB
    /// 11.8.10 refuse one of exactly that length and take one a byte
    /// shorter. Only a payload of several packets costs the question; when
    /// it is not answered the payload is sent.
    static func requireAccepted(
        _ sql: String, binds: [MySQLData] = [], on connection: MySQLConnection
    ) async throws {
        let length = max(1 + sql.utf8.count, executeLength(binds))
        guard length >= longestPacket else { return }
        let rows = try? await connection.simpleQuery("SELECT @@max_allowed_packet").get()
        guard let answer = rows?.first?.values.first ?? nil,
              let accepted = Int(String(buffer: answer)), length >= accepted else { return }
        throw DriverError.statementTooLong(bytes: length, limit: accepted)
    }

    /// The length of the COM_STMT_EXECUTE that MySQLNIO writes for `binds`:
    /// the command, the statement's ID, the flags and the iteration count,
    /// 10 bytes, then a bit for each value that says whether it is NULL, the
    /// flag before the types, and for each value its type, 2 bytes, and the
    /// value
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_com_stmt_execute.html).
    static func executeLength(_ binds: [MySQLData]) -> Int {
        guard !binds.isEmpty else { return 10 }
        return binds.reduce(10 + (binds.count + 7) / 8 + 1) { $0 + 2 + valueLength($1) }
    }

    private static func valueLength(_ value: MySQLData) -> Int {
        guard let length = value.buffer?.readableBytes else { return 0 }
        switch value.type {
        // The numbers `MySQLDriverConnection.binds(for:)` makes go without
        // their length.
        case .tiny, .longlong, .double: return length
        default: break
        }
        switch length {
        case ..<251: return 1 + length
        case ..<(1 << 16): return 3 + length
        case ..<(1 << 24): return 4 + length
        default: return 9 + length
        }
    }
}

/// Follows the packets of a connection by their headers.
struct MySQLPacketHeaders {
    /// Bytes of the current packet still to come.
    private var rest = 0
    /// The first bytes of a header that the end of a read cut, and how many.
    private var header: UInt32 = 0
    private var headerBytes: UInt32 = 0

    /// Whether a packet of `MySQLLongPackets.longestPacket` bytes begins in
    /// `bytes`, which go on where those of the last call ended. After true
    /// the headers are not followed any further.
    mutating func beginsLongPacket(in bytes: UnsafeRawBufferPointer) -> Bool {
        var index = 0
        while index < bytes.count {
            if rest > 0 {
                let step = min(rest, bytes.count - index)
                rest -= step
                index += step
                continue
            }
            if headerBytes == 0, bytes.count - index >= 4 {
                header = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: index, as: UInt32.self))
                index += 4
            } else {
                header |= UInt32(bytes[index]) << (8 * headerBytes)
                headerBytes += 1
                index += 1
                guard headerBytes == 4 else { continue }
            }
            rest = Int(header & 0xFF_FFFF)
            header = 0
            headerBytes = 0
            if rest == MySQLLongPackets.longestPacket { return true }
        }
        return false
    }
}

/// Adds the joining handler when the first long packet begins, before
/// MySQLNIO's decoder can have the whole of it. A handler for `MySQLPacket`
/// costs every row one more step through the pipeline: a million rows of
/// four short columns took 1.54 s with it and 1.50 s without it or with this
/// handler, which only looks at each header (release build, MySQL 8.4.13 on
/// the same machine).
///
/// Its first byte must be the first of a packet. It is added when the login
/// has just been accepted, and from then on the server only answers
/// commands, of which none is sent yet.
private final class MySQLLongPacketWatch: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let decoder: ByteToMessageHandler<MySQLPacketDecoder>
    private let limit: Int
    private var headers = MySQLPacketHeaders()
    private var joins = false

    init(decoder: ByteToMessageHandler<MySQLPacketDecoder>, limit: Int) {
        self.decoder = decoder
        self.limit = limit
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if !joins, unwrapInboundIn(data).withUnsafeReadableBytes({ headers.beginsLongPacket(in: $0) }) {
            joins = true
            do {
                try context.pipeline.syncOperations.addHandler(MySQLPacketJoiner(limit: limit), position: .after(decoder))
            } catch {
                context.fireErrorCaught(error)
                context.close(promise: nil)
                return
            }
        }
        context.fireChannelRead(data)
    }
}

private final class MySQLPacketJoiner: ChannelInboundHandler {
    typealias InboundIn = MySQLPacket
    typealias InboundOut = MySQLPacket

    private enum State {
        /// The next packet begins a payload.
        case between
        /// The next packet continues the payload in `joined`.
        case joining
        /// A payload passed the limit. Everything up to the end of the
        /// result is dropped; `midPayload` when the next packet continues
        /// one.
        case dropping(midPayload: Bool)
    }

    private let limit: Int
    private var state = State.between
    /// The packets of a payload so far. Beside the state, not in it, so that
    /// each packet is appended in place: a copy of the buffer for every
    /// 16 MB would make a long value take time by the square of its length.
    private var joined = ByteBuffer()

    init(limit: Int) {
        self.limit = limit
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let packet = unwrapInboundIn(data)
        let isLast = packet.payload.readableBytes < MySQLLongPackets.longestPacket
        switch state {
        case .between where isLast:
            context.fireChannelRead(data)
        case .between, .joining:
            join(packet, isLast: isLast, context: context)
        case .dropping(midPayload: true):
            state = .dropping(midPayload: !isLast)
        case .dropping(midPayload: false):
            drop(packet, isLast: isLast, context: context)
        }
    }

    private func join(_ packet: MySQLPacket, isLast: Bool, context: ChannelHandlerContext) {
        guard joined.readableBytes + packet.payload.readableBytes <= limit else {
            joined = ByteBuffer()
            state = .dropping(midPayload: !isLast)
            return
        }
        joined.writeImmutableBuffer(packet.payload)
        guard isLast else {
            state = .joining
            return
        }
        state = .between
        let whole = MySQLPacket(payload: joined)
        joined = ByteBuffer()
        context.fireChannelRead(wrapInboundOut(whole))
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
        payload.writeInteger(MySQLLongPackets.payloadTooLong.rawValue, endianness: .little)
        payload.writeString("#HY000A row is longer than \(limit) bytes")
        return MySQLPacket(payload: payload)
    }
}

private final class MySQLPacketSplitter: ChannelOutboundHandler {
    typealias OutboundIn = MySQLPacket
    typealias OutboundOut = MySQLPacket

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        var rest = unwrapOutboundIn(data).payload
        guard rest.readableBytes >= MySQLLongPackets.longestPacket else {
            context.write(data, promise: promise)
            return
        }
        while let part = rest.readSlice(length: MySQLLongPackets.longestPacket) {
            context.write(wrapOutboundOut(MySQLPacket(payload: part)), promise: nil)
        }
        context.write(wrapOutboundOut(MySQLPacket(payload: rest)), promise: promise)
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
