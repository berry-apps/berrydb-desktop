import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// The Users screen on a scripted connection: what it leaves in history and
/// what it shows.
@MainActor
@Suite("Workspace users", .serialized)
struct WorkspaceUsersTests {
    private func workspace(
        _ replies: [RecordedConnection.Reply], transactionIsOpen: Bool = false
    ) throws -> (WorkspaceViewModel, Session) {
        let path = NSTemporaryDirectory() + "berry-users-\(UUID().uuidString).sqlite"
        let vm = try WorkspaceViewModel(storePath: path)
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: false,
            config: UserAccessCatalog.config(),
            connection: RecordedConnection(matching: .contains, replies: (transactionIsOpen ? [] : [.noTransactionIsOpen(.postgres)]) + replies),
            capabilities: Capabilities(transactions: true, userManagement: true), dialect: PostgresDialect(),
            driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: true
        )
        vm.session = session
        return (vm, session)
    }

    private let design = UserDesign(username: "app", password: "hunter2")

    /// The list is read on a connection of its own, so that a refusal there
    /// cannot end the transaction the user has open, and leaves no history.
    @Test func listUsersDoesNotRecordHistory() async throws {
        let (vm, session) = try workspace([])
        let side = RecordedConnection(matching: .contains, replies: UserAccessCatalog.postgres)
        vm.accountConnections = UserAccessCatalog.connections(to: side, named: session.config.name)
        let model = DatabaseUsersModel()
        let recorded = try await HistoryRecorder.statements(of: session, control: "SELECT 1") {
            vm.loadUsers(into: model)
            await model.waitForReads()
        }
        #expect(model.listing?.accounts.map(\.name.name) == ["app", "pg_monitor", "postgres", "staff"])
        #expect(recorded == ["SELECT 1", "SELECT 1"])
        let own = try #require(session.connection as? RecordedConnection).statements
        #expect(!own.contains { $0.contains("pg_roles") })
    }

    @Test func createdUserLeavesNoPasswordInHistory() async throws {
        let (vm, session) = try workspace([])
        let recorded = try await HistoryRecorder.statements(of: session, control: "SELECT 1") {
            #expect(await vm.applyUserDesign(design) == nil)
        }
        #expect(recorded.contains { $0.hasPrefix(#"CREATE ROLE "app""#) })
        #expect(recorded.allSatisfy { !$0.contains("hunter2") })
        let sent = try #require(session.connection as? RecordedConnection).statements
        #expect(sent.contains { $0.contains("'hunter2'") })
    }

    @Test func previewAndErrorShowNoPassword() async throws {
        let (vm, _) = try workspace([
            .fails("CREATE ROLE", with: DriverError.queryFailed(message: #"syntax error at or near "'hunter2'""#, code: nil)),
        ])
        #expect(vm.userDesignPreview(design) == [#"CREATE ROLE "app" WITH LOGIN PASSWORD '\#(SQLSecretRedactor.mask)'"#])
        let error = try #require(await vm.applyUserDesign(design))
        #expect(error.contains("syntax error at or near"))
        #expect(!error.contains("hunter2"))
    }

    /// The designer offers the connected engine's own grants, and none
    /// without a connection.
    @Test func grantOptionsFollowTheConnection() throws {
        let (vm, _) = try workspace([])
        #expect(vm.userGrantOptions == PostgresDialect().grantOptions())
        #expect(!vm.userGrantOptions.isEmpty)
        vm.session = nil
        #expect(vm.userGrantOptions.isEmpty)
    }

    /// A high privilege on production reaches the prompter with its name,
    /// and a declined prompt creates no user.
    @Test func highPrivilegeOnProductionIsAskedBeforeTheUserIsCreated() async throws {
        let vm = try WorkspaceViewModel(storePath: NSTemporaryDirectory() + "berry-users-\(UUID().uuidString).sqlite")
        let connection = RecordedConnection(matching: .contains, replies: [])
        connection.announceDatabase("shop")
        vm.session = Session(
            id: UUID(), profileID: nil, isProduction: true,
            config: ConnectionConfig(driver: .sqlserver, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(userManagement: true),
            dialect: TestSQLDialect(
                createUser: { username, _, _ in "CREATE LOGIN \(username)" },
                grant: { role, _, username, _ in "ALTER SERVER ROLE \(role) ADD MEMBER \(username)" },
                grantOptions: [GrantOption("sysadmin", scope: .serverRole, isHighPrivilege: true)]
            ),
            driverDisplayName: "SQL Server", tunnel: nil, recordHistory: false
        )
        let design = UserDesign(username: "app", password: "hunter2", grants: [UserGrantDesign(privilege: "sysadmin")])

        let declining = Prompter(approves: false)
        #expect(await vm.applyUserDesign(design, presenter: declining) != nil)
        #expect(declining.levels == [.typedConfirm(objectName: "shop", reason: .highPrivilegeGrant(["sysadmin"]))])
        #expect(!connection.statements.contains { $0.contains("LOGIN") })

        #expect(await vm.applyUserDesign(design, presenter: Prompter(approves: true)) == nil)
        #expect(connection.statements.contains("ALTER SERVER ROLE sysadmin ADD MEMBER app"))
    }

    /// A role that owns objects cannot be dropped, and the error must not
    /// cost the user the transaction that is open.
    @Test func aRefusedDropIsUndoneInTheOpenTransaction() async throws {
        let refused = DriverError.queryFailed(message: "role \"app\" cannot be dropped", code: nil)
        let (vm, session) = try workspace([.fails("DROP ROLE", with: refused)], transactionIsOpen: true)

        #expect(await vm.dropAccount(AccountInfo(AccountName("app"))) == refused.localizedDescription)

        #expect(try #require(session.connection as? RecordedConnection).statements == [
            "SAVEPOINT berrydb_apply_1", #"DROP ROLE "app""#,
            "ROLLBACK TO SAVEPOINT berrydb_apply_1", "RELEASE SAVEPOINT berrydb_apply_1",
        ])
    }

    /// MySQL commits the open transaction at a DROP USER.
    @Test func aDropThatWouldCommitTheOpenTransactionIsRefused() async throws {
        let vm = try WorkspaceViewModel(storePath: NSTemporaryDirectory() + "berry-users-\(UUID().uuidString).sqlite")
        let connection = RecordedConnection(matching: .contains, replies: [])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .mysql, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, userManagement: true),
            dialect: MySQLDialect(),
            driverDisplayName: "MySQL", tunnel: nil, recordHistory: false
        )
        vm.session = session
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        #expect(await TransactionController(session: session).begin(session: session))

        let prompter = Prompter(approves: true)
        let message = await vm.dropAccount(AccountInfo(AccountName("app", host: "%")), presenter: prompter)

        #expect(message == writeFailureMessage(OpenTransactionRefusal.schemaChange))
        #expect(prompter.levels.isEmpty)
        #expect(!connection.statements.contains { $0.hasPrefix("DROP USER") })
    }

    /// A role of MariaDB is dropped as one: its empty host must not become
    /// the account of the same name at `%`. An account the server keeps is
    /// not dropped at all.
    @Test func theDroppedAccountIsTheChosenOne() async throws {
        let vm = try WorkspaceViewModel(storePath: NSTemporaryDirectory() + "berry-users-\(UUID().uuidString).sqlite")
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.mysql)])
        vm.session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .mysql, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, userManagement: true), dialect: MySQLDialect(),
            driverDisplayName: "MariaDB", tunnel: nil, recordHistory: false
        )
        let staff = AccountInfo(AccountName("staff", host: ""), kind: .role, canSignIn: false)
        let prompter = Prompter(approves: true)
        #expect(await vm.dropAccount(staff, presenter: prompter) == nil)
        #expect(prompter.levels == [.typedConfirm(objectName: "staff", reason: .dropAccount)])
        #expect(connection.statements.filter { $0.hasPrefix("DROP") } == ["DROP ROLE `staff`"])

        let kept = AccountInfo(AccountName("mysql.sys", host: "localhost"), isSystem: true, isPermanent: true)
        #expect(await vm.dropAccount(kept, presenter: prompter) != nil)
        #expect(connection.statements.filter { $0.hasPrefix("DROP") }.count == 1)
    }

    /// MySQL and MariaDB drop the account that asks for it, and the next
    /// sign-in fails.
    @Test func onesOwnAccountIsNotDropped() async throws {
        let vm = try WorkspaceViewModel(storePath: NSTemporaryDirectory() + "berry-users-\(UUID().uuidString).sqlite")
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.mysql)])
        vm.session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .mysql, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, userManagement: true), dialect: MySQLDialect(),
            driverDisplayName: "MySQL", tunnel: nil, recordHistory: false
        )
        let own = AccountInfo(AccountName("lead", host: "10.%")), other = AccountInfo(AccountName("lead", host: "%"))
        let scope = AccessScope(reader: own.name, product: .mysql(matchesWildcards: true))
        let listing = AccountListing(scope: scope, accounts: [own, other])
        let prompter = Prompter(approves: true)
        let refusal = await vm.dropAccount(own, in: listing, presenter: prompter)
        #expect(refusal == UserAccessText.dropRefusal(own, in: listing))
        #expect(refusal != nil && prompter.levels.isEmpty)
        #expect(!connection.statements.contains { $0.hasPrefix("DROP") })
        #expect(await vm.dropAccount(other, in: listing, presenter: prompter) == nil)
        #expect(connection.statements.filter { $0.hasPrefix("DROP") } == ["DROP USER `lead`@`%`"])
        // A reader that the list does not have can be any of its name.
        let unlisted = AccountListing(scope: AccessScope(reader: AccountName("Lead", host: "::1"), product: .mariadb), accounts: [own, other])
        #expect(unlisted.isOwn(own) && unlisted.isOwn(other))
        #expect(!unlisted.isOwn(AccountInfo(AccountName("app", host: "%"))))
    }

    private final class Prompter: WritePrompter, @unchecked Sendable {
        private let lock = NSLock()
        private let approves: Bool
        private var asked: [DangerLevel] = []

        init(approves: Bool) { self.approves = approves }

        var levels: [DangerLevel] { lock.withLock { asked } }

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            lock.withLock { asked.append(prompt.level) }
            return approves ? .approved(typed: prompt.expectedTypedName) : .declined
        }
    }

    /// Saved for Replay, a statement keeps neither its password nor a hash
    /// of it.
    @Test func savedReplayHoldsNoPassword() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berry-users-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: path + ".db", contents: nil)
        let vm = try WorkspaceViewModel(storePath: path + ".sqlite")
        await vm.connect(profile: ConnectionProfile(driverID: "sqlite", name: "local", filePath: path + ".db"))
        let profileID = try #require(vm.activeProfileID)
        _ = await vm.saveQueryReplay(sql: "CREATE USER app IDENTIFIED BY 'hunter2'", durationMS: 3, origin: .run, database: .none)

        let masked = "CREATE USER app IDENTIFIED BY '\(SQLSecretRedactor.mask)'"
        let saved = try #require(vm.store).queryReplaySnapshots(profileID: profileID, queryHash: QueryReplayRecord.hash(of: masked))
        #expect(saved.map(\.sql) == [masked])
        vm.disconnect()
    }
}
