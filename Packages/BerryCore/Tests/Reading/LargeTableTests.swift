import BerryDriverKit
import BerryDriverTestKit
import Darwin
import Foundation
import Testing

@testable import BerryCore

// Measures the reader and the reads of the catalog on a table of many million
// rows. Runs only when BERRYDB_LARGE_TABLES gives the number of rows (1 for the
// usual 20 million), so neither CI nor a plain `swift test` pays for it. One
// server at a time, from the root of the repository:
//
//     BERRYDB_LARGE_TABLES=20000000 scripts/test-docker.sh --service postgres16 \
//         --expect-label -- swift test --filter LargeTableTests
//
// The numbers are printed in lines that begin with LARGE.

/// `.serialized`: one large table at a time, and FreeTDS DB-Library's error and
/// message handlers are process-global C function pointers.
@Suite("Large tables", .serialized, .enabled(if: LargeTable.wantedRows != nil))
struct LargeTableTests {
    @Test(arguments: ReadingTarget.servers)
    func aServerWithALargeTable(target: ReadingTarget) async throws { try await LargeTable.measure(target) }
}

/// Apart from the servers, so that the run of one engine does not make the
/// file as well.
@Suite("Large table in a SQLite file", .enabled(if: LargeTable.wantedRows != nil))
struct LargeTableSQLiteTests {
    @Test func aFileWithALargeTable() async throws { try await LargeTable.measure(.sqlite) }
}

private func text(_ time: Duration) -> String {
    let seconds: Double = time / Duration.seconds(1)
    return seconds < 1 ? String(format: "%.2f ms", seconds * 1_000) : String(format: "%.2f s", seconds)
}

private func percent(_ part: Int64, of whole: Int64) -> String {
    String(format: "%.4f%%", Double(part) / Double(max(whole, 1)) * 100)
}

extension LargeTable {
    private static let measures: [ReadingMeasure] = [.rows, .filled("rare"), .longest("note")]
    /// After a stop or a limit, the server has to be free within this time.
    private static let mostAfterEnd = Duration.seconds(3)
    private static let longestBlock = Duration.seconds(1)
    private static let longestMeasurement = Duration.seconds(3_600)

    /// Without limits that end a reading of the whole table.
    private static let free = ReadingLimits(statement: .seconds(1_800), run: .seconds(3_000), rests: false)

    fileprivate static func measure(_ target: ReadingTarget) async throws {
        try await run(target, rows: try #require(wantedRows)) { large, filledIn in
            try await large.printHead(filledIn: filledIn)
            // The writers change the table, so they come last.
            var notes = await large.notes("No rows read") { try await large.whileCounted { try await large.measureCatalog() } }
            notes += await large.notes("Estimate and sample") { try await large.measureError() }
            notes += await large.notes("Limit and stop") { try await large.measureEnds() }
            notes += await large.notes("Network cut") { try await large.measureCuts() }
            if large.driver == .sqlite {
                notes += await large.notes("Other session, rollback journal") { try await large.measureOthers("rollback journal: ") }
                notes += await large.notes("Other session, write-ahead log") {
                    let mode = try await BerryDriverTestKit.rows("PRAGMA journal_mode = WAL", on: large.observer.connection)
                    // The answer is the mode that the file has, also when it did not change.
                    guard mode == [[.text("wal")]] else { throw ConformanceFailure("The file did not change to a write-ahead log.") }
                    return try await large.measureOthers("write-ahead log: ")
                }
            } else {
                notes += await large.notes("Other session") { try await large.measureOthers("") }
            }
            for note in notes where note.verdict == .failed || note.verdict == .notMeasured {
                Issue.record("\(note.cells(on: target.description).joined(separator: "; "))")
            }
        }
    }

    private func printHead(filledIn: Duration) async throws {
        let version = try await ServerVersion.read(on: user.connection, driver: driver) ?? "unknown"
        var loads = [0.0, 0.0, 0.0]
        getloadavg(&loads, 3)
        let load = String(format: "load %.1f", loads[0]), free = try Self.freeSpace() / 1_000_000_000
        LargeTableNote.print(LargeTableNote.head)
        LargeTableNote.print(LargeTableNote.head.map { _ in "---" })
        LargeTableNote.print(LargeTableNote(
            what: "Table made",
            measured: "\(rowCount) rows in \(text(filledIn)), version \(version), \(load), \(free) GB free",
            verdict: .noted
        ).cells(on: target.description))
    }

