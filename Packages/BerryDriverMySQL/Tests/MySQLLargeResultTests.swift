import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOCore
import NIOPosix
import Testing

@testable import BerryDriverMySQL

/// Runs without a server. Connections share event loops, so one that
/// streams a large result must leave the loop to the others after every
/// read, and must stop reading while its own reader is behind.
@Suite("MySQL large result on a shared event loop")
struct MySQLLargeResultTests {
    private static let many = "SELECT many_rows"
    /// Rows of a result that a KILL has to end. A Stop reads what was sent
    /// already until the KILL arrives, and an optimized build on a busy
    /// machine reads 200,000 rows before that.
    private static let endless = 20_000_000

    /// A stub server and connections that all run on one event loop of
    /// their own.
    private struct Fixture {
        let stub: MySQLStatementStubServer
        let loop: any EventLoop

        func connect() async throws -> MySQLDriverConnection {
            try await MySQLDriverConnection(
                config: ConnectionConfig(
                    driver: .mysql, name: "large-result", host: "127.0.0.1", port: stub.port,
                    username: "berry", password: "secret", database: "berry", tlsMode: .disable
                ),
                on: loop
            )
        }

        /// Runs `body` with a second connection on the loop and closes it
        /// however `body` goes: MySQLNIO stops a debug build when a
        /// connection goes away open.
        func withAnother(_ body: (MySQLDriverConnection) async throws -> Void) async throws {
            let other = try await within { try await connect() }
            do {
                try await body(other)
            } catch {
                await other.close(waitingForCancel: hangLimit)
                throw error
            }
            await other.close(waitingForCancel: hangLimit)
        }
    }

    private func withFixture(
        rows: Int, _ body: (Fixture, MySQLDriverConnection) async throws -> Void
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let stub = try await MySQLStatementStubServer(manyRows: rows)
        let fixture = Fixture(stub: stub, loop: group.next())
        let connection = try await fixture.connect()
        // What a stalled reader lets through would only delay a failure.
        await connection.allowForTesting(.init(bytes: 0, interval: .hours(1)))
        var failure: (any Error)?
        do { try await body(fixture, connection) } catch { failure = error }
        try await stub.stop()
        // Takes the connection's turn, so every statement has ended. It fails
        // when `body` closed the connection.
        _ = await Task { for try await _ in connection.execute("SELECT short_statement") {} }.result
        await connection.close(waitingForCancel: hangLimit)
        try await group.shutdownGracefully()
        if let failure { throw failure }
    }

    /// A login is several answers of the server, and each waits for the
    /// loop to come round. Counted in reads, because how long a read's rows
    /// take depends on the machine.
    @Test func theLoopComesRoundAfterEveryReadOfTheResult() async throws {
        try await withFixture(rows: 20_000) { fixture, connection in
            let reads = ReadsPerTurn()
            try await connection.channelForTesting.pipeline.addHandler(reads, position: .first).get()

            var rows = 0
            for try await event in connection.execute(Self.many) {
                if case .rows(let batch) = event { rows += batch.count }
            }

            #expect(rows == 20_000)
            #expect(try await fixture.loop.submit { reads.most }.get() == 1)
        }
    }

    // MARK: - A reader that falls behind

    /// Takes one batch of a `many` statement, and the rest when it is told.
    /// The test awaits each call before the next, so nothing guards it.
    private final class SlowReader: @unchecked Sendable {
        private var iterator: AsyncThrowingStream<ResultEvent, any Error>.Iterator
        private(set) var ids: [Int64] = []
        private(set) var largestBatch = 0
        private(set) var isComplete = false
        private(set) var lastRow: [BerryValue] = []

        init(_ stream: AsyncThrowingStream<ResultEvent, any Error>) { iterator = stream.makeAsyncIterator() }

        /// False at the end of the stream.
        func takeNext() async throws -> Bool {
            switch try await iterator.next() {
            case .rows(let rows):
                largestBatch = max(largestBatch, rows.count)
                for row in rows { if case .int(let id)? = row.first { ids.append(id) } }
                lastRow = rows.last ?? []
            case .complete: isComplete = true
            case .columns: break
            case nil: return false
            }
            return true
        }

        func takeFirstBatch() async throws {
            while ids.isEmpty, try await takeNext() {}
        }

        func takeRest() async throws {
            while try await takeNext() {}
        }
    }

    /// Starts a `many` statement whose reader takes one batch, and returns
    /// once the connection has stopped reading.
    private func stall(_ connection: MySQLDriverConnection) async throws -> SlowReader {
        let reader = SlowReader(connection.execute(Self.many))
        try await reader.takeFirstBatch()
        try await waitUntil { await connection.isReadGateShutForTesting }
        return reader
    }

    private func waitUntil(_ condition: @escaping @Sendable () async -> Bool) async throws {
        try await within {
            while await !condition() { try await Task.sleep(nanoseconds: 2_000_000) }
        }
    }

    /// The rows stay with the server and the loop is free for others.
    @Test func aResultNobodyReadsIsNotReadFromTheServer() async throws {
        try await withFixture(rows: 200_000) { fixture, connection in
            let reader = try await stall(connection)

            try await fixture.withAnother { other in
                for _ in 0..<20 {
                    let name = try await within { try await other.currentDatabase() }
                    #expect(name == "berry")
                }
            }

            #expect(await connection.isReadGateShutForTesting)
            let seen = try await fixture.stub.observed()
            #expect(seen.statementsClosed == 0)
            #expect(seen.rowsWritten < 200_000)

            try await within { try await reader.takeRest() }
            #expect(reader.ids == Array(1...200_000))
            #expect(reader.isComplete)
            #expect(reader.largestBatch <= 500)
        }
    }

