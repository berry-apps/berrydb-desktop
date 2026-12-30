import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

@MainActor
@Suite("User access: the Users tab", .serialized)
struct UserAccessModelTests {
    private func model(_ replies: [RecordedConnection.Reply] = UserAccessCatalog.postgres) -> (DatabaseUsersModel, DatabaseUsersSource, RecordedConnection) {
        let connection = RecordedConnection(matching: .contains, replies: replies)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: true, config: UserAccessCatalog.config(),
            connection: connection, capabilities: Capabilities(userManagement: true), dialect: PostgresDialect(),
            driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: false
        )
        var reader = AccountDirectory(connections: UserAccessCatalog.connections(to: connection, named: session.config.name))
        reader.bound = .seconds(600)
        let directory = reader
        let source = DatabaseUsersSource(
            place: DatabaseUsersSource.Place(sessionID: session.id, database: "shop"),
            accounts: { try await directory.accounts(on: session) },
            access: { try await directory.access(of: $0, in: $1, on: session) },
            tableAccess: { try await directory.access(to: $0, in: $1, on: session) }
        )
        return (DatabaseUsersModel(), source, connection)
    }

    private static let elsewhere = DatabaseUsersSource.Place(sessionID: UUID(), database: nil)

    /// The list is there before any access is read, however many tables the
    /// server has.
    @Test func accessIsReadOnlyForAChoice() async throws {
        let (model, source, connection) = self.model()
        model.load(from: source)
        await model.waitForReads()
        #expect(model.listing?.accounts.count == 4)
        #expect(!connection.statements.contains { $0.contains("aclexplode") || $0.contains("pg_auth_members") })

        model.select(AccountName("app"))
        await model.waitForReads()
        let access = try #require(model.access.value)
        #expect(access.objects.contains { $0.object.name == "orders" && $0.effective == ["INSERT", "SELECT", "UPDATE"] })

        model.show(.tables)
        model.select(TableRef(database: "sales", name: "orders"))
        await model.waitForReads()
        #expect(model.tableAccess.value?.map(\.account.name.name) == ["app", "postgres"])
    }

    @Test func systemAccountsAreHiddenUntilAskedFor() async {
        let (model, source, _) = self.model()
        model.load(from: source)
        await model.waitForReads()
        #expect(model.shownAccounts.server.map(\.name.name) == ["app", "postgres", "staff"])
        #expect(model.hiddenSystemCount == 1)
        model.showsSystemAccounts = true
        #expect(model.shownAccounts.server.count == 4)
        model.filter = "PG"
        #expect(model.shownAccounts.server.map(\.name.name) == ["pg_monitor"])
    }

    @Test func aRefusalNamesThePrivilegeInsteadOfAnEmptyList() async {
        let model = DatabaseUsersModel()
        model.load(from: DatabaseUsersSource(
            place: Self.elsewhere,
            accounts: { throw AccessReadRefused(reader: "app@%", privilege: "SELECT ON mysql.*") },
            access: { _, _ in throw DriverError.notConnected }, tableAccess: { _, _ in [] }
        ))
        await model.waitForReads()
        #expect(model.listing == nil)
        #expect(model.loadError == "The server does not let “app@%” read users and privileges. It needs SELECT ON mysql.*.")
    }

    /// An account that is gone after a reload is not kept as chosen.
    @Test func aDroppedAccountIsNoLongerChosen() async {
        let (model, source, _) = self.model()
        model.load(from: source)
        await model.waitForReads()
        model.select(AccountName("app"))
        model.load(from: DatabaseUsersSource(
            place: source.place,
            accounts: { AccountListing(scope: AccessScope(reader: AccountName("postgres"), product: .mariadb), accounts: []) },
            access: source.access, tableAccess: source.tableAccess
        ))
        await model.waitForReads()
        #expect(model.selection == nil)
        #expect(model.access.value == nil)
    }

    /// The model lives as long as the window. An account of the server
    /// before, shown until the next one answers, could be dropped there.
    @Test func anotherConnectionStartsEmpty() async {
        let (model, source, _) = self.model()
        model.load(from: source)
        await model.waitForReads()
        model.select(AccountName("app"))
        await model.waitForReads()
        model.show(.tables)
        model.select(TableRef(database: "sales", name: "orders"))
        await model.waitForReads()

        // The same place keeps what is shown while it reads again.
        model.load(from: source)
        #expect(model.listing != nil)
        #expect(model.isLoading)
        await model.waitForReads()

        var other = source
        other.place = Self.elsewhere
        model.load(from: other)
        #expect(model.listing == nil)
        #expect(model.selection == nil)
        #expect(model.table == nil)
        #expect(model.access.value == nil)
        #expect(model.tableAccess.value == nil)
        await model.waitForReads()
        #expect(model.listing?.accounts.count == 4)

        model.load(from: nil)
        #expect(model.listing == nil)
        #expect(!model.isLoading)
    }

    /// A name in the path of one account opens the account it names, also a
    /// hidden one.
    @Test func aNamedRoleOpens() async {
        let (model, source, _) = self.model()
        model.load(from: source)
        await model.waitForReads()
        model.show(.tables)
        model.filter = "orders"
        model.open(AccountName("pg_monitor"))
        #expect(model.subject == .accounts)
        #expect(model.filter.isEmpty)
        #expect(model.selection == AccountName("pg_monitor"))
        #expect(model.shownAccounts.server.contains { $0.name == AccountName("pg_monitor") })
        model.open(AccountName("gone"))
        #expect(model.selection == AccountName("pg_monitor"))
        await model.waitForReads()
    }

    @Test func aDisabledDropSaysWhy() {
        #expect(UserAccessText.dropRefusal(AccountInfo(AccountName("app"))) == nil)
        #expect(UserAccessText.dropRefusal(AccountInfo(AccountName("sa"), isPermanent: true)) == "The server keeps this account.")
        #expect(UserAccessText.dropRefusal(AccountInfo(AccountName("app", database: "shop")))
            == "It exists only in the database “shop”.")
        let emptyHost = AccountInfo(AccountName("app", host: ""))
        #expect(UserAccessText.dropRefusal(emptyHost) == UserAccessText.emptyHost)
        #expect(UserAccessText.passwordRefusal(emptyHost) == UserAccessText.emptyHost)
        #expect(UserAccessText.accessRefusal(emptyHost) == UserAccessText.emptyHost)
    }

    @Test func aLoginThatWasNotSeenIsSaid() {
        let name = AccountName("web", database: "shop")
        let hidden = AccountInfo(name, kind: .databaseUser(orphaned: false), hasHiddenLogin: true)
        #expect(UserAccessText.summary(hidden) == "User, login not seen")
        #expect(UserAccessText.signIn(hidden) == "Not checked whether it can sign in")
        #expect(UserAccessText.passwordRefusal(hidden) == "Its login has the password, and that login was not seen.")
        let windows = AccountInfo(name, kind: .windowsUser, hasHiddenLogin: true)
        #expect(UserAccessText.summary(windows) == "Windows user · Not checked whether it can sign in")
        let made = AccountInfo(name, kind: .databaseUser(orphaned: false), canSignIn: false)
        #expect(UserAccessText.summary(made) == "User without a login" && UserAccessText.signIn(made) == "Cannot sign in")
        #expect(UserAccessText.passwordRefusal(made) == "It has no login, so it has no password.")
        #expect(UserAccessText.signIn(AccountInfo(name)) == nil)
    }

    /// A login can hold something in a database that is not open.
    @Test func anEmptyListNamesWhatWasRead() {
        func said(_ product: AccessScope.Product, _ database: String?) -> String {
            UserAccessText.noPrivileges(AccessScope(reader: AccountName("sa"), database: database, product: product))
        }
        let both = "No privileges on the server or in the database “shop” are recorded for this account."
        #expect(said(.sqlServer, "shop") == both && said(.postgres(version: 170_000), "shop") == both)
        #expect(said(.azureSQLDatabase, "shop") == "No privileges in the database “shop” are recorded for this account.")
        #expect(said(.mariadb, nil) == "No privileges are recorded for this account.")
    }

    /// A table has no list below that an administrator could reach beyond.
    @Test func whoReachesATableIsCountedApart() async throws {
        let (model, source, _) = self.model()
        model.load(from: source)
        await model.waitForReads()
        model.show(.tables)
        model.select(TableRef(database: "sales", name: "orders"))
        await model.waitForReads()
        let access = try #require(model.tableAccess.value)
        #expect(UserAccessText.reach(access) == "Can reach this table: 2")
        let administrator = try #require(access.first { $0.administrator != nil })
        #expect(UserAccessText.reasons(administrator).first == "Superuser or server administrator. It can do everything on this server.")
        let kept = TableAccess(
            account: AccountInfo(AccountName("web")), administrator: nil, verbs: [], columnVerbs: [], deniedColumnVerbs: [],
            entries: [], missingGate: AccessGate(privilege: "USAGE", object: AccessObject(.schema, database: "shop", schema: "sales"))
        )
        #expect(UserAccessText.reach(access + [kept]) == "Can reach this table: 2 · Kept from it: 1")
        let later = TableAccess(
            account: AccountInfo(AccountName("ops")), administrator: .possible([AccountName("postgres")]), verbs: [], columnVerbs: [],
            deniedColumnVerbs: [], entries: [], missingGate: nil, needsSetRole: true
        )
        #expect(UserAccessText.reach(access + [later]) == "Can reach this table: 2 · only after SET ROLE: 1")
        #expect(UserAccessText.reach([kept, later]) == "Can reach this table: 0 · only after SET ROLE: 1 · Kept from it: 1")
        #expect(UserAccessText.administrator(.itself, isAboveList: true).hasSuffix("whatever is listed below."))
    }

    @Test func aDeniedColumnIsSaid() {
        let access = TableAccess(
            account: AccountInfo(AccountName("app")), administrator: nil, verbs: [.read, .insert], columnVerbs: [], deniedColumnVerbs: [.read],
            entries: [], missingGate: nil
        )
        #expect(UserAccessText.verbs(access) == "read, add rows · except some columns: read")
    }

    /// A name can start like a formula, and a spreadsheet would run it.
    @Test func theSavedListIsProtectedAgainstFormulas() async throws {
        let (model, source, _) = self.model()
        model.load(from: source)
        await model.waitForReads()
        model.select(AccountName("app"))
        await model.waitForReads()
        let access = try #require(model.access.value)
        // The list is kept as a record, so it says of what and of when.
        let csv = UserAccessText.csv(access, readAt: Date(timeIntervalSince1970: 0))
        #expect(csv.hasPrefix("User,Level,Object,Privileges,Source,Note,Database,Read at"))
        #expect(csv.contains("app,Table or view,sales.orders,SELECT,Through the role staff,\"\",shop,1970-01-01T00:00:00Z"))

        let account = AccountInfo(AccountName("=cmd()"), isAdministrator: true)
        let scope = AccessScope(reader: account.name, missingPrivilege: "SELECT ON mysql.*", product: .mariadb)
        let resolver = AccessResolver(scope: scope, rules: AccessRules(owningCovers: []), accounts: [account], memberships: [])
        let orders = TableRef(name: "orders")
        let rows = resolver.access(to: AccessObject(.table, name: orders.name), grants: [])
        let ofTable = UserAccessText.csv(orders, rows, scope: scope, readAt: Date())
        #expect(ofTable.contains("'=cmd()"))
        #expect(ofTable.contains("What is shown can be incomplete."))
    }

    // MARK: Pictures

    private func view(_ model: DatabaseUsersModel) -> some View {
        UserManagementView(
            session: nil, model: model, driver: .postgres, grantOptions: [],
            tables: [TableRef(database: "sales", name: "customers"), TableRef(database: "sales", name: "orders")],
            onReload: {}, onDrop: { _ in nil }, passwordChange: { _, _ in nil }, accessChange: { _, _ in nil },
            designPreview: { _ in [] }, designRejection: { _ in nil },
            onCreate: { _ in nil }, onClose: {}
        )
    }

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let (model, source, _) = self.model()
        model.load(from: source)
        await model.waitForReads()
        model.select(AccountName("app"))
        await model.waitForReads()
        for (name, size) in [("wide", CGSize(width: 980, height: 620)), ("narrow", CGSize(width: 480, height: 620))] {
            try await ViewSnapshot.write("users-access-\(name)", size: size, view(model))
        }
        model.select(AccountName("postgres"))
        await model.waitForReads()
        try await ViewSnapshot.write("users-administrator", size: CGSize(width: 980, height: 520), looks: [.light], view(model))
        model.select(AccountName("staff"))
        await model.waitForReads()
        try await ViewSnapshot.write("users-role", size: CGSize(width: 980, height: 520), looks: [.light], view(model))
        model.show(.tables)
        model.select(TableRef(database: "sales", name: "orders"))
        await model.waitForReads()
        try await ViewSnapshot.write("users-table", size: CGSize(width: 980, height: 520), view(model))
        let refused = DatabaseUsersModel()
        refused.load(from: DatabaseUsersSource(
            place: Self.elsewhere,
            accounts: { throw AccessReadRefused(reader: "app@%", privilege: "SELECT ON mysql.*") },
            access: source.access, tableAccess: source.tableAccess
        ))
        await refused.waitForReads()
        try await ViewSnapshot.write("users-refused", size: CGSize(width: 600, height: 400), looks: [.light], view(refused))
    }
}
