import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverSQLServer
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
        },
        grantOptions: [GrantOption("SELECT", scope: .database), GrantOption("CONNECT", scope: .database)]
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
        let options = dialect.grantOptions()
        func grant(_ privilege: String, _ database: String) -> UserDesign {
            UserDesign(username: "alice", password: "pw", grants: [UserGrantDesign(privilege: privilege, database: database)])
        }
        #expect(!UserDesign(username: "", password: "pw").isValid(grantOptions: options))
        #expect(!UserDesign(username: "alice", password: "").isValid(grantOptions: options))
        #expect(UserDesign(username: "alice", password: "pw").isValid(grantOptions: []))
        #expect(!grant("", "appdb").isValid(grantOptions: options), "a grant missing a privilege must invalidate the whole design")
        #expect(!grant("SELECT", " ").isValid(grantOptions: options))
        #expect(grant("SELECT", "appdb").isValid(grantOptions: options))
        #expect(!grant("SUPERUSER", "appdb").isValid(grantOptions: options), "only the engine's own options are valid")
        #expect(!grant("SELECT", "appdb").isValid(grantOptions: []))
    }

    /// PostgreSQL grants four privileges on a database; the table privileges
    /// are refused there
    /// (https://www.postgresql.org/docs/current/sql-grant.html).
    @Test func postgresOffersOnlyDatabasePrivileges() {
        let options = PostgresDriver.dialect.grantOptions()
        #expect(options.map(\.id) == ["CONNECT", "CREATE", "TEMPORARY", "ALL PRIVILEGES"])
        #expect(options.allSatisfy { $0.scope == .database && !$0.isHighPrivilege })
        #expect(sql(granting: "CONNECT", on: "shop", dialect: PostgresDriver.dialect)
            == #"GRANT CONNECT ON DATABASE "shop" TO "app""#)
    }

    /// MySQL has no CONNECT privilege, and MariaDB, which the same dialect
    /// serves, has none either
    /// (https://dev.mysql.com/doc/refman/8.4/en/privileges-provided.html,
    /// https://mariadb.com/kb/en/grant/).
    @Test func mysqlDoesNotOfferConnect() {
        let options = MySQLDriver.dialect.grantOptions()
        #expect(options.map(\.id) == [
            "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "INDEX", "ALL PRIVILEGES",
        ])
        #expect(options.allSatisfy { $0.scope == .database && !$0.isHighPrivilege })
        #expect(sql(granting: "INDEX", on: "shop", dialect: MySQLDriver.dialect) == "GRANT INDEX ON `shop`.* TO `app`@`%`")
    }

    /// `public` is left out: its membership cannot be changed
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/server-level-roles).
    @Test func sqlServerOffersFixedServerRoles() {
        let options = SQLServerDriver.dialect.grantOptions()
        #expect(Set(options.map(\.id)) == [
            "sysadmin", "securityadmin", "serveradmin", "setupadmin", "processadmin", "diskadmin", "dbcreator", "bulkadmin",
        ])
        #expect(options.allSatisfy { $0.scope == .serverRole })
        #expect(Set(options.filter(\.isHighPrivilege).map(\.id)) == ["sysadmin", "securityadmin", "serveradmin", "setupadmin"])
        #expect(sql(granting: "dbcreator", on: "", dialect: SQLServerDriver.dialect)
            == "ALTER SERVER ROLE [dbcreator] ADD MEMBER [app]")
    }

    @Test func engineWithoutUserManagementOffersNoGrants() {
        #expect(SQLiteDriver.dialect.grantOptions().isEmpty)
    }

    /// A server role names no database: the field is hidden, also before a
    /// role is chosen, and the design is complete without it.
    @Test func sqlServerHidesDatabaseFieldForServerRole() {
        let roles = SQLServerDriver.dialect.grantOptions()
        #expect(!UserGrantDesign().takesDatabase(in: roles))
        #expect(!UserGrantDesign(privilege: "dbcreator").takesDatabase(in: roles))
        #expect(UserDesign(username: "app", password: "pw", grants: [UserGrantDesign(privilege: "dbcreator")])
            .isValid(grantOptions: roles))

        let privileges = PostgresDriver.dialect.grantOptions()
        #expect(UserGrantDesign().takesDatabase(in: privileges))
        #expect(UserGrantDesign(privilege: "CONNECT").takesDatabase(in: privileges))
        #expect(!UserDesign(username: "app", password: "pw", grants: [UserGrantDesign(privilege: "CONNECT")])
            .isValid(grantOptions: privileges))
    }

    /// A privilege the engine cannot grant builds no statement, and applying
    /// the design sends none: MySQL would keep the account created before
    /// the refused GRANT.
    @Test func unlistedPrivilegeIsRefusedBeforeAnythingRuns() async throws {
        let design = UserDesign(
            username: "app", password: "hunter2", host: "%",
            grants: [UserGrantDesign(privilege: "CONNECT", database: "shop")]
        )
        #expect(design.statements(dialect: MySQLDialect()).isEmpty)
        #expect(design.rejection(dialect: MySQLDialect())?.contains("CONNECT") == true)

        let (session, connection) = recordedSession(.mysql, dialect: MySQLDialect(), isProduction: false)
        await #expect(throws: DriverError.self) { try await design.apply(on: session) }
        #expect(!connection.statements.contains { $0.contains("CREATE USER") || $0.contains("GRANT") })
    }

    /// While a grant is being filled in, the preview shows the rest and no
    /// reason; Create is disabled by `isValid`, and `apply` refuses too.
    @Test func unfinishedGrantIsLeftOutOfThePreviewAndNotApplied() async throws {
        for grant in [UserGrantDesign(), UserGrantDesign(privilege: "SELECT"), UserGrantDesign(database: "shop")] {
            let design = UserDesign(username: "app", password: "hunter2", grants: [grant])
            #expect(design.statements(dialect: MySQLDialect()).map(\.sql) == ["CREATE USER `app`@`%` IDENTIFIED BY 'hunter2'"])
            #expect(design.rejection(dialect: MySQLDialect()) == nil)

            let (session, connection) = recordedSession(.mysql, dialect: MySQLDialect(), isProduction: false)
            await #expect(throws: DriverError.self) { try await design.apply(on: session) }
            #expect(!connection.statements.contains { $0.contains("CREATE USER") })
        }
    }

    /// The prompt names the role, and only the exact database name approves
    /// it. A role without that reach keeps the prompt any two statements on
    /// production get.
    @Test func sqlServerHighPrivilegeRoleRequiresTypedConfirmOnProduction() async throws {
        func design(_ roles: String...) -> UserDesign {
            UserDesign(username: "app", password: "Hunter2-secret", grants: roles.map { UserGrantDesign(privilege: $0) })
        }
        let dialect = SQLServerDialect()

        for role in ["sysadmin", "securityadmin", "serveradmin", "setupadmin"] {
            let (session, connection) = recordedSession(.sqlserver, dialect: dialect, isProduction: true)
            let approving = RecordingPrompter(.typeExpectedName)
            #expect(try await design(role).apply(on: session, presenter: approving) == 2)
            #expect(approving.prompts.map(\.level) == [.typedConfirm(objectName: "shop", reason: .highPrivilegeGrant([role]))])
            #expect(approving.prompts.flatMap(\.operations).allSatisfy { !$0.display.contains("Hunter2") })
            #expect(connection.statements.contains("ALTER SERVER ROLE [\(role)] ADD MEMBER [app]"))

            for refusal in [RecordingPrompter(.type("sho")), RecordingPrompter(.type(nil)), RecordingPrompter(.decline), nil] {
                let (refused, untouched) = recordedSession(.sqlserver, dialect: dialect, isProduction: true)
                await #expect(throws: DriverError.self) { try await design(role).apply(on: refused, presenter: refusal) }
                #expect(!untouched.statements.contains { $0.contains("LOGIN") || $0.contains("ROLE") })
            }
        }

        let (session, _) = recordedSession(.sqlserver, dialect: dialect, isProduction: true)
        let several = RecordingPrompter(.typeExpectedName)
        try await design("dbcreator", "sysadmin", "sysadmin", "setupadmin").apply(on: session, presenter: several)
        #expect(several.prompts.map(\.level)
            == [.typedConfirm(objectName: "shop", reason: .highPrivilegeGrant(["sysadmin", "setupadmin"]))])

        let (ordinarySession, _) = recordedSession(.sqlserver, dialect: dialect, isProduction: true)
        let ordinary = RecordingPrompter(.typeExpectedName)
        try await design("dbcreator").apply(on: ordinarySession, presenter: ordinary)
        #expect(ordinary.prompts.map(\.level) == [.typedConfirm(objectName: "shop", reason: .batchOnProduction(count: 2))])

        let (unlabelled, _) = recordedSession(.sqlserver, dialect: dialect, isProduction: false)
        let silent = RecordingPrompter(.decline)
        #expect(try await design("sysadmin").apply(on: unlabelled, presenter: silent) == 2)
        #expect(silent.prompts.isEmpty, "off production the designer's own warning is enough")
    }

    private func sql(granting privilege: String, on database: String, dialect: any SQLDialect) -> String? {
        dialect.grantOptions().first { $0.id == privilege }?.sql(on: database, to: "app", host: nil, dialect: dialect)
    }

    private func recordedSession(
        _ driver: DriverID, dialect: any SQLDialect, isProduction: Bool
    ) -> (Session, RecordedConnection) {
        let connection = RecordedConnection(matching: .contains, replies: [])
        connection.announceDatabase("shop")
        let session = Session(
            id: UUID(), profileID: nil, isProduction: isProduction,
            config: ConnectionConfig(driver: driver, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(), dialect: dialect,
            driverDisplayName: driver.rawValue, tunnel: nil, recordHistory: false
        )
        return (session, connection)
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
