import BerryDriverKit
import BerryDriverTestKit
import CryptoKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// Values longer than a session returns by default. The server cuts `(max)`,
/// `text`, `ntext` and `image` values at `@@TEXTSIZE` bytes, 4096 for a
/// DB-Library login, and says nothing
/// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-textsize-transact-sql).
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server long values", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerLongValueTests {
    // MARK: - Whole values

    /// How a type stores a value, and how a client that reads it whole sees it.
    struct LongType: Sendable, CustomTestStringConvertible {
        let name: String
        /// The type the server can hash; `text`, `ntext` and `image` need a cast.
        let hashedAs: String
        let value: @Sendable (Int) -> BerryValue
        let stored: @Sendable (BerryValue) -> Data

        var testDescription: String { name }
    }

    /// Characters of one to four UTF-8 bytes and of one or two UTF-16 units.
    /// The pieces differ in length, so over the whole text every kind of
    /// character meets the edge of a network packet and of the 4096-byte
    /// buffer FreeTDS converts through (`tds_convert_stream` in FreeTDS 1.6.5
    /// `src/tds/stream.c`).
    static func unicodeText(units: Int) -> String {
        joined(until: units, measuredIn: { $0.utf16.count }) { String(repeating: "a", count: $0 % 7) + "Nguyễn Văn Ấn 👩‍👩‍👧 \($0) " }
    }

    /// Characters of code page 1252, one byte each on the server and one to
    /// three in UTF-8.
    static func codePageText(characters: Int) -> String {
        joined(until: characters, measuredIn: { $0.unicodeScalars.count }) { String(repeating: "a", count: $0 % 5) + "é€ÿ \($0) " }
    }

    /// Each piece is measured once: counting the whole text again for every
    /// piece takes minutes for a text of a megabyte.
    private static func joined(until length: Int, measuredIn count: (String) -> Int, piece: (Int) -> String) -> String {
        var text = ""
        var reached = 0
        var index = 0
        while reached < length {
            let next = piece(index)
            text += next
            reached += count(next)
            index += 1
        }
        return text
    }

    /// Every byte value, NUL included, in an order that does not repeat with
    /// a power of two.
    static func binary(count: Int) -> Data {
        var state: UInt32 = 1
        return Data((0..<count).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 16)
        })
    }

    static let types: [LongType] = [
        LongType(name: "NVARCHAR(MAX)", hashedAs: "NVARCHAR(MAX)", value: { .text(unicodeText(units: $0)) }, stored: utf16),
        LongType(name: "NTEXT", hashedAs: "NVARCHAR(MAX)", value: { .text(unicodeText(units: $0)) }, stored: utf16),
        LongType(
            name: "VARCHAR(MAX) COLLATE Latin1_General_100_CI_AS_SC_UTF8", hashedAs: "VARCHAR(MAX)",
            value: { .text(unicodeText(units: $0)) }, stored: { Data(($0.displayString ?? "").utf8) }
        ),
        LongType(name: "VARCHAR(MAX) COLLATE Latin1_General_CI_AS", hashedAs: "VARCHAR(MAX)", value: { .text(codePageText(characters: $0)) }, stored: codePage),
        LongType(name: "TEXT COLLATE Latin1_General_CI_AS", hashedAs: "VARCHAR(MAX)", value: { .text(codePageText(characters: $0)) }, stored: codePage),
        LongType(name: "VARBINARY(MAX)", hashedAs: "VARBINARY(MAX)", value: { .bytes(binary(count: $0)) }, stored: bytes),
        LongType(name: "IMAGE", hashedAs: "VARBINARY(MAX)", value: { .bytes(binary(count: $0)) }, stored: bytes),
    ]

    private static let utf16: @Sendable (BerryValue) -> Data = {
        ($0.displayString ?? "").data(using: .utf16LittleEndian) ?? Data()
    }
    private static let codePage: @Sendable (BerryValue) -> Data = {
        ($0.displayString ?? "").data(using: .windowsCP1252) ?? Data()
    }
    private static let bytes: @Sendable (BerryValue) -> Data = {
        if case .bytes(let data) = $0 { data } else { Data() }
    }

    /// The hash is the server's own, so a fault on the way in that the way
    /// out undoes does not pass.
    @Test(arguments: TestServer.sqlServerFamily, types)
    func aLongValueArrivesWhole(server: TestServer, type: LongType) async throws {
        try await Self.withConnection(to: server) { connection in
            _ = try await SQLServerRepro.run(connection, "CREATE TABLE #long (size INT, v \(type.name))")
            for size in [4_000, 70_000, 1_500_000] {
                let value = type.value(size)
                let literal = switch value {
                case .text(let text): "N'\(text)'"
                default: SQLServerDialect().literal(value)
                }
                _ = try await SQLServerRepro.run(connection, "INSERT INTO #long VALUES (\(size), \(literal))")
                let row = try #require(try await SQLServerRepro.run(connection, """
                    SELECT v, CAST(DATALENGTH(v) AS INT), HASHBYTES('SHA2_256', CAST(CAST(v AS \(type.hashedAs)) AS VARBINARY(MAX)))
                    FROM #long WHERE size = \(size)
                    """).rows.first)
                let stored = type.stored(value)
                #expect(row[1] == .int(Int64(stored.count)), "\(size)")
                #expect(row[2] == .bytes(Data(SHA256.hash(data: stored))), "\(size)")
                // Not compared inside `#expect`, which would print both.
                let isWhole = row[0] == value
                #expect(isWhole, "\(type.name) of \(stored.count) bytes came back as \(Self.size(of: row[0]))")
            }
        }
    }

    /// Microsoft's page on TEXTSIZE does not name `xml`.
    @Test(arguments: TestServer.sqlServerFamily)
    func aLongXMLValueArrivesWhole(server: TestServer) async throws {
        try await Self.withConnection(to: server) { connection in
            for size in [70_000, 1_500_000] {
                let xml = "<a>\(Self.unicodeText(units: size))</a>"
                let row = try #require(try await SQLServerRepro.run(connection, "SELECT CAST(N'\(xml)' AS XML)").rows.first)
                let isWhole = row[0] == .text(xml)
                #expect(isWhole, "\(xml.utf8.count) bytes came back as \(Self.size(of: row[0]))")
            }
        }
    }

    // MARK: - The session's size

    /// A size a statement sets holds for that batch alone, so what the app
    /// reads next, a table grid for one, is whole. `@@TEXTSIZE` is not asked:
    /// the values are what counts.
    @Test(arguments: TestServer.sqlServerFamily)
    func valuesStayWholeWhateverRanBefore(server: TestServer) async throws {
        try await Self.withConnection(to: server) { connection in
            let long = "SELECT REPLICATE(CAST(N'ệ' AS NVARCHAR(MAX)), 50000) AS v"
            let whole: [[BerryValue]] = [[.text(String(repeating: "ệ", count: 50_000))]]
            func expectWhole(after what: String) async throws {
                let isWhole = try await SQLServerRepro.run(connection, long).rows == whole
                #expect(isWhole, "after \(what)")
            }
            for batch in ["USE tempdb", "SET TEXTSIZE 10", "set\n\ttextsize 0", "SET ROWCOUNT 0; SET TEXTSIZE 20; SELECT 1 AS n"] {
                _ = try await SQLServerRepro.run(connection, batch)
                try await expectWhole(after: batch)
            }
            // The size is set before the statement that fails.
            _ = try? await SQLServerRepro.run(connection, "SET TEXTSIZE 10; SELECT 1 / 0")
            try await expectWhole(after: "a failed batch")

            _ = try await SQLServerRepro.run(connection, "SET TEXTSIZE 10")
            let read = try await connection.queryAll(long) == whole
            #expect(read, "read by the introspector")
        }
    }

    /// The server puts the size back when a procedure or a dynamic batch that
    /// set it ends, so only the text of a batch has to be looked at
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-statements-transact-sql).
    @Test(arguments: TestServer.sqlServerFamily)
    func aNestedSetEndsWithItsScope(server: TestServer) async throws {
        try await Self.withConnection(to: server) { connection in
            _ = try await SQLServerRepro.run(connection, "CREATE PROCEDURE #sets AS SET TEXTSIZE 10")
            let before = try await SQLServerRepro.run(connection, "SELECT @@TEXTSIZE").rows
            for call in ["EXEC #sets", "EXEC ('SET ' + 'TEXT' + 'SIZE 10')", "EXEC sp_executesql N'EXEC #sets'"] {
                _ = try await SQLServerRepro.run(connection, call)
                #expect(try await SQLServerRepro.run(connection, "SELECT @@TEXTSIZE").rows == before, "\(call)")
            }
        }
    }

    /// With NOEXEC on, the server runs no SET but the one that turns it off,
    /// so the size cannot be put back until then.
    @Test(arguments: TestServer.sqlServerFamily)
    func aSizeSetBeforeNoExecIsPutBackLater(server: TestServer) async throws {
        try await Self.withConnection(to: server) { connection in
            _ = try await SQLServerRepro.run(connection, "SET TEXTSIZE 10; SET NOEXEC ON")
            _ = try await SQLServerRepro.run(connection, "SELECT 1 AS n")
            _ = try await SQLServerRepro.run(connection, "SET NOEXEC OFF")
            let row = try await SQLServerRepro.run(connection, "SELECT REPLICATE(CAST('a' AS VARCHAR(MAX)), 50000)").rows.first
            #expect(row?.first?.displayString?.count == 50_000)
        }
    }

    /// Cut values would look whole to whoever saves, copies or exports them,
    /// so the batch that asks for them gets an error instead.
    @Test(arguments: TestServer.sqlServerFamily)
    func aBatchThatCutsItsOwnValuesIsRefused(server: TestServer) async throws {
        try await Self.withConnection(to: server) { connection in
            let long = "SELECT REPLICATE(CAST('a' AS VARCHAR(MAX)), 5000) AS v FROM (VALUES (1), (2), (3)) t(n)"
            for batch in ["SET TEXTSIZE 100 \(long)", "SET TEXTSIZE 0; \(long); SELECT 1 AS n", "SELECT 1 AS n; SET TEXTSIZE /* */ 100; \(long)"] {
                await #expect(throws: DriverError.self, "\(batch)") { try await SQLServerRepro.run(connection, batch) }
                #expect(try await SQLServerRepro.run(connection, "SELECT 42 AS answer").rows == [[.int(42)]])
            }
            #expect(try await SQLServerRepro.run(connection, "SET TEXTSIZE 100 SELECT 'short' AS v").rows == [[.text("short")]])
            for size in ["2147483647", "-1"] {
                let rows = try await SQLServerRepro.run(connection, "SET TEXTSIZE \(size); \(long)").rows
                #expect(rows.map { $0[0].displayString?.count } == [5000, 5000, 5000], "\(size)")
            }
            _ = try await SQLServerRepro.run(connection, "CREATE TABLE #kept (v VARCHAR(MAX))")
            let copied = "INSERT INTO #kept \(long)"
            _ = try await SQLServerRepro.run(connection, "SET TEXTSIZE 100 \(copied)")
            #expect(try await SQLServerRepro.run(connection, "SELECT CAST(MIN(DATALENGTH(v)) AS INT) FROM #kept").rows == [[.int(5000)]])
        }
    }

    /// A column can have the name of the option, between delimiters.
    @Test(arguments: TestServer.sqlServerFamily)
    func aColumnOfThatNameChangesNothing(server: TestServer) async throws {
        try await Self.withConnection(to: server) { connection in
            let rows = try await SQLServerRepro.run(
                connection, "SELECT [TextSize], v FROM (SELECT 12 AS [TextSize], REPLICATE(CAST('a' AS VARCHAR(MAX)), 5000) AS v) t"
            ).rows
            #expect(rows.first?.last?.displayString?.count == 5000)
        }
    }

    // MARK: - The largest value

    /// The size a session asks for is too large to reach in a test, so this
    /// one asks for less. What the server cut there is an error, neither a
    /// value nor NULL, and the connection goes on.
    @Test(arguments: TestServer.sqlServerFamily)
    func aValueTheServerCutIsAnError(server: TestServer) async throws {
        let size = SQLServerTextSize(bytes: 100_000)
        let connection = try await SQLServerConnection(config: Self.config(server), textSize: size)
        var failure: (any Error)?
        do {
            func long(_ character: String, _ type: String, _ count: Int) -> String {
                "SELECT REPLICATE(CAST(\(character) AS \(type)), \(count)) AS v FROM (VALUES (1), (2), (3)) t(n)"
            }
            let cut = [
                long("'a'", "VARCHAR(MAX)", 100_001), long("N'ệ'", "NVARCHAR(MAX)", 50_001), long("N'a'", "NVARCHAR(MAX)", 50_001),
                long("N'ệ' COLLATE Latin1_General_100_CI_AS_SC_UTF8", "VARCHAR(MAX)", 33_334),
                "SELECT CAST(REPLICATE(CAST('a' AS VARCHAR(MAX)), 100001) AS VARBINARY(MAX))",
                "SELECT CAST(REPLICATE(CAST('a' AS VARCHAR(MAX)), 100001) AS TEXT)",
                "SELECT CAST(REPLICATE(CAST(N'👩' AS NVARCHAR(MAX)), 25001) AS NTEXT)",
                "SELECT CAST(CAST(REPLICATE(CAST('a' AS VARCHAR(MAX)), 100001) AS VARBINARY(MAX)) AS IMAGE)",
            ]
            for sql in cut {
                await #expect(throws: DriverError.self, "\(sql)") { try await SQLServerRepro.run(connection, sql) }
                await #expect(throws: DriverError.self, "\(sql)") { try await connection.queryAll(sql) }
                #expect(try await SQLServerRepro.run(connection, "SELECT 42 AS answer").rows == [[.int(42)]])
            }
            let read = try await SQLServerRepro.run(connection, long("N'ệ'", "NVARCHAR(MAX)", 16_000)).rows
            #expect(read.map { $0[0].displayString?.count } == [16_000, 16_000, 16_000])
        } catch {
            failure = error
        }
        await connection.close()
        if let failure { throw failure }
    }

    /// A batch of rows ends early when its values are large.
    @Test(arguments: TestServer.sqlServerFamily)
    func largeRowsArriveInSmallerBatches(server: TestServer) async throws {
        try await Self.withConnection(to: server) { connection in
            var batches: [Int] = []
            for try await event in connection.execute("""
                SELECT CAST(REPLICATE(CAST('a' AS VARCHAR(MAX)), 3000000) AS VARBINARY(MAX)) FROM (VALUES (1), (2), (3), (4), (5), (6), (7)) t(n)
                """) {
                if case .rows(let rows) = event { batches.append(rows.count) }
            }
            #expect(batches == [6, 1])
        }
    }

    // MARK: - Helpers

    static func size(of value: BerryValue) -> String {
        switch value {
        case .text(let text): "\(text.utf8.count) bytes of text"
        case .bytes(let data): "\(data.count) bytes"
        default: "\(value)"
        }
    }

    /// Runs `body` on a connection of its own, closed before this returns.
    static func withConnection(
        to server: TestServer, _ body: (SQLServerConnection) async throws -> Void
    ) async throws {
        let connection = try await SQLServerConnection(config: config(server))
        var failure: (any Error)?
        do { try await body(connection) } catch { failure = error }
        await connection.close()
        if let failure { throw failure }
    }

    static func config(_ server: TestServer) -> ConnectionConfig {
        ConnectionConfig(
            driver: .sqlserver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
    }
}
