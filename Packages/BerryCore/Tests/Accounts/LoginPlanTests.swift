import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Logins of SQL Server and their users in databases: what is read, what is
/// sent, and what is reported when a part of it fails.
@Suite("Logins and their databases")
struct LoginPlanTests {
    /// Answers with prepared rows and keeps what it was asked.
    private actor Catalog: ActivityQuerying {
        private(set) var statements: [String] = []
        private let answers: [(String, ActivityRows)]

        init(_ answers: [(String, ActivityRows)] = []) { self.answers = answers }

        func rows(_ statement: String) async throws -> ActivityRows {
            statements.append(statement)
            return answers.first { statement.contains($0.0) }?.1 ?? ActivityRows(columns: [], rows: [])
        }
    }

    private static let dialect = SQLServerDialect()
    private static let app = AccountName("app")
    private static let password = "hunter2-Berry"
    private static let onServer = AccessScope(reader: AccountName("sa"), database: "shop", product: .sqlServer)
    private static let onAzure = AccessScope(
        reader: AccountName("admin", database: "shop"), database: "shop", product: .azureSQLDatabase
    )

    // MARK: Reading

    /// Nothing of it may change the server or stop to ask, whatever a name
    /// holds.
    @Test(arguments: [onServer, onAzure])
    func everyStatementOnlyReads(scope: AccessScope) async throws {
        let catalog = Catalog(), odd = AccountName(UserAccessStatementTests.odd)
        for login in [nil, odd] {
            _ = try await Self.dialect.databases(of: login, catalog, scope: scope)
            _ = try await Self.dialect.content(of: odd.name, for: login, catalog, scope: scope)
        }
        let sent = await catalog.statements
        // Azure SQL Database has only the database of the connection.
        #expect(sent.count == (scope.product == .sqlServer ? 4 : 2))
        let target = WriteTarget(sessionID: UUID(), connectionName: "Shop", databaseName: "shop", driver: .sqlserver)
        for sql in sent {
            #expect(DangerGuard.classify(sql, isProduction: true, driver: .sqlserver, target: target) == .safe, "\(sql)")
        }
    }

