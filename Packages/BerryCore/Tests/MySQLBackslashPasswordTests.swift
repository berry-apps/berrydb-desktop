import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// A password with a backslash set through the user designer, and changed
/// with `alterUserPasswordSQL`, then used to log in, on every server of
/// `TestServer.mysqlFamily`, under the server's default `sql_mode` and under
/// `NO_BACKSLASH_ESCAPES`.
///
/// `IDENTIFIED BY` takes only a quoted string, whose backslash the server
/// reads by the session's mode
/// (https://dev.mysql.com/doc/refman/8.4/en/string-literals.html), so the
/// statements are built after `UserDesign.dialect(for:)` reads that mode on
/// the same session. A login with the typed password proves the server
/// stored that password and not another.
@Suite("MySQL password with a backslash", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLBackslashPasswordTests {
    /// A backslash before a quote, before a letter that forms an escape
    /// sequence, and at the end.
    static let passwords = (first: #"p\'w\nd\"#, second: #"q\\r\"#)

    @Test(arguments: TestServer.mysqlFamily, MySQLBackslashWritePathTests.Mode.allCases)
    func passwordWithBackslashLogsIn(server: TestServer, mode: MySQLBackslashWritePathTests.Mode) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .mysql, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let user = "berry_pw_\(String(UUID().uuidString.prefix(8)).lowercased())"
        var failure: (any Error)?
        do {
            if mode == .noBackslashEscapes {
                _ = try await MySQLBackslash.rows(
                    "SET SESSION sql_mode = CONCAT(@@SESSION.sql_mode, ',NO_BACKSLASH_ESCAPES')", on: session
                )
            }
            let design = UserDesign(username: user, password: Self.passwords.first, host: "%")
            let dialect = await UserDesign.dialect(for: session)
            #expect(design.rejection(dialect: dialect) == nil, "\(server.label) \(mode)")
            try await design.apply(on: session, previewed: design.statements(dialect: dialect))
            try await Self.logIn(server, user: user, password: Self.passwords.first, label: "\(mode) create")

            let alter = try #require(dialect.alterUserPasswordSQL(username: user, password: Self.passwords.second, host: "%"))
            _ = try await MySQLBackslash.rows(alter, on: session)
            try await Self.logIn(server, user: user, password: Self.passwords.second, label: "\(mode) alter")
        } catch {
            failure = error
        }
        _ = try? await MySQLBackslash.rows("DROP USER IF EXISTS `\(user)`@`%`", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    private static func logIn(_ server: TestServer, user: String, password: String, label: String) async throws {
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "backslash-password", host: server.host, port: server.port,
            username: user, password: password
        ))
        var rows: [[BerryValue]] = []
        do {
            for try await event in connection.execute("SELECT CURRENT_USER()") {
                if case .rows(let batch) = event { rows += batch }
            }
        } catch {
            // MySQLNIO asserts on deinit that its channel is closed.
            await connection.close()
            throw error
        }
        await connection.close()
        #expect(rows.first?.first?.displayString == "\(user)@%", "\(server.label) \(label)")
    }
}
