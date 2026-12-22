import BerryDriverKit
import BerryDriverMySQL
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("User designer DDL")
struct UserDesignTests {
    private let dialect = TestSQLDialect(
        createUser: { username, password, host in
            let plain = TestSQLDialect()
            return "CREATE USER \(plain.quoteIdentifier(username)) [\(host ?? "-")] PW=\(plain.stringLiteral(password))"
        },
        grant: { privilege, target, username, host in
            "GRANT \(privilege) ON \(target) TO \(TestSQLDialect().quoteIdentifier(username)) [\(host ?? "-")]"
        }
    )

    @Test func createUserWithNoGrantsProducesOnlyTheCreateStatement() {
        let design = UserDesign(username: "alice", password: "s3cret", host: "")
        let sql = design.statements(dialect: dialect).map(\.sql)
        #expect(sql == [#"CREATE USER "alice" [-] PW='s3cret'"#])
    }

    @Test func createUserWithHostAndGrants() {
        let design = UserDesign(
            username: "bob",
            password: "pw",
            host: "%",
            grants: [
                UserGrantDesign(privilege: "SELECT", database: "appdb"),
                UserGrantDesign(privilege: "CONNECT", database: "appdb"),
            ]
        )
        let sql = design.statements(dialect: dialect).map(\.sql)
        #expect(sql == [
            #"CREATE USER "bob" [%] PW='pw'"#,
            #"GRANT SELECT ON appdb TO "bob" [%]"#,
            #"GRANT CONNECT ON appdb TO "bob" [%]"#,
        ])
    }

    @Test func passwordWithAQuoteIsEscaped() {
        let design = UserDesign(username: "eve", password: "o'brien")
        #expect(design.statements(dialect: dialect)[0].sql.contains("'o''brien'"))
    }

    /// A dialect without user-management overrides keeps the protocol's nil
    /// defaults, as SQLite does.
    @Test func unsupportedDialectProducesNoStatements() {
        let design = UserDesign(username: "alice", password: "s3cret")
        #expect(design.statements(dialect: TestSQLDialect()).isEmpty)
    }

    /// The sheet shows `display`, which keeps the rest of the statement.
    @Test func displayedStatementsHaveNoPassword() {
        let design = UserDesign(
            username: "app", password: "hunter2", grants: [UserGrantDesign(privilege: "SELECT", database: "shop")]
        )
        #expect(design.statements(dialect: MySQLDialect()).map(\.display) == [
            "CREATE USER `app`@`%` IDENTIFIED BY '\(SQLSecretRedactor.mask)'",
            "GRANT SELECT ON `shop`.* TO `app`@`%`",
        ])
    }

    /// A password the dialect refuses builds no statement at all, not the
    /// grants alone, and the design reports the dialect's reason.
    @Test func refusedPasswordProducesNoStatements() {
        let design = UserDesign(
            username: "app", password: #"a\b"#,
            grants: [UserGrantDesign(privilege: "SELECT", database: "shop")]
        )
        #expect(design.statements(dialect: MySQLDriver.dialect).isEmpty)
        #expect(design.rejection(dialect: MySQLDriver.dialect) != nil)
        #expect(design.rejection(dialect: dialect) == nil)

        var accepted = design
        accepted.password = "a'b"
        #expect(accepted.rejection(dialect: MySQLDriver.dialect) == nil)
        #expect(accepted.statements(dialect: MySQLDriver.dialect).map(\.sql) == [
            "CREATE USER `app`@`%` IDENTIFIED BY 'a''b'",
            "GRANT SELECT ON `shop`.* TO `app`@`%`",
        ])
    }

    /// Once the session's `sql_mode` is read, a password with a backslash
    /// is escaped for that mode and the design is accepted.
    @Test func backslashPasswordFollowsTheSessionMode() {
        let design = UserDesign(username: "app", password: #"a\b"#)
        let defaultMode = MySQLDriver.dialect.adjustedForQuotingSettings(.text("STRICT_TRANS_TABLES"))
        #expect(design.rejection(dialect: defaultMode) == nil)
        #expect(design.statements(dialect: defaultMode).map(\.sql) == [#"CREATE USER `app`@`%` IDENTIFIED BY 'a\\b'"#])
        let noEscapes = MySQLDriver.dialect.adjustedForQuotingSettings(.text("NO_BACKSLASH_ESCAPES"))
        #expect(design.statements(dialect: noEscapes).map(\.sql) == [#"CREATE USER `app`@`%` IDENTIFIED BY 'a\b'"#])
    }

    /// A dialect whose quoting depends on no session setting reads nothing
    /// and keeps the session's dialect.
    @Test func sessionWithoutQuotingSettingsKeepsItsDialect() async throws {
        let (session, path) = try await sqliteSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let dialect = await UserDesign.dialect(for: session)
        #expect(dialect.quotingSettingsSQL() == nil)
        #expect(dialect.plainQuotedString("it's") == "'it''s'")
    }

    /// The statements shown are the ones that run: when the statements
    /// built at apply time differ from the preview, nothing runs.
    @Test func applyRefusesStatementsThatDifferFromThePreview() async throws {
        let (session, path) = try await sqliteSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let design = UserDesign(username: "alice", password: "s3cret")
        await #expect(throws: DriverError.self) {
            try await design.apply(on: session, previewed: [DesignStatement(sql: "CREATE USER alice")])
        }
        #expect(try await design.apply(on: session, previewed: []) == 0)
    }

    private func sqliteSession() async throws -> (Session, String) {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-userdesign-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        return (try await ConnectionManager().open(.sqlite(path: path)), path)
    }

    @Test func validityRequiresUsernamePasswordAndCompleteGrants() {
        #expect(!UserDesign(username: "", password: "pw").isValid)
        #expect(!UserDesign(username: "alice", password: "").isValid)
        #expect(UserDesign(username: "alice", password: "pw").isValid)
        #expect(!UserDesign(
            username: "alice", password: "pw",
            grants: [UserGrantDesign(privilege: "", database: "appdb")]
        ).isValid, "a grant missing a privilege must invalidate the whole design")
        #expect(UserDesign(
            username: "alice", password: "pw",
            grants: [UserGrantDesign(privilege: "SELECT", database: "appdb")]
        ).isValid)
    }

    @Test func applyRequestsAuthorization() async throws {
        let design = UserDesign(username: "alice", password: "s3cret-pw", host: "%")
        let dialect = MySQLDialect()
        let statements = design.statements(dialect: dialect).map(\.sql)
        // `apply` reads the session's sql_mode before it builds the
        // statements; the read needs no approval, the writes do.
        let modeRead = try #require(dialect.quotingSettingsSQL())
        let connection = RecordedConnection(
            replies: [.rows(modeRead, columns: ["@@SESSION.sql_mode"], rows: [[.text("STRICT_TRANS_TABLES")]])]
                + statements.map { .completes($0) }
        )
        let session = Session(
            id: UUID(), profileID: nil, isProduction: true,
            config: ConnectionConfig(driver: .mysql, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(), dialect: dialect,
            driverDisplayName: "MySQL", tunnel: nil, recordHistory: false
        )

        await #expect(throws: DriverError.self) {
            try await design.apply(on: session)
        }
        #expect(connection.statements == [modeRead])

        let prompter = RecordingPrompter(.typeExpectedName)
        let authorization = try #require(await QueryService.authorize(statements, on: session, presenter: prompter))
        #expect(try await design.apply(on: session, authorization: authorization) == statements.count)
        #expect(connection.statements == [modeRead, modeRead] + statements)
        // The dialog never shows the new password.
        let shown = prompter.prompts.flatMap(\.operations).map(\.display)
        #expect(!shown.isEmpty)
        #expect(shown.allSatisfy { !$0.contains("s3cret-pw") })
    }

    /// MySQL commits CREATE USER on its own, so a refused GRANT leaves a user
    /// behind. The error says so and never shows the password.
    @Test func mysqlRefusedGrantReportsTheUserThatStays() async throws {
        let design = UserDesign(
            username: "alice", password: "s3cret-pw", host: "%",
            grants: [UserGrantDesign(privilege: "SELECT", database: "shop")]
        )
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.mysql), .fails("GRANT")])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .mysql, name: "Shop"),
            connection: connection, capabilities: Capabilities(transactions: true),
            // The connection answers no rows for sql_mode, and only a
            // password without a backslash is written without knowing it.
            dialect: MySQLDialect(), driverDisplayName: "MySQL", tunnel: nil, recordHistory: false
        )

        let error = try await #require(throws: PartialApplyError.self) {
            try await design.apply(on: session)
        }

        #expect(error.applied.count == 1)
        #expect(error.applied.first?.hasPrefix("CREATE USER") == true)
        #expect(!error.applied.joined().contains("s3cret-pw"))
        #expect(!error.localizedDescription.contains("s3cret-pw"))
        #expect(!connection.statements.contains("START TRANSACTION"))
    }
}
