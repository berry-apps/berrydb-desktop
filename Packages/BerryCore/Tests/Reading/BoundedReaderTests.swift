import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Synchronization
import Testing

@testable import BerryCore

private typealias Reply = RecordedConnection.Reply

private let items = TableRef(name: "items")

/// Time that passes only when a test or a rest lets it.
private final class FakeTime: Sendable {
    private struct State {
        var now = Duration.zero
        var rests: [Duration] = []
    }

    private let state = Mutex(State())

    var rests: [Duration] { state.withLock { $0.rests } }
    func pass(_ time: Duration) { state.withLock { $0.now += time } }

    var clock: ReadingClock {
        ReadingClock(
            now: { self.state.withLock { $0.now } },
            date: { Date(timeIntervalSince1970: self.state.withLock { $0.now } / .seconds(1)) },
            rest: { time in
                self.state.withLock { state in
                    state.now += time
                    state.rests.append(time)
                }
            },
            // Not of the time that a test looks at.
            pause: { _ in try await Task.sleep(nanoseconds: 1_000_000) }
        )
    }
}

/// A reader on a session whose connections for reading are `sides`, one after
/// another. MySQL unless a test says otherwise, since its driver sends no
/// statement for the catalog of a scripted table.
private struct ReaderScene: Sendable {
    static let filled = TableReading(table: items, measures: [.rows, .filled("note")])
    static let listed = TableReading(table: items, measures: [.rows, .values("note", atMost: 3)])
    static let free = ReadingLimits(statement: .seconds(100), run: .seconds(1_000), rests: false)

    let session: Session
    let around: BoundedReader.Surroundings
    let reader: BoundedReader
    let time = FakeTime()

    init(_ driver: DriverID = .mysql, sides: [RecordedConnection]) async {
        let script = PlanScript(connections: sides)
        // A reading on SQL Server has to know the database of the session.
        let main: any DriverConnection = driver == .sqlserver
            ? SwitchedPlanConnection(database: "shop") : RecordedConnection(matching: .contains)
        session = await script.session(driver, on: main)
        var around = BoundedReader.Surroundings()
        around.connections = PlanConnections(
            purpose: .reading, closeLimit: .seconds(100), driverType: { _ in PlanScriptedDriver.self }
        )
        around.turns = ServerTurns()
        // An answer that is late on a busy machine still counts.
        around.patience.afterServerLimit = .seconds(100)
        around.patience.afterStop = .seconds(100)
        around.patience.forTheLastLook = .seconds(100)
        around.clock = time.clock
        around.runs = ReadingRuns()
        self.around = around
        reader = BoundedReader(session: session, in: around)
    }

    /// The last result.
    func read(
        _ reading: TableReading = filled, as way: ReadingWay = .parts, within limits: ReadingLimits = free, from mark: ReadingMark? = nil
    ) async throws -> ReadingResult {
        let reader = reader
        let last = try await within {
            var last: ReadingResult?
            for await result in reader.run(reading, as: way, within: limits, from: mark) { last = result }
            return last
        }
        return try #require(last)
    }

    // MARK: The server

    static func detail(key: String = "bigint") -> TableDetail {
        TableDetail(
            ref: items, columns: [
                ColumnInfo(name: "id", declaredType: key, isNullable: false, defaultValue: nil, isPrimaryKey: true),
                ColumnInfo(name: "note", declaredType: "varchar(40)", isNullable: true, defaultValue: nil, isPrimaryKey: false),
            ], indexes: [], foreignKeys: [], uniqueKeys: [UniqueKey(name: "items_pkey", columns: ["id"])]
        )
    }

    static func side(
        _ replies: [Reply], rows: Int64? = 500_000, key: String = "bigint", plan: Reply = .fails("EXPLAIN"),
        hold: (@Sendable (String) async -> Void)? = nil, holdDetail: (@Sendable () async -> Void)? = nil
    ) -> RecordedConnection {
        // The request for a plan has the text of the statement.
        var holdReads: (@Sendable (String) async -> Void)?
        if let hold { holdReads = { sql in if !sql.hasPrefix("EXPLAIN") { await hold(sql) } } }
        return RecordedConnection(
            matching: .contains, replies: [plan] + replies, hold: holdReads,
            tableDetail: detail(key: key), holdTableDetail: holdDetail, tableStats: TableStats(estimatedRowCount: rows, sizeBytes: nil, engine: nil, comment: nil)
        )
    }

    /// The last key of a part, or none for the last part.
    static func end(_ key: BerryValue?) -> Reply { .rows("LIMIT 1 OFFSET", columns: ["id"], rows: key.map { [[$0]] } ?? []).once }

    static func count(_ rows: Int64, _ filled: Int64) -> Reply {
        .rows("COUNT(*)", columns: ["n", "m0"], rows: [[.int(rows), .int(filled)]]).once
    }

    /// A part of SQL Server, which has the key of its last row.
    static func part(_ rows: Int64, _ filled: Int64, last: BerryValue) -> Reply {
        .rows("ROW_NUMBER()", columns: ["n", "m0", "k0"], rows: [[.int(rows), .int(filled), last]]).once
    }

    static func failure(_ error: any Error) -> Reply { .fails("COUNT(*)", with: error).once }
}

extension RecordedConnection {
    /// The statements that read the rows of `items`.
    fileprivate nonisolated var reads: [String] { statements.filter { $0.hasPrefix("SELECT") && $0.contains("items` AS c") } }
    /// For how many rows each end of a part was asked.
    fileprivate nonisolated var sizes: [Int] {
        statements.filter { !$0.hasPrefix("EXPLAIN") }.compactMap { sql in
            sql.range(of: "LIMIT 1 OFFSET ").flatMap { Int(sql[$0.upperBound...]) }.map { $0 + 1 }
        }
    }
}

/// A reader on a SQLite file of its own.
private struct ReaderFile: Sendable {
    let manager: ConnectionManager
    let session: Session
    let reader: BoundedReader

    static func with(_ setup: [String], clock: ReadingClock = .system, _ body: (ReaderFile) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("berry-reader-\(UUID().uuidString).sqlite").path
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path), profileID: UUID())
        for sql in setup { try await rows(sql, on: session.connection) }
        var around = BoundedReader.Surroundings()
        around.connections = PlanConnections(purpose: .reading, driverType: DriverRegistry.driverType)
        around.patience.forTheLastLook = .seconds(100)
        around.clock = clock
        let reader = BoundedReader(session: session, in: around)
        let result: Result<Void, any Error>
        do {
            result = .success(try await body(ReaderFile(manager: manager, session: session, reader: reader)))
        } catch {
            result = .failure(error)
        }
        await around.connections.closeAll()
        await manager.close(session.id)
        try result.get()
    }

    /// The last result.
    func read(as way: ReadingWay = .parts, mostRows: Int64? = nil, from mark: ReadingMark? = nil) async throws -> ReadingResult {
        let reader = reader
        var limits = ReaderScene.free
        limits.mostRows = mostRows
        let bounds = limits
        let last = try await within {
            var last: ReadingResult?
            for await result in reader.run(ReaderScene.filled, as: way, within: bounds, from: mark) { last = result }
            return last
        }
        return try #require(last)
    }
}

