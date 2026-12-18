import BerryDriverKit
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
}
