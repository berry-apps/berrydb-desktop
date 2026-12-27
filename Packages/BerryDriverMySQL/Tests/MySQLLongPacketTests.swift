import BerryDriverKit
import BerryDriverTestKit
import Foundation
import MySQLNIO
import NIOCore
import NIOPosix
import Testing

@testable import BerryDriverMySQL

/// The protocol splits a payload of 0xFFFFFF bytes or more into packets of
/// that length and a shorter last one, which is empty when nothing is left
/// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_basic_packets.html).
/// Runs without a server: `MySQLStatementStubServer` splits what it sends
/// and checks the packets it receives.
@Suite("MySQL payloads of several packets", .serialized)
struct MySQLLongPacketTests {
    private static let longest = 0xFF_FFFF
    /// Around the length of one packet, past 2^24, where the length written
    /// before a value takes more bytes, and around twice one packet.
    static let payloads = [
        longest - 1, longest, longest + 1, longest + 20, 2 * longest - 1, 2 * longest, 2 * longest + 1,
    ]

    /// How a statement ended. The values are compared outside `#expect`,
    /// which would print tens of megabytes.
    private struct Answer {
        var rows: [BerryValue] = []
        var completed = false
        var error: DriverError?
    }

    private static func read(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> Answer {
        try await within {
            var answer = Answer()
            do {
                for try await event in stream {
                    switch event {
                    case .rows(let rows): answer.rows += rows.compactMap(\.first)
                    case .complete: answer.completed = true
                    default: break
                    }
                }
            } catch let error as DriverError {
                answer.error = error
            }
            return answer
        }
    }

    private static func open(
        _ stub: MySQLStatementStubServer, longestMessage: Int? = nil
    ) async throws -> MySQLDriverConnection {
        var config = ConnectionConfig(
            driver: .mysql, name: "long-packets", host: "127.0.0.1", port: stub.port,
            username: "berry", password: "secret", database: "berry", tlsMode: .disable
        )
        config.longestMessage = longestMessage
        return try await MySQLDriverConnection(config: config)
    }

    private func withConnection(
        to stub: MySQLStatementStubServer, longestMessage: Int? = nil, _ body: (MySQLDriverConnection) async throws -> Void
    ) async throws {
        let connection = try await Self.open(stub, longestMessage: longestMessage)
        var failure: Error?
        do { try await body(connection) } catch { failure = error }
        try await stub.stop()
        await connection.close()
        if let failure { throw failure }
    }

    /// A connection out of step answers the next statement with what is
    /// left of the one before.
    private func expectNextStatementRuns(
        on connection: MySQLDriverConnection, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let next = try await Self.read(connection.execute(MySQLStatementStubServer.longRow(payload: 70_000)))
        #expect(next.error == nil, sourceLocation: sourceLocation)
        #expect(next.completed && next.rows.count == 2, sourceLocation: sourceLocation)
        #expect(next.rows.last == .text("after"), sourceLocation: sourceLocation)
    }

    private func expectLongRow(
        _ rows: [BerryValue], payload: Int, asText: Bool, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let expected = MySQLStatementStubServer.longValue(
            length: MySQLStatementStubServer.longValueLength(payload: payload, asText: asText)
        )
        #expect(rows.count == 2, sourceLocation: sourceLocation)
        let isWhole = rows.first == .text(expected)
        #expect(isWhole, "the long value is not the one sent", sourceLocation: sourceLocation)
        #expect(rows.last == .text("after"), sourceLocation: sourceLocation)
    }

    // MARK: - Received

    /// Reads end anywhere, also inside a header.
    @Test(arguments: [1, 2, 3, 4, 5, 7, 64, 1_000])
    func aLongPacketIsSeenHoweverItsHeaderIsCut(readLength: Int) {
        func packet(_ length: Int, sending sent: Int? = nil) -> [UInt8] {
            // The bytes of a payload are all 0xFF, so that one taken for a
            // header reads as a long packet.
            [UInt8(length & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length >> 16), 0]
                + Array(repeating: 0xFF, count: sent ?? length)
        }
        func isSeen(in bytes: [UInt8]) -> Bool {
            var headers = MySQLPacketHeaders()
            return stride(from: 0, to: bytes.count, by: readLength).contains { start in
                bytes[start..<min(start + readLength, bytes.count)].withUnsafeBytes { headers.beginsLongPacket(in: $0) }
            }
        }
        let before = packet(0) + packet(1) + packet(6) + packet(300) + packet(70_000) + packet(5)

        #expect(!isSeen(in: before + packet(Self.longest - 1, sending: 100)))
        #expect(isSeen(in: before + packet(Self.longest, sending: 0)))
        #expect(isSeen(in: packet(Self.longest, sending: 0)))
    }

    /// The length alone decides: the row is not read to its end first.
    @Test(arguments: [70_000, longest + 1], [false, true])
    func aMessageLongerThanTheConnectionTakesEndsIt(payload: Int, asText: Bool) async throws {
        let stub = try await MySQLStatementStubServer(refusesPrepare: asText)
        try await withConnection(to: stub, longestMessage: 69_999) { connection in
            let taken = try await Self.read(connection.execute(MySQLStatementStubServer.longRow(payload: 69_999)))
            #expect(taken.error == nil && taken.completed && taken.rows.count == 2)

            let refused = try await Self.read(connection.execute(MySQLStatementStubServer.longRow(payload: payload)))

            #expect(refused.error?.errorDescription == DriverError.rowTooLong(limit: 69_999).errorDescription)
            #expect(refused.rows.isEmpty && !refused.completed)
            let next = try await Self.read(connection.execute(MySQLStatementStubServer.longRow(payload: 69_999)))
            #expect(next.error != nil && next.rows.isEmpty)
        }
    }

    /// A statement the server will not prepare is sent again as text, and
    /// its rows then come in the text protocol's form.
    @Test(arguments: payloads, [false, true])
    func aLongRowArrivesWhole(payload: Int, asText: Bool) async throws {
        let stub = try await MySQLStatementStubServer(refusesPrepare: asText)
        try await withConnection(to: stub) { connection in
            let answer = try await Self.read(connection.execute(MySQLStatementStubServer.longRow(payload: payload)))

            #expect(answer.error == nil)
            #expect(answer.completed)
            expectLongRow(answer.rows, payload: payload, asText: asText)
            try await expectNextStatementRuns(on: connection)
        }
    }

    /// The first value of a text row starts with 0xFE from 2^24 bytes on,
    /// like the packet that ends the rows.
    @Test(arguments: payloads)
    func aLongRowOfACatalogReadArrivesWhole(payload: Int) async throws {
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            let rows = try await within {
                try await connection.queryAll(MySQLStatementStubServer.longRow(payload: payload))
            }

            expectLongRow(rows.compactMap(\.first), payload: payload, asText: true)
            try await expectNextStatementRuns(on: connection)
        }
    }

