import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Text and binary values with a backslash through the write paths of the
/// app, in a session with `standard_conforming_strings` on and in one with it
/// off, on every server of `TestServer.postgresFamily`. PostgreSQL 19 has the
/// setting on for good and refuses to turn it off.
///
/// Values are read back with `encode`, whose text holds no backslash, so
/// reading does not depend on how a literal is written.
@Suite("Postgres backslash write paths", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresBackslashServerTests {
    /// A path ending in `\`, a backslash before a quote, a value ending in
    /// `\`, and the two characters `\n`.
    private static let values = [#"C:\dir\"#, #"a\'b"#, #"x\"#, #"\n"#]
    private static let bytes = Data([0x00, 0x5C, 0x27, 0xFF])

    private struct Fixture: Sendable {
        let manager: ConnectionManager
        let session: Session
        let table: String

        var ref: TableRef { TableRef(name: table) }

        @discardableResult
        func rows(_ sql: String) async throws -> [[BerryValue]] {
            var rows: [[BerryValue]] = []
            for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
                if case .rows(let batch) = event { rows += batch }
            }
            return rows
        }

        /// `id: text in hexadecimal, bytes in hexadecimal` of every row.
        func stored() async throws -> [String] {
            try await rows(
                "SELECT id, encode(convert_to(v, 'UTF8'), 'hex'), coalesce(encode(b, 'hex'), '-') FROM \(table) ORDER BY id"
            ).map { row in row.compactMap(\.displayString).joined(separator: ": ") }
        }
    }

    private static func hex(_ data: Data) -> String { SQLQuoting.hex(data, prefix: "") }

    private static func row(_ id: Int, _ text: String, _ bytes: Data?) -> String {
        "\(id): \(hex(Data(text.utf8))): \(bytes.map(hex) ?? "-")"
    }

    /// Runs `body` with an empty table, unless the server refuses the
    /// setting, which only PostgreSQL 19 and later may.
    private func run(
        _ server: TestServer, standardStrings: Bool, _ body: (Fixture) async throws -> Void
    ) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .postgres, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let table = "berry_bs_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let fixture = Fixture(manager: manager, session: session, table: table)
        // Held until the table is dropped.
        var failure: (any Error)?
        do {
            let version = try await fixture.rows("SELECT current_setting('server_version_num')::int").first?.first
            guard case .int(let number) = version else { throw DriverError.queryFailed(message: "no server version", code: nil) }
            if standardStrings || number < 190_000 {
                try await fixture.rows("SET standard_conforming_strings = \(standardStrings ? "on" : "off")")
                try await fixture.rows("CREATE TABLE \(table) (id int PRIMARY KEY, v text UNIQUE, b bytea)")
                try await body(fixture)
            }
        } catch {
            failure = error
        }
        _ = try? await fixture.rows("DROP TABLE IF EXISTS \(table)")
        await manager.close(session.id)
        if let failure { throw failure }
    }

    @Test(arguments: TestServer.postgresFamily, [true, false])
    func gridEditsKeepTheValueAndChangeOneRow(server: TestServer, standardStrings: Bool) async throws {
        try await run(server, standardStrings: standardStrings) { fixture in
            var inserts = ChangeSet(table: fixture.ref, pkColumns: ["id"])
            for (index, value) in Self.values.enumerated() {
                inserts.stageInsert(values: ["id": .int(Int64(index + 1)), "v": .text(value), "b": .bytes(Self.bytes)])
            }
            try await inserts.apply(on: fixture.session)
            var expected = Self.values.enumerated().map { Self.row($0.offset + 1, $0.element, Self.bytes) }
            #expect(try await fixture.stored() == expected)

            // The key itself holds a backslash before a quote.
            var update = ChangeSet(table: fixture.ref, pkColumns: ["v"])
            update.stageUpdate(pk: ["v": .text(Self.values[1])], column: "b", value: .bytes(Data([0x5C])))
            try await update.apply(on: fixture.session)
            expected[1] = Self.row(2, Self.values[1], Data([0x5C]))
            #expect(try await fixture.stored() == expected)

            var delete = ChangeSet(table: fixture.ref, pkColumns: ["v"])
            delete.stageDelete(pk: ["v": .text(Self.values[1])])
            try await delete.apply(on: fixture.session)
            expected.remove(at: 1)
            #expect(try await fixture.stored() == expected)
        }
    }

    @Test(arguments: TestServer.postgresFamily, [true, false])
    func aCSVFileIsImportedUnchanged(server: TestServer, standardStrings: Bool) async throws {
        try await run(server, standardStrings: standardStrings) { fixture in
            let mapping = [
                CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "id"),
                CSVImporter.ColumnMapping(csvIndex: 1, tableColumn: "v"),
            ]
            let records = Self.values.enumerated().map { index, value in
                CSVParser.Record(line: index + 2, fields: ["\(index + 1)", value])
            }
            let result = try await CSVImporter.import(
                records: records, into: fixture.ref, mapping: mapping, on: fixture.session
            )
            #expect(result.failure == nil, "\(String(describing: result.failure))")
            #expect(try await fixture.stored() == Self.values.enumerated().map { Self.row($0.offset + 1, $0.element, nil) })
        }
    }

    /// The file is written in a session with one setting and read in one
    /// with the other.
    @Test(arguments: TestServer.postgresFamily, [true, false])
    func anExportedFileLoadsUnderTheOtherSetting(server: TestServer, standardStrings: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry_bs_\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: url) }
        try await run(server, standardStrings: standardStrings) { fixture in
            for (index, value) in Self.values.enumerated() {
                let text = Self.hex(Data(value.utf8))
                try await fixture.rows(
                    "INSERT INTO \(fixture.table) VALUES (\(index + 1), convert_from(decode('\(text)', 'hex'), 'UTF8'), "
                        + "decode('\(Self.hex(Self.bytes))', 'hex'))"
                )
            }
            let expected = try await fixture.stored()
            try await ExportEngine.export(
                stream: QueryService.execute(
                    "SELECT id, v, b FROM \(fixture.table) ORDER BY id", on: fixture.session, autoLimit: nil, recordHistory: false
                ),
                to: url,
                format: .sqlInsert(table: fixture.ref, dialect: fixture.session.dialect)
            )
            try await fixture.rows("TRUNCATE \(fixture.table)")
            let version = try await fixture.rows("SELECT current_setting('server_version_num')::int >= 190000")
            if version != [[.bool(true)]] {
                try await fixture.rows("SET standard_conforming_strings = \(standardStrings ? "off" : "on")")
            }
            for try await statement in SQLStreamReader.statements(from: url, syntax: .postgres) {
                try await fixture.rows(statement.sql)
            }
            #expect(try await fixture.stored() == expected)
            #expect(expected.count == Self.values.count)
        }
    }
}