    /// The answer to the KILL comes after every row already sent, which
    /// nobody is going to take.
    @Test func droppingAStalledStreamFreesTheConnection() async throws {
        try await withFixture(rows: Self.endless) { fixture, connection in
            do {
                let stream = connection.execute(Self.many)
                for try await event in stream { if case .rows = event { break } }
            }
            let next = Task { for try await _ in connection.execute("SELECT short_statement") {} }
            try await within { try await next.value }
            let seen = try await fixture.stub.observed()
            #expect(seen.killed == 1)
            #expect(seen.rowsWritten < Self.endless)
        }
    }

    /// Stop ends the statement on the server whether or not the reader
    /// takes another row.
    @Test func stoppingAStalledStatementEndsIt() async throws {
        try await withFixture(rows: Self.endless) { fixture, connection in
            let reader = try await stall(connection)
            connection.cancelCurrentQuery()
            try await fixture.stub.wait { $0.killed == 1 && $0.statementsClosed == 1 }

            do {
                try await within { try await reader.takeRest() }
                Issue.record("the statement was not cancelled")
            } catch DriverError.cancelled {}
            #expect(reader.ids.count < Self.endless)
            #expect(try await connection.currentDatabase() == "berry")
        }
    }

    /// A disconnect ends the statement before the connection closes, whether
    /// or not the reader takes another row. MySQLNIO stops a debug build
    /// when the connection closes first.
    @Test func closingAStalledConnectionEndsItsStatementFirst() async throws {
        try await withFixture(rows: Self.endless) { fixture, connection in
            let reader = try await stall(connection)
            try await within(.seconds(480)) { await connection.close(waitingForCancel: hangLimit) }

            // The server can read what was sent before the close after it.
            try await fixture.stub.wait { $0.killed == 1 && $0.statementsClosed == 1 }
            do {
                try await within { try await reader.takeRest() }
                Issue.record("the statement was not cancelled")
            } catch DriverError.cancelled {}
        }
    }

    /// The COMMIT of a read-only statement is answered even when the
    /// statement's last rows are what made the reader fall behind.
    /// Otherwise the connection's turn would wait for the reader.
    @Test func aReadOnlyStatementCommitsBeforeItsRowsAreRead() async throws {
        // The column names and seven batches make eight items.
        let rows = 7 * MySQLDriverConnection.batchSize
        try await withFixture(rows: rows) { fixture, connection in
            let reader = SlowReader(connection.executeReadOnly(Self.many, timeout: .seconds(600)))
            // The end of the result comes in the same read as its last row,
            // or rarely in the next one, which the reader has to let in.
            while try await !fixture.stub.closesAStatement(within: .seconds(2)) {
                _ = try await within { try await reader.takeNext() }
            }
            let next = Task { for try await _ in connection.execute("SELECT short_statement") {} }
            try await within { try await next.value }
            try await within { try await reader.takeRest() }
            #expect(reader.ids.count == rows)
            #expect(reader.isComplete)
        }
    }

    /// The connection stops reading at the last short row, while a value of
    /// several packets is still to come, and that value then arrives whole:
    /// once its reader has caught up, or for a Stop, which must not wait for
    /// the reader.
    @Test(arguments: [false, true])
    func aLongValueAfterAStallArrivesWhole(stopped: Bool) async throws {
        // The column names and seven batches make eight items.
        let rows = 7 * MySQLDriverConnection.batchSize, payload = 40_000_000
        try await withFixture(rows: rows) { fixture, connection in
            let reader = SlowReader(connection.execute(MySQLStatementStubServer.manyThenLongRow(payload: payload)))
            try await waitUntil { await connection.isReadGateShutForTesting }
            #expect(try await fixture.stub.observed().statementsClosed == 0)

            if stopped {
                connection.cancelCurrentQuery()
                try await fixture.stub.wait { $0.statementsClosed == 1 }
            }
            try await within { try await reader.takeRest() }

            #expect(reader.isComplete)
            #expect(reader.ids.count == rows + 1)
            let length = MySQLStatementStubServer.longValueLength(payload: payload - 4, asText: false)
            // Compared outside `#expect`, which would print the value.
            let isWhole = reader.lastRow.last == .text(MySQLStatementStubServer.longValue(length: length))
            #expect(isWhole, "the long value is not the one sent")
            #expect(try await connection.currentDatabase() == "berry")
        }
    }

    /// A server that can write nothing for its `net_write_timeout` closes
    /// the connection, so a reader that stands still does not hold back
    /// every byte.
    @Test func aStalledReaderStillLetsTheServerWrite() async throws {
        try await withFixture(rows: 200_000) { fixture, connection in
            await connection.allowForTesting(.init(bytes: 4 << 20, interval: .milliseconds(20)))
            let reader = SlowReader(connection.execute(Self.many))
            try await reader.takeFirstBatch()
            try await fixture.stub.wait { $0.statementsClosed == 1 }

            try await within { try await reader.takeRest() }
            #expect(reader.ids == Array(1...200_000))
        }
    }
}

/// Counts the reads a channel hands on before its event loop turns to
/// anything else. Used on that loop only.
private final class ReadsPerTurn: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private(set) var most = 0
    private var inThisTurn = 0

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // The loop runs its tasks once it has served its sockets.
        if inThisTurn == 0 { context.eventLoop.execute { self.inThisTurn = 0 } }
        inThisTurn += 1
        most = max(most, inThisTurn)
        context.fireChannelRead(data)
    }
}

extension MySQLStatementStubServer {
    fileprivate func closesAStatement(within limit: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if try await observed().statementsClosed > 0 { return true }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return false
    }
}