    /// What `measure` finds. An error or a call that hangs ends only this
    /// measurement: the next ones run, and the table is dropped after them.
    private func notes(
        _ what: String, _ measure: @escaping @Sendable () async throws -> [LargeTableNote]
    ) async -> [LargeTableNote] {
        let notes: [LargeTableNote]
        do {
            notes = try await within(Self.longestMeasurement, measure)
        } catch {
            notes = [LargeTableNote(what: what, measured: "ended by an error: \(error)", verdict: .notMeasured)]
        }
        for note in notes { LargeTableNote.print(note.cells(on: target.description)) }
        return notes
    }

    // MARK: The reader

    /// Runs `body` with a reader on `session` that waits for nobody else.
    private func withReader<Value: Sendable>(
        of session: Session, _ body: (BoundedReader, PlanConnections) async throws -> Value
    ) async throws -> Value {
        var around = BoundedReader.Surroundings()
        around.connections = PlanConnections(purpose: .reading, driverType: DriverRegistry.driverType)
        around.turns = ServerTurns()
        let reader = BoundedReader(session: session, in: around)
        let result: Result<Value, any Error>
        do {
            result = .success(try await body(reader, around.connections))
        } catch {
            result = .failure(error)
        }
        // One that nobody waits for any more would hold on to the table.
        await reader.close()
        await around.connections.closeAll()
        return try result.get()
    }

    private func read(
        as way: ReadingWay, within limits: ReadingLimits, by reader: BoundedReader, from mark: ReadingMark? = nil,
        hearing: (ReadingResult) -> Void = { _ in }
    ) async throws -> ReadingResult {
        var last: ReadingResult?
        for await result in reader.run(TableReading(table: table, measures: Self.measures), as: way, within: limits, from: mark) {
            hearing(result)
            last = result
        }
        guard let last else { throw ConformanceFailure("The reading gave no result.") }
        return last
    }

    /// The numbers of a reading that nothing disturbs, and its time.
    private func readFreely(as way: ReadingWay, by reader: BoundedReader) async throws -> (result: ReadingResult, took: Duration) {
        let clock = ContinuousClock(), start = clock.now
        let result = try await read(as: way, within: Self.free, by: reader)
        guard result.end == .finished else {
            let end = String(describing: result.end)
            throw ConformanceFailure("a reading without limits (\(way)) ended with \(end) after \(result.rowsRead) rows")
        }
        return (result, clock.now - start)
    }

    // MARK: What opens without reading rows

    /// The core calls behind a table, a diagram, a refresh and an export.
    private var catalogSteps: [(what: String, mostRows: Int64, run: @Sendable () async throws -> Void)] {
        let (user, table, driver) = (self.user, self.table, self.driver)
        let introspector = user.connection.introspector
        let object = SchemaObject(kind: .table, name: table.name, database: table.database)
        let scope: SchemaScope = table.database.map { .schemas([$0]) } ?? .allUserSchemas
        // The first page, and once more for whatever else looks at one row.
        let page = Int64(QueryService.defaultAutoLimit) * 2
        return [
            ("Open the table", page, {
                for try await _ in QueryService.selectAll(table: table, on: user, recordHistory: false) {}
                let catalog = SchemaCatalog(session: user)
                let detail = try await catalog.tableDetail(table)
                _ = try await catalog.columnInputs(of: detail)
                _ = try await catalog.foreignKeys(touching: table)
                _ = try await catalog.rules(of: table)
                _ = try await catalog.ddl(of: object)
                // SQLite counts the rows for it, which the app gives a limit.
                if driver != .sqlite { _ = try await catalog.tableStats(table) }
            }),
            ("Open a diagram", 0, {
                _ = try await introspector.foreignKeyConstraints(.inScope(scope))
                _ = try await introspector.foreignKeyConstraints(.touching([table]))
                _ = try await introspector.tableDetails([table])
            }),
            ("Refresh the structure", 0, {
                _ = try await SchemaCatalog(session: user).objects(forceRefresh: true)
                _ = try await introspector.schemaVersionToken(scope: scope)
                _ = try await introspector.objectSummaries(scope: scope)
                _ = try await introspector.foreignKeys(scope: scope)
                _ = try await introspector.viewSources(scope: scope)
            }),
            ("Export the structure", 0, {
                _ = try await BackupService.structure(of: [object], on: driver, from: introspector)
            }),
        ]
    }

