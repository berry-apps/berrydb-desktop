import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import CryptoKit
import Foundation
import Testing

@testable import BerryCore

/// A file written from a table holds the whole of its long values. A session
/// that takes the server's default size gets 4096 bytes of each and no error.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server long value export", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerLongValueExportTests {
    private static let text = (0..<6000).map { "Nguyễn 👩‍👩‍👧, \"\($0)\" 'x'" }.joined(separator: "\n")
    private static let binary = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })

    @Test(arguments: TestServer.sqlServerFamily)
    func everyFormatHoldsTheWholeText(server: TestServer) async throws {
        try await withTable(on: server) { session, table, file in
            func export(_ format: ExportFormat) async throws -> Data {
                let sql = session.dialect.selectAll(from: table.ref, limit: nil)
                try await ExportEngine.export(
                    stream: QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false), to: file, format: format
                )
                return try Data(contentsOf: file)
            }
            let csv = String(decoding: try await export(.csv()), as: UTF8.self)
            let hasText = csv.contains(Self.text.replacingOccurrences(of: "\"", with: "\"\""))
            #expect(hasText)

            let objects = try JSONSerialization.jsonObject(with: try await export(.jsonArray)) as? [[String: Any]]
            let row = try #require(objects?.first)
            let isWhole = row["v"] as? String == Self.text && row["b"] as? String == Self.binary.base64EncodedString()
            #expect(isWhole)
        }
    }

    /// Dumped, dropped and restored, the table holds what it held, by the
    /// server's own hash.
    @Test(arguments: TestServer.sqlServerFamily)
    func aRestoredBackupHoldsTheSameValues(server: TestServer) async throws {
        try await withTable(on: server) { session, table, file in
            let hashes = """
                SELECT HASHBYTES('SHA2_256', CAST(v AS VARBINARY(MAX))), HASHBYTES('SHA2_256', b) FROM \(table.name)
                """
            let before = try await rows(hashes, on: session)
            #expect(before == [[
                .bytes(Data(SHA256.hash(data: try #require(Self.text.data(using: .utf16LittleEndian))))),
                .bytes(Data(SHA256.hash(data: Self.binary))),
            ]])
            try await BackupService.backupSQL(session: session, objects: [table], options: .init(includeStructure: false), to: file)
            _ = try await rows("DELETE FROM \(table.name)", on: session)
            let restored = try await SQLScriptRunner.run(file, on: session, options: .restore(on: session))
            #expect(restored.failures.map(\.error.localizedDescription) == [])
            #expect(restored.isComplete)
            #expect(try await rows(hashes, on: session) == before)
        }
    }

    private func withTable(on server: TestServer, _ body: (Session, SchemaObject, URL) async throws -> Void) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .sqlserver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let table = SchemaObject(kind: .table, name: "berry_long_\(UUID().uuidString.prefix(8).lowercased())", database: "dbo")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(table.name).out")
        defer { try? FileManager.default.removeItem(at: file) }
        var failure: (any Error)?
        do {
            _ = try await rows("CREATE TABLE \(table.name) (id INT PRIMARY KEY, v NVARCHAR(MAX), b VARBINARY(MAX))", on: session)
            let values = [BerryValue.int(1), .text(Self.text), .bytes(Self.binary)].map(session.dialect.literal)
            _ = try await rows("INSERT INTO \(table.name) VALUES (\(values.joined(separator: ", ")))", on: session)
            try await body(session, table, file)
        } catch {
            failure = error
        }
        _ = try? await rows("DROP TABLE IF EXISTS \(table.name)", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    private func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
