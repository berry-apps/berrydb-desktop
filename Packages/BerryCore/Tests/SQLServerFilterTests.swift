import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The grid filter's `contains` and `startsWith` on the real servers of
/// `TestServer.sqlServerFamily`, checking that the bracket-escaped patterns the
/// SQL Server dialect writes match the typed text and nothing else. Each
/// value with a wildcard has a decoy row that the pattern would also match
/// if the wildcard stayed live: `505` for `0%`, `axb` for `a_b`, and every
/// row holding an `a` for `[a]`, and `%` for `%` followed by U+0301.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server grid filter", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerFilterTests {
    static let values = [
        "50%", "505", "a_b", "axb", "[a]", "a", "x]y", "^z", "!q",
        "%", "%\u{0301}", "x%\u{0301}y", "[\u{0301}",
    ]

    /// The values every engine is checked with, `=` and `<>` included.
    @Test(arguments: TestServer.sqlServerFamily)
    func filtersMatchTheTypedText(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await GridFilterCheck.withTable(
            GridFilterCheck.config(.sqlserver, server), type: "NVARCHAR(50)"
        ) { session, table in
            try await GridFilterCheck.expectTypedText(column: "v", of: table, on: session, context: server.label)
        }
    }

    /// What a table tab sends when it opens, reloads, filters and sorts. The
    /// server refuses `OFFSET ... FETCH` without an ORDER BY.
    @Test(arguments: TestServer.sqlServerFamily)
    func theGridReadsWithAndWithoutASort(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await GridFilterCheck.withTable(
            GridFilterCheck.config(.sqlserver, server), type: "NVARCHAR(50)"
        ) { session, table in
            func count(_ filter: String?, sortedBy column: String? = nil, limit: Int = 1000) async throws -> Int {
                var count = 0
                for try await event in QueryService.selectAll(
                    table: table, on: session, whereClause: filter,
                    orderBy: column.map { ($0, true) }, limit: limit
                ) {
                    if case .rows(let rows) = event { count += rows.count }
                }
                return count
            }
            let all = try await count(nil)
            #expect(all > 1)
            #expect(try await count(nil, limit: 1) == 1)
            #expect(try await count("1 = 1") == all)
            #expect(try await count("1 = 0") == 0)
            #expect(try await count(nil, sortedBy: "v") == all)
            #expect(try await count("1 = 1 ORDER BY v") == all)
        }
    }

    /// The server has no time zone of a session: a `datetimeoffset` brings
    /// its own. The date order of the session is not that of the texts.
    @Test(arguments: TestServer.sqlServerFamily)
    func timesAreShownCopiedAndFilteredAsTheyAre(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(GridFilterCheck.config(.sqlserver, server))
        let table = TableRef(name: "berry_times_\(String(UUID().uuidString.prefix(8)).lowercased())")
        let types = ["at": "datetimeoffset", "wall": "datetime2", "old": "datetime"]
        let shown = ["at": "2024-03-04T00:30:00.1234567+07:00", "wall": "2024-03-04T10:00:00.1234567", "old": "2024-03-04T10:00:00.123"]
        var failure: (any Error)?
        do {
            try await GridFilterCheck.run("SET DATEFORMAT dmy", on: session)
            try await GridFilterCheck.run(
                "CREATE TABLE \(table.name) (id int PRIMARY KEY, at datetimeoffset(7), wall datetime2(7), old datetime)", on: session
            )
            try await GridFilterCheck.run(
                "INSERT INTO \(table.name) VALUES (1, '\(shown["at"]!)', '\(shown["wall"]!)', '\(shown["old"]!)')", on: session
            )
            let names = ["at", "wall", "old"]
            let read = try await SQLServerAppTransaction.rows("SELECT at, wall, old FROM \(table.name)", on: session)
            let row = try #require(read.first)
            #expect(row.map(\.displayString) == names.map { shown[$0] })

            var copy = ChangeSet(table: table, pkColumns: ["id"], catalogTypes: types)
            copy.stageInsert(values: ["id": .int(2), "at": row[0], "wall": row[1], "old": row[2]])
            try await copy.apply(on: session)
            for name in names {
                let input = ColumnInput(catalogType: types[name]!, driver: .sqlserver, isNullable: true)
                let filter = FilterBuilder.whereClause(
                    [FilterBuilder.Condition(column: name, value: shown[name]!)], dialect: session.dialect, inputs: [name: input]
                )
                let found = try await SQLServerAppTransaction.rows(
                    "SELECT id FROM \(table.name) WHERE \(filter) ORDER BY id", on: session
                )
                #expect(found == [[.int(1)], [.int(2)]], "\(server.label): \(filter)")
            }
            // The same moment with the offset of another zone.
            let input = ColumnInput(catalogType: "datetimeoffset", driver: .sqlserver, isNullable: true)
            let inUTC = FilterBuilder.whereClause(
                [FilterBuilder.Condition(column: "at", value: "2024-03-03 17:30:00.1234567")],
                dialect: session.dialect, inputs: ["at": input]
            )
            let same = try await SQLServerAppTransaction.rows("SELECT id FROM \(table.name) WHERE \(inUTC)", on: session)
            #expect(same.count == 2, "\(server.label): \(inUTC)")
        } catch {
            failure = error
        }
        try? await GridFilterCheck.run("DROP TABLE IF EXISTS \(table.name)", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func likeFiltersMatchTheTypedText(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(
            ConnectionConfig(
                driver: .sqlserver, name: "grid-filter", host: server.host, port: server.port,
                username: server.username, password: server.password, database: server.database
            ))
        let table = "berry_filter_\(String(UUID().uuidString.prefix(8)).lowercased())"
        var failure: (any Error)?
        do {
            _ = try await SQLServerAppTransaction.rows("CREATE TABLE \(table) (v NVARCHAR(50))", on: session)
            let rows = Self.values.map { "(\(session.dialect.stringLiteral($0)))" }.joined(separator: ", ")
            _ = try await SQLServerAppTransaction.rows("INSERT INTO \(table) (v) VALUES \(rows)", on: session)

            try await Self.expect(.contains, "0%", matches: ["50%"], in: table, on: session)
            try await Self.expect(.contains, "a_b", matches: ["a_b"], in: table, on: session)
            try await Self.expect(.contains, "[a]", matches: ["[a]"], in: table, on: session)
            try await Self.expect(.contains, "]", matches: ["[a]", "x]y"], in: table, on: session)
            try await Self.expect(.startsWith, "^", matches: ["^z"], in: table, on: session)
            try await Self.expect(.contains, "!", matches: ["!q"], in: table, on: session)
            try await Self.expect(.startsWith, "%\u{0301}", matches: ["%\u{0301}"], in: table, on: session)
            try await Self.expect(.contains, "%\u{0301}", matches: ["%\u{0301}", "x%\u{0301}y"], in: table, on: session)
            try await Self.expect(.startsWith, "[\u{0301}", matches: ["[\u{0301}"], in: table, on: session)
        } catch {
            failure = error
        }
        _ = try? await SQLServerAppTransaction.rows("DROP TABLE IF EXISTS \(table)", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    /// Runs the filter the builder renders for `value` and expects exactly
    /// the rows `expected`, compared as UTF-8 bytes so a combining mark
    /// cannot compare equal to a precomposed letter.
    static func expect(
        _ op: FilterBuilder.Operator, _ value: String, matches expected: [String],
        in table: String, on session: Session
    ) async throws {
        let condition = FilterBuilder.Condition(column: "v", op: op, value: value)
        let filter = try #require(FilterBuilder.render(condition, dialect: session.dialect))
        let rows = try await SQLServerAppTransaction.rows("SELECT v FROM \(table) WHERE \(filter)", on: session)
        let found = rows.compactMap { row -> [UInt8]? in
            guard case .text(let text)? = row.first else { return nil }
            return Array(text.utf8)
        }
        #expect(
            found.sorted { $0.lexicographicallyPrecedes($1) }
                == expected.map { Array($0.utf8) }.sorted { $0.lexicographicallyPrecedes($1) },
            "\(filter)"
        )
        #expect(found.count == rows.count, "\(filter) returned a value that is not text: \(rows)")
    }
}
