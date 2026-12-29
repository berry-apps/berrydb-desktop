import MySQLNIO
import NIOCore

extension MySQLConnection {
    /// This and `query(_:_:)` take the place of MySQLNIO's methods of the same
    /// name for every call in this module: a method of the class goes before
    /// one of a protocol it conforms to.
    func simpleQuery(_ sql: String) -> EventLoopFuture<[MySQLRow]> {
        let command = MySQLRowsCommand(sql)
        return run(command).map { command.rows }
    }

    /// Prepares `sql` and runs it with `binds`.
    func query(_ sql: String, _ binds: [MySQLData] = []) -> EventLoopFuture<[MySQLRow]> {
        let command = MySQLRowsCommand(sql, binds: binds)
        return run(command).map { command.rows }
    }

    /// The same, with each row as it comes. `onOK` has the affected rows and
    /// the last insert ID of a statement without a result.
    func query(
        _ sql: String, _ binds: [MySQLData] = [], onRow: @escaping @Sendable (MySQLRow) -> Void,
        onOK: @escaping @Sendable (MySQLProtocol.OK_Packet) -> Void
    ) -> EventLoopFuture<Void> {
        run(MySQLRowsCommand(sql, binds: binds, onRow: onRow, onOK: onOK))
    }

    /// The columns that `sql` would return. The server prepares it and is not
    /// told to run it.
    func describe(_ sql: String) -> EventLoopFuture<[MySQLProtocol.ColumnDefinition41]> {
        let command = MySQLRowsCommand(sql, binds: [], isRun: false)
        return run(command).map { command.columns }
    }

    /// Sends `command` from the event loop, where the connection cannot end
    /// in between. `send` of MySQLNIO 1.10.0 looks whether it is open and then
    /// hands the command over: from another thread the end can come in
    /// between, and the command is kept and never answered:
    /// https://github.com/vapor/mysql-nio/issues/141. Send it directly once
    /// a release of MySQLNIO fixes that.
    private func run(_ command: MySQLRowsCommand) -> EventLoopFuture<Void> {
        eventLoop.flatSubmit { self.send(command, logger: self.logger) }
    }
}

/// Runs one statement, as text or prepared, and reads its result, or only
/// asks what columns that has.
///
/// It takes the place of two commands of MySQLNIO 1.10.0. A number or length
/// that the protocol or the packet has no room for ends the statement with an
/// error, a text result does not end at a row whose first value is 2^24 bytes
/// or longer (`MySQLPacket.endsRows`), and a statement prepared without
/// columns can answer with some after its placeholders, as `EXPLAIN` does.
/// Remove it once the commands of MySQLNIO read rows the same way.
///
/// MySQLNIO calls it on the connection's event loop only, and its rows are
/// read there too.
final class MySQLRowsCommand: MySQLCommand, @unchecked Sendable {
    /// What the next packet is. The order is that of
    /// https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_com_stmt_prepare.html,
    /// and of
    /// https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_com_query_response.html
    /// with CLIENT_DEPRECATE_EOF, which MySQLNIO asks for.
    private enum Step {
        case answerToPrepare
        /// A definition of a parameter or a column that follows that answer.
        case prepared(left: Int)
        /// The same of a statement that is only described. The parameters
        /// come first.
        case described(parameters: Int, left: Int)
        case columnCount
        case column(left: Int)
        case row
    }

    /// What the command does after a packet.
    struct Reply {
        var packets: [MySQLPacket] = []
        /// The command has ended, with `error` when it failed.
        var isLast = false
        var error: (any Error)?
    }

    /// The most columns a result is read with. The answer to a prepare counts
    /// them in 16 bits, so no statement has more; a table has at most 4096
    /// (https://dev.mysql.com/doc/refman/8.4/en/column-count-limit.html).
    static let mostColumns: UInt64 = 0xFFFF

