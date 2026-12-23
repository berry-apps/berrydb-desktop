import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The statement a whole-table export sends, a table read with a filter and
/// a sort but no row limit, streamed to a file from real PostgreSQL, MySQL
/// and MariaDB servers.
@Suite("Whole table export", .serialized, .enabled(if: !WholeTableExport.servers.isEmpty))
struct WholeTableExportServerTests {
    @Test(arguments: WholeTableExport.servers)
    func everyMatchingRowReachesTheFile(server: WholeTableExport.Server) async throws {
        try await WholeTableExport.expectEveryMatchingRow(from: server)
    }

    @Test(arguments: WholeTableExport.servers)
    func connectionAnswersAfterACancelledExport(server: WholeTableExport.Server) async throws {
        try await WholeTableExport.expectAnswerAfterCancel(from: server)
    }

    @Test(arguments: WholeTableExport.servers)
    func binaryValuesAreWrittenWhole(server: WholeTableExport.Server) async throws {
        try await WholeTableExport.expectWholeBinaryValues(from: server)
    }
}

/// The same on SQL Server. A suite of its own, because
/// `scripts/test-docker.sh` runs the suites named after SQL Server without
/// parallelism.
@Suite("SQL Server whole table export", .serialized, .enabled(if: !WholeTableExport.sqlServers.isEmpty))
struct SQLServerWholeTableExportTests {
    @Test(arguments: WholeTableExport.sqlServers)
    func everyMatchingRowReachesTheFile(server: WholeTableExport.Server) async throws {
        try await WholeTableExport.expectEveryMatchingRow(from: server)
    }

    @Test(arguments: WholeTableExport.sqlServers)
    func connectionAnswersAfterACancelledExport(server: WholeTableExport.Server) async throws {
        try await WholeTableExport.expectAnswerAfterCancel(from: server)
    }

    @Test(arguments: WholeTableExport.sqlServers)
    func binaryValuesAreWrittenWhole(server: WholeTableExport.Server) async throws {
        try await WholeTableExport.expectWholeBinaryValues(from: server)
    }
}

enum WholeTableExport {
    /// A test server and the driver that talks to it.
    struct Server: Sendable, CustomStringConvertible {
        let driver: DriverID
        let coordinates: TestServer
        var description: String { coordinates.label }
    }

    static let servers: [Server] =
        TestServer.postgresFamily.map { Server(driver: .postgres, coordinates: $0) }
        + TestServer.mysqlFamily.map { Server(driver: .mysql, coordinates: $0) }
    static let sqlServers = TestServer.sqlServerFamily.map { Server(driver: .sqlserver, coordinates: $0) }

    static func expectEveryMatchingRow(from server: Server) async throws {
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
    static func expectAnswerAfterCancel(from server: Server) async throws {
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
            let answers = try await answers(session)
            #expect(answers, "\(server)")
        }
    }

    /// Lengths around the 64 bytes a grid shows of a value, and one well past
    /// a network packet. Every byte value occurs in the long one.
    private static let binaryValues: [BerryValue] = {
        var values: [BerryValue] = [0, 3, 64, 65, 100_000].map { (count: Int) -> BerryValue in
            let bytes = (0..<count).map { UInt8(truncatingIfNeeded: $0) }
            return .bytes(Data(bytes))
        }
        values.append(.null)
        return values
    }()

    /// Exports the values, compares the file with them and imports it into a
    /// second table with the types the server's catalog names.
    static func expectWholeBinaryValues(from server: Server) async throws {
        try await withTable(on: server) { session, table, file in
            let type = switch server.driver {
            case .postgres: "BYTEA"
            case .mysql: "LONGBLOB"
            default: "VARBINARY(MAX)"
            }
            let stored = TableRef(name: table.name + "_b"), copy = TableRef(name: table.name + "_c")
            var failure: (any Error)?
            do {
                for name in [stored.name, copy.name] {
                    _ = try await rows("CREATE TABLE \(name) (id INT PRIMARY KEY, v \(type) NULL)", on: session)
                }
                for (id, value) in binaryValues.enumerated() {
                    _ = try await rows("INSERT INTO \(stored.name) VALUES (\(id), \(session.dialect.literal(value)))", on: session)
                }
                let sql = session.dialect.select(from: stored, whereClause: nil, orderBy: (column: "id", ascending: true), limit: nil)
                let stream = QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false)
                let count = try await ExportEngine.export(stream: stream, to: file, format: .csv())
                #expect(count == binaryValues.count)

                let records = CSVParser.parse(try String(contentsOf: file, encoding: .utf8)).dropFirst()
                #expect(records.map { $0.fields[1] } == binaryValues.map { value in
                    guard case .bytes(let data) = value else { return "" }
                    return "0x" + data.map { String(format: "%02x", $0) }.joined()
                })

                let columns = try await SchemaCatalog(session: session).tableDetail(copy).columns
                let result = try await CSVImporter.import(
                    records: Array(records), into: copy,
                    mapping: columns.enumerated().map {
                        CSVImporter.ColumnMapping(csvIndex: $0.offset, tableColumn: $0.element.name, catalogType: $0.element.declaredType)
                    },
                    on: session
                )
                #expect(result == CSVImporter.Result(insertedRows: binaryValues.count, failure: nil))
                #expect(try await rows("SELECT v FROM \(copy.name) ORDER BY id", on: session) == binaryValues.map { [$0] })
            } catch {
                failure = error
            }
            for name in [stored.name, copy.name] { _ = try? await rows("DROP TABLE IF EXISTS \(name)", on: session) }
            if let failure { throw failure }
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

    /// Runs `body` with a table of 5,000 rows, `id` from 1 and `v` = 1 for
    /// the odd ones, and a file that does not exist yet.
    private static func withTable(
        on server: Server, _ body: (Session, TableRef, URL) async throws -> Void
    ) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        let manager = ConnectionManager()
        let coordinates = server.coordinates
        let session = try await manager.open(ConnectionConfig(
            driver: server.driver, name: coordinates.label, host: coordinates.host, port: coordinates.port,
            username: coordinates.username, password: coordinates.password, database: coordinates.database
        ))
        let table = TableRef(name: "berry_export_\(String(UUID().uuidString.prefix(8)).lowercased())")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(table.name).csv")
        defer { try? FileManager.default.removeItem(at: file) }
        var failure: (any Error)?
        do {
            _ = try await rows("CREATE TABLE \(table.name) (id INT PRIMARY KEY, v INT)", on: session)
            // A cross join of digits, because the engines share no way to
            // generate a series.
            let digits = "(" + (0...9).map { "SELECT \($0) AS n" }.joined(separator: " UNION ALL ") + ")"
            let index = "a.n + 10 * b.n + 100 * c.n + 1000 * d.n"
            _ = try await rows(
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
        _ = try? await rows("DROP TABLE IF EXISTS \(table.name)", on: session)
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
