import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// The rows of `SQLServerCatalogReader.textsSQL`, without a server.
@Suite("SQL Server catalog texts")
struct SQLServerCatalogTextTests {
    private static func row(_ id: String, _ text: String, length: Int? = nil) throws -> [BerryValue] {
        let bytes = try #require(text.data(using: .utf16LittleEndian))
        return [.text(id), .int(Int64(length ?? bytes.count)), .bytes(bytes)]
    }

    /// Longer than 4,000 bytes and than the 4,096 a DB-Library session starts
    /// with. The character of two units lies across the first of them.
    @Test func aLongTextComesBackWhole() throws {
        let long = String(repeating: "a", count: 1_999) + "👩" + String(repeating: "ệ", count: 30_000)
        let texts = try SQLServerCatalogReader.texts(from: [
            Self.row("m2", long), Self.row("c1.3", "([số]*(2))"), Self.row("m1", "SELECT 1"),
        ])
        // Not compared inside `#expect`, which would print both.
        let isWhole = texts["m2"] == long
        #expect(isWhole)
        #expect(texts["c1.3"] == "([số]*(2))" && texts["m1"] == "SELECT 1" && texts.count == 3)
    }

    /// Of an encrypted module, or one the login may not see.
    @Test func anObjectWithoutADefinitionHasNoText() throws {
        #expect(try SQLServerCatalogReader.texts(from: [[.text("m1"), .null, .null], Self.row("m2", "SELECT 2")]) == ["m2": "SELECT 2"])
    }

    /// It would make a backup that cannot be restored, or one with another
    /// procedure in it.
    @Test func aTextWithoutItsEndIsAnError() throws {
        let cut = try Self.row("m1", "SELECT 1", length: 40)
        #expect(throws: DriverError.self) { try SQLServerCatalogReader.texts(from: [cut]) }
        #expect(throws: DriverError.self) { try SQLServerCatalogReader.texts(from: [[.text("m1"), .int(40), .null]]) }
        #expect(throws: DriverError.self) { try SQLServerCatalogReader.texts(from: [[.text("m1"), .int(40)]]) }
    }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Memory for the SQL Server catalog", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerCatalogMemoryTests {
    /// The memory, in KB, the server would like for `sql`, from its plan, so
    /// that nothing runs
    /// (https://learn.microsoft.com/en-us/troubleshoot/sql/database-engine/performance/troubleshoot-memory-grant-issues).
    private func desiredMemory(for sql: String, on connection: SQLServerConnection) async throws -> Int {
        let steps = try SQLServerDialect().planSteps(for: PlanRequest(statement: sql, kind: .estimated))
        let plan = try await connection.capturePlan(steps, in: nil)
        let xml = try #require(plan.rows.first?.text(0))
        return xml.matches(of: /SerialDesiredMemory="(\d+)"/).compactMap { Int($0.output.1) }.max() ?? 0
    }

    /// A server that is short of memory keeps a read waiting that asks for
    /// much, however small the database is.
    @Test(arguments: TestServer.sqlServerFamily)
    func theTextsAskForLittle(server: TestServer) async throws {
        let connection = try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: "tempdb"
        ))
        var failure: (any Error)?
        do {
            // In `tempdb` SQL Server 2022 and 2025 would like 2.5 MB for the
            // texts, and more than 210 MB once they are numbered and sorted.
            let limit = 16 * 1024
            // Shows that the plan names the memory at all.
            let sorted = "SELECT CONVERT(varbinary(4000), a.name) AS v FROM sys.all_columns a CROSS JOIN sys.all_columns b ORDER BY v"
            #expect(try await desiredMemory(for: sorted, on: connection) > limit)
            let whole = try await SQLServerCatalogReader(connection: connection, database: nil)
            let some = try await SQLServerCatalogReader(connection: connection, database: nil, objects: [1, 2])
            for reader in [whole, some] {
                #expect(try await desiredMemory(for: reader.textsSQL, on: connection) < limit)
            }
        } catch {
            failure = error
        }
        await connection.close()
        if let failure { throw failure }
    }
}
