import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Text values holding `\` written through the app's three write paths, on
/// every server of `TestServer.mysqlFamily`, under the server's default
/// `sql_mode` and under `NO_BACKSLASH_ESCAPES`: grid edits
/// (`ChangeSet.apply`), CSV import (`CSVImporter.import`), and an SQL export
/// (`ExportEngine`) loaded back the way the import sheet runs a script
/// (`SQLStreamReader` statements through `QueryService`).
///
/// `SQLDialect.stringLiteral` doubles `'` and leaves `\` as it is, and
/// `MySQLDialect` has no literal of its own. Under the default mode `\`
/// starts an escape sequence in a MySQL string literal
/// (https://dev.mysql.com/doc/refman/8.4/en/string-literals.html); under
/// `NO_BACKSLASH_ESCAPES` it is an ordinary character
/// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_no_backslash_escapes).
/// The symptom these references lead to expect is bytes read back that differ
/// from the bytes written, or a write that fails. For grid edits and CSV
/// import it is expected under the default mode only, which is where their
/// known issue is marked (`when:`); their cases under `NO_BACKSLASH_ESCAPES`
/// assert the correct result. For the export it is expected under both modes:
/// `SQLStreamReader` splits a MySQL script by the mode the script itself
/// sets, starting without NO_BACKSLASH_ESCAPES whatever the session's mode,
/// so a value ending in `\` is read as an escaped quote and the statements
/// around it are split in the wrong place.
///
/// Values are read back with `HEX(v)`, which carries no literal of its own,
/// so the read does not depend on how a literal is escaped.
@Suite("MySQL backslash write paths reproduction", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLBackslashReproductionTests {
    enum Mode: String, CaseIterable, Sendable, CustomStringConvertible {
        case serverDefault = "default"
        case noBackslashEscapes = "NO_BACKSLASH_ESCAPES"

        var description: String { rawValue }
    }

    /// A path ending in `\`, a backslash before a quote, a value ending in
    /// `\`, and the two characters `\n`.
    static let values = [#"C:\dir\"#, #"a\'b"#, #"x\"#, #"\n"#]

    private struct Fixture: Sendable {
        let manager: ConnectionManager
        let session: Session
        let table: String

        func close() async {
            _ = try? await MySQLBackslash.rows("DROP TABLE IF EXISTS `\(table)`", on: session)
            await manager.close(session.id)
        }
    }

    private func fixture(_ server: TestServer, _ mode: Mode) async throws -> Fixture {
        DriverRegistry.register(MySQLDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .mysql, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let table = "berry_bs_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let fixture = Fixture(manager: manager, session: session, table: table)
        do {
            if mode == .noBackslashEscapes {
                _ = try await MySQLBackslash.rows(
                    "SET SESSION sql_mode = CONCAT(@@SESSION.sql_mode, ',NO_BACKSLASH_ESCAPES')", on: session
                )
            }
            _ = try await MySQLBackslash.rows(
                "CREATE TABLE `\(table)` (id INT PRIMARY KEY, v VARCHAR(100)) DEFAULT CHARSET = utf8mb4", on: session
            )
        } catch {
            await fixture.close()
            throw error
        }
        return fixture
    }

    @Test(arguments: TestServer.mysqlFamily, Mode.allCases)
    func changeSetKeepsBackslashes(server: TestServer, mode: Mode) async throws {
        let fixture = try await fixture(server, mode)
        // `withKnownIssue` rethrows an error from its body that its matcher
        // rejects, and every error where `when:` is false, so the error is
        // held until the table is dropped.
        var thrown: (any Error)?
        do {
            try await withKnownIssue("A MySQL literal leaves \\ unescaped") {
                for (index, value) in Self.values.enumerated() {
                    var changes = ChangeSet(table: TableRef(name: fixture.table), pkColumns: ["id"])
                    changes.stageInsert(values: ["id": .int(Int64(index + 1)), "v": .text(value)])
                    do {
                        try await changes.apply(on: fixture.session)
                    } catch {
                        print("MySQLBackslashReproductionTests \(server.label) \(mode) ChangeSet \(value): \(error)")
                        Issue.record("symptom: writing \(value) failed: \(error)")
                    }
                }
                try await MySQLBackslash.compare(fixture.table, on: fixture.session, path: "ChangeSet", server: server, mode: mode)
            } when: {
                mode == .serverDefault
            } matching: { MySQLBackslash.isSymptom($0) }
        } catch {
            thrown = error
        }
        await fixture.close()
        if let thrown { throw thrown }
    }

    @Test(arguments: TestServer.mysqlFamily, Mode.allCases)
    func csvImportKeepsBackslashes(server: TestServer, mode: Mode) async throws {
        let fixture = try await fixture(server, mode)
        let mapping = [
            CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "id"),
            CSVImporter.ColumnMapping(csvIndex: 1, tableColumn: "v"),
        ]
        // Held until the table is dropped, as in the test above.
        var thrown: (any Error)?
        do {
            try await withKnownIssue("A MySQL literal leaves \\ unescaped") {
                // One import per value, so a value that breaks its statement
                // does not hide what the others do.
                for (index, value) in Self.values.enumerated() {
                    let result = try await CSVImporter.import(
                        records: [CSVParser.Record(line: index + 2, fields: ["\(index + 1)", value])],
                        into: TableRef(name: fixture.table), mapping: mapping, on: fixture.session
                    )
                    if let failure = result.failure {
                        print("MySQLBackslashReproductionTests \(server.label) \(mode) CSV \(value): \(failure.message)")
                        Issue.record("symptom: importing \(value) failed: \(failure.message)")
                    }
                }
                try await MySQLBackslash.compare(fixture.table, on: fixture.session, path: "CSV", server: server, mode: mode)
            } when: {
                mode == .serverDefault
            } matching: { MySQLBackslash.isSymptom($0) }
        } catch {
            thrown = error
        }
        await fixture.close()
        if let thrown { throw thrown }
    }

    @Test(arguments: TestServer.mysqlFamily, Mode.allCases)
    func sqlExportLoadsBackWithBackslashes(server: TestServer, mode: Mode) async throws {
        let fixture = try await fixture(server, mode)
        let source = fixture.table + "_src"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry_bs_\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: url) }
        var failure: (any Error)?
        do {
            // The source rows are written as hex literals, which read the
            // same under either mode, so only the export and the load are
            // under test.
            _ = try await MySQLBackslash.rows(
                "CREATE TABLE `\(source)` (id INT PRIMARY KEY, v VARCHAR(100)) DEFAULT CHARSET = utf8mb4", on: fixture.session
            )
            for (index, value) in Self.values.enumerated() {
                _ = try await MySQLBackslash.rows(
                    "INSERT INTO `\(source)` VALUES (\(index + 1), CONVERT(X'\(MySQLBackslash.hex(value))' USING utf8mb4))",
                    on: fixture.session
                )
            }
            try await ExportEngine.export(
                stream: QueryService.execute(
                    "SELECT id, v FROM `\(source)` ORDER BY id", on: fixture.session, autoLimit: nil, recordHistory: false
                ),
                to: url,
                // One row per INSERT, so a value that breaks its statement
                // does not hide what the others do.
                format: .sqlInsert(table: TableRef(name: fixture.table), dialect: fixture.session.dialect, batchSize: 1)
            )
            let script = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            print("MySQLBackslashReproductionTests \(server.label) \(mode) export:\n\(script)")

            try await withKnownIssue("A MySQL literal leaves \\ unescaped") {
                do {
                    for try await statement in SQLStreamReader.statements(from: url, syntax: .mysql) {
                        do {
                            _ = try await MySQLBackslash.rows(statement.sql, on: fixture.session)
                        } catch {
                            print("MySQLBackslashReproductionTests \(server.label) \(mode) load, line \(statement.lineNumber): \(error)")
                            Issue.record("symptom: loading the export failed at line \(statement.lineNumber): \(error)")
                        }
                    }
                } catch {
                    print("MySQLBackslashReproductionTests \(server.label) \(mode) reading the export: \(error)")
                    Issue.record("symptom: reading the export failed: \(error)")
                }
                try await MySQLBackslash.compare(fixture.table, on: fixture.session, path: "export", server: server, mode: mode)
            } matching: { MySQLBackslash.isSymptom($0) }
        } catch {
            failure = error
        }
        _ = try? await MySQLBackslash.rows("DROP TABLE IF EXISTS `\(source)`", on: fixture.session)
        await fixture.close()
        if let failure { throw failure }
    }
}

