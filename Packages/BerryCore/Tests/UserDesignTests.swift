import BerryDriverKit
import BerryDriverMySQL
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
        let sql = design.statements(dialect: dialect)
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
        let sql = design.statements(dialect: dialect)
        #expect(sql == [
            #"CREATE USER "bob" [%] PW='pw'"#,
            #"GRANT SELECT ON appdb TO "bob" [%]"#,
            #"GRANT CONNECT ON appdb TO "bob" [%]"#,
        ])
    }

    @Test func passwordWithAQuoteIsEscaped() {
        let design = UserDesign(username: "eve", password: "o'brien")
        #expect(design.statements(dialect: dialect)[0].contains("'o''brien'"))
    }

    /// A dialect without user-management overrides keeps the protocol's nil
    /// defaults, as SQLite does.
    @Test func unsupportedDialectProducesNoStatements() {
        let design = UserDesign(username: "alice", password: "s3cret")
        #expect(design.statements(dialect: TestSQLDialect()).isEmpty)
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
        #expect(accepted.statements(dialect: MySQLDriver.dialect) == [
            "CREATE USER `app`@`%` IDENTIFIED BY 'a''b'",
            "GRANT SELECT ON `shop`.* TO `app`@`%`",
        ])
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
        let statements = design.statements(dialect: dialect)
        let connection = RecordedConnection(replies: statements.map { .completes($0) })
        let session = Session(
            id: UUID(), profileID: nil, isProduction: true,
            config: ConnectionConfig(driver: .mysql, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(), dialect: dialect,
            driverDisplayName: "MySQL", tunnel: nil, recordHistory: false
        )

        await #expect(throws: DriverError.self) {
            try await design.apply(on: session)
        }
        #expect(connection.statements.isEmpty)

        let prompter = RecordingPrompter(.typeExpectedName)
        let authorization = try #require(await QueryService.authorize(statements, on: session, presenter: prompter))
        #expect(try await design.apply(on: session, authorization: authorization) == statements.count)
        #expect(connection.statements == statements)
        // The dialog never shows the new password.
        let shown = prompter.prompts.flatMap(\.operations).map(\.display)
        #expect(!shown.isEmpty)
        #expect(shown.allSatisfy { !$0.contains("s3cret-pw") })
    }
}
