import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryDriverMySQL
@testable import BerryDriverPostgres

/// The new password of an account: what each engine is sent, what anybody
/// may see of it, and what is said when no answer comes.
@Suite("Password change")
struct PasswordChangeTests {
    /// Answers with prepared rows and keeps what it was asked.
    private actor Catalog: ActivityQuerying {
        private(set) var statements: [String] = []
        private let answers: [(String, ActivityRows)]

        init(_ answers: [(String, ActivityRows)]) { self.answers = answers }

        func rows(_ statement: String) async throws -> ActivityRows {
            statements.append(statement)
            return answers.first { statement.contains($0.0) }?.1 ?? ActivityRows(columns: [], rows: [])
        }
    }

    struct Case: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let dialect: any PasswordChanging
        let driver: DriverID
        let product: AccessScope.Product
        let account: AccountName
        let method: PasswordMethod
    }

    static let new = "new-hunter2", current = "old-hunter1"

    /// Every way a statement of this app can carry a password.
    static let cases: [Case] = {
        // The mode of a session whose backslashes escape, as it is by default.
        let mysql = MySQLDialect(noBackslashEscapes: false)
        let ann = AccountName("o'ann", host: "10.1.%"), role = AccountName("o'ann"), user = AccountName("o'ann", database: "shop")
        return [
            Case(testDescription: "PostgreSQL SCRAM", dialect: PostgresDialect(), driver: .postgres, product: .postgres(version: 170_000),
                 account: role, method: PasswordMethod(.scramSHA256(iterations: 4096))),
            Case(testDescription: "PostgreSQL MD5", dialect: PostgresDialect(), driver: .postgres, product: .postgres(version: 90_600),
                 account: role, method: PasswordMethod(.md5)),
            Case(testDescription: "MySQL", dialect: mysql, driver: .mysql, product: .mysql(matchesWildcards: true),
                 account: ann, method: PasswordMethod(.plain, plugin: "caching_sha2_password", needsCurrent: true)),
            Case(testDescription: "MariaDB hash", dialect: mysql, driver: .mysql, product: .mariadb,
                 account: ann, method: PasswordMethod(.nativeHash)),
            Case(testDescription: "MariaDB password", dialect: mysql, driver: .mysql, product: .mariadb,
                 account: ann, method: PasswordMethod(.plain)),
            Case(testDescription: "SQL Server login", dialect: SQLServerDialect(), driver: .sqlserver, product: .sqlServer,
                 account: role, method: PasswordMethod(.plain, needsCurrent: true)),
            Case(testDescription: "SQL Server user", dialect: SQLServerDialect(), driver: .sqlserver, product: .azureSQLDatabase,
                 account: user, method: PasswordMethod(.plain)),
        ]
    }()

    /// History, the confirmation, an error that quotes the statement and the
    /// preview hold neither password, whatever the engine.
    @Test(arguments: cases)
    func noPasswordIsSeenAnywhere(of one: Case) throws {
        let account = AccountInfo(one.account), scope = AccessScope(reader: AccountName("me"), product: one.product)
        let sql = try #require(try one.dialect.passwordStatement(
            for: account, password: Self.new, current: Self.current, method: one.method, scope: scope
        ))
        let change = try #require(try PasswordChange(account: account, scope: scope, method: one.method, dialect: one.dialect))
        let isHashed = one.method.value != .plain
        #expect(sql.contains(Self.new) != isHashed)
        #expect(sql.contains(Self.current) == one.method.needsCurrent)

        let error = SQLSecretRedactor.redact(message: "syntax error near '\(sql)'", of: [sql], driver: one.driver)
        let shown = DangerGuard.classify(sql, driver: one.driver)
        let seen = [SQLSecretRedactor.redact(sql, driver: one.driver), change.preview, error] + shown.map(\.display)
        for text in seen {
            #expect(!text.contains("hunter"), "\(text)")
            #expect(!text.contains("'x'"), "\(text)")
            #expect(text.contains(SQLSecretRedactor.mask), "\(text)")
        }
        #expect(shown.map(\.effect) == [.privilege])
        // A verifier or a hash is enough to guess the password from.
        if isHashed {
            let secret = try #require(sql.split(separator: "'").last.map(String.init))
            #expect(secret.count > 30)
            for text in seen { #expect(!text.contains(secret), "\(text)") }
        }
    }

    // MARK: What each engine is sent

    /// The conversation of RFC 7677 section 3: its salt and password give
    /// these keys, with which the proof printed there can be recomputed.
    @Test func aVerifierHoldsTheKeysOfThePublishedExample() throws {
        let salt = try #require(Data(base64Encoded: "W22ZaJ0SNY7soEsUEjb6gQ=="))
        #expect(
            try PostgresPassword.verifier(for: "pencil", iterations: 4096, salt: salt)
                == "SCRAM-SHA-256$4096:W22ZaJ0SNY7soEsUEjb6gQ==$"
                + "WG5d8oPm3OtcPnkdi4Uo7BkeZkBFzpcXkuLmtbsT4qY=:wfPLwcE6nTWhTAmQ7tl2KeoiWGPlZqQxSrmfPwDl2dU="
        )
        #expect(PostgresPassword.newSalt().count == 16)
        #expect(PostgresPassword.newSalt() != PostgresPassword.newSalt())
    }

    /// U+2163 is `IV` once it is prepared, and a password of which nothing
    /// is left is taken as it was typed.
    @Test func aVerifierIsMadeFromThePreparedPassword() throws {
        let salt = Data(repeating: 7, count: 16)
        func verifier(_ password: String) throws -> String {
            try PostgresPassword.verifier(for: password, iterations: 2, salt: salt)
        }
        #expect(try verifier("\u{2163}") == verifier("IV"))
        #expect(try verifier("\u{00AD}") != verifier(""))
    }

    /// Of a task that is cancelled already, so that no clock decides.
    @Test func aCancelledTaskEndsTheCalculationOfAVerifier() async {
        await #expect(throws: CancellationError.self) {
            try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                _ = try PostgresPassword.verifier(for: "pencil", iterations: 4096)
            }.value
        }
    }

    @Test func hashesAreThoseTheServersStore() {
        #expect(PostgresPassword.md5("pencil", username: "user") == "md520c46e3762c864548e296b33c3406aa9")
        // The value https://mariadb.com/kb/en/password/ would give for it.
        #expect(MySQLDialect.nativeHash("pencil") == "*7614BE58636C810A9D8970A50B3B2A78450413E4")
    }

    @Test func postgresIsAskedHowItStoresPasswords() async throws {
        let account = AccountInfo(AccountName("app"))
        func method(_ version: Int, _ encryption: String, _ iterations: BerryValue) async throws -> (PasswordMethod, [String]) {
            let answer = ActivityRows(columns: ["encryption", "iterations"], rows: [[.text(encryption), iterations]])
            let catalog = Catalog([("password_encryption", answer)])
            let scope = AccessScope(reader: AccountName("me"), product: .postgres(version: version))
            let found = try await PostgresDialect().passwordMethod(for: account, isOwn: false, catalog, scope: scope)
            return (found, await catalog.statements)
        }
        let (new, asked) = try await method(170_000, "scram-sha-256", .text("20000"))
        #expect(new == PasswordMethod(.scramSHA256(iterations: 20_000)))
        #expect(asked.allSatisfy { $0.contains("scram_iterations") })
        // The setting is not there before version 16, and asking for it fails.
        let (old, askedOld) = try await method(150_000, "scram-sha-256", .null)
        #expect(old == PasswordMethod(.scramSHA256(iterations: 4096)))
        #expect(!askedOld.contains { $0.contains("scram_iterations") })
        #expect(try await method(140_000, "md5", .null).0 == PasswordMethod(.md5))
        let most = SCRAMKeys.maximumIterations
        #expect(try await method(170_000, "scram-sha-256", .text("\(most)")).0 == PasswordMethod(.scramSHA256(iterations: most)))
        // The setting goes up to the largest 32-bit number.
        for count in [most + 1, Int(Int32.max)] {
            let error = await #expect(throws: DriverError.self) {
                try await method(170_000, "scram-sha-256", .text("\(count)"))
            }
            #expect(error?.errorDescription?.contains(count.formatted()) == true)
        }
        #expect(try await method(90_600, "on", .null).0 == PasswordMethod(.md5))
    }

    /// The account keeps its plugin, and only the chosen host is named.
    @Test func mysqlKeepsThePluginAndTheHost() async throws {
        func statement(plugin: String, needsCurrent: BerryValue, isOwn: Bool, setting: String = "OFF") async throws -> String? {
            let row = ActivityRows(columns: ["plugin", "needs_current"], rows: [[.text(plugin), needsCurrent]])
            let variable = ActivityRows(columns: ["Variable_name", "Value"], rows: [[.text("password_require_current"), .text(setting)]])
            let catalog = Catalog([("FROM mysql.user", row), ("password_require_current", variable)])
            let account = AccountInfo(AccountName("app", host: "10.%"))
            let scope = AccessScope(reader: AccountName("me", host: "%"), product: .mysql(matchesWildcards: true))
            let method = try await MySQLDialect().passwordMethod(for: account, isOwn: isOwn, catalog, scope: scope)
            return MySQLDialect().passwordStatement(for: account, password: "n", current: "c", method: method, scope: scope)
        }
        let sha2 = "ALTER USER `app`@`10.%` IDENTIFIED WITH caching_sha2_password BY 'n'"
        #expect(try await statement(plugin: "caching_sha2_password", needsCurrent: .null, isOwn: false) == sha2)
        #expect(try await statement(plugin: "caching_sha2_password", needsCurrent: .null, isOwn: true) == sha2)
        #expect(try await statement(plugin: "caching_sha2_password", needsCurrent: .null, isOwn: true, setting: "ON") == sha2 + " REPLACE 'c'")
        #expect(try await statement(plugin: "caching_sha2_password", needsCurrent: .text("N"), isOwn: true, setting: "ON") == sha2)
        #expect(
            try await statement(plugin: "mysql_native_password", needsCurrent: .text("Y"), isOwn: true)
                == "ALTER USER `app`@`10.%` IDENTIFIED WITH mysql_native_password BY 'n' REPLACE 'c'"
        )
        // The name of a plugin that is not known here is not written into SQL.
        #expect(try await statement(plugin: "x' BY", needsCurrent: .null, isOwn: false) == "ALTER USER `app`@`10.%` IDENTIFIED BY 'n'")
    }

    @Test func mariaDBGetsAHashUnlessItChecksPasswords() async throws {
        func statement(plugin: String, validates: Bool) async throws -> String? {
            let row = ActivityRows(columns: ["plugin", "needs_current"], rows: [[.text(plugin), .null]])
            let found = ActivityRows(columns: ["found"], rows: [[.int(validates ? 1 : 0)]])
            let catalog = Catalog([("FROM mysql.user", row), ("PASSWORD VALIDATION", found)])
            let account = AccountInfo(AccountName("app", host: "10.%"))
            let scope = AccessScope(reader: AccountName("me", host: "%"), product: .mariadb)
            let method = try await MySQLDialect().passwordMethod(for: account, isOwn: true, catalog, scope: scope)
            return MySQLDialect().passwordStatement(for: account, password: "pencil", current: nil, method: method, scope: scope)
        }
        let hash = "SET PASSWORD FOR `app`@`10.%` = '*7614BE58636C810A9D8970A50B3B2A78450413E4'"
        #expect(try await statement(plugin: "mysql_native_password", validates: false) == hash)
        #expect(try await statement(plugin: "", validates: false) == hash)
        #expect(try await statement(plugin: "mysql_native_password", validates: true) == "SET PASSWORD FOR `app`@`10.%` = PASSWORD('pencil')")
        #expect(try await statement(plugin: "ed25519", validates: false) == "SET PASSWORD FOR `app`@`10.%` = PASSWORD('pencil')")
    }

    /// The server may read an empty host as every host, so nothing is made
    /// for the account that has one.
    @Test func anAccountWithAnEmptyHostGetsNoStatement() {
        let account = AccountInfo(AccountName("app", host: "")), dialect = MySQLDialect()
        for product in [AccessScope.Product.mariadb, .mysql(matchesWildcards: true)] {
            let scope = AccessScope(reader: AccountName("me", host: "%"), product: product)
            for value in [PasswordMethod.Value.plain, .nativeHash] {
                #expect(dialect.passwordStatement(for: account, password: "n", current: nil, method: PasswordMethod(value), scope: scope) == nil)
            }
        }
        #expect(dialect.dropStatement(for: account) == nil)
        #expect(!AccountInfo(AccountName("staff", host: ""), kind: .role).hasEmptyHost)
        #expect(!AccountInfo(AccountName("app")).hasEmptyHost)
    }

    @Test func sqlServerNamesTheOldPasswordOnlyWhereItHasTo() async throws {
        func statement(_ name: AccountName, isOwn: Bool, isFree: Bool) async throws -> (String?, [String]) {
            let catalog = Catalog([("HAS_PERMS_BY_NAME", ActivityRows(columns: ["allowed"], rows: [[.int(isFree ? 1 : 0)]]))])
            let account = AccountInfo(name), scope = AccessScope(reader: AccountName("me"), product: .sqlServer)
            let method = try await SQLServerDialect().passwordMethod(for: account, isOwn: isOwn, catalog, scope: scope)
            let sql = SQLServerDialect().passwordStatement(for: account, password: "n'", current: "c", method: method, scope: scope)
            return (sql, await catalog.statements)
        }
        let changed = "ALTER LOGIN [a]]b] WITH PASSWORD = 'n'''"
        let login = AccountName("a]b")
        let (other, askedForOther) = try await statement(login, isOwn: false, isFree: false)
        #expect(other == changed)
        #expect(askedForOther.isEmpty)
        #expect(try await statement(login, isOwn: true, isFree: true).0 == changed)
        #expect(try await statement(login, isOwn: true, isFree: false).0 == changed + " OLD_PASSWORD = 'c'")
        let (user, askedForUser) = try await statement(AccountName("u", database: "shop"), isOwn: true, isFree: false)
        #expect(user == "ALTER USER [u] WITH PASSWORD = 'n''' OLD_PASSWORD = 'c'")
        #expect(askedForUser.allSatisfy { $0.contains("ALTER ANY USER") })
    }

    /// Accounts that sign in without a password of the server have nothing
    /// to change, and get no sheet.
    @Test(arguments: cases)
    func anAccountWithoutAPasswordGetsNoStatement(of one: Case) throws {
        let scope = AccessScope(reader: AccountName("me"), product: one.product)
        let kinds: [AccountInfo.Kind] = [.role, .databaseUser(orphaned: true)]
        for kind in kinds {
            let account = AccountInfo(one.account, kind: kind)
            #expect(try PasswordChange(account: account, scope: scope, method: one.method, dialect: one.dialect) == nil)
        }
    }

    // MARK: Sending it

    private static func session(
        _ replies: [RecordedConnection.Reply], protection: ConnectionProtection = ConnectionProtection()
    ) -> (Session, RecordedConnection) {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)] + replies)
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: protection.isProduction, protection: protection,
            config: ConnectionConfig(driver: .postgres, name: "Shop", username: "app", password: current, database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, userManagement: true), dialect: PostgresDialect(),
            driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: true
        )
        return (session, connection)
    }

    private static func change(of name: String = "app", reader: String = "admin") throws -> PasswordChange {
        let scope = AccessScope(reader: AccountName(reader), database: "shop", product: .postgres(version: 170_000))
        let method = PasswordMethod(.scramSHA256(iterations: 2))
        return try #require(try PasswordChange(account: AccountInfo(AccountName(name)), scope: scope, method: method, dialect: PostgresDialect()))
    }

    /// The password is that of the account that signed in, whichever role
    /// its sessions act as.
    @Test func theAccountThatSignedInIsOnesOwn() async throws {
        let row = ActivityRows(
            columns: ["reader", "sign_in", "database", "version"], rows: [[.text("owner"), .text("app"), .text("shop"), .text("170000")]]
        )
        let scope = try await PostgresDialect().accessScope(Catalog([("AS reader", row)]), database: nil)
        #expect(scope.reader == AccountName("owner") && scope.signIn == AccountName("app"))
        let method = PasswordMethod(.scramSHA256(iterations: 2))
        func change(_ name: String) throws -> PasswordChange {
            let account = AccountInfo(AccountName(name))
            return try #require(try PasswordChange(account: account, scope: scope, method: method, dialect: PostgresDialect()))
        }
        #expect(try change("app").isOwn)
        let (session, _) = Self.session([])
        #expect(try await change("owner").apply(Self.new, on: session, presenter: nil))
        #expect(session.config.password == Self.current)
        #expect(try await change("app").apply(Self.new, on: session, presenter: nil))
        #expect(session.config.password == Self.new)
    }

    /// A user that SQL Server keeps in its database has no login.
    @Test func aUserOfTheDatabaseIsOnesOwn() async throws {
        func scope(authentication: Int64) async throws -> AccessScope {
            let row = ActivityRows(
                columns: ["reader", "edition", "db", "own_db", "db_user", "authentication", "sees_server", "sees_db"],
                rows: [[.text("app"), .int(3), .text("shop"), .text("shop"), .text("app"), .int(authentication), .int(1), .int(1)]]
            )
            return try await SQLServerDialect().accessScope(Catalog([("AS reader", row)]), database: "shop")
        }
        #expect(try await scope(authentication: 2).signIn == AccountName("app", database: "shop"))
        #expect(try await scope(authentication: 1).signIn == AccountName("app"))
    }

    @Test func productionIsAskedAboutTheNamedAccount() async throws {
        let (session, connection) = Self.session([], protection: ConnectionProtection(label: .production))
        let declining = RecordingPrompter(.decline)
        #expect(try await Self.change().apply(Self.new, on: session, presenter: declining) == false)
        #expect(!connection.statements.contains { $0.hasPrefix("ALTER") })
        let shown = declining.prompts.flatMap(\.operations).map(\.display)
        #expect(shown == [#"ALTER ROLE "app" WITH PASSWORD '\#(SQLSecretRedactor.mask)'"#])

        #expect(try await Self.change().apply(Self.new, on: session, presenter: RecordingPrompter(.typeExpectedName)))
        #expect(connection.statements.filter { $0.hasPrefix(#"ALTER ROLE "app" WITH PASSWORD 'SCRAM-SHA-256$2:"#) }.count == 1)
    }

    /// Nobody is asked about a change that a read-only connection refuses.
    @Test func aReadOnlyConnectionSendsNothing() async throws {
        let (session, connection) = Self.session([], protection: ConnectionProtection(isReadOnly: true))
        let prompter = RecordingPrompter(.typeExpectedName)
        #expect(try await Self.change().apply(Self.new, on: session, presenter: prompter) == false)
        #expect(prompter.prompts.isEmpty)
        #expect(!connection.statements.contains { $0.hasPrefix("ALTER") })
    }

    @Test func historyHasNeitherThePasswordNorTheVerifier() async throws {
        let (session, _) = Self.session([])
        let change = try Self.change()
        let recorded = try await RecordedHistory.statements(of: session, atLeast: 1) {
            _ = try await change.apply(Self.new, on: session, presenter: nil)
        }
        #expect(recorded.map(\.sql).contains { $0.hasPrefix("ALTER ROLE") })
        for statement in recorded {
            #expect(!statement.sql.contains("hunter") && !statement.sql.contains("SCRAM"), "\(statement.sql)")
        }
    }

    /// The open connection keeps running, and what it opens later signs in
    /// with the new password. That of another account changes nothing here.
    @Test func onesOwnPasswordIsUsedFromThenOn() async throws {
        let (session, _) = Self.session([])
        let copies = [
            session.config.withDatabase("other"), session.config.withApplicationName("BerryDB"),
            session.config.throughTunnel(localPort: 50_000),
        ]
        #expect(try await Self.change(reader: "admin").apply(Self.new, on: session, presenter: nil))
        #expect(copies.map(\.password) == [Self.current, Self.current, Self.current])
        #expect(try await Self.change(reader: "app").apply(Self.new, on: session, presenter: nil))
        #expect(session.config.password == Self.new)
        #expect(copies.map(\.password) == [Self.new, Self.new, Self.new])
    }

    /// After a lost connection the server may have made the change. It is not
    /// sent again, and the old password stays in use here.
    @Test func aLostConnectionLeavesTheOutcomeOpen() async throws {
        let (session, connection) = Self.session([.fails("ALTER ROLE", with: DriverError.connectionLost("the server closed the connection"))])
        let change = try Self.change(reader: "app")
        await #expect(throws: PasswordChange.OutcomeUnknown.self) {
            _ = try await change.apply(Self.new, on: session, presenter: nil)
        }
        #expect(connection.statements.filter { $0.hasPrefix("ALTER") }.count == 1)
        #expect(session.config.password == Self.current)
    }

    /// The server's own words, without the statement it quotes.
    @Test func aRefusalIsShownWithoutTheStatementsSecret() async throws {
        let quoting = DriverError.queryFailed(message: "permission denied to alter role", code: 42501)
        let (session, _) = Self.session([.fails("ALTER ROLE", with: quoting)])
        let change = try Self.change()
        do {
            _ = try await change.apply(Self.new, on: session, presenter: nil)
            Issue.record("The refusal was not reported")
        } catch let DriverError.queryFailed(message, code, _) {
            #expect(message == "permission denied to alter role")
            #expect(code == 42501)
        }
    }

    /// Joined to an open transaction the change would be undone with it,
    /// after it was reported as made.
    @Test func anOpenTransactionIsRefusedBeforeAnybodyIsAsked() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: true, config: ConnectionConfig(driver: .postgres, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, userManagement: true), dialect: PostgresDialect(),
            driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: false
        )
        let change = try Self.change(), prompter = RecordingPrompter(.typeExpectedName)
        await #expect(throws: OpenTransactionRefusal.self) {
            _ = try await change.apply(Self.new, on: session, presenter: prompter)
        }
        #expect(prompter.prompts.isEmpty)
        #expect(!connection.statements.contains { $0.hasPrefix("ALTER") })
    }
}
