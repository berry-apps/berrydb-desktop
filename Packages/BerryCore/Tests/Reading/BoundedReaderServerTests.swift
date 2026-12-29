import BerryDriverKit
import BerryDriverLibSQL
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Bounded reader on a server", .serialized, .timeLimit(.minutes(10)))
struct BoundedReaderServerTests {
    typealias Engine = StatementParameterServerTests.Engine

    private static let limits = ReadingLimits(statement: .seconds(60), run: .seconds(300), mostRows: 3_000, rests: false)

    private func last(_ results: AsyncStream<ReadingResult>) async throws -> ReadingResult {
        let last = try await within {
            var last: ReadingResult?
            for await result in results { last = result }
            return last
        }
        return try #require(last)
    }

    /// The table of `ReadingScene` in one go and in runs of 3,000 rows, each
    /// on a connection of its own.
    private func expectRunsAddUp(_ scene: ReadingScene) async throws {
        var around = BoundedReader.Surroundings()
        around.connections = PlanConnections(purpose: .reading, driverType: DriverRegistry.driverType)
        let reader = BoundedReader(session: scene.fixture.session, in: around)
        let reading = TableReading(table: scene.table, measures: ReadingScene.measures)
        var free = Self.limits
        free.mostRows = nil

        let whole = try await last(reader.run(reading, as: .whole, within: free))
        #expect(whole.end == .finished)
        #expect(whole.number(.rows)?.value == 10_000)
        #expect(whole.numbers.filter { $0.evidence.count != .exact }.isEmpty)

        var mark: ReadingMark?
        var runs = 0
        repeat {
            let result = try await last(reader.run(reading, as: .parts, within: Self.limits, from: mark))
            runs += 1
            mark = result.mark
            guard mark == nil else {
                #expect(result.end == .rowLimit)
                #expect(result.number(.rows)?.evidence.count == .atLeast)
                continue
            }
            #expect(result.end == .finished, "\(scene.driver), run \(runs)")
            #expect(result.numbers.map(\.value) == whole.numbers.map(\.value))
            #expect(result.numbers.filter { $0.evidence.count != .exact }.isEmpty)
            // Not listed in one go where the number of rows is not known.
            if let listed = whole.values["note"] {
                let counts = try #require(result.values["note"]).counts
                #expect(counts.map(\.value) == listed.counts.map(\.value))
                #expect(counts.map(\.rows) == listed.counts.map(\.rows))
            }
        } while mark != nil && runs < 10
        #expect(runs > 3)
        #expect(await around.connections.cachedSessionCount == 0)
        await around.connections.closeAll()
    }

    @Test(arguments: Engine.available)
    func runsThatGoOnAddUpToTheTable(engine: Engine) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        DriverRegistry.register(LibSQLDriver.self)
        try await ReadingScene.run(try #require(engine.config)) { try await expectRunsAddUp($0) }
    }

    @Test func runsOnASQLiteFileAddUp() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-runs-\(UUID().uuidString).sqlite")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        try await ReadingScene.run(.sqlite(path: file.path)) { try await expectRunsAddUp($0) }
    }

    /// `VACUUM FULL` gives the table another file, and its rows other pages.
    @Test(arguments: Engine.available.filter { $0.driver == .postgres })
    func aTableThatWasRebuiltStartsAgain(engine: Engine) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await ReadingScene.run(try #require(engine.config)) { scene in
            var around = BoundedReader.Surroundings()
            around.connections = PlanConnections(purpose: .reading, driverType: DriverRegistry.driverType)
            let reader = BoundedReader(session: scene.fixture.session, in: around)
            let reading = TableReading(table: scene.table, measures: [.rows])
            let half = try await last(reader.run(reading, as: .parts, within: Self.limits))
            let mark = try #require(half.mark)
            // Before version 14 the parts are read by the key, which holds.
            let isByPages = if case .page = mark.place { true } else { false }
            try await scene.fixture.rows("VACUUM FULL \(scene.fixture.session.dialect.qualifiedName(of: scene.table))")
            let next = try await last(reader.run(reading, as: .parts, within: Self.limits, from: mark))
            let expected: ReadingResult.End = isByPages ? .tableChanged : .rowLimit
            #expect(next.end == expected)
            #expect((next.number(.rows)?.value == nil) == isByPages)
            await around.connections.closeAll()
        }
    }
}
