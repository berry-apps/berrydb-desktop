import BerryDriverKit
import BerryDriverSQLServer
import SwiftUI
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryUI

/// The screens about a login of SQL Server: which databases they read and
/// when, what they plan, and what they say when only a part was done.
@MainActor
@Suite("Logins: the sheets", .serialized)
struct LoginDatabasesModelTests {
    /// A server from a script. It keeps what was asked, and what was sent
    /// changes its users.
    private final class Server: Sendable {
        let databases: [LoginDatabase]
        let users: Mutex<[String: DatabaseUser]>
        let hidden: Set<String>
        let asked = Mutex<[String]>([])
        let sent = Mutex<[[String]]>([])
        /// What the next run ends in, a complete one when it is nil.
        let answer = Mutex<(@Sendable () throws -> LoginPlan.Outcome?)?>(nil)

        init(_ databases: [LoginDatabase], users: [DatabaseUser] = [], hidden: Set<String> = []) {
            self.databases = databases
            self.users = Mutex(users.reduce(into: [:]) { $0[$1.database] = $1 })
            self.hidden = hidden
        }

        func content(_ database: String) -> LoginDatabaseContent {
            asked.withLock { $0.append(database) }
            return LoginDatabaseContent(
                user: users.withLock { $0[database] }, roles: ["db_datareader", "db_datawriter", "db_owner", "staff"],
                missingPrivilege: hidden.contains(database) ? "VIEW DEFINITION" : nil
            )
        }

        func run(_ plan: LoginPlan) throws -> LoginPlan.Outcome? {
            sent.withLock { $0.append(plan.statements) }
            if let answer = answer.withLock({ $0 }) { return try answer() }
            return LoginPlan.Outcome(done: plan.subjects)
        }

        func source(_ product: AccessScope.Product = .sqlServer) -> LoginDatabasesSource {
            LoginDatabasesSource(
                dialect: SQLServerDialect(), scope: AccessScope(reader: AccountName("sa"), database: "shop", product: product),
                databases: { _ in self.databases }, content: { database, _ in self.content(database) }, send: { try self.run($0) }
            )
        }
    }

    private static let app = AccountInfo(AccountName("app"))
    private static let password = "hunter2-Berry"
    private static let design = UserDesign(username: "app", password: password)

    /// One database for each thing that can be so.
    private static func company() -> Server {
        Server([
            LoginDatabase("audit"), LoginDatabase("hr", obstacle: .closed), LoginDatabase("master", isSystem: true),
            LoginDatabase("old", obstacle: .notOnline("OFFLINE")), LoginDatabase("secret"), LoginDatabase("shop"),
        ], users: [DatabaseUser(database: "shop", name: "app_user", roles: ["db_datareader"])], hidden: ["secret"])
    }

    // MARK: Reading