    private let sql: String
    /// Nil for a statement sent as text.
    private let binds: [MySQLData]?
    /// False for a statement that is prepared, described and closed.
    private let isRun: Bool
    private let onRow: (@Sendable (MySQLRow) -> Void)?
    private let onOK: (@Sendable (MySQLProtocol.OK_Packet) -> Void)?
    /// The rows when there is no `onRow`.
    private(set) var rows: [MySQLRow] = []

    private var step: Step
    /// The prepared statement the server keeps until it is closed.
    private var statementID: UInt32?
    private(set) var columns: [MySQLProtocol.ColumnDefinition41] = []
    /// `fixedLength` of each column, looked up once and not for every value.
    private var fixedLengths: [Int?] = []
    /// Why a row could not be read. The rows after it are dropped, and the
    /// statement fails at the end of the result, so that the connection can
    /// run the next one.
    private var failure: (any Error)?

    init(
        _ sql: String, binds: [MySQLData]? = nil, isRun: Bool = true, onRow: (@Sendable (MySQLRow) -> Void)? = nil,
        onOK: (@Sendable (MySQLProtocol.OK_Packet) -> Void)? = nil
    ) {
        self.sql = sql
        self.binds = binds
        self.isRun = isRun
        self.onRow = onRow
        self.onOK = onOK
        step = binds == nil ? .columnCount : .answerToPrepare
    }

    func activate(capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        // COM_QUERY or COM_STMT_PREPARE, each the command's byte and the text
        // (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_com_query.html).
        var packet = MySQLPacket()
        packet.payload.reserveCapacity(1 + sql.utf8.count)
        packet.payload.writeInteger(binds == nil ? 0x03 : 0x16, as: UInt8.self)
        packet.payload.writeString(sql)
        return MySQLCommandState(response: [packet])
    }

    func handle(packet: inout MySQLPacket, capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        let next = reply(to: packet)
        // Each command, and each packet sent on its own, counts from 0.
        let startsOver = next.isLast || !next.packets.isEmpty
        return MySQLCommandState(response: next.packets, done: next.isLast, resetSequence: startsOver, error: next.error)
    }

    func reply(to packet: MySQLPacket) -> Reply {
        do {
            guard packet.isError else { return try read(packet) }
            return end(with: try Self.error(in: packet))
        } catch {
            return end(with: error)
        }
    }

    private func read(_ packet: MySQLPacket) throws -> Reply {
        switch step {
        case .answerToPrepare:
            return try execute(prepared: packet)
        case .prepared(let left):
            _ = try Self.definition(in: packet)
            step = left > 1 ? .prepared(left: left - 1) : .columnCount
        case .described(let parameters, let left):
            let definition = try Self.definition(in: packet)
            if parameters == 0 { columns.append(definition) }
            guard left > 1 else { return end(with: nil) }
            step = .described(parameters: max(0, parameters - 1), left: left - 1)
        case .columnCount:
            // A statement without a result is answered with OK.
            guard !packet.isOK else {
                if let onOK { onOK(try Self.ok(in: packet)) }
                return end(with: nil)
            }
            var payload = packet.payload
            let count = try payload.readLengthEncodedNumber()
            guard (1...Self.mostColumns).contains(count) else { throw MySQLError.protocolError }
            step = .column(left: Int(count))
        case .column(let left):
            let column = try Self.definition(in: packet)
            columns.append(column)
            fixedLengths.append(column.columnType.fixedLength)
            step = left > 1 ? .column(left: left - 1) : .row
        case .row:
            guard !packet.endsRows else { return end(with: failure) }
            guard failure == nil else { break }
            do {
                let isText = binds == nil
                let values = try isText ? textValues(of: packet) : binaryValues(of: packet)
                let row = MySQLRow(format: isText ? .text : .binary, columnDefinitions: columns, values: values)
                if let onRow { onRow(row) } else { rows.append(row) }
            } catch {
                failure = error
            }
        }
        return Reply()
    }

