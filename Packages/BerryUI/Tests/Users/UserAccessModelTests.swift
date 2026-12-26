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
            id: UUID(), profileID: nil, isProduction: true, config: ConnectionConfig(driver: .postgres, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(userManagement: true), dialect: PostgresDialect(),
            driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: false
        )
        let directory = AccountDirectory(connections: UserAccessCatalog.connections(to: connection))
        let source = DatabaseUsersSource(
            accounts: { try await directory.accounts(on: session) },
            access: { try await directory.access(of: $0, in: $1, on: session) },
            tableAccess: { try await directory.access(to: $0, in: $1, on: session) }
        )
        return (DatabaseUsersModel(), source, connection)
    }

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
            accounts: { AccountListing(scope: AccessScope(reader: AccountName("postgres"), product: .mariadb), accounts: []) },
            access: source.access, tableAccess: source.tableAccess
        ))
        await model.waitForReads()
        #expect(model.selection == nil)
        #expect(model.access.value == nil)
    }

    /// A name can start like a formula, and a spreadsheet would run it.
    @Test func theSavedListIsProtectedAgainstFormulas() async throws {
        let (model, source, _) = self.model()
        model.load(from: source)
        await model.waitForReads()
        model.select(AccountName("app"))
        await model.waitForReads()
        let access = try #require(model.access.value)
        let csv = UserAccessText.csv(access)
        #expect(csv.hasPrefix("User,Level,Object,Privileges,Source,Note"))
        #expect(csv.contains("app,Table,sales.orders,SELECT,Through the role staff,"))

        let account = AccountInfo(AccountName("=cmd()"), isAdministrator: true)
        let resolver = AccessResolver(
            scope: AccessScope(reader: account.name, product: .mariadb), rules: AccessRules(owningCovers: []), accounts: [account], memberships: []
        )
        let orders = TableRef(name: "orders")
        let rows = resolver.access(to: AccessObject(.table, name: orders.name), grants: [])
        #expect(UserAccessText.csv(orders, rows).contains("'=cmd()"))
    }

    // MARK: Pictures

    private func view(_ model: DatabaseUsersModel) -> some View {
        UserManagementView(
            session: nil, model: model, driver: .postgres, grantOptions: [],
            tables: [TableRef(database: "sales", name: "customers"), TableRef(database: "sales", name: "orders")],
            onReload: {}, onDrop: { _, _ in nil }, designPreview: { _ in [] }, designRejection: { _ in nil }, onCreate: { _ in nil }, onClose: {}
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
            accounts: { throw AccessReadRefused(reader: "app@%", privilege: "SELECT ON mysql.*") },
            access: source.access, tableAccess: source.tableAccess
        ))
        await refused.waitForReads()
        try await ViewSnapshot.write("users-refused", size: CGSize(width: 600, height: 400), looks: [.light], view(refused))
    }
}
