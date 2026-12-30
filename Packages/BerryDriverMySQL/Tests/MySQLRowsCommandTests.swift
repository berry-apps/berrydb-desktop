import BerryDriverKit
import BerryDriverTestKit
import Foundation
import MySQLNIO
import NIOCore
import Testing

@testable import BerryDriverMySQL

/// The packets `MySQLRowsCommand` writes, byte for byte, and what it makes of
/// those it is given. Runs without a server.
@Suite("MySQL rows command")
struct MySQLRowsCommandTests {
    private static func bytes(_ packet: MySQLPacket) -> [UInt8] {
        Array(packet.payload.readableBytesView)
    }

    private static func packet(_ bytes: [UInt8]) -> MySQLPacket {
        MySQLPacket(payload: ByteBuffer(bytes: bytes))
    }

    /// The command, statement 7, no cursor and one iteration.
    private static let executeHead: [UInt8] = [0x17, 7, 0, 0, 0, 0, 1, 0, 0, 0]
    /// The COM_STMT_CLOSE of statement 7.
    private static let close: [UInt8] = [0x19, 7, 0, 0, 0]

    // MARK: - Sent

    /// Each kind of parameter with its type, the flag for an unsigned number
    /// and its value.
    static let parameters: [(SQLParameter, [UInt8], [UInt8])] = [
        (.null, [0x06, 0], []),
        (.bool(true), [0x01, 0x80], [1]),
        (.bool(false), [0x01, 0x80], [0]),
        (.int(-2), [0x08, 0], [0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]),
        (.int(258), [0x08, 0], [2, 1, 0, 0, 0, 0, 0, 0]),
        (.double(1.5), [0x05, 0], [0, 0, 0, 0, 0, 0, 0xF8, 0x3F]),
        (.text(""), [0xFD, 0], [0]),
        (.text("é"), [0xFD, 0], [2, 0xC3, 0xA9]),
        // Not as a date: the server would take one without a month for NULL.
        (.text("2024-00-00"), [0xFD, 0], [10, 0x32, 0x30, 0x32, 0x34, 0x2D, 0x30, 0x30, 0x2D, 0x30, 0x30]),
    ]

    @Test(arguments: parameters.indices)
    func aBoundValueIsSentWithItsType(index: Int) {
        let (parameter, type, value) = Self.parameters[index]
        let binds = MySQLDriverConnection.binds(for: [parameter])
        let isNull: UInt8 = parameter == .null ? 1 : 0
        let flags: [UInt8] = [isNull, 1]
        let expected: [UInt8] = Self.executeHead + flags + type + value
        #expect(Self.bytes(MySQLPacket(executing: 7, binds: binds)) == expected)
        #expect(MySQLLongPackets.executeLength(binds) == expected.count)
    }

    /// Nine values take a second byte of the bitmap.
    @Test func valuesAreSentAfterAllTheTypes() {
        let some: [SQLParameter] = [.null, .int(1), .null, .text("a"), .bool(true), .int(2), .int(3), .null, .null]
        let packet = MySQLPacket(executing: 7, binds: MySQLDriverConnection.binds(for: some))
        var expected = Self.executeHead
        expected += [0b1000_0101, 0b1, 1]
        expected += [6, 0, 8, 0, 6, 0, 0xFD, 0, 1, 0x80, 8, 0, 8, 0, 6, 0, 6, 0]
        expected += [1, 0, 0, 0, 0, 0, 0, 0]
        expected += [1, 0x61, 1]
        expected += [2, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0]
        #expect(Self.bytes(packet) == expected)
    }

    @Test func aStatementWithoutValuesIsSentWithoutTheirTypes() {
        #expect(Self.bytes(MySQLPacket(executing: 7, binds: [])) == Self.executeHead)
        #expect(Self.bytes(MySQLPacket(closing: 7)) == Self.close)
    }

    static let textLengths: [(Int, [UInt8])] = [
        (250, [250]), (251, [0xFC, 251, 0]), (65_535, [0xFC, 0xFF, 0xFF]), (65_536, [0xFD, 0, 0, 1]),
        (0xFF_FFFF, [0xFD, 0xFF, 0xFF, 0xFF]), (0x100_0000, [0xFE, 0, 0, 0, 1, 0, 0, 0, 0]),
    ]

    @Test(arguments: textLengths)
    func theLengthOfATextIsSentInAsFewBytesAsItNeeds(length: Int, number: [UInt8]) {
        let text = MySQLStatementStubServer.longValue(length: length)
        let packet = MySQLPacket(executing: 7, binds: MySQLDriverConnection.binds(for: [.text(text)]))
        var head = Self.executeHead
        head += [0, 1, 0xFD, 0]
        head += number
        #expect(Array(packet.payload.readableBytesView.prefix(head.count)) == head)
        #expect(packet.payload.readableBytes == head.count + length)
    }