    /// Past the limit the rest of the result is read and dropped, so the
    /// statement fails and the connection stays in step. A Stop meanwhile
    /// ends the result with the server's own error.
    @Test(arguments: [2 * longest - 1, 2 * longest, 3 * longest], [false, true])
    func aRowPastTheLimitEndsTheStatementWithAnError(payload: Int, interrupted: Bool) async throws {
        let stub = try await MySQLStatementStubServer()
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let address = try SocketAddress(ipAddress: "127.0.0.1", port: stub.port)
        let connection = try await loop.flatSubmit {
            MySQLConnection.connect(
                to: address, username: "berry", database: "berry", password: "secret", tlsConfiguration: nil, on: loop
            ).flatMap { MySQLLongPackets.install(on: $0, longestPayload: 20_000_000) }
        }.get()

        let answers = try await within {
            var errors: [DriverError] = []
            for asText in [false, true] {
                let sql = MySQLStatementStubServer.longRow(payload: payload, interrupted: interrupted)
                do {
                    let rows = asText
                        ? try await connection.simpleQuery(sql).get() : try await connection.query(sql).get()
                    Issue.record("\(rows.count) rows instead of an error")
                } catch {
                    errors.append(MySQLDriverConnection.mapError(error))
                }
            }
            return errors
        }
        let next = try await within {
            try await connection.query(MySQLStatementStubServer.longRow(payload: 70_000)).get().count
        }
        try await connection.close().get()
        try await stub.stop()

        let expected = interrupted ? DriverError.cancelled : .rowTooLong(limit: 1 << 30)
        #expect(answers.map(\.errorDescription) == Array(repeating: expected.errorDescription, count: 2))
        #expect(next == 2)
    }

