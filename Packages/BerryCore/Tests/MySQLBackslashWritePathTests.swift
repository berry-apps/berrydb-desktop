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
/// Under the default mode `\` starts an escape sequence in a MySQL string
/// literal (https://dev.mysql.com/doc/refman/8.4/en/string-literals.html);
/// under `NO_BACKSLASH_ESCAPES` it is an ordinary character
/// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_no_backslash_escapes).
/// A literal quoted as `'…'` with only `'` doubled therefore stored `C:\dir\`
/// altered, failed on `x\`, and an export of such values split into the wrong
/// statements when loaded back, since `SQLStreamReader` starts a MySQL script
/// without NO_BACKSLASH_ESCAPES whatever the session's mode.
/// `MySQLDialect.stringLiteral` writes a value with a backslash as a
/// hexadecimal utf8mb4 literal instead; every path must store the bytes it
/// was given, in both modes, and the literal must compare and fill a JSON
/// column the way a quoted one does.
///
/// Values are read back with `HEX(v)`, which carries no literal of its own,
/// so the read does not depend on how a literal is escaped.
@Suite("MySQL backslash write paths", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLBackslashWritePathTests {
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
        // Held until the table is dropped.
        var failure: (any Error)?
        do {
            for (index, value) in Self.values.enumerated() {
                var changes = ChangeSet(table: TableRef(name: fixture.table), pkColumns: ["id"])
                changes.stageInsert(values: ["id": .int(Int64(index + 1)), "v": .text(value)])
                do {
                    try await changes.apply(on: fixture.session)
                } catch {
                    Issue.record("\(server.label) \(mode): writing \(value) with a ChangeSet failed: \(error)")
                }
            }
            try await MySQLBackslash.compare(fixture.table, on: fixture.session, path: "ChangeSet", server: server, mode: mode)
        } catch {
            failure = error
        }
        await fixture.close()
        if let failure { throw failure }
    }

    @Test(arguments: TestServer.mysqlFamily, Mode.allCases)
    func csvImportKeepsBackslashes(server: TestServer, mode: Mode) async throws {
        let fixture = try await fixture(server, mode)
        let mapping = [
            CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "id"),
            CSVImporter.ColumnMapping(csvIndex: 1, tableColumn: "v"),
        ]
        // Held until the table is dropped.
        var failure: (any Error)?
        do {
            // One import per value, so a value that breaks its statement
            // does not hide what the others do.
            for (index, value) in Self.values.enumerated() {
                let result = try await CSVImporter.import(
                    records: [CSVParser.Record(line: index + 2, fields: ["\(index + 1)", value])],
                    into: TableRef(name: fixture.table), mapping: mapping, on: fixture.session
                )
                if let rejected = result.failure {
                    Issue.record("\(server.label) \(mode): importing \(value) failed: \(rejected.message)")
                }
            }
            try await MySQLBackslash.compare(fixture.table, on: fixture.session, path: "CSV", server: server, mode: mode)
        } catch {
            failure = error
        }
        await fixture.close()
        if let failure { throw failure }
    }

    /// One CSV row with two text fields. Under the default mode a quoted
    /// first field ending in `\` would escape its closing quote, so the
    /// string would end at the second field's opening quote and the second
    /// field would run as SQL: the row would store `x', ` and the current
    /// user. Both fields must be stored as given.
    @Test(arguments: TestServer.mysqlFamily, Mode.allCases)
    func csvTrailingBackslashDoesNotSpliceNextValue(server: TestServer, mode: Mode) async throws {
        let fixture = try await fixture(server, mode)
        let table = fixture.table + "_two"
        let values = [#"x\"#, ", (SELECT CURRENT_USER())) -- "]
        var failure: (any Error)?
        do {
            _ = try await MySQLBackslash.rows(
                "CREATE TABLE `\(table)` (id INT PRIMARY KEY, a VARCHAR(100), b VARCHAR(100)) DEFAULT CHARSET = utf8mb4",
                on: fixture.session
            )
            let result = try await CSVImporter.import(
                records: [CSVParser.Record(line: 2, fields: ["1"] + values)],
                into: TableRef(name: table),
                mapping: [
                    CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "id"),
                    CSVImporter.ColumnMapping(csvIndex: 1, tableColumn: "a"),
                    CSVImporter.ColumnMapping(csvIndex: 2, tableColumn: "b"),
                ],
                on: fixture.session
            )
            #expect(result.failure == nil, "\(server.label) \(mode): \(String(describing: result.failure))")
            let stored = try await MySQLBackslash.rows("SELECT id, HEX(a), HEX(b) FROM `\(table)` ORDER BY id", on: fixture.session)
            #expect(stored.map { $0.map(\.displayString) } == [
                ["1", MySQLBackslash.hex(values[0]), MySQLBackslash.hex(values[1])],
            ], "\(server.label) \(mode)")
        } catch {
            failure = error
        }
        _ = try? await MySQLBackslash.rows("DROP TABLE IF EXISTS `\(table)`", on: fixture.session)
        await fixture.close()
        if let failure { throw failure }
    }

    /// Grid updates and deletes, the filter builder and the foreign key
    /// lookup compare a column with the dialect's literal rather than store
    /// it. The hexadecimal form must match like a quoted literal against a
    /// column of another collation and of another character set, and a JSON
    /// column must take it as text.
    @Test(arguments: TestServer.mysqlFamily, Mode.allCases)
    func literalComparesAndFillsJSONLikeAQuotedString(server: TestServer, mode: Mode) async throws {
        let fixture = try await fixture(server, mode)
        let dialect = fixture.session.dialect
        let table = fixture.table + "_cmp"
        var failure: (any Error)?
        do {
            _ = try await MySQLBackslash.rows(
                """
                CREATE TABLE `\(table)` (
                    id INT PRIMARY KEY,
                    b VARCHAR(100) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin,
                    l VARCHAR(100) CHARACTER SET latin1,
                    j JSON
                )
                """,
                on: fixture.session
            )
            for (index, value) in Self.values.enumerated() {
                let hex = MySQLBackslash.hex(value)
                _ = try await MySQLBackslash.rows(
                    """
                    INSERT INTO `\(table)` (id, b, l) VALUES
                    (\(index + 1), CONVERT(X'\(hex)' USING utf8mb4), CONVERT(X'\(hex)' USING latin1))
                    """,
                    on: fixture.session
                )
                let literal = dialect.literal(.text(value))
                let matches = try await MySQLBackslash.rows(
                    "SELECT COUNT(*) FROM `\(table)` WHERE id = \(index + 1) AND b = \(literal) AND l = \(literal)",
                    on: fixture.session
                )
                #expect(matches.first?.first?.displayString == "1", "\(server.label) \(mode): \(literal) for \(value)")
            }

            // `{"a":"x\"y\\z"}`: the value of `a` is x"y\z.
            let json = #"{"a":"x\"y\\z"}"#
            _ = try await MySQLBackslash.rows(
                "INSERT INTO `\(table)` (id, j) VALUES (100, \(dialect.literal(.json(json))))", on: fixture.session
            )
            let member = try await MySQLBackslash.rows(
                "SELECT HEX(JSON_UNQUOTE(JSON_EXTRACT(j, '$.a'))) FROM `\(table)` WHERE id = 100", on: fixture.session
            )
            #expect(member.first?.first?.displayString == MySQLBackslash.hex(#"x"y\z"#), "\(server.label) \(mode)")
        } catch {
            failure = error
        }
        _ = try? await MySQLBackslash.rows("DROP TABLE IF EXISTS `\(table)`", on: fixture.session)
        await fixture.close()
        if let failure { throw failure }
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
            print("MySQLBackslashWritePathTests \(server.label) \(mode) export:\n\(script)")

            do {
                for try await statement in SQLStreamReader.statements(from: url, syntax: .mysql) {
                    do {
                        _ = try await MySQLBackslash.rows(statement.sql, on: fixture.session)
                    } catch {
                        Issue.record("\(server.label) \(mode): loading the export failed at line \(statement.lineNumber): \(error)")
                    }
                }
            } catch {
                Issue.record("\(server.label) \(mode): reading the export failed: \(error)")
            }
            try await MySQLBackslash.compare(fixture.table, on: fixture.session, path: "export", server: server, mode: mode)
        } catch {
            failure = error
        }
        _ = try? await MySQLBackslash.rows("DROP TABLE IF EXISTS `\(source)`", on: fixture.session)
        await fixture.close()
        if let failure { throw failure }
    }
}