    // MARK: - Received

    private static func text(_ string: String) -> [UInt8] { [UInt8(string.utf8.count)] + Array(string.utf8) }

    /// A definition with the name `c`; the flag 0x20 is that of an unsigned
    /// number.
    private static func column(_ type: UInt8, isUnsigned: Bool = false) -> MySQLPacket {
        let flag: UInt8 = isUnsigned ? 0x20 : 0
        var definition = text("def")
        definition += [0, 0, 0]
        definition += text("c")
        definition += [0, 0x0C, 33, 0, 0xFF, 0, 0, 0, type, flag, 0, 0, 0, 0]
        return packet(definition)
    }

    /// The answer to a prepare, for statement 7 without columns.
    private static func prepared(parameters: UInt8 = 0) -> MySQLPacket {
        packet([0, 7, 0, 0, 0, 0, 0, parameters, 0, 0, 0, 0])
    }

    private static var endOfRows: MySQLPacket { packet([0xFE, 0, 0, 2, 0, 0, 0]) }

    /// Gives `packets` to `command` and returns what it answered to the last
    /// one. None before it ends the command.
    private static func give(_ packets: [MySQLPacket], to command: MySQLRowsCommand) -> MySQLRowsCommand.Reply {
        var reply = MySQLRowsCommand.Reply()
        for (index, packet) in packets.enumerated() {
            reply = command.reply(to: packet)
            let isLast = index == packets.count - 1
            #expect(reply.isLast == isLast, "packet \(index)")
        }
        return reply
    }

    /// Values of every length the binary protocol fixes, and NULL in both
    /// bytes of the bitmap.
    @Test func everyValueOfAPreparedRowIsReadByItsType() throws {
        let types: [UInt8] = [0x01, 0x02, 0x0D, 0x03, 0x09, 0x04, 0x08, 0x05, 0xFD, 0xF6, 0x0C, 0x0A]
        let lengths: [Int?] = [1, 2, 2, 4, 4, 4, 8, 8, nil, nil, nil, nil]
        let values: [[UInt8]?] = [
            [200], nil, [0xEA, 7], [1, 2, 3, 4], [5, 6, 7, 8], [0, 0, 0xC0, 0x3F],
            [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], [0, 0, 0, 0, 0, 0, 0xF8, 0x3F],
            Array("ab".utf8), nil, [], [0xEA, 7, 1, 2],
        ]
        var nulls: [UInt8] = [0, 0]
        var body: [UInt8] = []
        for (index, value) in values.enumerated() {
            guard let value else {
                nulls[(index + 2) / 8] |= 1 << UInt8((index + 2) % 8)
                continue
            }
            if lengths[index] == nil { body.append(UInt8(value.count)) }
            body += value
        }
        let command = MySQLRowsCommand("SELECT 1", binds: [])
        var packets = [Self.prepared(), Self.packet([UInt8(types.count)])]
        for type in types { packets.append(Self.column(type, isUnsigned: type == 0x01 || type == 0x08)) }
        packets.append(Self.packet([0] + nulls + body))
        packets.append(Self.endOfRows)

        let end = Self.give(packets, to: command)

        #expect(end.error == nil)
        #expect(end.packets.map(Self.bytes) == [Self.close])
        #expect(command.rows.count == 1)
        let row = try #require(command.rows.first)
        let read = row.values.map { value in value.map { Array($0.readableBytesView) } }
        #expect(read == values)
        let first = MySQLDriverConnection.berryValues(from: row).prefix(2)
        #expect(Array(first) == [.int(200), .null])
    }

    /// `EXPLAIN` is prepared as a statement without columns.
    @Test func columnsThatThePrepareDidNotNameAreReadAfterPlaceholders() throws {
        let command = MySQLRowsCommand("EXPLAIN SELECT ?", binds: MySQLDriverConnection.binds(for: [.int(1)]))
        let end = Self.give([
            Self.prepared(parameters: 1), Self.column(0x08), Self.packet([1]), Self.column(0xFD),
            Self.packet([0, 0] + Self.text("plan")), Self.endOfRows,
        ], to: command)
        #expect(end.error == nil)
        let row = try #require(command.rows.first)
        #expect(MySQLDriverConnection.berryValues(from: row) == [.text("plan")])
    }

