import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Loading more rows after a read that stopped at its row limit.
@Suite("ResultBuffer load more")
@MainActor
struct ResultBufferTests {
    private static let columns = [ColumnMeta(name: "a", declaredType: "N")]

    private func stream(
        columns: [ColumnMeta]? = Self.columns, rows: [[BerryValue]], resumeAt: Int? = nil,
        duration: Duration = .milliseconds(10), capacity: Double? = nil, error: DriverError? = nil
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            if let columns { continuation.yield(.columns(columns)) }
            if !rows.isEmpty { continuation.yield(.rows(rows)) }
            if let error {
                continuation.finish(throwing: error)
                return
            }
            continuation.yield(.complete(QueryStats(
                rowsAffected: nil, duration: duration,
                resume: resumeAt.map { PageCursor(sql: "SELECT", position: $0) }, consumedCapacity: capacity
            )))
            continuation.finish()
        }
    }

    private func loaded(
        rows: [[BerryValue]] = [[.int(1)], [.int(2)]], resumeAt: Int? = 2, capacity: Double? = 0.5
    ) async -> ResultBuffer {
        let buffer = ResultBuffer()
        buffer.consume(stream(rows: rows, resumeAt: resumeAt, capacity: capacity))
        await buffer.waitUntilFinished()
        return buffer
    }

    @Test func appendKeepsExistingRows() async {
        let buffer = await loaded()
        #expect(buffer.canLoadMore)

        buffer.append(stream(rows: [[.int(3)]], resumeAt: 3, capacity: 1.5))
        #expect(buffer.isAppending)
        #expect(buffer.state == .complete)
        #expect(buffer.rows == [[.int(1)], [.int(2)]])
        await buffer.waitUntilFinished()

        #expect(!buffer.isAppending)
        #expect(buffer.rows == [[.int(1)], [.int(2)], [.int(3)]])
        #expect(buffer.columns == Self.columns)
        #expect(buffer.stats?.resume?.position as? Int == 3)
        // The status line describes every row shown, not the last read.
        #expect(buffer.stats?.consumedCapacity == 2)
        #expect(buffer.stats?.duration == .milliseconds(20))
    }

    @Test func appendingTheLastRowsClearsTheCursor() async {
        let buffer = await loaded(capacity: nil)
        buffer.append(stream(columns: nil, rows: []))
        await buffer.waitUntilFinished()
        #expect(buffer.rowCount == 2)
        #expect(!buffer.canLoadMore)
        #expect(buffer.stats?.consumedCapacity == nil)
    }

    /// The rows of a failed read are left out, because its cursor never
    /// arrived: loading again from the old one would add them twice.
    @Test func failedAppendKeepsRowsAndCursorForAnotherTry() async {
        let buffer = await loaded()
        buffer.append(stream(rows: [[.int(3)]], error: .queryFailed(message: "throttled", code: 400)))
        await buffer.waitUntilFinished()
        #expect(buffer.rows == [[.int(1)], [.int(2)]])
        #expect(buffer.state == .complete)
        #expect(buffer.appendError?.contains("throttled") == true)
        #expect(buffer.canLoadMore)

        buffer.append(stream(rows: [[.int(3)]]))
        #expect(buffer.appendError == nil)
        await buffer.waitUntilFinished()
        #expect(buffer.rows == [[.int(1)], [.int(2)], [.int(3)]])
    }

    @Test func cancelledAppendKeepsRowsAndCursor() async {
        let buffer = await loaded()
        let (endless, continuation) = AsyncThrowingStream.makeStream(of: ResultEvent.self)
        continuation.yield(.columns(Self.columns))
        continuation.yield(.rows([[.int(3)]]))
        buffer.append(endless)
        buffer.cancel()
        await buffer.waitUntilFinished()
        #expect(!buffer.isAppending)
        #expect(buffer.state == .complete)
        #expect(buffer.rows == [[.int(1)], [.int(2)]])
        #expect(buffer.appendError == nil)
        #expect(buffer.canLoadMore)
    }

    /// A stream read by a cancelled task ends without an error, which must
    /// not count as the read having finished.
    @Test func cancelledReadStaysCancelledOnceItsStreamEnds() async {
        let buffer = ResultBuffer()
        let (endless, continuation) = AsyncThrowingStream.makeStream(of: ResultEvent.self)
        continuation.yield(.rows([[.int(1)]]))
        buffer.consume(endless)
        // Once the row is here, the read waits for the next event.
        while buffer.rowCount == 0 { await Task.yield() }
        buffer.cancel()
        await buffer.waitUntilFinished()
        #expect(buffer.state == .cancelled)
        #expect(buffer.rows == [[.int(1)]])
    }

    /// The read a new one replaced is cancelled and ends first. It must not
    /// mark the buffer finished while the new read still runs.
    @Test func replacedReadLeavesTheNewOneRunning() async {
        let buffer = ResultBuffer()
        let (first, firstContinuation) = AsyncThrowingStream.makeStream(of: ResultEvent.self)
        firstContinuation.yield(.rows([[.int(1)]]))
        buffer.consume(first)
        while buffer.rowCount == 0 { await Task.yield() }
        let (second, continuation) = AsyncThrowingStream.makeStream(of: ResultEvent.self)
        buffer.consume(second)
        continuation.yield(.rows([[.int(2)]]))
        // By the time the new read has its row, the replaced one has ended.
        while buffer.rowCount == 0 { await Task.yield() }
        #expect(buffer.state == .running)

        continuation.finish()
        await buffer.waitUntilFinished()
        #expect(buffer.state == .complete)
        #expect(buffer.rows == [[.int(2)]])
    }

    @Test func newResultReplacesAnAppendInProgress() async {
        let buffer = await loaded()
        let (endless, continuation) = AsyncThrowingStream.makeStream(of: ResultEvent.self)
        continuation.yield(.rows([[.int(3)]]))
        buffer.append(endless)
        buffer.consume(stream(rows: [[.int(9)]]))
        #expect(!buffer.isAppending)
        await buffer.waitUntilFinished()
        #expect(buffer.rows == [[.int(9)]])
        #expect(!buffer.canLoadMore)
    }

    /// A first read can end without a row when its filter matches nothing in
    /// the pages it was allowed. The columns seeded from the catalog give way
    /// to those of the first rows that arrive.
    @Test func appendAfterAnEmptyReadTakesTheNewColumns() async {
        let buffer = ResultBuffer()
        buffer.consume(stream(columns: nil, rows: [], resumeAt: 0))
        await buffer.waitUntilFinished()
        buffer.seedColumnsIfEmpty([ColumnMeta(name: "id", declaredType: "S")])
        let found = [ColumnMeta(name: "id", declaredType: "S"), ColumnMeta(name: "n", declaredType: "N")]
        buffer.append(stream(columns: found, rows: [[.text("x"), .int(1)]]))
        await buffer.waitUntilFinished()
        #expect(buffer.columns == found)
        #expect(buffer.rows == [[.text("x"), .int(1)]])
    }

    /// The grid indexes every row by the shown columns, so a row of another
    /// width would crash it.
    @Test func appendRefusesRowsOfAnotherShape() async {
        let buffer = await loaded()
        let other = [ColumnMeta(name: "a", declaredType: "N"), ColumnMeta(name: "b", declaredType: "N")]
        buffer.append(stream(columns: other, rows: [[.int(3), .int(4)]]))
        await buffer.waitUntilFinished()
        #expect(buffer.columns == Self.columns)
        #expect(buffer.rows == [[.int(1)], [.int(2)]])
        #expect(buffer.appendError != nil)
    }

    // MARK: Refresh

    /// The rows stay until the new ones are complete, so edits staged on
    /// them never point at a half-read table.
    @Test func refreshReplacesTheRowsAtOnce() async {
        let buffer = await loaded()
        var replacedWith: [[BerryValue]]?
        buffer.refresh(stream(rows: [[.int(7)]], resumeAt: 1, capacity: 1)) { replacedWith = buffer.rows }
        #expect(buffer.rows == [[.int(1)], [.int(2)]])
        #expect(!buffer.canLoadMore)
        await buffer.waitUntilFinished()

        #expect(replacedWith == [[.int(7)]])
        #expect(buffer.rows == [[.int(7)]])
        #expect(buffer.state == .complete)
        #expect(buffer.stats?.resume?.position as? Int == 1)
        #expect(buffer.stats?.consumedCapacity == 1)
    }

    @Test func failedRefreshKeepsTheRows() async {
        let buffer = await loaded()
        var replaced = false
        buffer.refresh(stream(rows: [[.int(7)]], error: .connectionFailed("offline"))) { replaced = true }
        await buffer.waitUntilFinished()

        #expect(!replaced)
        #expect(buffer.rows == [[.int(1)], [.int(2)]])
        #expect(buffer.appendError?.contains("offline") == true)
        #expect(!buffer.isAppending)
    }

    /// DynamoDB names the columns after the attributes it finds, so the one
    /// a new row was typed into can be missing from the next read.
    @Test func refreshKeepsAColumnThatIsStillNeeded() async {
        let buffer = ResultBuffer()
        let wide = ["a", "b", "c"].map { ColumnMeta(name: $0, declaredType: "") }
        buffer.consume(stream(columns: wide, rows: [[.int(1), .int(2), .int(3)]]))
        await buffer.waitUntilFinished()

        buffer.refresh(stream(rows: [[.int(1)]]), keeping: ["c"]) {}
        await buffer.waitUntilFinished()

        #expect(buffer.columns.map(\.name) == ["a", "c"])
        #expect(buffer.rows == [[.int(1), .null]])
    }

    @Test func refreshThatFindsNothingKeepsTheColumns() async {
        let buffer = await loaded()
        buffer.refresh(stream(columns: nil, rows: [])) {}
        await buffer.waitUntilFinished()
        #expect(buffer.rows.isEmpty)
        #expect(buffer.columns == Self.columns)
    }

    @Test func loadMoreReadsOnceWhileALoadIsRunning() async throws {
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        let connection = PagedConnection(
            columns: ["n"], rows: (0..<2500).map { [.int(Int64($0))] },
            hold: { call in
                if case .page(_, _, offset: 1000) = call { for await _ in released { break } }
            }
        )
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .dynamodb, name: "paged"),
            connection: connection, capabilities: Capabilities(), dialect: PartiQLDialect(),
            driverDisplayName: "Paged", tunnel: nil, recordHistory: false
        )
        let buffer = ResultBuffer()
        buffer.consume(QueryService.selectAll(table: TableRef(name: "T"), on: session))
        await buffer.waitUntilFinished()

        buffer.loadMore(on: session)
        #expect(!buffer.canLoadMore)
        buffer.loadMore(on: session)
        release.yield()
        await buffer.waitUntilFinished()

        #expect(buffer.rowCount == 2000)
        #expect(connection.calls.count == 2)
        #expect(Set(buffer.rows.map(\.description)).count == 2000)
    }
}