    /// The protocol has 64 bits for the number of columns.
    @Test(arguments: [0, 65_536, 1 << 63, UInt64.max])
    func aNumberOfColumnsNoResultHasIsAnError(count: UInt64) async throws {
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            await #expect(throws: DriverError.self) {
                try await within { try await connection.queryAll(MySQLStatementStubServer.result(announcingColumns: count)) }
            }
        }
    }

    /// The statement is closed, and the next one runs.
    @Test(arguments: [0, 65_536, 1 << 63, UInt64.max])
    func aNumberOfColumnsNoResultHasEndsAPreparedStatement(count: UInt64) async throws {
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            let sql = MySQLStatementStubServer.result(announcingColumns: count)
            let answer = try await Self.read(connection.execute(sql))
            #expect(answer.error != nil)
            #expect(answer.rows.isEmpty && !answer.completed)
            try await expectNextStatementRuns(on: connection)
            try await stub.wait { $0.statementsClosed >= 2 }
        }
    }

    @Test(arguments: [1, 7, 4096])
    func aPreparedStatementWithParametersAndColumnsIsRead(count: Int) async throws {
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            let sql = MySQLStatementStubServer.result(announcingColumns: UInt64(count))
            for _ in 0..<2 {
                let answer = try await Self.read(connection.execute(sql))
                #expect(answer.error == nil)
                #expect(answer.completed)
                #expect(answer.rows == [.text("v")])
            }
            try await expectNextStatementRuns(on: connection)
        }
    }

    /// Lengths that no `Int` holds, and one that the packet does not hold.
    static let lengths: [UInt64] = [1 << 20, 1 << 63, .max]

    @Test(arguments: lengths)
    func aColumnNameLongerThanItsPacketEndsAPreparedStatement(length: UInt64) async throws {
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            let sql = MySQLStatementStubServer.result(announcingLength: length, of: .columnName)
            let answer = try await Self.read(connection.execute(sql))
            #expect(answer.error != nil)
            #expect(answer.rows.isEmpty && !answer.completed)
            try await expectNextStatementRuns(on: connection)
        }
    }

    @Test(arguments: lengths)
    func aColumnNameLongerThanItsPacketEndsATextStatement(length: UInt64) async throws {
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            let sql = MySQLStatementStubServer.result(announcingLength: length, of: .columnName)
            let error = await #expect(throws: DriverError.self) {
                try await within { try await connection.queryAll(sql) }
            }
            #expect(error?.errorDescription == DriverError.unreadableAnswer.errorDescription)
        }
    }

    /// The rows before it are shown, those after it are not, and the
    /// connection stays in step.
    @Test(arguments: lengths, MySQLStatementStubServer.LengthOwner.values)
    func aValueLongerThanItsRowEndsAPreparedStatement(
        length: UInt64, owner: MySQLStatementStubServer.LengthOwner
    ) async throws {
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            let sql = MySQLStatementStubServer.result(announcingLength: length, of: owner)
            let answer = try await Self.read(connection.execute(sql))
            #expect(answer.error?.errorDescription == DriverError.unreadableAnswer.errorDescription)
            #expect(answer.rows == [.text("v")])
            try await expectNextStatementRuns(on: connection)
            try await stub.wait { $0.statementsClosed >= 2 }
        }
    }

    /// `aShortTextRowThatStartsLikeTheEndIsTheEnd(length:)` has the others.
    static let lengthsInTextRows = lengths.flatMap { length in
        MySQLStatementStubServer.LengthOwner.values.map { (length, $0) }
    }.filter { $0.0 < 1 << 24 || $0.1 != .firstValue }

    @Test(arguments: lengthsInTextRows)
    func aValueLongerThanItsRowEndsATextStatement(
        length: UInt64, owner: MySQLStatementStubServer.LengthOwner
    ) async throws {
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            let sql = MySQLStatementStubServer.result(announcingLength: length, of: owner)
            let error = await #expect(throws: DriverError.self) {
                try await within { try await connection.queryAll(sql) }
            }
            #expect(error?.errorDescription == DriverError.unreadableAnswer.errorDescription)
            try await expectNextStatementRuns(on: connection)
        }
    }

    /// A text row whose first value has a length of eight bytes starts with
    /// 0xFE. In a packet shorter than 0xFFFFFF that is the end of the rows
    /// (https://mariadb.com/kb/en/result-set-packets/), so the result ends
    /// there. What the server sends after it is no answer to the next
    /// statement: the connection ends.
    @Test(arguments: lengths.filter { $0 >= 1 << 24 })
    func aShortTextRowThatStartsLikeTheEndIsTheEnd(length: UInt64) async throws {
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            let sql = MySQLStatementStubServer.result(announcingLength: length, of: .firstValue)
            let rows = try await within { try await connection.queryAll(sql) }
            #expect(rows == [[.text("v"), .text("v"), .text("v")]])
            let next = try await Self.read(connection.execute(MySQLStatementStubServer.longRow(payload: 70_000)))
            #expect(next.error != nil)
            #expect(next.rows.isEmpty && !next.completed)
        }
    }

    @Test func aResultWithTheMostColumnsOfATableIsRead() async throws {
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            let rows = try await within {
                try await connection.queryAll(MySQLStatementStubServer.result(announcingColumns: 4096))
            }
            #expect(rows.count == 1)
            #expect(rows.first?.count == 4096)
            #expect(rows.first?.last == .text("v"))
            try await expectNextStatementRuns(on: connection)
        }
    }

    @Test func aCatalogRowWithTooFewColumnsIsAnError() async throws {
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            let schema = MySQLStatementStubServer.result(announcingColumns: 1)
            let error = await #expect(throws: DriverError.self) {
                try await within { try await connection.introspector.objects(in: schema) }
            }
            #expect(error?.errorDescription == DriverError.incompleteCatalogAnswer.errorDescription)
            try await expectNextStatementRuns(on: connection)
        }
    }

    // MARK: - Sent

    /// `SELECT 'short', '…'`, whose command, a byte and the text, is exactly
    /// `length` bytes long.
    private static func statement(payload length: Int) -> String {
        let start = "SELECT 'short', '", end = "'"
        return start + MySQLStatementStubServer.longValue(length: length - 1 - start.utf8.count - end.utf8.count) + end
    }

    @Test(arguments: payloads, [false, true])
    func aLongStatementArrivesWhole(payload: Int, asText: Bool) async throws {
        let stub = try await MySQLStatementStubServer(refusesPrepare: asText)
        try await withConnection(to: stub) { connection in
            let sql = Self.statement(payload: payload)

            let answer = try await Self.read(connection.execute(sql))

            #expect(answer.error == nil)
            #expect(answer.completed)
            let observed = try await stub.observed()
            #expect(observed.outOfOrder == 0)
            let isWhole = observed.prepared == [sql] && observed.executed == [sql]
            #expect(isWhole, "the server did not get the statement that was sent")
            try await expectNextStatementRuns(on: connection)
        }
    }

    @Test(arguments: payloads)
    func aLongBoundValueArrivesWhole(length: Int) async throws {
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            let answer = try await Self.read(connection.executeReadOnly(
                "SELECT 'short', ?", parameters: [.text(MySQLStatementStubServer.longValue(length: length))],
                timeout: .seconds(60)
            ))

            #expect(answer.error == nil)
            #expect(answer.completed)
            let observed = try await stub.observed()
            #expect(observed.outOfOrder == 0)
            // The command, the statement's ID, the flags, the iteration
            // count, the bitmap of NULLs, the flag before the types and one
            // type take 14 bytes, then the value's own length and the value
            // (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_com_stmt_execute.html).
            #expect(observed.lastExecuteLength == 14 + (length < 1 << 24 ? 4 : 9) + length)
            try await expectNextStatementRuns(on: connection)
        }
    }

    /// Values of every kind a parameter can be, and texts around the lengths
    /// from which their own length takes more bytes. The stub does not read
    /// the values, so it takes any number of them.
    @Test func theLengthOfBoundValuesIsCountedAsSent() async throws {
        let texts = [0, 250, 251, 65_535, 65_536].map { SQLParameter.text(MySQLStatementStubServer.longValue(length: $0)) }
        let parameters = [.null, .bool(true), .int(-1), .double(1.5)] + texts
        let stub = try await MySQLStatementStubServer()
        try await withConnection(to: stub) { connection in
            for count in [1, 4, 8, 9] {
                let some = Array(parameters.prefix(count))
                let answer = try await Self.read(connection.executeReadOnly(
                    "SELECT 'short'" + String(repeating: ", ?", count: count), parameters: some, timeout: .seconds(60)
                ))
                #expect(answer.error == nil)
                let sent = try await stub.observed().lastExecuteLength
                #expect(MySQLLongPackets.executeLength(MySQLDriverConnection.binds(for: some)) == sent, "\(count) values")
            }
        }
    }

    /// A server that gets a longer payload than it accepts closes the
    /// connection, and with it an open transaction, so none is sent.
    @Test func aStatementTheServerWouldRefuseIsNotSent() async throws {
        let accepted = 1 << 24
        let stub = try await MySQLStatementStubServer(maxAllowedPacket: accepted)
        try await withConnection(to: stub) { connection in
            let tooLong = Self.statement(payload: accepted)
            let executed = try await Self.read(connection.execute(tooLong))
            let bound = try await Self.read(connection.executeReadOnly(
                "SELECT 'short', ?", parameters: [.text(MySQLStatementStubServer.longValue(length: accepted))],
                timeout: .seconds(60)
            ))
            let catalogRead = await #expect(throws: DriverError.self) {
                try await within { try await connection.queryAll(tooLong) }
            }

            for error in [executed.error, bound.error, catalogRead] {
                let text = try #require(error?.errorDescription)
                #expect(text.contains("max_allowed_packet"), "\(text)")
                #expect(text.contains(accepted.formatted()), "\(text)")
            }
            let observed = try await stub.observed()
            #expect(observed.prepared.isEmpty && observed.executed.isEmpty)
            let longest = try await Self.read(connection.execute(Self.statement(payload: accepted - 1)))
            #expect(longest.completed)
            // 14 bytes and the value's own length, 4 bytes, go before it, as
            // in `aLongBoundValueArrivesWhole(length:)`.
            let longestBound = try await Self.read(connection.executeReadOnly(
                "SELECT 'short', ?",
                parameters: [.text(MySQLStatementStubServer.longValue(length: accepted - 1 - 14 - 4))],
                timeout: .seconds(60)
            ))
            #expect(longestBound.error == nil)
            #expect(try await stub.observed().lastExecuteLength == accepted - 1)
            try await expectNextStatementRuns(on: connection)
        }
    }
}