    /// COM_STMT_PREPARE_OK: a zero, the statement's ID, the number of columns
    /// and that of parameters. The statement is run before the definitions
    /// have come, which saves a round trip.
    private func execute(prepared answer: MySQLPacket) throws -> Reply {
        var payload = answer.payload
        guard payload.readInteger(as: UInt8.self) == 0,
              let id = payload.readInteger(endianness: .little, as: UInt32.self),
              let columns = payload.readInteger(endianness: .little, as: UInt16.self),
              let parameters = payload.readInteger(endianness: .little, as: UInt16.self)
        else { throw MySQLError.protocolError }
        statementID = id
        let definitions = Int(columns) + Int(parameters)
        guard isRun else {
            guard definitions > 0 else { return end(with: nil) }
            step = .described(parameters: Int(parameters), left: definitions)
            return Reply()
        }
        step = definitions > 0 ? .prepared(left: definitions) : .columnCount
        return Reply(packets: [MySQLPacket(executing: id, binds: binds ?? [])])
    }

    /// Ends the command, and closes the statement on the server, which does
    /// not answer that.
    private func end(with error: (any Error)?) -> Reply {
        let closing = statementID.map { [MySQLPacket(closing: $0)] } ?? []
        statementID = nil
        return Reply(packets: closing, isLast: true, error: error)
    }

    // MARK: - Reading

    /// The lengths of the six names are checked before MySQLNIO reads them.
    private static func definition(in packet: MySQLPacket) throws -> MySQLProtocol.ColumnDefinition41 {
        var names = packet.payload
        for _ in 0..<6 { _ = try names.readLengthEncodedValue() }
        var definition = packet
        return try definition.decode(MySQLProtocol.ColumnDefinition41.self, capabilities: .clientDefault)
    }

    /// Read with the capabilities MySQLNIO logs in with. Those of the server
    /// can name more, and the packet then has another form.
    private static func ok(in packet: MySQLPacket) throws -> MySQLProtocol.OK_Packet {
        var packet = packet
        guard let ok = try? packet.decode(MySQLProtocol.OK_Packet.self, capabilities: .clientDefault) else {
            throw MySQLError.protocolError
        }
        return ok
    }

    /// Every value after its length; 0xFB stands for NULL.
    private func textValues(of row: MySQLPacket) throws -> [ByteBuffer?] {
        var payload = row.payload
        var values: [ByteBuffer?] = []
        values.reserveCapacity(columns.count)
        for _ in columns.indices {
            if payload.getInteger(at: payload.readerIndex, as: UInt8.self) == 0xFB {
                payload.moveReaderIndex(forwardBy: 1)
                values.append(nil)
            } else {
                values.append(try payload.readLengthEncodedValue())
            }
        }
        return values
    }

    /// A zero, a bit for each column that says whether it is NULL, starting
    /// at the third, and the other values, those of a varying length after
    /// their length
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_binary_resultset.html).
    private func binaryValues(of row: MySQLPacket) throws -> [ByteBuffer?] {
        // A row waits for its reader. A buffer of its own keeps it from
        // holding all that was received together with it.
        var payload = ByteBuffer(buffer: row.payload)
        guard payload.readInteger(as: UInt8.self) == 0,
              let nulls = payload.readSlice(length: (columns.count + 9) / 8)
        else { throw MySQLError.protocolError }
        var values: [ByteBuffer?] = []
        values.reserveCapacity(columns.count)
        for (index, fixedLength) in fixedLengths.enumerated() {
            let bit = index + 2
            let byte = nulls.getInteger(at: nulls.readerIndex + bit / 8, as: UInt8.self) ?? 0
            if byte & (1 << UInt8(bit % 8)) != 0 {
                values.append(nil)
            } else if let fixedLength {
                guard let value = payload.readSlice(length: fixedLength) else { throw MySQLError.protocolError }
                values.append(value)
            } else {
                values.append(try payload.readLengthEncodedValue())
            }
        }
        return values
    }

    private static func error(in packet: MySQLPacket) throws -> MySQLError {
        var packet = packet
        let failure = try packet.decode(MySQLProtocol.ERR_Packet.self, capabilities: .clientDefault)
        return switch failure.errorCode {
        case .DUP_ENTRY: .duplicateEntry(failure.errorMessage)
        case .PARSE_ERROR: .invalidSyntax(failure.errorMessage)
        default: .server(failure)
        }
    }
}