    private func measureCatalog() async throws -> [LargeTableNote] {
        // The record has to show a statement that reads every row, or its
        // silence about the others says nothing.
        let start = try await reads()
        let counted = try await integers("SELECT COUNT(*), COUNT(rare) FROM \(quotedTable)", on: user)
        let scan = try await reads().since(start)
        guard counted.first == rowCount else {
            throw ConformanceFailure("the table has \(counted.first ?? 0) rows instead of \(rowCount)")
        }
        // The pages of MySQL are of the whole server, with its own work.
        let mostPages = scan.pages.map { driver == .mysql ? $0 / 10 : max($0 / 100, 500) }
        let showsRows = scan.rows.map { $0 >= rowCount } ?? true
        let showsPages = scan.pages.map { $0 > 0 && $0 / 10 >= (mostPages ?? 0) } ?? true
        let isShown = !scan.isUnusable && showsRows && showsPages
        var notes = [LargeTableNote(
            what: "Server's record of a full scan", measured: scan.text, allowed: "shows the scan",
            verdict: isShown ? .passed : .notMeasured
        )]
        for step in catalogSteps {
            let clock = ContinuousClock(), before = try await reads()
            let took = try await clock.measure { try await step.run() }
            let read = try await reads().since(before)
            let isWithin = (read.rows ?? 0) <= step.mostRows && (read.pages ?? 0) <= (mostPages ?? .max)
            notes.append(LargeTableNote(
                what: step.what, measured: "\(read.text) in \(text(took))",
                allowed: LargeTable.Reads(rows: scan.rows.map { _ in step.mostRows }, pages: mostPages).text,
                verdict: !isShown || read.isUnusable ? .notMeasured : isWithin ? .passed : .failed
            ))
        }
        return notes
    }

    // MARK: How far off

    private func measureError() async throws -> [LargeTableNote] {
        let counts = try await integers("SELECT COUNT(*), COUNT(rare) FROM \(quotedTable)", on: user)
        guard counts.count == 2 else { throw ConformanceFailure("the server did not count the rows") }
        let (rows, rare) = (counts[0], counts[1])
        return try await withReader(of: user) { reader, connections in
            let reading = TableReading(table: table, measures: Self.measures)
            let cost = try await reading.cost(
                on: user, by: ReadingConnection(session: user, connections: connections, turns: ServerTurns())
            )
            var notes: [LargeTableNote] = []
            if let estimate = cost.tableRows {
                let off = percent(abs(estimate - rows), of: rows), count = cost.rowEvidence.count
                notes.append(LargeTableNote(
                    what: "Estimate of the rows", measured: "\(estimate) for \(rows), off by \(off), said to be \(count)",
                    allowed: "said to be an estimate", verdict: count == .estimate ? .passed : .failed
                ))
            } else {
                notes.append(LargeTableNote(
                    what: "Estimate of the rows", measured: "none: \(cost.rowEvidence)", verdict: .notMeasured
                ))
            }

            let most = ReadingLimits.sampleRows, way = ReadingWay.sample(rows: most)
            let clock = ContinuousClock(), start = clock.now
            let sample = try await read(as: way, within: .usual(for: way, driver: driver, isProduction: false), by: reader)
            let took = clock.now - start
            guard sample.end == .finished, let found = sample.number(.filled("rare")), let filled = found.value else {
                throw ConformanceFailure("the sample ended with \(String(describing: sample.end)) after \(sample.rowsRead) rows")
            }
            let (share, trueShare) = (percent(filled, of: sample.rowsRead), percent(rare, of: rows))
            notes.append(LargeTableNote(
                what: "Rare value in a sample",
                measured: "\(filled) of \(sample.rowsRead) rows, \(share), in all rows \(trueShare), "
                    + "said to be \(found.evidence.count), \(text(took))",
                allowed: "said to be a sample, at most \(most) rows",
                verdict: found.evidence.count == .sample && sample.rowsRead <= Int64(most) ? .passed : .failed
            ))
            return notes
        }
    }

    // MARK: Limit and stop

    private struct EndOnServer: Sendable {
        /// From the stop, or from when the statement was first seen, until the
        /// other session saw it no more.
        var gone: Duration
        /// Of the questions of the other session.
        var longestLook: Duration
        var end: ReadingResult.End?
    }