    /// The text protocol sends a moment as text. What is none stays that text.
    @Test func aMomentSentAsTextIsReadOnlyWhenEveryPartIsInRange() throws {
        var packet = Self.column(0x0C)
        let definition = try MySQLProtocol.ColumnDefinition41.decode(from: &packet, capabilities: .clientDefault)
        func read(_ text: String) -> BerryValue? {
            let row = MySQLRow(format: .text, columnDefinitions: [definition], values: [ByteBuffer(string: text)])
            return MySQLDriverConnection.berryValues(from: row).first
        }
        let day = Date(timeIntervalSince1970: 1_706_659_200)
        #expect(read("2024-01-31 00:00:00") == .timestamp(day, hasTimezone: false))
        #expect(read("2024-01-31 23:59:59.5") == .timestamp(day.addingTimeInterval(86_399.5), hasTimezone: false))
        for text in [
            "2024-01-31 00:00:60", "2024-01-31 00:00:99999", "2024-01-31 00:00:nan", "2024-01-31 00:00:1e9", "2024-01-31 00:00:-1",
            "2024-01-31 00:60:00", "2024-01-31 24:00:00", "2024-02-30 00:00:00", "2024-13-01 00:00:00", "2024-00-10 00:00:00",
            "0000-00-00 00:00:00", "2024-01-31 00:00:00.", "2024-01-31 00:00:00.1234567", "2024-01-31", "",
        ] {
            #expect(read(text) == .text(text), "\(text)")
        }
    }

    /// 300 rows changed, the insert ID 7 and one warning, with the text that
    /// a server adds.
    @Test func aStatementWithoutAResultNamesItsRowsAndItsInsertID() {
        let seen = Seen()
        let command = MySQLRowsCommand("UPDATE t SET a = 1", binds: [], onOK: { seen.ok = $0 })
        let ok: [UInt8] = [0, 0xFC, 0x2C, 1, 7, 2, 0, 1, 0]
        let end = Self.give([Self.prepared(), Self.packet(ok + Self.text("Rows matched: 300"))], to: command)
        #expect(end.error == nil)
        #expect(end.packets.map(Self.bytes) == [Self.close])
        #expect(seen.ok?.affectedRows == 300)
        #expect(seen.ok?.lastInsertID == 7)
        #expect(seen.ok?.warningsCount == 1)
    }

    /// Written and read by the one thread of its test.
    private final class Seen: @unchecked Sendable {
        var ok: MySQLProtocol.OK_Packet?
    }

    /// A Stop, or a server that gives up in the middle of a result. Its
    /// reason is told, also after a row that could not be read.
    @Test(arguments: [false, true])
    func anErrorBetweenTheRowsEndsTheStatement(afterABrokenRow: Bool) {
        let command = MySQLRowsCommand("SELECT 1", binds: [])
        let second: [UInt8] = afterABrokenRow ? [0, 0, 9] : [0, 0, 1, 0x62]
        let interrupted: [UInt8] = [0xFF, 0x25, 5] + Array("#70100interrupted".utf8)
        let end = Self.give([
            Self.prepared(), Self.packet([1]), Self.column(0xFD), Self.packet([0, 0, 1, 0x61]),
            Self.packet(second), Self.packet(interrupted),
        ], to: command)
        #expect(command.rows.count == (afterABrokenRow ? 1 : 2))
        #expect(end.packets.map(Self.bytes) == [Self.close])
        guard case MySQLError.server(let packet)? = end.error else {
            Issue.record("ended with \(String(describing: end.error))")
            return
        }
        #expect(packet.errorCode == .QUERY_INTERRUPTED)
    }
}

/// How long a million rows of four short columns take, prepared and as text.
/// Only a release build tells the cost of a row:
/// `BERRYDB_PERF=1 swift test -c release -Xswiftc -enable-testing --filter MySQLRowSpeedTests`
/// with a MySQL server for `TestServer.mysql`. The times are printed and not
/// judged, since they depend on the machine and the server.
@Suite(
    "MySQL row speed (1M rows)", .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["BERRYDB_PERF"] != nil && TestServer.mysql != nil)
)
struct MySQLRowSpeedTests {
    @Test func aMillionRowsAreRead() async throws {
        let server = try #require(TestServer.mysql)
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "row-speed", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let digits = "(" + (0...9).map { "SELECT \($0) AS n" }.joined(separator: " UNION ALL ") + ")"
        let tables = ["a", "b", "c", "d", "e", "f"].map { "\(digits) \($0)" }
        let sql = "SELECT a.n, b.n, 'some text', c.n * 1.5 FROM " + tables.joined(separator: " CROSS JOIN ")
        let clock = ContinuousClock()
        for round in 1...5 {
            var started = clock.now
            var rows = 0
            for try await event in connection.execute(sql) {
                if case .rows(let batch) = event { rows += batch.count }
            }
            let prepared = clock.now - started
            #expect(rows == 1_000_000)
            started = clock.now
            let asText = try await connection.queryAll(sql).count
            let text = clock.now - started
            #expect(asText == 1_000_000)
            print("MySQL row speed, round \(round): prepared \(prepared), text \(text)")
        }
        await connection.close()
    }
}