enum MySQLBackslash {
    static func isSymptom(_ issue: Issue) -> Bool {
        issue.comments.contains { $0.rawValue.hasPrefix("symptom:") }
    }

    static func hex(_ text: String) -> String {
        Data(text.utf8).map { String(format: "%02X", $0) }.joined()
    }

    static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(
            sql, on: session, autoLimit: nil, recordHistory: false, dangerPreconfirmed: true
        ) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    /// Records a symptom for each value whose row is missing or whose bytes
    /// differ, and logs the session's `sql_mode` and the server version so
    /// the log says which mode and engine the result belongs to.
    static func compare(
        _ table: String, on session: Session, path: String,
        server: TestServer, mode: MySQLBackslashReproductionTests.Mode
    ) async throws {
        let settings = try await rows("SELECT @@SESSION.sql_mode, VERSION()", on: session)
        let stored = try await rows("SELECT id, HEX(v) FROM `\(table)` ORDER BY id", on: session)
        var byID: [Int64: String] = [:]
        for row in stored {
            if case .int(let id) = row.first { byID[id] = row.last?.displayString ?? "NULL" }
        }
        print("MySQLBackslashReproductionTests \(server.label) \(mode) \(path): settings \(settings), stored \(byID)")
        for (index, value) in MySQLBackslashReproductionTests.values.enumerated() {
            let expected = hex(value)
            switch byID[Int64(index + 1)] {
            case nil:
                Issue.record("symptom: \(path) row for \(value) is missing")
            case let actual? where actual != expected:
                Issue.record("symptom: \(path) stored \(actual) for \(value), expected \(expected)")
            default:
                break
            }
        }
    }
}
