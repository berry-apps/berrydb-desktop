import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// A test server and the driver that talks to it.
struct ExportTestServer: Sendable, CustomStringConvertible {
    let driver: DriverID
    let server: TestServer
    var description: String { server.label }

    static let all: [ExportTestServer] =
        TestServer.postgresFamily.map { ExportTestServer(driver: .postgres, server: $0) }
        + TestServer.mysqlFamily.map { ExportTestServer(driver: .mysql, server: $0) }
        + TestServer.sqlServerFamily.map { ExportTestServer(driver: .sqlserver, server: $0) }
}

/// The statement a whole-table export sends, a table read with a filter and
/// a sort but no row limit, streamed to a file from a real server of each
/// engine.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Whole table export from a server", .serialized, .enabled(if: !ExportTestServer.all.isEmpty))
struct WholeTableExportServerTests {
    @Test(arguments: ExportTestServer.all)
    func everyMatchingRowReachesTheFile(server: ExportTestServer) async throws {
        try await withTable(on: server) { session, table, file in
            let sql = session.dialect.select(
                from: table, whereClause: "v = 1", orderBy: (column: "id", ascending: false), limit: nil
            )

            let count = try await ExportEngine.export(
                stream: QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false),
                to: file, format: .csv()
            )

            #expect(count == 2500)
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            #expect(lines.count == 2501)
            #expect(lines.prefix(2) == ["id,v", "4999,1"])
            #expect(lines.last == "1,1")
        }
    }

    /// Cancelling ends the statement on the server. The connection is the
    /// one the user's own queries run on, so it has to answer afterwards.
    @Test(arguments: ExportTestServer.all)
    func connectionAnswersAfterACancelledExport(server: ExportTestServer) async throws {
        try await withTable(on: server) { session, table, file in
            // 25 million rows, so the export cannot end before the cancel.
            let name = session.dialect.qualifiedName(of: table)
            let stream = QueryService.execute(
                "SELECT a.id, b.v FROM \(name) a CROSS JOIN \(name) b", on: session, autoLimit: nil, recordHistory: false
            )
            let (batches, written) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let export = Task {
                try await ExportEngine.export(
                    stream: stream, to: file, format: .csv(), onProgress: { written.yield($0) }
                )
            }
            for await rowCount in batches where rowCount > 0 { break }
            export.cancel()

            await #expect(throws: CancellationError.self) { try await export.value }
            #expect(!FileManager.default.fileExists(atPath: file.path))
            let answers = try await Self.answers(session)
            #expect(answers, "\(server)")
        }
    }

    /// The cancel request travels on its own and can still reach the first
    /// statement sent after it, so one refused statement is not a failure.
    private static func answers(_ session: Session) async throws -> Bool {
        for _ in 0..<5 {
            let answer = try? await rows("SELECT 1", on: session)
            if answer?.first?.first?.displayString == "1" { return true }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }

    // MARK: Fixture

    /// A table of 5,000 rows, `id` from 1 and `v` = 1 for the odd ones.
    private func withTable(
        on server: ExportTestServer, _ body: (Session, TableRef, URL) async throws -> Void
    ) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        let manager = ConnectionManager()
        let coordinates = server.server
        let session = try await manager.open(ConnectionConfig(
            driver: server.driver, name: coordinates.label, host: coordinates.host, port: coordinates.port,
            username: coordinates.username, password: coordinates.password, database: coordinates.database
        ))
        let table = TableRef(name: "berry_export_\(String(UUID().uuidString.prefix(8)).lowercased())")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(table.name).csv")
        defer { try? FileManager.default.removeItem(at: file) }
        var failure: (any Error)?
        do {
            _ = try await Self.rows("CREATE TABLE \(table.name) (id INT PRIMARY KEY, v INT)", on: session)
            // A cross join of digits, because the engines share no way to
            // generate a series.
            let digits = "(" + (0...9).map { "SELECT \($0) AS n" }.joined(separator: " UNION ALL ") + ")"
            let index = "a.n + 10 * b.n + 100 * c.n + 1000 * d.n"
            _ = try await Self.rows(
                """
                INSERT INTO \(table.name) (id, v)
                SELECT \(index) + 1, (\(index) + 1) % 2
                FROM \(digits) a CROSS JOIN \(digits) b CROSS JOIN \(digits) c CROSS JOIN \(digits) d
                WHERE \(index) < 5000
                """,
                on: session
            )
            try await body(session, table, file)
        } catch {
            failure = error
        }
        _ = try? await Self.rows("DROP TABLE IF EXISTS \(table.name)", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    private static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