private func failed(
    _ code: Int32, _ message: String = "", state: String? = nil, isStop: Bool = false, isRefusal: Bool = false
) -> DriverError {
    var fields = ServerErrorFields()
    fields.sqlState = state
    fields.isStop = isStop
    fields.isRefusal = isRefusal
    return .queryFailed(message: message, code: code, fields: fields)
}

@Suite("Bounded reader", .timeLimit(.minutes(5)))
struct BoundedReaderTests {
    // MARK: To the end

    @Test func partsAreAddedUp() async throws {
        let side = ReaderScene.side([
            ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000), ReaderScene.end(nil), ReaderScene.count(5, 4),
        ])
        let scene = await ReaderScene(sides: [side])

        let result = try await scene.read()

        #expect(side.reads == [
            "SELECT c.`id` FROM `items` AS c ORDER BY c.`id` LIMIT 1 OFFSET 9999",
            "SELECT COUNT(*), COUNT(CASE WHEN c.`note` IS NOT NULL THEN 1 END) FROM `items` AS c WHERE c.`id` <= ?",
            // The first part took no time, so this one may be larger.
            "SELECT c.`id` FROM `items` AS c WHERE c.`id` > ? ORDER BY c.`id` LIMIT 1 OFFSET 39999",
            "SELECT COUNT(*), COUNT(CASE WHEN c.`note` IS NOT NULL THEN 1 END) FROM `items` AS c WHERE c.`id` > ?",
        ])
        #expect(result.end == .finished)
        #expect(result.isOver)
        #expect(result.mark == nil)
        #expect(result.numbers.map(\.value) == [10_005, 9_004])
        #expect(result.numbers.map(\.evidence.count) == [.exact, .exact])
        #expect(result.number(.rows)?.evidence.readFrom != nil)
        #expect(result.share == 1)
        #expect(result.notes == [.planNotShown])
        try await until { side.isClosed }
    }

    @Test(arguments: [ReadingWay.parts, .whole, .sample(rows: 50_000)])
    func anEmptyTableIsZeroAndExact(way: ReadingWay) async throws {
        // By statistics from before its last row went.
        let side = ReaderScene.side([ReaderScene.end(nil), ReaderScene.count(0, 0)], rows: 1)
        let result = try await ReaderScene(sides: [side]).read(as: way)
        #expect(result.end == .finished)
        #expect(result.numbers.map(\.value) == [0, 0])
        #expect(result.numbers.map(\.evidence.count) == [.exact, .exact])
    }

    /// The rows of a sample are fewer than those of the table.
    @Test func aSampleStaysASample() async throws {
        let side = ReaderScene.side([ReaderScene.count(50_000, 0)], rows: 60_000)
        let result = try await ReaderScene(sides: [side]).read(as: .sample(rows: 50_000))
        #expect(result.end == .finished)
        #expect(result.numbers.map(\.value) == [50_000, 0])
        #expect(result.numbers.map(\.evidence.sampleKind) == [.first, .first])
    }

    /// Both a part and a spread sample are cut by values of the key.
    @Test func withoutParametersNothingIsCutByTheKey() async throws {
        var limits = ReaderScene.free
        limits.mostRows = 10_000
        let half = try await ReaderScene(sides: [ReaderScene.side([ReaderScene.end(.int(10_000)), ReaderScene.count(10_000, 9_000)])])
            .read(within: limits)
        #expect(half.end == .rowLimit)
        for mark in [nil, half.mark] {
            let side = ReaderScene.side([])
            await side.reportValueForm(.literals)
            let result = try await ReaderScene(sides: [side]).read(from: mark)
            guard case .notInParts(let cost)? = result.end else {
                throw ConformanceFailure("ended with \(String(describing: result.end))")
            }
            #expect(cost.offers.map(\.way) == [.sample(rows: 50_000), .whole])
            #expect(cost.notOffered == [.parts: .noParameters])
            #expect(side.reads.isEmpty)
        }

        let side = ReaderScene.side([ReaderScene.count(25_000, 0), ReaderScene.count(25_000, 5)])
        await side.reportValueForm(.neither(characterSet: "gbk"))
        let sample = try await ReaderScene(sides: [side]).read(as: .sample(rows: 50_000))
        #expect(sample.end == .finished)
        #expect(sample.numbers.map(\.value) == [50_000, 5])
        #expect(sample.numbers.map(\.evidence.sampleKind) == [.firstAndLast, .firstAndLast])
        #expect(side.reads.count == 2)
    }

    /// "At least 0" would say nothing.
    @Test func noneSoFarHoldsForTheRowsThatWereRead() async throws {
        let side = ReaderScene.side([ReaderScene.end(.int(17)), ReaderScene.count(10_000, 0)], rows: 10_000)
        var limits = ReaderScene.free
        limits.mostRows = 10_000
        let result = try await ReaderScene(sides: [side]).read(within: limits)
        let filled = try #require(result.number(.filled("note")))
        #expect(filled.value == 0)
        #expect(filled.evidence.count == .sample)
        #expect(filled.evidence.sampleKind == .first)
        #expect(filled.evidence.rowsRead == 10_000)
        // As many as the server estimates, and the table goes on.
        #expect(result.share == 0.99)
    }

    // MARK: Stops

    @Test func aStopKeepsWhatWasRead() async throws {
        let held = HeldStatement("COUNT(*)")
        let side = ReaderScene.side([ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000), ReaderScene.end(.int(20))]) { sql in
            if sql.contains("`id` > ?") { await held.hold(sql) }
        }
        let scene = await ReaderScene(sides: [side])
        let reading = Task { try await scene.read() }
        try await until { side.reads.count == 4 }

        await scene.reader.pause()

        let result = try await reading.value
        #expect(result.end == .early(.stopped))
        #expect(result.numbers.map(\.value) == [10_000, 9_000])
        #expect(result.numbers.map(\.evidence.count) == [.atLeast, .atLeast])
        #expect(result.numbers.map(\.evidence.reason) == [.stopped, .stopped])
        #expect(result.mark != nil)
        try await until { side.isClosed }
        #expect(scene.around.runs.count == 0)
    }

    @Test func aStopBeforeTheFirstPartIsNotZero() async throws {
        let held = HeldStatement("COUNT(*)")
        let side = ReaderScene.side([ReaderScene.end(.int(17))], hold: held.hold)
        let scene = await ReaderScene(sides: [side])
        let reading = Task { try await scene.read() }
        try await until { side.reads.count == 2 }

        await scene.reader.pause()

        let result = try await reading.value
        #expect(result.end == .early(.stopped))
        #expect(result.numbers.map(\.value) == [nil, nil])
        #expect(result.numbers.map(\.evidence.count) == [.notCounted, .notCounted])
        #expect(result.numbers.map(\.evidence.reason) == [.stopped, .stopped])
        #expect(result.mark == nil)
    }

    /// The task that takes the results ends, and nobody pauses.
    @Test func aReadingThatNobodyTakesEnds() async throws {
        let held = HeldStatement("COUNT(*)")
        let side = ReaderScene.side([ReaderScene.end(.int(17))], hold: held.hold)
        let scene = await ReaderScene(sides: [side])
        let reading = Task { try await scene.read() }
        try await until { side.reads.count == 2 }
        let results = Task { for await _ in scene.reader.run(ReaderScene.filled, as: .parts, within: ReaderScene.free) {} }
        try await until { scene.around.runs.count == 2 }

        results.cancel()

        try await until { scene.around.runs.count == 1 }
        // The other one goes on, on the same connection.
        #expect(!side.isClosed)
        await scene.reader.close()
        #expect(scene.around.runs.count == 0)
        #expect(await scene.around.connections.cachedSessionCount == 0)
        _ = try await reading.value
        try await until { side.isClosed }
    }

    /// The server ends its statement a while after it was asked to, and the
    /// tunnel closes next.
    private static func slowToStop(telling events: Heard) -> @Sendable (String) async -> Void {
        { sql in
            guard sql.contains("COUNT(*)") else { return }
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
            // The statement's own task is cancelled, and its sleep would be over.
            await Task.detached { _ = try? await Task.sleep(nanoseconds: 200_000_000) }.value
            events.add("statement ended")
        }
    }

    @Test func theLastWindowEndsTheReadingsOfItsSession() async throws {
        let events = Heard()
        let side = ReaderScene.side([ReaderScene.end(.int(17))], hold: Self.slowToStop(telling: events))
        let scene = await ReaderScene(sides: [side])
        let reading = Task { try await scene.read() }
        try await until { side.reads.count == 2 }
        let other = await PlanScript().session(.mysql)

        await BoundedReader.endAll(of: other, in: scene.around)
        #expect(scene.around.runs.count == 1)
        let (session, around) = (scene.session, scene.around)
        try await within { await BoundedReader.endAll(of: session, in: around) }
        events.add("closed")

        #expect(events.texts == ["statement ended", "closed"])
        try await until { side.isClosed }
        #expect(scene.around.runs.count == 0)
        #expect(await scene.around.connections.cachedSessionCount == 0)
        let result = try await reading.value
        #expect(result.end == .early(.stopped))
    }

    /// The run is over as soon as it is stopped, and gives its connection up.
    @Test(arguments: [true, false])
    func aSessionThatClosesWaitsForAStopOnItsWay(isTheApp: Bool) async throws {
        let events = Heard()
        let side = ReaderScene.side([ReaderScene.end(.int(17))], hold: Self.slowToStop(telling: events))
        let scene = await ReaderScene(sides: [side])
        let reading = Task { try await scene.read() }
        try await until { side.reads.count == 2 }
        await scene.reader.pause()
        _ = try await reading.value

        let (pool, session) = (scene.around.connections, scene.session)
        try await within { if isTheApp { await pool.closeAll() } else { await pool.close(sessionID: session.id) } }
        events.add("closed")

        #expect(events.texts == ["statement ended", "closed"])
        try await until { side.isClosed }
    }

    /// Which error a server gives at its limit depends on the statement.
    @Test(arguments: [DriverError.cancelled, failed(1317, isStop: true), failed(57014, isStop: true)])
    func aTimeLimitIsKnownByTheClock(error: DriverError) async throws {
        let side = ReaderScene.side([ReaderScene.failure(error)]) { _ in _ = try? await Task.sleep(nanoseconds: 150_000_000) }
        var limits = ReaderScene.free
        limits.statement = .milliseconds(100)
        let result = try await ReaderScene(sides: [side]).read(as: .whole, within: limits)
        #expect(result.end == .early(.tookTooLong))
        #expect(result.number(.rows)?.value == nil)
    }

    @Test(arguments: [DriverError.cancelled, failed(1317, isStop: true)])
    func aStopByTheServerIsNotATimeLimit(error: DriverError) async throws {
        let side = ReaderScene.side([ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000), ReaderScene.end(nil), ReaderScene.failure(error)])
        let result = try await ReaderScene(sides: [side]).read()
        #expect(result.end == .early(.stoppedByServer))
        #expect(result.rowsRead == 10_000)
        #expect(result.mark != nil)
    }

    @Test func aPartThatTookTooLongIsTriedOnceSmaller() async throws {
        let slow: @Sendable (String) async -> Void = { sql in
            if sql.contains("COUNT(*)") { _ = try? await Task.sleep(nanoseconds: 150_000_000) }
        }
        var limits = ReaderScene.free
        limits.statement = .milliseconds(100)
        let side = ReaderScene.side([
            ReaderScene.end(.int(17)), ReaderScene.failure(DriverError.cancelled), ReaderScene.end(.int(9)), ReaderScene.count(2_500, 2_000),
            ReaderScene.end(nil), ReaderScene.count(5, 5),
        ], hold: slow)

        let result = try await ReaderScene(sides: [side]).read(within: limits)

        #expect(result.end == .finished)
        #expect(result.rowsRead == 2_505)
        #expect(side.sizes == [10_000, 2_500, 10_000])

        let stuck = ReaderScene.side([
            .rows("LIMIT 1 OFFSET", columns: ["id"], rows: [[.int(17)]]), .fails("COUNT(*)", with: DriverError.cancelled),
        ], hold: slow)
        let nothing = try await ReaderScene(sides: [stuck]).read(within: limits)
        #expect(nothing.end == .early(.tookTooLong))
        #expect(nothing.number(.rows)?.value == nil)
        #expect(stuck.sizes == [10_000, 2_500])
    }

    @Test func theRowLimitEndsTheRun() async throws {
        let first = ReaderScene.side([
            ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000), ReaderScene.end(.int(19)), ReaderScene.count(2_000, 1_000),
        ])
        let second = ReaderScene.side([ReaderScene.end(nil), ReaderScene.count(1, 1)])
        let scene = await ReaderScene(sides: [first, second])
        var limits = ReaderScene.free
        limits.mostRows = 12_000

        let result = try await scene.read(within: limits)

        #expect(result.end == .rowLimit)
        #expect(first.sizes == [10_000, 2_000])
        #expect(result.number(.rows)?.value == 12_000)
        #expect(result.number(.rows)?.evidence.count == .atLeast)
        #expect(result.number(.rows)?.evidence.reason == nil)
        // The limit counts anew.
        let end = try await scene.read(within: limits, from: result.mark)
        #expect(end.end == .finished)
        #expect(end.numbers.map(\.value) == [12_001, 10_001])
    }

    @Test func theTimeOfTheRunEndsIt() async throws {
        let time = FakeTime()
        let side = ReaderScene.side([ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000)]) { sql in
            if sql.contains("COUNT(*)") { time.pass(.seconds(1_000)) }
        }
        let scene = await ReaderScene(sides: [side])
        var around = scene.around
        around.clock = time.clock
        let reader = BoundedReader(session: scene.session, in: around)
        let result = try await within {
            var last: ReadingResult?
            for await next in reader.run(ReaderScene.filled, as: .parts, within: ReaderScene.free) { last = next }
            return last
        }
        #expect(result?.end == .early(.tookTooLong))
        #expect(result?.rowsRead == 10_000)
        #expect(result?.mark != nil)
        #expect(side.sizes == [10_000])
    }

    @Test func itRestsBetweenParts() async throws {
        for rests in [true, false] {
            let time = FakeTime()
            let side = ReaderScene.side([
                ReaderScene.end(.int(1)), ReaderScene.count(10_000, 1), ReaderScene.end(.int(2)), ReaderScene.count(10_000, 1),
                ReaderScene.end(nil), ReaderScene.count(1, 1),
            ]) { sql in
                if sql.contains("COUNT(*)") { time.pass(.seconds(2)) }
            }
            let scene = await ReaderScene(sides: [side])
            var around = scene.around
            around.clock = time.clock
            let reader = BoundedReader(session: scene.session, in: around)
            var limits = ReaderScene.free
            limits.rests = rests
            let bounds = limits
            let last = try await within {
                var last: ReadingResult?
                for await result in reader.run(ReaderScene.filled, as: .parts, within: bounds) { last = result }
                return last
            }
            let evidence = try #require(last?.number(.rows)?.evidence)
            #expect(evidence.readFrom == Date(timeIntervalSince1970: 0))
            #expect(evidence.readAt == Date(timeIntervalSince1970: rests ? 10 : 6))
            let expected: [Duration] = rests ? [.seconds(2), .seconds(2)] : []
            #expect(time.rests == expected)
            // Each took as long as it should.
            #expect(side.sizes == [10_000, 10_000, 10_000])
        }
    }

    /// The server worked for it as for any other part. A rest is never longer
    /// than a statement may take, as after a part that spans the sleep of the
    /// Mac.
    @Test func itRestsAfterAPartThatTookTooLong() async throws {
        let time = FakeTime()
        let side = ReaderScene.side([
            ReaderScene.end(.int(17)), ReaderScene.failure(DriverError.cancelled), ReaderScene.end(.int(9)), ReaderScene.count(2_500, 2_000),
            ReaderScene.end(nil), ReaderScene.count(5, 5),
        ]) { sql in
            guard sql.contains("COUNT(*)") else { return }
            time.pass(.seconds(2))
            _ = try? await Task.sleep(nanoseconds: 150_000_000)
        }
        let scene = await ReaderScene(sides: [side])
        var around = scene.around
        around.clock = time.clock
        let reader = BoundedReader(session: scene.session, in: around)
        let limits = ReadingLimits(statement: .milliseconds(100), run: .seconds(1_000), rests: true)

        try await within { for await _ in reader.run(ReaderScene.filled, as: .parts, within: limits) {} }

        #expect(side.sizes == [10_000, 2_500, 2_500])
        #expect(time.rests == [.milliseconds(100), .milliseconds(100)])
    }

    // MARK: Going on

    @Test func itGoesOnAfterALostConnection() async throws {
        let parts = [ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000), ReaderScene.end(.int(19))]
        let lost = ReaderScene.side(parts + [ReaderScene.failure(DriverError.connectionLost("gone"))])
        let next = ReaderScene.side([ReaderScene.end(.int(19)), ReaderScene.count(40_000, 7), ReaderScene.end(nil), ReaderScene.count(5, 4)])
        let scene = await ReaderScene(sides: [lost, next])

        let half = try await scene.read()

        #expect(half.end == .early(.connectionLost))
        #expect(half.numbers.map(\.value) == [10_000, 9_000])
        #expect(half.numbers.map(\.evidence.count) == [.atLeast, .atLeast])
        try await until { lost.isClosed }
        let whole = try await scene.read(from: half.mark)
        #expect(next.reads.first == "SELECT c.`id` FROM `items` AS c WHERE c.`id` > ? ORDER BY c.`id` LIMIT 1 OFFSET 39999")

        let steady = ReaderScene.side(parts + [ReaderScene.count(40_000, 7), ReaderScene.end(nil), ReaderScene.count(5, 4)])
        let once = try await ReaderScene(sides: [steady]).read()
        #expect(whole.end == .finished)
        #expect(whole.numbers == once.numbers)
        #expect(whole.rowsRead == once.rowsRead)
    }

    /// The first time may be bad luck.
    @Test func aPartThatIsRefusedAgainLeavesNothingToGoOnFrom() async throws {
        let first = ReaderScene.side([
            ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000), ReaderScene.end(nil), ReaderScene.failure(failed(1292)),
        ])
        let second = ReaderScene.side([ReaderScene.end(nil), ReaderScene.failure(failed(1292))])
        let scene = await ReaderScene(sides: [first, second])
        let half = try await scene.read()
        #expect(half.end == .early(.serverError(code: "1292")))
        #expect(half.mark != nil)
        let again = try await scene.read(from: half.mark)
        #expect(again.end == .early(.serverError(code: "1292")))
        #expect(again.mark == nil)
        #expect(again.numbers.map(\.value) == [10_000, 9_000])
        #expect(again.numbers.map(\.evidence.count) == [.atLeast, .atLeast])
    }

    /// The server chose this statement to end so that other work could go on:
    /// MySQL and PostgreSQL for a deadlock, a standby of PostgreSQL for the
    /// changes it takes over, and SQL Server for a deadlock.
    static let conflicts = [failed(1213, state: "40001"), failed(0, state: "40P01"), failed(0, state: "40001"), failed(1205)]

    @Test(arguments: conflicts)
    func aConflictIsNoRefusalOfThePart(error: DriverError) async throws {
        let first = ReaderScene.side([
            ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000), ReaderScene.end(nil), ReaderScene.failure(error),
        ])
        let second = ReaderScene.side([ReaderScene.end(nil), ReaderScene.failure(error)])
        let third = ReaderScene.side([ReaderScene.end(nil), ReaderScene.count(5, 4)])
        let scene = await ReaderScene(sides: [first, second, third])
        let half = try await scene.read()
        let again = try await scene.read(from: half.mark)
        #expect(again.mark != nil)
        let whole = try await scene.read(from: again.mark)
        #expect(whole.end == .finished)
        #expect(whole.numbers.map(\.value) == [10_005, 9_004])
    }

    // MARK: SQL Server

    /// The answer of a part has the key of its last row there.
    @Test func thePartsOfSQLServerAreAddedUp() async throws {
        let side = ReaderScene.side([
            ReaderScene.part(10_000, 9_000, last: .int(17)), ReaderScene.part(5, 4, last: .null),
        ])
        let result = try await ReaderScene(.sqlserver, sides: [side]).read()
        #expect(result.end == .finished)
        #expect(result.numbers.map(\.value) == [10_005, 9_004])
        #expect(result.numbers.map(\.evidence.count) == [.exact, .exact])
    }

    /// The rows are counted before their last key turns out to be one that no
    /// part can begin at. Then the catalog is read for the ways that are left,
    /// and that ends early. From the place before, the part would be counted
    /// again.
    @Test func aPartWithoutAnEndIsNotCountedAgainAfterAStop() async throws {
        let held = HeldStatement(), reads = Heard()
        let side = ReaderScene.side([
            ReaderScene.part(10_000, 9_000, last: .int(17)), ReaderScene.part(40_000, 7, last: .bytes(Data([1]))),
        ], holdDetail: {
            reads.add("detail")
            if reads.texts.count > 1 { await held.hold("") }
        })
        let scene = await ReaderScene(.sqlserver, sides: [side])
        let reading = Task { try await scene.read() }
        try await until { reads.texts.count == 2 }

        await scene.reader.pause()

        let result = try await reading.value
        #expect(result.end == .early(.stopped))
        #expect(result.numbers.map(\.value) == [50_000, 9_007])
        #expect(result.numbers.map(\.evidence.count) == [.atLeast, .atLeast])
        #expect(result.mark == nil)
    }

    @Test func aKeyThatCannotBeSentBackEndsTheParts() async throws {
        let side = ReaderScene.side([
            ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000), ReaderScene.end(.bytes(Data([1]))),
        ])
        let result = try await ReaderScene(sides: [side]).read()
        guard case .notInParts(let cost)? = result.end else { throw ConformanceFailure("ended with \(String(describing: result.end))") }
        #expect(cost.offers.map(\.way) == [.sample(rows: 50_000), .whole])
        #expect(cost.notOffered == [.parts: .noKey])
        #expect(result.mark == nil)
        #expect(result.number(.rows)?.value == 10_000)
        #expect(result.number(.rows)?.evidence.count == .atLeast)
    }

    /// A server that compares the key as another type finds the last row of a
    /// part again after it, and would do so for ever.
    @Test(arguments: [DriverID.mysql, .sqlserver])
    func aMarkThatDoesNotMoveEndsTheParts(driver: DriverID) async throws {
        let replies = driver == .sqlserver
            ? [ReaderScene.part(10_000, 9_000, last: .int(17)), ReaderScene.part(40_000, 7, last: .int(17))]
            : [ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000), ReaderScene.end(.int(17))]
        let result = try await ReaderScene(driver, sides: [ReaderScene.side(replies)]).read()
        guard case .notInParts(let cost)? = result.end else { throw ConformanceFailure("ended with \(String(describing: result.end))") }
        #expect(cost.notOffered == [.parts: .noKey])
        #expect(result.mark == nil)
        #expect(result.number(.rows)?.value == 10_000)
        #expect(result.number(.rows)?.evidence.count == .atLeast)
    }

    @Test func anotherTableUnderTheNameStartsAgain() async throws {
        let first = ReaderScene.side([ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000)])
        let scene = await ReaderScene(sides: [first, ReaderScene.side([], key: "int")])
        var limits = ReaderScene.free
        limits.mostRows = 10_000
        let half = try await scene.read(within: limits)
        let changed = try await scene.read(from: half.mark)
        #expect(changed.end == .tableChanged)
        #expect(changed.numbers.map(\.value) == [nil, nil])
        #expect(changed.rowsRead == 0)
        #expect(changed.mark == nil)
    }

    // MARK: PostgreSQL

    /// What the catalog says of the table or of one of its partitions.
    private static func relation(_ name: String = "items", _ kind: String = "r", pages: Int64, file: Int64?) -> [BerryValue] {
        [
            .text("public"), .text(name), .text(kind), .bool(true), .int(pages), .int(pages), .bool(name == "items"), .bool(true),
            .bool(false), file.map { .int($0) } ?? .null,
        ]
    }

    /// `trees` are what it says one time after another. The last one stays.
    private static func postgres(
        _ trees: [[[BerryValue]]], version: String = "16.4", rows: Int64?, replies: [Reply] = [], plan: Reply = .fails("EXPLAIN"),
        hold: (@Sendable (String) async -> Void)? = nil
    ) -> RecordedConnection {
        let columns = ["n", "r", "k", "h", "p", "t", "o", "s", "l", "f"]
        let relations: [Reply] = trees.enumerated().map { index, tree in
            let reply = Reply.rows("pg_inherits", columns: columns, rows: tree)
            return index < trees.count - 1 ? reply.once : reply
        }
        return ReaderScene.side(relations + [
            .rows("SHOW server_version", columns: ["server_version"], rows: [[.text(version)]]),
        ] + replies, rows: rows, plan: plan, hold: hold)
    }

    private static func postgres(
        pages: Int64, version: String = "16.4", file: [Int64] = [1], replies: [Reply] = [], plan: Reply = .fails("EXPLAIN"),
        hold: (@Sendable (String) async -> Void)? = nil
    ) -> RecordedConnection {
        postgres(
            file.map { [relation(pages: pages, file: $0)] }, version: version, rows: pages * 100, replies: replies, plan: plan, hold: hold
        )
    }

    /// The server chose no page that has one.
    @Test func aSampleWithoutARowSaysWhy() async throws {
        let side = Self.postgres(pages: 5_000, replies: [ReaderScene.count(0, 0)])
        let result = try await ReaderScene(.postgres, sides: [side]).read(as: .sample(rows: 50_000))
        #expect(result.end == .finished)
        #expect(result.numbers.map(\.value) == [nil, nil])
        #expect(result.numbers.map(\.evidence.reason) == [.notGiven, .notGiven])
    }

    /// `VACUUM FULL` puts the rows on other pages.
    @Test func aRebuiltTableStartsAgain() async throws {
        let first = Self.postgres(pages: 300, file: [1], replies: [ReaderScene.count(10_000, 9_000)])
        let scene = await ReaderScene(.postgres, sides: [first, Self.postgres(pages: 200, file: [2])])
        var limits = ReaderScene.free
        limits.mostRows = 10_000
        let half = try await scene.read(within: limits)
        #expect(half.end == .rowLimit)
        #expect(half.number(.rows)?.value == 10_000)
        let changed = try await scene.read(from: half.mark)
        #expect(changed.end == .tableChanged)
        #expect(changed.numbers.map(\.value) == [nil, nil])
        #expect(changed.mark == nil)
    }

    /// Between the first part and the last.
    @Test func aTableThatIsRebuiltMeanwhileHasNoNumber() async throws {
        let kept = Self.postgres(pages: 100, file: [1, 1], replies: [ReaderScene.count(10_000, 9_000)])
        let exact = try await ReaderScene(.postgres, sides: [kept]).read()
        #expect(exact.number(.rows)?.evidence.count == .exact)
        let rebuilt = Self.postgres(pages: 100, file: [1, 2], replies: [ReaderScene.count(10_000, 9_000)])
        let changed = try await ReaderScene(.postgres, sides: [rebuilt]).read()
        #expect(changed.end == .tableChanged)
        #expect(changed.number(.rows)?.value == nil)
        // A row can have been read on its old page and on its new one.
        let limited = Self.postgres(pages: 300, file: [1, 2], replies: [ReaderScene.count(10_000, 9_000)])
        var limits = ReaderScene.free
        limits.mostRows = 10_000
        let half = try await ReaderScene(.postgres, sides: [limited]).read(within: limits)
        #expect(half.end == .tableChanged)
        #expect(half.mark == nil)
    }

    /// "At least" holds only while each row has its place. A reading that ends
    /// early looks once more, unless it has lost the connection.
    @Test func aPartOfARebuiltTableIsNotAtLeast() async throws {
        func read(_ error: any Error, file: [Int64]) async throws -> ReadingResult {
            let side = Self.postgres(pages: 1_000, file: file, replies: [ReaderScene.count(10_000, 9_000), ReaderScene.failure(error)])
            return try await ReaderScene(.postgres, sides: [side]).read()
        }
        let same = try await read(failed(1038), file: [1, 1])
        #expect(same.end == .early(.serverError(code: "1038")))
        #expect(same.number(.rows)?.evidence.count == .atLeast)
        let rebuilt = try await read(failed(1038), file: [1, 2])
        #expect(rebuilt.end == .tableChanged)
        #expect(rebuilt.number(.rows)?.value == nil)
        #expect(rebuilt.mark == nil)
        let lost = try await read(DriverError.connectionLost("gone"), file: [1, 1])
        #expect(lost.end == .early(.connectionLost))
        #expect(lost.number(.rows)?.value == 10_000)
        #expect(lost.number(.rows)?.evidence.count == .sample)
        #expect(lost.number(.rows)?.evidence.sampleKind == .first)
        // Going on looks at the table first.
        #expect(lost.mark != nil)
    }

    /// The task of the reading is cancelled then, and still looks.
    @Test(arguments: [1, 2])
    func aStoppedReadingLooksOnceMore(file: Int64) async throws {
        let held = HeldStatement("COUNT(*)"), reads = Heard()
        let side = Self.postgres(pages: 1_000, file: [1, file], replies: [ReaderScene.count(10_000, 9_000)]) { sql in
            guard sql.contains("COUNT(*)") else { return }
            reads.add(sql)
            if reads.texts.count > 1 { await held.hold(sql) }
        }
        let scene = await ReaderScene(.postgres, sides: [side])
        let reading = Task { try await scene.read() }
        try await until { reads.texts.count == 2 }

        await scene.reader.pause()

        let result = try await reading.value
        let expected: ReadingResult.End = file == 1 ? .early(.stopped) : .tableChanged
        #expect(result.end == expected)
        #expect(result.number(.rows)?.value == (file == 1 ? 10_000 : nil))
        #expect(result.number(.rows)?.evidence.count == (file == 1 ? .atLeast : .notCounted))
    }

    /// The rows of a partition that came are missing, and those of one that
    /// went are counted.
    @Test func otherPartitionsStartAgain() async throws {
        let root = Self.relation("items", "p", pages: 0, file: nil)
        let first = Self.relation("items_1", pages: 100, file: 1), empty = Self.relation("items_2", pages: 0, file: 2)
        let last = Self.relation("items_3", pages: 100, file: 3)
        let before = [root, first, empty, last]
        func read(_ now: [[BerryValue]]) async throws -> ReadingResult {
            let half = Self.postgres([before], rows: 20_000, replies: [ReaderScene.count(10_000, 1)])
            let next = Self.postgres([now], rows: 20_000, replies: [ReaderScene.count(10_000, 1)])
            let scene = await ReaderScene(.postgres, sides: [half, next])
            var limits = ReaderScene.free
            limits.mostRows = 10_000
            let result = try await scene.read(within: limits)
            return try await scene.read(from: result.mark)
        }
        // Rows that come into a table that was there are later ones.
        let same = try await read([root, first, Self.relation("items_2", pages: 5, file: 2), last])
        #expect(same.end == .finished)
        #expect(same.number(.rows)?.value == 20_000)
        for now in [before + [Self.relation("items_4", pages: 100, file: 4)], [root, first, last], [root, empty, last]] {
            let changed = try await read(now)
            #expect(changed.end == .tableChanged)
            #expect(changed.number(.rows)?.value == nil)
        }
        let meanwhile = Self.postgres(
            [before, before + [Self.relation("items_4", pages: 0, file: 4)]], rows: 20_000,
            replies: [ReaderScene.count(10_000, 1), ReaderScene.count(10_000, 1)]
        )
        let changed = try await ReaderScene(.postgres, sides: [meanwhile]).read()
        #expect(changed.end == .tableChanged)
    }

    /// Without statistics a page is taken for one with 100 rows. A failure
    /// leaves the size of the next part in the mark.
    @Test func partsGrowWhereAPageHasFewRows() async throws {
        let failure = ReaderScene.failure(failed(1038))
        let narrow = Self.postgres(
            [[Self.relation(pages: 100_000, file: 1)]], rows: nil,
            replies: [ReaderScene.count(2_000, 1), ReaderScene.count(8_000, 1), failure]
        )
        let result = try await ReaderScene(.postgres, sides: [narrow]).read()
        #expect(result.rowsRead == 10_000)
        #expect(result.mark?.progress?.nextPart == 160_000)

        // The first partition has a tenth of the pages of a part.
        let root = Self.relation("items", "p", pages: 0, file: nil)
        let divided = Self.postgres(
            [[root, Self.relation("items_1", pages: 10, file: 1), Self.relation("items_2", pages: 100_000, file: 2)]], rows: nil,
            replies: [ReaderScene.count(1_000, 1), ReaderScene.count(10_000, 1), failure]
        )
        let second = try await ReaderScene(.postgres, sides: [divided]).read()
        #expect(second.rowsRead == 11_000)
        #expect(second.mark?.progress?.nextPart == 40_000)
    }

    private static func plan(_ json: String, of statement: String = "EXPLAIN") -> Reply {
        .rows(statement, columns: ["QUERY PLAN"], rows: [[.json(#"[{"Plan": \#(json)}]"#)]])
    }

    private static let search = #"{"Node Type": "Index Only Scan", "Parent Relationship": "Outer", "Relation Name": "items", "Alias": "c", "#
        + #""Index Name": "items_pkey", "Index Cond": "(id > 17)", "Startup Cost": 0, "Total Cost": 5, "Plan Rows": 10000}"#

    private static func scan(of table: String, as alias: String, rows: Int) -> String {
        #"{"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Relation Name": "\#(table)", "Alias": "\#(alias)", "#
            + #""Startup Cost": 0, "Total Cost": 5, "Plan Rows": \#(rows)}"#
    }

    /// The first part shows no search, so the plan is that of the second.
    @Test func aPlanThatScansEndsTheParts() async throws {
        let side = Self.postgres(
            pages: 5_000, version: "12.22",
            replies: [ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000), ReaderScene.end(.int(19))],
            plan: Self.plan(Self.scan(of: "items", as: "c", rows: 10_000))
        )
        let result = try await ReaderScene(.postgres, sides: [side]).read()
        guard case .notInParts(let cost)? = result.end else { throw ConformanceFailure("ended with \(String(describing: result.end))") }
        #expect(cost.offers.map(\.way) == [.sample(rows: 50_000), .whole])
        #expect(result.number(.rows)?.value == 10_000)
        #expect(result.number(.rows)?.evidence.count == .atLeast)
        #expect(result.mark == nil)
    }

    /// The rows of a part have to be in order only there.
    @Test func thePlanOfTheEndOfAPartCountsAsWell() async throws {
        let side = Self.postgres(
            pages: 5_000, version: "12.22",
            replies: [
                Self.plan(Self.search), ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000), ReaderScene.end(.int(19)),
            ],
            plan: Self.plan(Self.scan(of: "items", as: "c", rows: 10_000), of: "FORMAT JSON) SELECT c.")
        )
        let result = try await ReaderScene(.postgres, sides: [side]).read()
        guard case .notInParts? = result.end else { throw ConformanceFailure("ended with \(String(describing: result.end))") }
        #expect(side.statements.filter { $0.hasPrefix("EXPLAIN") }.count == 2)
        #expect(result.number(.rows)?.value == 10_000)
    }

    @Test func aScanOfTheParentIsAskedAboutOnceSmaller() async throws {
        let join = #"{"Node Type": "Nested Loop", "Join Type": "Anti", "Startup Cost": 1, "Total Cost": 9, "Plan Rows": 1, "Plans": ["#
            + Self.search + ", " + Self.scan(of: "shops", as: "p", rows: 500_000) + "]}"
        let side = Self.postgres(
            pages: 5_000, version: "12.22", replies: [
                ReaderScene.end(.int(17)), ReaderScene.count(10_000, 9_000), ReaderScene.end(.int(30)), ReaderScene.end(.int(19)),
            ], plan: Self.plan(join)
        )
        let result = try await ReaderScene(.postgres, sides: [side]).read()
        guard case .notInParts(let cost)? = result.end else { throw ConformanceFailure("ended with \(String(describing: result.end))") }
        // In one go the server would read the parent as often.
        #expect(cost.offers.map(\.way) == [.sample(rows: 50_000)])
        #expect(side.sizes == [10_000, 40_000, 10_000])
        #expect(result.number(.rows)?.value == 10_000)
    }

    // MARK: Lists of values

    private static func list(_ values: [(String, Int64)]) -> Reply {
        .rows("GROUP BY", columns: ["v", "n"], rows: values.map { [.text($0.0), .int($0.1)] }).once
    }

    @Test func valuesOfThePartsAreAddedUp() async throws {
        let side = ReaderScene.side([
            ReaderScene.end(.int(17)), Self.list([("a", 6_000), ("b", 4_000)]), ReaderScene.count(10_000, 0),
            ReaderScene.end(nil), Self.list([("b", 3_000), ("c", 1)]), ReaderScene.count(3_001, 0),
        ])
        let result = try await ReaderScene(sides: [side]).read(ReaderScene.listed)
        let values = try #require(result.values["note"])
        #expect(values.isComplete)
        #expect(values.counts.map(\.value) == [.text("b"), .text("a"), .text("c")])
        #expect(values.counts.map(\.rows) == [7_000, 6_000, 1])
    }

    /// A list has all rows that were read, or it is not there.
    @Test func aListThatFailsOnceIsAbsent() async throws {
        let side = ReaderScene.side([
            ReaderScene.end(.int(17)), Self.list([("a", 10_000)]), ReaderScene.count(10_000, 0),
            ReaderScene.end(.int(19)), .fails("GROUP BY", with: failed(1038)).once, ReaderScene.count(40_000, 0),
            ReaderScene.end(nil), ReaderScene.count(1, 0),
        ])
        let result = try await ReaderScene(sides: [side]).read(ReaderScene.listed)
        #expect(result.end == .finished)
        #expect(result.number(.rows)?.value == 50_001)
        #expect(result.values["note"] == nil)
        #expect(side.reads.filter { $0.contains("GROUP BY") }.count == 2)
    }

    /// The next run asks for the part again, with its list.
    @Test(arguments: conflicts)
    func aConflictDoesNotGiveUpAList(error: DriverError) async throws {
        let side = ReaderScene.side([
            ReaderScene.end(.int(17)), Self.list([("a", 10_000)]), ReaderScene.count(10_000, 0),
            ReaderScene.end(.int(19)), .fails("GROUP BY", with: error).once, ReaderScene.count(40_000, 0),
        ])
        let next = ReaderScene.side([ReaderScene.end(nil), Self.list([("a", 5)]), ReaderScene.count(5, 0)])
        let scene = await ReaderScene(sides: [side, next])
        let half = try await scene.read(ReaderScene.listed)
        #expect(half.rowsRead == 10_000)
        let whole = try await scene.read(ReaderScene.listed, from: half.mark)
        #expect(whole.end == .finished)
        #expect(whole.values["note"]?.counts.map(\.rows) == [10_005])
    }

    /// The statement for the list comes after the one with the numbers.
    @Test(arguments: [failed(1038), failed(1317, isStop: true)])
    func aListThatIsNotWholeIsAbsentBesideItsNumbers(error: DriverError) async throws {
        let side = ReaderScene.side([.fails("GROUP BY", with: error).once, ReaderScene.count(7, 0)], rows: 7)
        let result = try await ReaderScene(sides: [side]).read(ReaderScene.listed, as: .whole)
        let expected: ReadingResult.End = error.isStopByServer ? .early(.stoppedByServer) : .finished
        #expect(result.end == expected)
        #expect(result.number(.rows)?.value == 7)
        #expect(result.number(.rows)?.evidence.count == .exact)
        #expect(result.values.isEmpty)
    }

    /// The numbers of the values that were listed would be too low.
    @Test func moreValuesThanAskedForAreNotCounted() async throws {
        let side = ReaderScene.side([
            ReaderScene.end(.int(17)), Self.list([("a", 1), ("b", 1), ("c", 1)]), ReaderScene.count(10_000, 0),
            ReaderScene.end(nil), Self.list([("d", 1)]), ReaderScene.count(1, 0),
        ])
        let result = try await ReaderScene(sides: [side]).read(ReaderScene.listed)
        let values = try #require(result.values["note"])
        #expect(!values.isComplete)
        #expect(values.counts.isEmpty)
    }

    // MARK: What nobody else sees

    @Test func marksAndValuesDoNotPrint() async throws {
        let side = ReaderScene.side([
            ReaderScene.end(.text("anna@example.org")), Self.list([("anna@example.org", 10_000)]), ReaderScene.count(10_000, 0),
        ], key: "varchar(40)")
        var limits = ReaderScene.free
        limits.mostRows = 10_000
        let result = try await ReaderScene(sides: [side]).read(ReaderScene.listed, within: limits)
        let mark = try #require(result.mark)
        #expect(result.values["note"]?.counts.count == 1)
        var dumped = ""
        dump(result, to: &dumped)
        dump(mark, to: &dumped)
        for text in [dumped, String(describing: result), String(reflecting: result), "\(mark)", String(reflecting: mark)] {
            #expect(!text.contains("anna"))
        }
    }

    /// An error can quote the value it is about.
    @Test func noReasonHasTheWordsOfAServer() async throws {
        let words = "of anna@example.org"
        let cases: [(any Error, Evidence.Reason)] = [
            (failed(1142, words, isRefusal: true), .missingRight("SELECT")), (failed(1267, words), .cannotCompare),
            (failed(1064, words), .serverError(code: "1064")), (DriverError.queryFailed(message: words, code: nil), .serverError(code: nil)),
            (DriverError.connectionLost(words), .connectionLost), (DriverError.connectionFailed(words), .connectionLost),
            (DriverError.unsupported(words), .serverError(code: nil)), (DriverError.readOnlyUnavailable(words), .serverError(code: nil)),
        ]
        for (error, reason) in cases {
            let result = try await ReaderScene(sides: [ReaderScene.side([ReaderScene.failure(error)])]).read(as: .whole)
            #expect(result.end == .early(reason))
            #expect(result.numbers.map(\.evidence.reason) == [reason, reason])
            var dumped = ""
            dump(result, to: &dumped)
            #expect(!dumped.contains("anna"))
        }
    }

    @Test func nothingGoesIntoTheHistory() async throws {
        let setup = ["CREATE TABLE items (id INTEGER PRIMARY KEY, note TEXT)", "INSERT INTO items (id, note) VALUES (5, 'a'), (6, 'b'), (9, NULL)"]
        try await ReaderFile.with(setup) { file in
            let recorded = try await RecordedHistory.statements(of: file.session) {
                for way in [ReadingWay.whole, .parts, .sample(rows: 100)] {
                    let last = try await file.read(as: way)
                    #expect(last.numbers.map(\.value) == [3, 2])
                    #expect(last.numbers.map(\.evidence.count) == [.exact, .exact])
                }
            }
            #expect(recorded.map(\.sql) == [])
        }
    }

    // MARK: A SQLite file

    /// VACUUM numbers the rows anew where no column has the number.
    @Test(arguments: [("note TEXT", false), ("id INTEGER PRIMARY KEY, note TEXT", true)])
    func rowsThatAreNumberedAnewStartAgain(columns: String, isNumbered: Bool) async throws {
        let setup = [
            "CREATE TABLE items (\(columns))",
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000) INSERT INTO items (note) SELECT 'a' FROM n",
            "DELETE FROM items WHERE rowid % 2 = 0",
        ]
        try await ReaderFile.with(setup) { file in
            let half = try await file.read(mostRows: 5_000)
            #expect(half.end == .rowLimit)
            #expect(half.rowsRead == 5_000)
            try await rows("VACUUM", on: file.session.connection)

            let next = try await file.read(from: half.mark)

            let expected: ReadingResult.End = isNumbered ? .finished : .tableChanged
            #expect(next.end == expected)
            #expect(next.number(.rows)?.value == (isNumbered ? 10_000 : nil))
        }
    }

    /// Only a look at the table tells that its rows kept their numbers.
    @Test func aSessionThatClosesLetsAReadingLookOnceMore() async throws {
        let setup = [
            "CREATE TABLE items (note TEXT)",
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000) INSERT INTO items SELECT 'a' FROM n",
        ]
        var clock = ReadingClock.system
        // Until the reading is stopped.
        clock.rest = { _ in try await Task.sleep(for: .seconds(1_000)) }
        try await ReaderFile.with(setup, clock: clock) { file in
            let limits = ReadingLimits(statement: .seconds(100), run: .seconds(1_000), rests: true)
            let last = try await within {
                var last: ReadingResult?
                for await result in file.reader.run(ReaderScene.filled, as: .parts, within: limits) {
                    last = result
                    if result.end == nil, result.rowsRead > 0 { await file.manager.close(file.session.id) }
                }
                return last
            }
            let result = try #require(last)
            #expect(result.end == .early(.stopped))
            #expect(result.number(.rows)?.value == 10_000)
            #expect(result.number(.rows)?.evidence.count == .atLeast)
        }
    }

    /// A BLOB stands behind every other value of the key, and no part can
    /// begin at one. What was read before it came still counts.
    @Test func aKeyThatEndsWithABlobStartsNoParts() async throws {
        let setup = [
            "CREATE TABLE items (id NUMERIC NOT NULL PRIMARY KEY, note TEXT) WITHOUT ROWID",
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 10000) INSERT INTO items SELECT i, 'a' FROM n",
        ]
        try await ReaderFile.with(setup) { file in
            let half = try await file.read(mostRows: 5_000)
            #expect(half.end == .rowLimit)
            try await rows("INSERT INTO items VALUES (x'00', 'b')", on: file.session.connection)

            let anew = try await file.read()
            guard case .notInParts(let cost)? = anew.end else { throw ConformanceFailure("ended with \(String(describing: anew.end))") }
            #expect(cost.notOffered[.parts] == .noKey)
            #expect(anew.rowsRead == 0)
            let whole = try await file.read(from: half.mark)
            #expect(whole.end == .finished)
            #expect(whole.numbers.map(\.value) == [10_001, 10_001])
        }
    }

    // MARK: Telling

    @Test func aReadingSaysThatItWaits() async throws {
        let held = HeldStatement()
        let side = ReaderScene.side([ReaderScene.count(7, 7)], rows: 7)
        let scene = await ReaderScene(sides: [side])
        let (turns, place, reader) = (scene.around.turns, ServerPlace(scene.session), scene.reader)
        let other = Task { try await turns.take(on: place) { await held.hold("") } }
        try await until { await turns.serversInUse == 1 }

        let result = try await within {
            var last: ReadingResult?
            for await result in reader.run(ReaderScene.filled, as: .whole, within: ReaderScene.free) {
                if result.isWaiting { held.release() }
                last = result
            }
            return last
        }

        #expect(result?.end == .finished)
        #expect(result?.isWaiting == false)
        try await other.value
    }

    /// Before its first statement, while another window reads.
    @Test func aReadingSaysThatItWaitsForTheConnection() async throws {
        let held = HeldStatement("COUNT(*)")
        let side = ReaderScene.side([ReaderScene.count(7, 7), ReaderScene.count(7, 7)], rows: 7, hold: held.hold)
        let scene = await ReaderScene(sides: [side])
        let first = Task { try await scene.read(as: .whole) }
        try await until { side.reads.count == 1 }

        let reader = scene.reader
        let result = try await within {
            var last: ReadingResult?
            for await result in reader.run(ReaderScene.filled, as: .whole, within: ReaderScene.free) {
                if result.isWaiting { held.release() }
                last = result
            }
            return last
        }

        #expect(result?.end == .finished)
        _ = try await first.value
    }

    /// The next one can take as long as a statement.
    @Test func aResultThatCameTooSoonFollows() async throws {
        let time = FakeTime(), told = Heard(), held = HeldStatement()
        var clock = time.clock
        clock.pause = { _ in await held.hold("") }
        let news = ReadingNews(clock: clock) { told.add("\($0.rowsRead) \($0.isWaiting)") }
        news.tell(ReadingResult(numbers: [], rowsRead: 1, isOver: false))
        time.pass(.milliseconds(300))
        news.waits(true)
        news.waits(false)
        news.tell(ReadingResult(numbers: [], rowsRead: 2, isOver: false))
        #expect(told.texts == ["1 false", "1 true"])

        held.release()

        try await until { told.texts.count == 3 }
        #expect(told.texts.last == "2 false")
    }

    @Test func resultsComeFourTimesASecond() {
        let time = FakeTime(), told = Heard(), held = HeldStatement()
        defer { held.release() }
        var clock = time.clock
        clock.pause = { _ in await held.hold("") }
        let news = ReadingNews(clock: clock) { told.add("\($0.rowsRead)") }
        for rows in 1...6 {
            news.tell(ReadingResult(numbers: [], rowsRead: Int64(rows), isOver: false))
            time.pass(.milliseconds(100))
        }
        news.end(with: ReadingResult(numbers: [], rowsRead: 7, isOver: true))
        news.tell(ReadingResult(numbers: [], rowsRead: 8, isOver: false))
        #expect(told.texts == ["1", "4", "7"])
    }
}
