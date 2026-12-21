import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

/// How MySQL and MariaDB read a backslash inside a string literal quoted as
/// `'…'` with only `'` doubled and `\` left as it is. That reading is why
/// `MySQLDialect.stringLiteral` writes text with a backslash as a
/// hexadecimal utf8mb4 literal instead (`MySQLStringLiteral`). The SQL is
/// fixed text sent straight to the driver, so the tests record the server's
/// behaviour independently of how the app writes literals.
///
/// Expected, from the MySQL reference
/// (https://dev.mysql.com/doc/refman/8.4/en/string-literals.html): under the
/// default `sql_mode`, `\` starts an escape sequence, so `\n` and `\t`
/// become a newline and a tab, and `\'` is a quote inside the string. Under
/// `NO_BACKSLASH_ESCAPES`
/// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_no_backslash_escapes)
/// `\` is an ordinary character. MariaDB documents the same escapes
/// (https://mariadb.com/docs/server/reference/sql-structure/sql-language-structure/string-literals).
/// Each case is named after the variable its server was read from.
@Suite("MySQL backslash literal reproduction", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLLiteralReproductionTests {
    /// A path whose `\n` and `\t` are escape sequences under the default mode.
    static let pathInsert = #"INSERT INTO repro_bs (a, b) VALUES ('C:\new\table', 'plain')"#
    /// A value ending in `\`: under the default mode its closing quote is
    /// escaped, the string runs on, and the text after it becomes SQL.
    static let trailingBackslashInsert = #"INSERT INTO repro_bs (a, b) VALUES ('x\', ', (SELECT CURRENT_USER())) -- ')"#

    @Test(arguments: TestServer.mysqlFamily)
    func serverReadsBackslashAsEscapeByDefault(server: TestServer) async throws {
        let connection = try await connect(server)
        var failure: (any Error)?
        do {
            try await exec(connection, "CREATE TEMPORARY TABLE repro_bs (a VARCHAR(200), b VARCHAR(200))")
            let mode = try await rows(connection, "SELECT @@SESSION.sql_mode, CURRENT_USER(), VERSION()")
            print("MySQLLiteralReproductionTests \(server.label) default mode: \(mode)")
            let currentUser = try #require(mode.first?[1].displayString)

            let path = try await insertAndRead(Self.pathInsert, on: connection, server: server, mode: "default")
            #expect(path == [["C:\new\table", "433A0A65770961626C65", "plain"]])

            let trailing = try await insertAndRead(
                Self.trailingBackslashInsert, on: connection, server: server, mode: "default"
            )
            #expect(trailing == [["x', ", "78272C20", currentUser]])
        } catch {
            failure = error
        }
        await connection.close()
        if let failure { throw failure }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func serverKeepsBackslashUnderNoBackslashEscapes(server: TestServer) async throws {
        let connection = try await connect(server)
        var failure: (any Error)?
        do {
            try await exec(connection, "SET SESSION sql_mode = CONCAT(@@SESSION.sql_mode, ',NO_BACKSLASH_ESCAPES')")
            try await exec(connection, "CREATE TEMPORARY TABLE repro_bs (a VARCHAR(200), b VARCHAR(200))")
            let mode = try await rows(connection, "SELECT @@SESSION.sql_mode, VERSION()")
            print("MySQLLiteralReproductionTests \(server.label) NO_BACKSLASH_ESCAPES: \(mode)")

            let path = try await insertAndRead(
                Self.pathInsert, on: connection, server: server, mode: "NO_BACKSLASH_ESCAPES"
            )
            #expect(path == [[#"C:\new\table"#, "433A5C6E65775C7461626C65", "plain"]])

            let trailing = try await insertAndRead(
                Self.trailingBackslashInsert, on: connection, server: server, mode: "NO_BACKSLASH_ESCAPES"
            )
            #expect(trailing == [[#"x\"#, "785C", ", (SELECT CURRENT_USER())) -- "]])
        } catch {
            failure = error
        }
        await connection.close()
        if let failure { throw failure }
    }

    private func connect(_ server: TestServer) async throws -> MySQLDriverConnection {
        try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql,
            name: server.label,
            host: server.host,
            port: server.port,
            username: server.username,
            password: server.password,
            database: server.database
        ))
    }

    /// Runs `insert`, returns `a`, `HEX(a)` and `b` of the row it wrote,
    /// then empties the table for the next statement.
    private func insertAndRead(
        _ insert: String, on connection: MySQLDriverConnection, server: TestServer, mode: String
    ) async throws -> [[String]] {
        try await exec(connection, insert)
        let result = try await rows(connection, "SELECT a, HEX(a), b FROM repro_bs")
            .map { $0.map { $0.displayString ?? "NULL" } }
        print("MySQLLiteralReproductionTests \(server.label) \(mode): \(insert) -> \(result)")
        try await exec(connection, "DELETE FROM repro_bs")
        return result
    }

    private func exec(_ connection: MySQLDriverConnection, _ sql: String) async throws {
        for try await _ in connection.execute(sql) {}
    }

    private func rows(_ connection: MySQLDriverConnection, _ sql: String) async throws -> [[BerryValue]] {
        var result: [[BerryValue]] = []
        for try await event in connection.execute(sql) {
            if case .rows(let batch) = event { result += batch }
        }
        return result
    }
}