    @Test func aDatabaseThatCannotBeReadIsListedWithTheReason() async throws {
        let columns = ["name", "state", "state_name", "opens", "owned", "is_system"]
        func row(_ name: String, state: Int64 = 0, _ word: String = "ONLINE", opens: Int64 = 1, owned: Int64 = 0, system: Int64 = 0) -> [BerryValue] {
            [.text(name), .int(state), .text(word), .int(opens), .int(owned), .int(system)]
        }
        let catalog = Catalog([("sys.databases", ActivityRows(columns: columns, rows: [
            row("hr", opens: 0), row("master", system: 1), row("old", state: 6, "OFFLINE", opens: 0), row("shop", owned: 1),
        ]))])
        #expect(try await Self.dialect.databases(of: Self.app, catalog, scope: Self.onServer) == [
            LoginDatabase("hr", obstacle: .closed), LoginDatabase("master", isSystem: true),
            LoginDatabase("old", obstacle: .notOnline("OFFLINE")), LoginDatabase("shop", isOwned: true),
        ])
        #expect(try await Self.dialect.databases(of: nil, Catalog(), scope: Self.onAzure) == [LoginDatabase("shop")])
    }

    /// The user is found by the identifier it shares with the login, so it
    /// can have another name.
    @Test func theUserOfALoginComesWithItsRoles() async throws {
        func answer(_ rows: [[BerryValue]]) -> Catalog {
            Catalog([("database_principals", ActivityRows(columns: ["kind", "name", "role", "flag"], rows: rows))])
        }
        let roles: [[BerryValue]] = [
            [.text("role"), .text("db_datareader"), .null, .int(1)], [.text("role"), .text("staff"), .null, .int(0)],
        ]
        let found = try await Self.dialect.content(of: "shop", for: Self.app, answer(roles + [
            [.text("sees"), .text(""), .null, .int(1)],
            [.text("user"), .text("app_user"), .text("db_datareader"), .int(0)], [.text("user"), .text("app_user"), .text("staff"), .int(0)],
        ]), scope: Self.onServer)
        #expect(found.user == DatabaseUser(database: "shop", name: "app_user", roles: ["db_datareader", "staff"]))
        #expect(found.roles == ["db_datareader", "staff"])
        #expect(found.missingPrivilege == nil)

        // The server hides users without a word, so "none" is not known.
        let hidden = try await Self.dialect.content(
            of: "shop", for: Self.app, answer(roles + [[.text("sees"), .text(""), .null, .int(0)]]), scope: Self.onServer
        )
        #expect(hidden.user == nil && hidden.missingPrivilege == "VIEW DEFINITION")

        let owner = try await Self.dialect.content(of: "shop", for: Self.app, answer([
            [.text("sees"), .text(""), .null, .int(1)], [.text("user"), .text("dbo"), .text("db_owner"), .int(1)],
        ]), scope: Self.onServer)
        #expect(owner.user?.isOwner == true)
    }

    // MARK: Statements

    /// Every name is quoted twice over: in its statement, and with the
    /// statement in the string that runs in the other database.
    @Test func namesStayNames() {
        let login = AccountName("o'd]d"), database = "sh]o'p"
        #expect(Self.dialect.statements(opening: database, for: login, user: nil, roles: ["sta]ff", "db_datareader"]) == [
            "EXEC [sh]]o'p].sys.sp_executesql N'CREATE USER [o''d]]d] FOR LOGIN [o''d]]d]'",
            "EXEC [sh]]o'p].sys.sp_executesql N'ALTER ROLE [db_datareader] ADD MEMBER [o''d]]d]'",
            "EXEC [sh]]o'p].sys.sp_executesql N'ALTER ROLE [sta]]ff] ADD MEMBER [o''d]]d]'",
        ])
        #expect(Self.dialect.dropStatement(for: DatabaseUser(database: database, name: login.name))
            == "EXEC [sh]]o'p].sys.sp_executesql N'DROP USER [o''d]]d]'")
        #expect(Self.dialect.reconnectStatement(for: AccountName("old", database: database), to: login)
            == "EXEC [sh]]o'p].sys.sp_executesql N'ALTER USER [old] WITH LOGIN = [o''d]]d]'")
        #expect(Self.dialect.reconnectStatement(for: AccountName("old"), to: login) == nil)
    }

    /// Only what differs is sent, for the user under its own name.
    @Test func onlyTheDifferenceIsSent() {
        let user = DatabaseUser(database: "shop", name: "app_user", roles: ["db_datareader", "staff"])
        #expect(Self.dialect.statements(opening: "shop", for: Self.app, user: user, roles: ["staff", "audit"]) == [
            "EXEC [shop].sys.sp_executesql N'ALTER ROLE [audit] ADD MEMBER [app_user]'",
            "EXEC [shop].sys.sp_executesql N'ALTER ROLE [db_datareader] DROP MEMBER [app_user]'",
        ])
        let same = DatabaseUserDesign(database: "shop", user: user, roles: ["staff", "db_datareader"])
        #expect(LoginPlan.opening([same], for: Self.app, dialect: Self.dialect).isEmpty)
    }

    private static let design = UserDesign(username: "app", password: password)
    private static let twoDatabases = [
        DatabaseUserDesign(database: "shop", roles: ["db_datareader"]), DatabaseUserDesign(database: "audit"),
    ]

    @Test func theLoginComesFirstAndItsPasswordIsMasked() {
        let plan = Self.design.loginPlan(opening: Self.twoDatabases, dialect: Self.dialect, scope: Self.onServer)
        #expect(plan.subjects == [.account, .database("shop"), .database("audit")])
        #expect(plan.statements == [
            "CREATE LOGIN [app] WITH PASSWORD = '\(SQLSecretRedactor.mask)'",
            "EXEC [shop].sys.sp_executesql N'CREATE USER [app] FOR LOGIN [app]'",
            "EXEC [shop].sys.sp_executesql N'ALTER ROLE [db_datareader] ADD MEMBER [app]'",
            "EXEC [audit].sys.sp_executesql N'CREATE USER [app] FOR LOGIN [app]'",
        ])
    }

    /// No login and no server role, which Azure SQL Database refuses outside
    /// `master`.
    @Test func onAzureTheUserIsMadeInTheDatabase() {
        let plan = Self.design.loginPlan(opening: Self.twoDatabases, dialect: Self.dialect, scope: Self.onAzure)
        #expect(plan.subjects == [.account])
        #expect(plan.statements == [
            "CREATE USER [app] WITH PASSWORD = '\(SQLSecretRedactor.mask)'", "ALTER ROLE [db_datareader] ADD MEMBER [app]",
        ])
    }

    @Test func theLoginIsDroppedBeforeItsUsers() throws {
        let users = [
            DatabaseUser(database: "shop", name: "app_user"), DatabaseUser(database: "own", name: "dbo", isOwner: true),
        ]
        let plan = try #require(LoginPlan.dropping(AccountInfo(Self.app), users: users, dialect: Self.dialect))
        #expect(plan.statements == ["DROP LOGIN [app]", "EXEC [shop].sys.sp_executesql N'DROP USER [app_user]'"])
        #expect(LoginPlan.dropping(AccountInfo(Self.app, isPermanent: true), users: users, dialect: Self.dialect) == nil)
    }

    // MARK: Running it

    private func session(
        _ replies: [RecordedConnection.Reply] = [], isReadOnly: Bool = false, recordHistory: Bool = false
    ) -> (Session, RecordedConnection) {
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(Self.dialect.transactions)] + replies
        )
        let session = Session(
            id: UUID(), profileID: UUID(), protection: ConnectionProtection(isReadOnly: isReadOnly),
            config: ConnectionConfig(driver: .sqlserver, name: "Shop", database: "master"), connection: connection,
            capabilities: Capabilities(transactions: true, userManagement: true), dialect: Self.dialect,
            driverDisplayName: "SQL Server", tunnel: nil, recordHistory: recordHistory
        )
        return (session, connection)
    }

    private static func changes(_ connection: RecordedConnection) -> [String] {
        connection.statements.filter { $0.hasPrefix("CREATE LOGIN") || $0.hasPrefix("DROP LOGIN") || $0.hasPrefix("EXEC") }
    }

    /// The acceptance rule of a half finished creation: the login stays, the
    /// other database is opened, and the one that failed is named.
    @Test func aRefusedDatabaseTakesNothingElseDown() async throws {
        let refused = DriverError.queryFailed(message: "User, group, or role 'app' already exists", code: 15023)
        let (session, connection) = self.session([.fails("EXEC [shop].sys.sp_executesql N'CREATE USER", with: refused)])
        let plan = Self.design.loginPlan(opening: Self.twoDatabases, dialect: Self.dialect, scope: Self.onServer)
        let outcome = try #require(try await plan.apply(on: session, presenter: RecordingPrompter(.typeExpectedName)))
        #expect(outcome.done == [.account, .database("audit")])
        #expect(outcome.failures.map(\.database) == ["shop"])
        #expect(outcome.failures.first?.mayBeDone == false)
        #expect(outcome.notSent.isEmpty && !outcome.isComplete)
        // The role is not given to a user that is not there.
        #expect(!Self.changes(connection).contains { $0.contains("ALTER ROLE") })
    }

    @Test func aRefusedLoginSendsNothingElse() async throws {
        let (session, connection) = self.session([.fails("CREATE LOGIN")])
        let plan = Self.design.loginPlan(opening: Self.twoDatabases, dialect: Self.dialect, scope: Self.onServer)
        await #expect(throws: (any Error).self) { _ = try await plan.apply(on: session, presenter: nil) }
        #expect(Self.changes(connection).count == 1)
    }

    /// The login may be there although the statement failed, which is another
    /// thing than a refusal.
    @Test func aLoginWithoutAnAnswerIsNotRefused() async throws {
        let (session, connection) = self.session([.fails("CREATE LOGIN", with: DriverError.connectionLost("reset by peer"))])
        let plan = Self.design.loginPlan(opening: Self.twoDatabases, dialect: Self.dialect, scope: Self.onServer)
        await #expect(throws: LoginPlan.Unanswered.self) { _ = try await plan.apply(on: session, presenter: nil) }
        #expect(Self.changes(connection).count == 1)
    }

    /// Nothing further would arrive, and what was on its way can have been
    /// done.
    @Test func aLostConnectionEndsTheRun() async throws {
        let (session, connection) = self.session([.fails("EXEC [audit]", with: DriverError.connectionLost("reset by peer"))])
        let designs = ["audit", "shop", "stock"].map { DatabaseUserDesign(database: $0) }
        let plan = LoginPlan.opening(designs, for: Self.app, dialect: Self.dialect)
        let outcome = try #require(try await plan.apply(on: session, presenter: nil))
        #expect(outcome.done.isEmpty)
        #expect(outcome.failures.map(\.mayBeDone) == [true])
        #expect(outcome.notSent == ["shop", "stock"])
        #expect(!Self.changes(connection).contains { $0.contains("[shop]") })
    }

    @Test func aReadOnlyConnectionRefusesBeforeItAsks() async throws {
        let (session, connection) = self.session(isReadOnly: true)
        let prompter = RecordingPrompter(.typeExpectedName)
        let plan = LoginPlan.opening(Self.twoDatabases, for: Self.app, dialect: Self.dialect)
        #expect(try await plan.apply(on: session, presenter: prompter) == nil)
        #expect(prompter.prompts.isEmpty)
        #expect(Self.changes(connection).isEmpty)
    }

    /// One question for the login and all its users, with the name to type.
    @Test func droppingAsksOnceForTheNameOfTheLogin() async throws {
        let (session, connection) = self.session()
        let users = [DatabaseUser(database: "shop", name: "app_user")]
        let plan = try #require(LoginPlan.dropping(AccountInfo(Self.app), users: users, dialect: Self.dialect))
        let declining = RecordingPrompter(.decline)
        #expect(try await plan.apply(on: session, presenter: declining) == nil)
        #expect(declining.prompts.map(\.level) == [.typedConfirm(objectName: "app", reason: .dropAccount)])
        #expect(Self.changes(connection).isEmpty)

        #expect(try await plan.apply(on: session, presenter: RecordingPrompter(.typeExpectedName))?.isComplete == true)
        #expect(Self.changes(connection) == plan.statements)
    }

    @Test func thePasswordStaysOutOfTheHistory() async throws {
        let (session, connection) = self.session(recordHistory: true)
        let plan = Self.design.loginPlan(opening: Self.twoDatabases, dialect: Self.dialect, scope: Self.onServer)
        let kept = try await RecordedHistory.statements(of: session, atLeast: plan.statements.count) {
            let outcome = try await plan.apply(on: session, presenter: nil)
            #expect(outcome?.isComplete == true)
        }.map(\.sql)
        #expect(!kept.contains { $0.contains(Self.password) })
        #expect(kept.contains { $0.contains("CREATE USER [app]") })
        #expect(connection.statements.contains { $0.contains(Self.password) })
    }
}