enum MySQLBackslash {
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

    /// Records an issue for each value whose row is missing or whose bytes
    /// differ, and logs the session's `sql_mode` and the server version so
    /// the log says which mode and engine the result belongs to.
    static func compare(
        _ table: String, on session: Session, path: String,
        server: TestServer, mode: MySQLBackslashWritePathTests.Mode
    ) async throws {
        let settings = try await rows("SELECT @@SESSION.sql_mode, VERSION()", on: session)
        let stored = try await rows("SELECT id, HEX(v) FROM `\(table)` ORDER BY id", on: session)
        var byID: [Int64: String] = [:]
        for row in stored {
            if case .int(let id) = row.first { byID[id] = row.last?.displayString ?? "NULL" }
        }
        print("MySQLBackslashWritePathTests \(server.label) \(mode) \(path): settings \(settings), stored \(byID)")
        for (index, value) in MySQLBackslashWritePathTests.values.enumerated() {
            let expected = hex(value)
            switch byID[Int64(index + 1)] {
            case nil:
                Issue.record("\(server.label) \(mode): \(path) row for \(value) is missing")
            case let actual? where actual != expected:
                Issue.record("\(server.label) \(mode): \(path) stored \(actual) for \(value), expected \(expected)")
            default:
                break
            }
        }
    }
}