extension MySQLPacket {
    /// COM_STMT_EXECUTE
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_com_stmt_execute.html)
    /// without a cursor and with one iteration, the only number there is.
    init(executing statementID: UInt32, binds: [MySQLData]) {
        self.init()
        payload.reserveCapacity(MySQLLongPackets.executeLength(binds))
        payload.writeInteger(0x17, as: UInt8.self)
        payload.writeInteger(statementID, endianness: .little)
        payload.writeInteger(0, as: UInt8.self)
        payload.writeInteger(1, endianness: .little, as: UInt32.self)
        guard !binds.isEmpty else { return }
        var nulls = [UInt8](repeating: 0, count: (binds.count + 7) / 8)
        for (index, bind) in binds.enumerated() where bind.buffer == nil {
            nulls[index / 8] |= 1 << UInt8(index % 8)
        }
        payload.writeBytes(nulls)
        // The types follow, each with a flag for an unsigned number.
        payload.writeInteger(1, as: UInt8.self)
        for bind in binds {
            payload.writeInteger(bind.type.rawValue)
            payload.writeInteger(bind.isUnsigned ? 0x80 : 0, as: UInt8.self)
        }
        for bind in binds {
            guard let value = bind.buffer else { continue }
            if bind.type.fixedLength == nil { payload.writeLengthEncodedNumber(value.readableBytes) }
            payload.writeImmutableBuffer(value)
        }
    }

    /// COM_STMT_CLOSE
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_com_stmt_close.html).
    init(closing statementID: UInt32) {
        self.init()
        payload.writeInteger(0x19, as: UInt8.self)
        payload.writeInteger(statementID, endianness: .little)
    }
}

extension MySQLProtocol.DataType {
    /// The bytes a value of this type takes in the binary protocol, nil when
    /// its length goes before it
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_binary_resultset.html).
    var fixedLength: Int? {
        switch self {
        case .tiny: 1
        case .short, .year: 2
        case .long, .int24, .float: 4
        case .longlong, .double: 8
        default: nil
        }
    }
}

/// Numbers and values as
/// https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_basic_dt_integers.html
/// writes them: one byte below 251, or a marker and 2, 3 or 8 bytes.
private extension ByteBuffer {
    mutating func readLengthEncodedNumber() throws -> UInt64 {
        let number: UInt64?
        switch readInteger(as: UInt8.self) {
        case 0xFC?:
            number = readInteger(endianness: .little, as: UInt16.self).map { UInt64($0) }
        case 0xFD?:
            let low = readInteger(endianness: .little, as: UInt16.self)
            let high = readInteger(as: UInt8.self)
            if let low, let high { number = UInt64(high) << 16 | UInt64(low) } else { number = nil }
        case 0xFE?:
            number = readInteger(endianness: .little, as: UInt64.self)
        // 0xFB stands for NULL and 0xFF begins an error; neither is a number.
        case 0xFB?, 0xFF?, nil:
            number = nil
        case let single?:
            number = UInt64(single)
        }
        guard let number else { throw MySQLError.protocolError }
        return number
    }

    /// A value after its length.
    mutating func readLengthEncodedValue() throws -> ByteBuffer {
        let length = try readLengthEncodedNumber()
        guard let count = Int(exactly: length), let value = readSlice(length: count) else {
            throw MySQLError.protocolError
        }
        return value
    }

    mutating func writeLengthEncodedNumber(_ number: Int) {
        switch number {
        case ..<251:
            writeInteger(UInt8(number))
        case ..<(1 << 16):
            writeInteger(0xFC, as: UInt8.self)
            writeInteger(UInt16(number), endianness: .little)
        case ..<(1 << 24):
            writeInteger(0xFD, as: UInt8.self)
            writeInteger(UInt16(number & 0xFFFF), endianness: .little)
            writeInteger(UInt8(number >> 16))
        default:
            writeInteger(0xFE, as: UInt8.self)
            writeInteger(UInt64(number), endianness: .little)
        }
    }
}