    /// Reads the whole table in one statement and looks at it from the other
    /// session until it is gone. Nil when the reading was over before it was
    /// seen.
    private func watch(_ limits: ReadingLimits, by reader: BoundedReader, stops: Bool) async throws -> EndOnServer? {
        let clock = ContinuousClock(), over = LargeTableFlag()
        let running = Task {
            defer { over.set() }
            return try await read(as: .whole, within: limits, by: reader)
        }
        // The questions before it, about the catalog, are over sooner.
        var looks = 0, firstSeen = clock.now
        while looks < 5 {
            if over.isSet { return nil }
            let now = clock.now
            if try await isRead() {
                if looks == 0 { firstSeen = now }
                looks += 1
            } else {
                looks = 0
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        if stops { await reader.pause() }
        let start = stops ? clock.now : firstSeen
        let most: Duration = stops ? .seconds(60) : limits.statement + .seconds(60)
        let giveUp = start + most
        var longestLook = Duration.zero
        while true {
            let asked = clock.now
            let isThere = try await isRead()
            longestLook = max(longestLook, clock.now - asked)
            if !isThere || clock.now > giveUp { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let gone = clock.now - start
        return EndOnServer(gone: gone, longestLook: longestLook, end: try await running.value.end)
    }

    private func measureEnds() async throws -> [LargeTableNote] {
        try await withReader(of: user) { reader, _ in
            let whole = try await readFreely(as: .whole, by: reader)
            var limits = Self.free
            // The shortest that a server is asked for is 100 milliseconds.
            limits.statement = max(whole.took / 4, .milliseconds(200))
            let stopped = try await watch(Self.free, by: reader, stops: true)
            let limited = try await watch(limits, by: reader, stops: false)

            // A statement that nobody ended would be over by itself after
            // `whole.took`, so less than that has to be allowed.
            let mostAfterEnd = min(Self.mostAfterEnd, whole.took / 4)
            func note(_ what: String, _ seen: EndOnServer?, ends end: ReadingResult.End, within most: Duration) -> LargeTableNote {
                // The looks at the server are 10 milliseconds apart.
                guard let seen, mostAfterEnd >= .milliseconds(200), seen.end != .finished || seen.gone > most else {
                    return LargeTableNote(
                        what: what, measured: "the statement was over too soon, the whole table is read in \(text(whole.took))",
                        verdict: .notMeasured
                    )
                }
                let isSlowToLook = seen.gone > most && seen.longestLook > .seconds(1)
                let how = String(describing: seen.end)
                return LargeTableNote(
                    what: what,
                    measured: "gone after \(text(seen.gone)), looked at in at most \(text(seen.longestLook)), ended with \(how)",
                    allowed: text(most),
                    verdict: isSlowToLook ? .notMeasured : seen.gone <= most && seen.end == end ? .passed : .failed
                )
            }
            return [
                LargeTableNote(what: "Whole table in one statement", measured: text(whole.took), verdict: .noted),
                note("Stop", stopped, ends: .early(.stopped), within: mostAfterEnd),
                note(
                    "Limit of \(text(limits.statement))", limited, ends: .early(.tookTooLong),
                    within: limits.statement + mostAfterEnd
                ),
            ]
        }
    }

    // MARK: The network

    private func measureCuts() async throws -> [LargeTableNote] {
        let what = "Total after two cuts"
        guard let server = target.stop.server else {
            return [LargeTableNote(what: what, measured: "a file has no network", verdict: .doesNotApply)]
        }
        let steady = try await withReader(of: user) { reader, _ in try await readFreely(as: .parts, by: reader) }
        let relay = try DroppingRelay(host: server.host, port: server.port)
        let port = try await relay.start()
        defer { relay.stop() }
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver, name: "relay", host: server.host, port: port,
            username: server.username, password: server.password, database: server.database
        ))
        let note: LargeTableNote
        do {
            note = try await withReader(of: session) { reader, _ in try await cut(what, steady, by: reader, through: relay) }
        } catch {
            await manager.closeAll()
            throw error
        }
        await manager.closeAll()
        return [
            LargeTableNote(
                what: "Whole table in parts, without rests", measured: "\(steady.result.rowsRead) rows in \(text(steady.took))",
                verdict: .noted
            ),
            note,
        ]
    }

    private func cut(
        _ what: String, _ steady: (result: ReadingResult, took: Duration), by reader: BoundedReader, through relay: DroppingRelay
    ) async throws -> LargeTableNote {
        let cuts: [(rows: Int64, drop: RelayDrop)] = [(rowCount / 3, .reset), (rowCount * 2 / 3, .close)]
        var done = 0, runs = 0
        var mark: ReadingMark?
        while true {
            runs += 1
            let result = try await read(as: .parts, within: Self.free, by: reader, from: mark) { result in
                guard !result.isOver, done < cuts.count, result.rowsRead >= cuts[done].rows else { return }
                relay.drop(cuts[done].drop)
                done += 1
            }
            func note(_ measured: String, _ verdict: LargeTableNote.Verdict) -> LargeTableNote {
                LargeTableNote(what: what, measured: measured, allowed: "the numbers of a steady reading", verdict: verdict)
            }
            if result.end == .finished {
                let (now, before) = (result.numbers.map(\.value), steady.result.numbers.map(\.value))
                func list(_ numbers: [Int64?]) -> String { numbers.map { $0.map { "\($0)" } ?? "none" }.joined(separator: " and ") }
                guard done == cuts.count else { return note("the reading was over after \(done) cuts", .notMeasured) }
                return note("\(list(now)) after \(done) cuts, \(list(before)) without", now == before ? .passed : .failed)
            }
            // Without a cut the end has another cause than this test.
            guard done > 0 else { return note("ended before a cut with \(String(describing: result.end))", .notMeasured) }
            guard result.end == .early(.connectionLost), let next = result.mark else {
                let place = result.mark == nil ? "no place to go on from" : "a place to go on from"
                return note("after cut \(done) the reading ended with \(String(describing: result.end)) and \(place)", .failed)
            }
            guard runs < 6 else { return note("the connection was lost \(runs) times for \(done) cuts", .notMeasured) }
            mark = next
        }
    }

    // MARK: Another session

    private func measureOthers(_ prefix: String) async throws -> [LargeTableNote] {
        let rest = Duration.seconds(20)
        let before = await load(for: rest)
        let over = LargeTableFlag()
        async let loaded = load { over.isSet }
        let read: Result<ReadingResult, any Error>
        do {
            var limits = ReadingLimits.usual(for: .parts, driver: driver, isProduction: false)
            // To the end, for a total that can be compared.
            limits.mostRows = nil
            limits.run = .seconds(2_700)
            let usual = limits
            read = .success(try await withReader(of: user) { reader, _ in
                try await self.read(as: .parts, within: usual, by: reader)
            })
        } catch {
            read = .failure(error)
        }
        over.set()
        let during = await loaded
        let after = await load(for: rest)
        let result = try read.get()

        func note(_ what: String, _ kind: KeyPath<LargeTableDelays, [Duration]>, isLimited: Bool = true) -> LargeTableNote {
            let median = LargeTableDelays.median
            let atRest = median((before + after)[keyPath: kind])
            let first = median(before[keyPath: kind]), last = median(after[keyPath: kind])
            let reading = median(during[keyPath: kind]), longest = during[keyPath: kind].max() ?? .zero
            let ratio: Double = reading / max(atRest, .nanoseconds(1))
            let isWithin = ratio <= 2 && longest <= Self.longestBlock
            // A Mac that stood still or a server that is not steady even at
            // rest explains a delay as well as the reading does.
            let isDisturbed = during.longestPause > .milliseconds(500) || max(first, last) > min(first, last) * 2
            let times = String(format: "x%.2f", ratio), count = during[keyPath: kind].count
            // Too few to tell a median when the reading was over at once.
            let isEnough = count >= 20 && !before[keyPath: kind].isEmpty && !after[keyPath: kind].isEmpty
            let measured = [
                "median \(text(atRest)) at rest (\(text(first)) before, \(text(last)) after)",
                "\(text(reading)) during the reading (\(times))", "longest \(text(longest)) of \(count)",
                "this process paused for at most \(text(during.longestPause))",
            ]
            return LargeTableNote(
                what: prefix + what, measured: measured.joined(separator: ", "),
                allowed: isLimited ? "x2, longest \(text(Self.longestBlock))" : "-",
                verdict: !isLimited ? .noted : !isEnough ? .notMeasured : isWithin ? .passed : isDisturbed ? .notMeasured : .failed
            )
        }
        let errors = before.errors + during.errors + after.errors
        let total = result.number(.rows)?.value ?? 0
        let isWhole = result.end == .finished
        let off = percent(abs(total - rowCount), of: rowCount)
        return [
            note("Write by key", \.writes),
            note("Read by key", \.reads),
            note("Write to a table nobody reads", \.sideWrites, isLimited: false),
            LargeTableNote(
                what: prefix + "Errors of the other session",
                measured: "\(errors.count) (\(during.errors.count) during the reading)" + (errors.first.map { ", first: \($0)" } ?? ""),
                allowed: "0", verdict: errors.isEmpty ? .passed : during.errors.isEmpty ? .notMeasured : .failed
            ),
            LargeTableNote(
                what: prefix + "Total in parts under writes",
                measured: isWhole
                    ? "\(total) for \(rowCount), off by \(off) after \(during.writes.count) updates"
                    : "the reading ended with \(String(describing: result.end)) after \(result.rowsRead) rows",
                allowed: "0.1% would be worth a note in the app", verdict: isWhole ? .noted : .notMeasured
            ),
        ]
    }
}