    @Test func eachDatabaseIsAskedOnceAndTheOthersAreNamed() async {
        let server = Self.company(), model = LoginDatabasesModel(login: Self.app.name, source: server.source())
        await model.read()
        #expect(server.asked.withLock { $0 } == ["audit", "master", "secret", "shop"])
        #expect(model.opened.map(\.id) == ["shop"])
        #expect(model.opened.map(LoginText.user) == [L("As “\("app_user")”") + " · db_datareader"])
        #expect(model.unchecked.map(\.id) == ["hr", "old", "secret"])
        #expect(model.unchecked.compactMap(LoginText.unchecked) == [
            L("Not checked: this connection's account cannot open it."), L("Not checked: it is not online (\("OFFLINE"))."),
            L("Not certain: without \("VIEW DEFINITION") the server hides its users."),
        ])
        let progress = model.progress
        #expect(progress.read == 4 && progress.total == 4)
        // The server's own databases are nothing to choose.
        #expect(model.choosable.map(\.id) == ["audit", "hr", "old", "secret", "shop"])
    }

    /// For a new login only the roles of a database come back.
    @Test func aNewLoginAsksOnlyWhatIsChosen() async {
        let server = Self.company(), model = LoginDatabasesModel(login: nil, source: server.source())
        await model.read()
        #expect(model.choosable.count == 5)
        #expect(server.asked.withLock { $0 }.isEmpty)
        #expect(model.plan(for: Self.design).subjects == [.account])
    }

    private func users(
        of server: Server, _ accounts: [AccountInfo], in memberships: [RoleMembership] = [], grants: [AccessGrant] = []
    ) -> DatabaseUsersSource {
        let scope = AccessScope(reader: AccountName("sa"), database: "shop", product: .sqlServer)
        return DatabaseUsersSource(
            place: DatabaseUsersSource.Place(sessionID: UUID(), database: "shop"),
            accounts: { AccountListing(scope: scope, accounts: accounts) },
            access: { account, _ in
                AccessResolver(scope: scope, rules: SQLServerDialect().accessRules, accounts: accounts, memberships: memberships)
                    .access(of: account, grants: grants)
            },
            tableAccess: { _, _ in [] }, logins: { _ in server.source() }
        )
    }

    /// The last acceptance rule: the logins are there before any database is
    /// asked, and then only for the one that is chosen.
    @Test func twoHundredDatabasesAreReadForTheChosenLoginAlone() async throws {
        let server = Server((0..<200).map { LoginDatabase("db\($0)") }, users: [DatabaseUser(database: "db7", name: "app")])
        let role = AccountInfo(AccountName("dbcreator"), kind: .role, canSignIn: false)
        let orphan = AccountInfo(AccountName("old", database: "shop"), kind: .databaseUser(orphaned: true), canSignIn: false)
        let model = DatabaseUsersModel()
        model.load(from: users(of: server, [Self.app, role, orphan]))
        await model.waitForReads()
        #expect(model.listing?.accounts.count == 3)
        #expect(server.asked.withLock { $0 }.isEmpty)

        model.select(Self.app.name)
        await model.waitForReads()
        #expect(server.asked.withLock { $0 }.count == 200)
        #expect(try #require(model.databases).opened.map(\.id) == ["db7"])
        // Neither a role nor a user of one database is a login.
        for name in [role.name, orphan.name] {
            model.select(name)
            await model.waitForReads()
            #expect(model.databases == nil)
        }
        #expect(server.asked.withLock { $0 }.count == 200)
        #expect(model.reconnection(of: orphan) != nil && model.reconnection(of: Self.app) == nil)
    }

    // MARK: Making a login

    private func newLogin(_ server: Server) async -> LoginDatabasesModel {
        let model = LoginDatabasesModel(login: nil, source: server.source())
        await model.read()
        for name in ["audit", "secret"] {
            model.setOpen(name, true)
            await model.readContent(of: name)
        }
        model.setRole("db_datareader", true, in: "audit")
        return model
    }

    /// The login is there, one database is not: exactly that is said, and
    /// only the missing part is sent again.
    @Test func theMissingPartIsSentAgain() async throws {
        let server = Self.company(), model = await newLogin(server)
        #expect(model.plan(for: Self.design).subjects == [.account, .database("audit"), .database("secret")])
        server.answer.withLock {
            $0 = {
                let refused = DriverError.queryFailed(message: "the database is read-only", code: 3906)
                return LoginPlan.Outcome(done: [.account, .database("secret")], failures: [LoginPlan.Failure(database: "audit", error: refused)])
            }
        }
        #expect(await !model.create(Self.design))
        #expect(model.login == Self.app.name && model.isIncomplete && model.hasSent)
        let said = model.report.map(\.text)
        #expect(said.first == L("The login “\("app")” was created and can sign in, but not every database was opened to it."))
        #expect(said.contains(L("Done in: \("secret")")))
        #expect(said.contains { $0.contains("“audit”") && $0.contains("the database is read-only") })

        // The sheet of a login that is there reads again and keeps the rest
        // of what was chosen.
        server.answer.withLock { $0 = nil }
        await model.read()
        let missing = try #require(model.plan)
        #expect(missing.subjects == [.database("audit")])
        #expect(missing.statements.contains("EXEC [audit].sys.sp_executesql N'ALTER ROLE [db_datareader] ADD MEMBER [app]'"))
        await model.apply()
        #expect(server.sent.withLock { $0.last } == missing.statements)
        #expect(!model.isIncomplete && !model.canApply)
        #expect(server.sent.withLock { $0 }.joined().allSatisfy { !$0.contains(Self.password) })
    }

    /// Nothing was made, so the sheet stays where it is, and the password is
    /// not in what the server says.
    @Test func aRefusedLoginIsStillToBeMade() async {
        let server = Self.company(), model = await newLogin(server), password = Self.password
        server.answer.withLock {
            $0 = { throw DriverError.queryFailed(message: "Password validation failed near '\(password)'", code: 15118) }
        }
        #expect(await !model.create(Self.design))
        #expect(model.login == nil && model.report.map(\.weight) == [.stop])
        #expect(model.report.first?.text.contains("Password validation failed") == true)
        #expect(model.report.first?.text.contains(password) == false)
        #expect(model.plan(for: Self.design).subjects.count == 3)
    }

    @Test func aLoginWithoutAnAnswerMayBeThere() async {
        let server = Self.company(), model = await newLogin(server)
        server.answer.withLock { $0 = { throw LoginPlan.Unanswered(error: DriverError.connectionLost("reset by peer")) } }
        #expect(await !model.create(Self.design))
        #expect(model.login == nil && model.hasSent && model.report.map(\.weight) == [.warning])
        #expect(model.report.first?.text.contains("reset by peer") == true)
    }

    @Test func aDeclinedQuestionLeavesEverythingAsItWas() async {
        let server = Self.company(), model = await newLogin(server)
        server.answer.withLock { $0 = { nil } }
        #expect(await !model.create(Self.design))
        #expect(model.login == nil && model.report.isEmpty && !model.hasSent)
    }

    /// The account is made in the only database there is.
    @Test func azureOffersTheDatabaseOfTheConnection() async {
        let server = Server([LoginDatabase("shop")])
        let model = LoginDatabasesModel(login: nil, source: server.source(.azureSQLDatabase))
        await model.read()
        #expect(model.makesUsersWithoutLogin)
        model.setRole("db_datareader", true, in: "shop")
        #expect(model.plan(for: Self.design).statements == [
            "CREATE USER [app] WITH PASSWORD = '\(SQLSecretRedactor.mask)'", "ALTER ROLE [db_datareader] ADD MEMBER [app]",
        ])
        #expect(await model.create(Self.design))
    }

    // MARK: A login that is there

    /// Only roles change for a user that is there, under its own name.
    @Test func theRolesOfAUserAreChanged() async throws {
        let server = Self.company(), model = LoginDatabasesModel(login: Self.app.name, source: server.source())
        await model.read()
        let shop = try #require(model.rows.first { $0.id == "shop" })
        #expect(!model.canOpen(shop) && shop.canChange)
        #expect(!model.canApply)
        model.setRole("staff", true, in: "shop")
        #expect(model.plan?.statements == ["EXEC [shop].sys.sp_executesql N'ALTER ROLE [staff] ADD MEMBER [app_user]'"])
        model.setRole("staff", false, in: "shop")
        #expect(!model.canApply)
        // What cannot be opened cannot be chosen.
        for row in model.rows where ["hr", "old"].contains(row.id) { #expect(!model.canOpen(row)) }
    }

    /// Only what is taken away from oneself is a warning.
    @Test func losingOnesOwnRoleIsAWarning() async {
        let server = Self.company()
        for (login, isOwn) in [("sa", true), ("app", false)] {
            let model = LoginDatabasesModel(login: AccountName(login), source: server.source())
            await model.read()
            #expect(model.isOwn == isOwn)
            model.setRole("staff", true, in: "shop")
            #expect(!model.takesFromReader)
            model.setRole("db_datareader", false, in: "shop")
            #expect(model.takesFromReader == isOwn)
        }
    }

    @Test func droppingNamesTheUsersThatStay() async {
        let server = Self.company(), model = LoginDatabasesModel(login: Self.app.name, source: server.source())
        await model.read()
        #expect(model.leftBehind.map(\.name) == ["app_user"])
        #expect(model.dropPlan(of: Self.app)?.statements == ["DROP LOGIN [app]"])
        model.dropsUsers = true
        #expect(model.dropPlan(of: Self.app)?.subjects == [.account, .database("shop")])
        server.answer.withLock {
            $0 = {
                let owns = DriverError.queryFailed(message: "The database principal owns a schema", code: 15138)
                return LoginPlan.Outcome(done: [.account], failures: [LoginPlan.Failure(database: "shop", error: owns)])
            }
        }
        #expect(await !model.drop(Self.app))
        #expect(model.isDropped)
        #expect(model.report.map(\.text).first == L("The login “\("app")” was dropped."))
        #expect(model.report.last?.text.contains("The database principal owns a schema") == true)
    }

    @Test func theOwnerOfADatabaseIsNamed() async {
        let owner = DatabaseUser(database: "shop", name: "dbo", roles: ["db_owner"], isOwner: true)
        let server = Server([LoginDatabase("shop", isOwned: true)], users: [owner])
        let model = LoginDatabasesModel(login: Self.app.name, source: server.source())
        await model.read()
        #expect(model.owned == ["shop"] && model.leftBehind.isEmpty)
        #expect(model.rows.map(\.canChange) == [false])
        #expect(model.opened.map(LoginText.user) == [L("Owner of the database")])
    }

    // MARK: A user without its login

    private static let accounts = [
        app, AccountInfo(AccountName("old")), AccountInfo(AccountName(#"CORP\ann"#), kind: .windowsUser),
        AccountInfo(AccountName("staff"), kind: .role, canSignIn: false),
    ]

    @Test func aLoginOfTheSameNameIsOfferedFirst() async {
        let server = Server([LoginDatabase("shop")])
        let model = UserReconnectModel(user: AccountName("OLD", database: "shop"), accounts: Self.accounts, source: server.source())
        #expect(model.logins.map(\.name) == ["app", "old"])
        #expect(model.choice?.name == "old")
        #expect(!model.canApply)
        await model.check()
        #expect(model.canApply)
        #expect(await model.apply())
        #expect(server.sent.withLock { $0 } == [["EXEC [shop].sys.sp_executesql N'ALTER USER [OLD] WITH LOGIN = [old]'"]])
    }

    /// The server allows a login one user in a database.
    @Test func aLoginWithAUserThereIsNotOffered() async {
        let server = Self.company()
        let model = UserReconnectModel(user: AccountName("old", database: "shop"), accounts: Self.accounts, source: server.source())
        model.choice = Self.app.name
        await model.check()
        #expect(!model.canApply)
        #expect(await !model.apply())
        #expect(server.sent.withLock { $0 }.isEmpty)
    }

    // MARK: Pictures

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let options = SQLServerDialect().grantOptions()
        func designer(_ model: LoginDatabasesModel) -> UserDesignerSheet {
            UserDesignerSheet(
                session: nil, driver: .sqlserver, grantOptions: options, preview: { _ in [] }, rejection: { _ in nil },
                databases: model, onApply: { _ in nil }, onClose: {}
            )
        }
        let tall = CGSize(width: 480, height: 680), wide = CGSize(width: 560, height: 620)
        try await ViewSnapshot.write("login-new", size: tall, designer(await newLogin(Self.company())))
        let azure = LoginDatabasesModel(login: nil, source: Server([LoginDatabase("shop")]).source(.azureSQLDatabase))
        try await ViewSnapshot.write("login-new-azure", size: tall, looks: [.light], designer(azure))

        let server = Self.company(), partial = await newLogin(server)
        server.answer.withLock {
            $0 = {
                let refused = DriverError.queryFailed(message: "The database “audit” is read-only.", code: 3906)
                return LoginPlan.Outcome(done: [.account, .database("secret")], failures: [LoginPlan.Failure(database: "audit", error: refused)])
            }
        }
        _ = await partial.create(Self.design)
        try await ViewSnapshot.write("login-databases-partial", size: wide, LoginDatabasesSheet(session: nil, model: partial, onClose: {}))

        let dropped = LoginDatabasesModel(login: Self.app.name, source: Self.company().source())
        dropped.dropsUsers = true
        try await ViewSnapshot.write(
            "login-drop", size: CGSize(width: 520, height: 560), LoginDropSheet(session: nil, account: Self.app, model: dropped, onClose: {})
        )
        let reconnection = UserReconnectModel(
            user: AccountName("old", database: "shop"), accounts: Self.accounts, source: Server([LoginDatabase("shop")]).source()
        )
        try await ViewSnapshot.write(
            "user-reconnect", size: CGSize(width: 480, height: 340), looks: [.light],
            UserReconnectSheet(session: nil, model: reconnection, onClose: {})
        )

        // As in `company()`, where the login is a user of the open database.
        let user = AccountName("app_user", database: "shop"), reading = AccountName("db_datareader", database: "shop")
        let model = DatabaseUsersModel()
        model.load(from: users(
            of: Self.company(), Self.accounts, in: [RoleMembership(Self.app.name, in: user), RoleMembership(user, in: reading)],
            grants: [AccessGrant(reading, ["SELECT"], on: AccessObject(.database, database: "shop"))]
        ))
        await model.waitForReads()
        model.select(Self.app.name)
        await model.waitForReads()
        try await ViewSnapshot.write("users-login", size: CGSize(width: 980, height: 620), UserManagementView(
            session: nil, model: model, driver: .sqlserver, grantOptions: options, tables: [], onReload: {}, onDrop: { _ in nil },
            passwordChange: { _, _ in nil }, accessChange: { _, _ in nil }, designPreview: { _ in [] }, designRejection: { _ in nil },
            onCreate: { _ in nil }, onClose: {}
        ))
    }
}
