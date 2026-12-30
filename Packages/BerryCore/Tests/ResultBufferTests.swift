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

    @MainActor
    private final class Clock {
        var time = Date(timeIntervalSince1970: 1_000)
    }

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

    /// A stop reaches nothing on the server before that.
    @Test func aStatementRunsOnceItIsSent() {
        let buffer = ResultBuffer(), run = StatementRun()
        #expect(!buffer.isStatementRunning)
        let (endless, continuation) = AsyncThrowingStream.makeStream(of: ResultEvent.self)
        buffer.consume(endless, run: run)
        #expect(buffer.state == .running && !buffer.isStatementRunning)
        let isSent = run.begin("SELECT 1", driver: .postgres)
        #expect(isSent && buffer.isStatementRunning)
        buffer.cancel()
        #expect(!buffer.isStatementRunning)
        continuation.finish()
    }

    /// The time belongs to the statement, and each change of the rows can be
    /// told from the version.
    @Test func theRowsSayWhenTheyWereRead() async {
        let clock = Clock()
        let buffer = ResultBuffer(now: { clock.time })
        buffer.consume(stream(rows: [[.int(1)]], resumeAt: 1))
        #expect(buffer.readAt == nil)
        await buffer.waitUntilFinished()
        #expect(buffer.readAt == Date(timeIntervalSince1970: 1_000))

        clock.time = Date(timeIntervalSince1970: 2_000)
        var version = buffer.version
        buffer.append(stream(rows: [[.int(2)]], resumeAt: 2))
        await buffer.waitUntilFinished()
        #expect(buffer.version > version)
        version = buffer.version
        buffer.merge(changed: [0: [.int(9)]], removed: [], added: [])
        #expect(buffer.version > version)
        version = buffer.version
        #expect(buffer.readAt == Date(timeIntervalSince1970: 1_000))

        buffer.refresh(stream(rows: [[.int(3)]])) {}
        await buffer.waitUntilFinished()
        #expect(buffer.version > version)
        #expect(buffer.readAt == Date(timeIntervalSince1970: 2_000))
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

    /// The statement has ended, but its stream is still open. A delete must
    /// not look as if it never ran.
    @Test func aStatementThatHadEndedIsNotShownAsCancelled() async {
        let buffer = ResultBuffer()
        let (open, continuation) = AsyncThrowingStream.makeStream(of: ResultEvent.self)
        continuation.yield(.complete(QueryStats(rowsAffected: 3, duration: .zero)))
        buffer.consume(open)
        while buffer.stats == nil { await Task.yield() }
        buffer.cancel()
        await buffer.waitUntilFinished()
        #expect(buffer.state == .complete)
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

    @Test func refreshThatFindsNothingKeepsTheColumns() async {
        let buffer = await loaded()
        buffer.refresh(stream(columns: nil, rows: [])) {}
        await buffer.waitUntilFinished()
        #expect(buffer.rows.isEmpty)
        #expect(buffer.columns == Self.columns)
    }

    // MARK: Saved rows

    @Test func mergeChangesRemovesAndAddsInOneStep() async {
        let buffer = ResultBuffer()
        buffer.consume(stream(rows: [[.int(1)], [.int(2)], [.int(3)]]))
        #expect(!buffer.merge(changed: [0: [.int(9)]], removed: [], added: []), "the rows are still arriving")
        await buffer.waitUntilFinished()

        #expect(buffer.merge(changed: [2: [.int(30)]], removed: [1], added: [[.int(4)]]))

        #expect(buffer.rows == [[.int(1)], [.int(30)], [.int(4)]])
        #expect(buffer.columns == Self.columns)
    }

    /// A save reads its rows again, which can be in another time zone than
    /// the others were read in.
    @Test func theTimeZoneOfASavedRowIsKnown() async {
        func read(in zones: Set<String>) -> AsyncThrowingStream<ResultEvent, Error> {
            var stats = QueryStats(rowsAffected: nil, duration: .zero)
            stats.timestampZones = zones
            let end = stats
            return AsyncThrowingStream { continuation in
                continuation.yield(.columns(Self.columns))
                continuation.yield(.rows([[.int(1)]]))
                continuation.yield(.complete(end))
                continuation.finish()
            }
        }
        let buffer = ResultBuffer()
        buffer.consume(read(in: ["Europe/Berlin"]))
        await buffer.waitUntilFinished()
        buffer.merge(changed: [0: [.int(2)]], removed: [], added: [], readIn: ["Europe/Berlin"])
        #expect(buffer.timestampZones == ["Europe/Berlin"])
        buffer.merge(changed: [0: [.int(3)]], removed: [], added: [], readIn: ["Asia/Tokyo"])
        #expect(buffer.timestampZones == ["Europe/Berlin", "Asia/Tokyo"])

        buffer.refresh(read(in: ["Asia/Tokyo"])) {}
        await buffer.waitUntilFinished()
        #expect(buffer.timestampZones == ["Asia/Tokyo"])
    }

    /// A new row was added below the loaded ones. The rest of the table holds
    /// it too, so loading more would show it twice.
    @Test func loadMoreShowsASavedRowOnce() async {
        let connection = PagedConnection(columns: ["n"], rows: (0..<1500).map { [.int(Int64($0))] })
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .dynamodb, name: "merge"),
            connection: connection, capabilities: DynamoDBDriver.capabilities, dialect: DynamoDBDriver.dialect,
            driverDisplayName: "Merge", tunnel: nil, recordHistory: false
        )
        let buffer = ResultBuffer()
        buffer.consume(QueryService.selectAll(table: TableRef(name: "t"), on: session))
        await buffer.waitUntilFinished()
        #expect(buffer.canLoadMore)
        buffer.merge(changed: [:], removed: [], added: [[.int(1200)]], keyedBy: [0])
        buffer.loadMore(on: session)
        await buffer.waitUntilFinished()
        #expect(buffer.rowCount == 1500)
        #expect(Set(buffer.rows).count == 1500)
    }

    /// The server returns a saved row in other values than were sent, `1.5`
    /// as a decimal for example, or the row was changed again since. Its key
    /// tells that it is the same row, and is compared by what it says too.
    @Test(arguments: [(BerryValue.int(1200), "1200"), (.double(1200.5), "1200.5")])
    func aSavedRowIsKnownByItsKey(sent: BerryValue, stored: String) async {
        let connection = PagedConnection(
            columns: ["v", "n"], rows: (0..<1500).map { [.decimal("1.5"), $0 == 1200 ? .decimal(stored) : .int(Int64($0))] }
        )
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .dynamodb, name: "key"),
            connection: connection, capabilities: DynamoDBDriver.capabilities, dialect: DynamoDBDriver.dialect,
            driverDisplayName: "Key", tunnel: nil, recordHistory: false
        )
        let buffer = ResultBuffer()
        buffer.consume(QueryService.selectAll(table: TableRef(name: "t"), on: session))
        await buffer.waitUntilFinished()
        buffer.merge(changed: [:], removed: [], added: [[.double(1.5), sent]], keyedBy: [1])
        buffer.loadMore(on: session)
        await buffer.waitUntilFinished()
        #expect(buffer.rowCount == 1500)
        #expect(buffer.rows.contains { $0[1] == sent })
    }

    // MARK: - Size

    /// Each row holds a value of 10 bytes: the third reaches the limit and is
    /// the last one kept.
    private static let threeRows = (MemoryLayout<BerryValue>.stride + 10) * 5 / 2
    private static let tenByteRows: [[BerryValue]] = (0..<5).map { [.text("row \($0) long")] }

    @Test func rowsPastTheByteLimitAreLeftOutAndMarked() async {
        let buffer = ResultBuffer(byteLimit: Self.threeRows)
        buffer.consume(stream(rows: Self.tenByteRows, resumeAt: 5))
        await buffer.waitUntilFinished()
        #expect(buffer.state == .complete)
        #expect(buffer.rows == Array(Self.tenByteRows.prefix(3)))
        #expect(buffer.isCutShort)
        // The cursor stands after rows that are not shown.
        #expect(!buffer.canLoadMore)

        buffer.consume(stream(rows: Array(Self.tenByteRows.prefix(3)), resumeAt: 3))
        await buffer.waitUntilFinished()
        #expect(buffer.rowCount == 3)
        #expect(!buffer.isCutShort)
        #expect(buffer.canLoadMore)
    }

    /// So that the server need not send the others.
    @Test func aFullResultSaysSo() async {
        let buffer = ResultBuffer(byteLimit: Self.threeRows)
        for (count, isFull) in [(3, false), (4, true)] {
            let rows = Array(Self.tenByteRows.prefix(count))
            let (whole, refreshed) = (StatementRun(), StatementRun())
            for run in [whole, refreshed] { #expect(run.begin("SELECT 1", driver: .sqlserver)) }
            buffer.consume(stream(rows: rows), run: whole)
            await buffer.waitUntilFinished()
            buffer.refresh(stream(rows: rows), run: refreshed) {}
            await buffer.waitUntilFinished()
            #expect([whole, refreshed].map { $0.handOver { StatementTurn.next().isFull } } == [isFull, isFull])
        }
    }

    /// A batch of statements shows its last result set. That one is whole,
    /// even with no row to say so.
    @Test func aCutShortResultDoesNotMarkTheNextOne() async {
        let buffer = ResultBuffer(byteLimit: Self.threeRows)
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns(Self.columns))
            continuation.yield(.rows(Self.tenByteRows))
            continuation.yield(.columns([ColumnMeta(name: "other", declaredType: "text")]))
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .milliseconds(10))))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        #expect(buffer.rows.isEmpty)
        #expect(!buffer.isCutShort)
    }

    @Test func aValueLargerThanTheByteLimitIsKeptWhole() async {
        let long = BerryValue.bytes(Data(repeating: 1, count: 1000))
        let buffer = ResultBuffer(byteLimit: Self.threeRows)
        buffer.consume(stream(rows: [[long]]))
        await buffer.waitUntilFinished()
        #expect(buffer.rows == [[long]])
        #expect(!buffer.isCutShort)
    }

    /// They hold nothing outside the row.
    @Test func rowsOfNumbersCountTowardsTheByteLimit() async {
        let buffer = ResultBuffer(byteLimit: MemoryLayout<BerryValue>.stride * 4)
        buffer.consume(stream(rows: (0..<5).map { [.int($0), .int($0)] }))
        await buffer.waitUntilFinished()
        #expect(buffer.rowCount == 2)
        #expect(buffer.isCutShort)
    }

    /// A refresh reads the statement again, after rows a save may have added.
    @Test func rowsPastTheRowLimitAreLeftOutAndMarked() async {
        let buffer = ResultBuffer()
        buffer.consume(stream(rows: Self.tenByteRows), rowLimit: 5)
        await buffer.waitUntilFinished()
        #expect(buffer.rowCount == 5)
        #expect(!buffer.isCutShort)

        buffer.consume(stream(rows: Self.tenByteRows), rowLimit: 2)
        await buffer.waitUntilFinished()
        #expect(buffer.rows == Array(Self.tenByteRows.prefix(2)))
        #expect(buffer.isCutShort)

        buffer.merge(changed: [:], removed: [], added: [[.text("added")]])
        buffer.refresh(stream(rows: Self.tenByteRows)) {}
        await buffer.waitUntilFinished()
        #expect(buffer.rows == Array(Self.tenByteRows.prefix(3)))
        #expect(buffer.isCutShort)
    }

    @Test func aRefreshKeepsToTheByteLimit() async {
        let buffer = ResultBuffer(byteLimit: Self.threeRows)
        buffer.consume(stream(rows: [[.int(1)]]))
        await buffer.waitUntilFinished()
        buffer.refresh(stream(rows: Self.tenByteRows)) {}
        await buffer.waitUntilFinished()
        #expect(buffer.rowCount == 3)
        #expect(buffer.isCutShort)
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