/// On every server of `TestServer.mysqlFamily`; skipped when none is set.
@Suite("MySQL rows and statements above 16 MB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLLongPacketLiveTests {
    /// Two packets and three.
    static let lengths = [17_000_000, 40_000_000]
    /// What MySQL 8.0 and later accept by default. MariaDB's default is
    /// 16 MiB (https://mariadb.com/kb/en/server-system-variables/#max_allowed_packet).
    private static let accepted = 64 << 20

    private static func open(_ server: TestServer) async throws -> MySQLDriverConnection {
        try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "long-packets", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
    }

    /// Runs `body` with a connection the server accepts `accepted` bytes on.
    /// A session takes the global value when it connects and cannot change
    /// it (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_max_allowed_packet).
    private func withConnection(
        to server: TestServer, _ body: (MySQLDriverConnection) async throws -> Void
    ) async throws {
        let admin = try await Self.open(server)
        let opened: Result<MySQLDriverConnection, Error>
        do {
            let before = try await admin.queryAll("SELECT @@GLOBAL.max_allowed_packet").first?.first?.displayString
            _ = try await admin.queryAll("SET GLOBAL max_allowed_packet = \(Self.accepted)")
            do { opened = .success(try await Self.open(server)) } catch { opened = .failure(error) }
            _ = try await admin.queryAll("SET GLOBAL max_allowed_packet = \(try #require(before))")
        } catch {
            // MySQLConnection asserts on deinit that its channel is closed,
            // which would stop every test of the process.
            await admin.close()
            throw error
        }
        await admin.close()

        let connection = try opened.get()
        var failure: Error?
        do { try await body(connection) } catch { failure = error }
        await connection.close()
        if let failure { throw failure }
    }

    private func drain(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> [[BerryValue]] {
        try await within {
            var rows: [[BerryValue]] = []
            for try await event in stream {
                if case let .rows(batch) = event { rows += batch }
            }
            return rows
        }
    }

    /// The first `length` bytes of the text `MySQLStatementStubServer.longValue(length:)`
    /// returns, made by the server.
    private static func repeated(_ length: Int) -> String {
        let period = MySQLStatementStubServer.longValue(length: 31)
        return "LEFT(REPEAT('\(period)', \(length / 31 + 1)), \(length))"
    }

    /// Prepared, read-only, and as text with the long value first, where its
    /// length begins with the byte that also begins the end of the rows.
    @Test(arguments: TestServer.mysqlFamily, lengths)
    func longValuesArriveWhole(server: TestServer, length: Int) async throws {
        try await withConnection(to: server) { connection in
            let sql = "SELECT \(Self.repeated(length)) AS v, 7 AS n UNION ALL SELECT 'after', 8"
            let expected: [[BerryValue]] = [
                [.text(MySQLStatementStubServer.longValue(length: length)), .int(7)], [.text("after"), .int(8)],
            ]

            let prepared = try await drain(connection.execute(sql)) == expected
            let asText = try await within { try await connection.queryAll(sql) } == expected
            // The server does not prepare an EXECUTE, so the driver sends it
            // as text.
            _ = try await drain(connection.execute("PREPARE berry_long FROM '\(sql.replacingOccurrences(of: "'", with: "''"))'"))
            let fallback = try await drain(connection.execute("EXECUTE berry_long")) == expected
            let retries = await connection.textProtocolRetries
            try await connection.prepareReadOnly()
            let readOnly = try await drain(connection.executeReadOnly(sql, timeout: .seconds(60))) == expected

            #expect(prepared, "prepared statement")
            #expect(asText, "catalog read")
            #expect(fallback, "statement sent as text")
            #expect(retries > 0)
            #expect(readOnly, "read-only statement")
            let next = try await drain(connection.execute("SELECT 'next'"))
            #expect(next == [[.text("next")]])
        }
    }

    /// As a grid edit or a restore writes it.
    @Test(arguments: TestServer.mysqlFamily, lengths)
    func aLongValueWrittenReadsBackTheSame(server: TestServer, length: Int) async throws {
        try await withConnection(to: server) { connection in
            let table = "berry_long_" + UUID().uuidString.prefix(8).lowercased()
            let value = MySQLStatementStubServer.longValue(length: length)
            _ = try await drain(connection.execute("CREATE TABLE \(table) (id INT PRIMARY KEY, v LONGTEXT)"))
            let written: Result<[[BerryValue]], Error>
            do {
                _ = try await drain(connection.execute("INSERT INTO \(table) VALUES (1, '\(value)'), (2, 'after')"))
                written = .success(try await drain(connection.execute("SELECT id, v FROM \(table) ORDER BY id")))
            } catch {
                written = .failure(error)
            }
            _ = try await drain(connection.execute("DROP TABLE \(table)"))

            let isWhole = try written.get() == [[.int(1), .text(value)], [.int(2), .text("after")]]
            #expect(isWhole)
        }
    }

    /// Bound values travel in another command than the statement's text.
    @Test(arguments: TestServer.mysqlFamily, lengths)
    func aLongBoundValueArrivesWhole(server: TestServer, length: Int) async throws {
        try await withConnection(to: server) { connection in
            try await connection.prepareReadOnly()
            let value = MySQLStatementStubServer.longValue(length: length)

            let rows = try await drain(connection.executeReadOnly(
                "SELECT ? AS v", parameters: [.text(value)], timeout: .seconds(60)
            ))

            let isWhole = rows == [[.text(value)]]
            #expect(isWhole)
        }
    }

    /// A command that fills its last packet is ended by an empty one, which
    /// the server waits for.
    @Test(arguments: TestServer.mysqlFamily, [0xFF_FFFF - 1, 0xFF_FFFF, 0xFF_FFFF + 1, 2 * 0xFF_FFFF])
    func aCommandOfWholePacketsRuns(server: TestServer, payload: Int) async throws {
        try await withConnection(to: server) { connection in
            let start = "SELECT LENGTH('", end = "') AS n"
            let length = payload - 1 - start.utf8.count - end.utf8.count
            let sql = start + MySQLStatementStubServer.longValue(length: length) + end

            let prepared = try await drain(connection.execute(sql))
            let asText = try await within { try await connection.queryAll(sql) }

            #expect(prepared == [[.int(Int64(length))]])
            #expect(asText == [[.int(Int64(length))]])
        }
    }

    /// The longest command the server accepts runs. A longer one is not
    /// sent, so the open transaction is still there.
    @Test(arguments: TestServer.mysqlFamily)
    func theServersLimitIsReportedWithTheTransactionStillOpen(server: TestServer) async throws {
        try await withConnection(to: server) { connection in
            func statement(payload: Int) -> String {
                let start = "SELECT 1 /*", end = "*/"
                return start + MySQLStatementStubServer.longValue(length: payload - 1 - start.utf8.count - end.utf8.count) + end
            }
            _ = try await drain(connection.execute("START TRANSACTION"))

            let longest = try await drain(connection.execute(statement(payload: Self.accepted - 1)))
            let error = await #expect(throws: DriverError.self) {
                try await drain(connection.execute(statement(payload: Self.accepted)))
            }

            let state = await connection.probeTransactionState()
            #expect(longest == [[.int(1)]])
            #expect(error?.errorDescription?.contains("max_allowed_packet") == true, "\(String(describing: error))")
            #expect(state == .open)
            _ = try await drain(connection.execute("ROLLBACK"))
        }
    }
}
