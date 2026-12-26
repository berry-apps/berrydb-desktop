import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import SwiftUI
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryUI

/// The sheet that changes what an account may do: what it plans, what it
/// says and what it shows after the change.
@MainActor
@Suite("Access change: the sheet", .serialized)
struct AccessChangeModelTests {
    /// What the sheet read and sent, seen from outside.
    private final class Record: Sendable {
        let reads = Mutex(0)
        let sent = Mutex<[[String]]>([])
    }

    private static let app = AccountInfo(AccountName("app"))
    private static let staff = AccountName("staff")
    private static let everyone = AccountName("PUBLIC", isEveryone: true)
    private static let shop = AccessObject(.database, database: "shop")

    private static func schema(_ name: String) -> AccessObject { AccessObject(.schema, database: "shop", schema: name) }
    private static func table(_ schema: String, _ name: String) -> AccessObject {
        AccessObject(.table, database: "shop", schema: schema, name: name)
    }

    /// The account writes to one table itself and reads another through a
    /// role.
    private static func planner(
        reader: String = "admin", isGrantable: Bool = true, extra: [AccessGrant] = [], later: [LaterGrant] = []
    ) -> AccessChangePlanner {
        let scope = AccessScope(reader: AccountName(reader), database: "shop", everyone: [everyone], product: .postgres(version: 170_000))
        let usage = [schema("public"), schema("sales")].map { AccessGrant(scope.reader, ["USAGE"], on: $0, isGrantable: true) }
        let owner = AccountName("boss")
        let facts = AccessChangeFacts(
            places: [shop, schema("finance"), schema("public"), schema("sales")], passable: isGrantable ? usage : [],
            relations: [
                AccessChangeFacts.Relation(
                    schema: "sales", name: "orders", owner: owner, isReadGrantable: isGrantable, isWriteGrantable: isGrantable
                ),
                AccessChangeFacts.Relation(
                    schema: "sales", name: "customers", owner: owner, isReadGrantable: isGrantable, isWriteGrantable: isGrantable
                ),
            ], later: later
        )
        let grants = [
            AccessGrant(everyone, ["CONNECT", "TEMPORARY"], on: shop), AccessGrant(app.name, ["INSERT", "SELECT"], on: table("sales", "orders")),
            AccessGrant(staff, ["USAGE"], on: schema("sales")), AccessGrant(staff, ["SELECT"], on: table("sales", "customers")),
        ]
        let basis = AccessChangeBasis(
            accounts: [app], memberships: [RoleMembership(app.name, in: staff)], grants: grants + extra,
            active: [app.name, staff, everyone], facts: facts
        )
        return AccessChangePlanner(account: app, scope: scope, basis: basis, dialect: PostgresDialect())
    }

    private func prepared(
        _ record: Record, _ planner: AccessChangePlanner = Self.planner(), send: @escaping @Sendable () throws -> Bool = { true }
    ) async -> AccessChangeModel {
        let model = AccessChangeModel(accountText: "app", database: "shop") {
            record.reads.withLock { $0 += 1 }
            return planner
        } send: { change in
            record.sent.withLock { $0.append(change.statements) }
            return try send()
        }
        await model.prepare()
        return model
    }

    private func texts(_ model: AccessChangeModel) throws -> [String] {
        let planner = try #require(model.planner), change = try #require(model.change)
        return AccessChangeText.effects(change, scope: planner.scope, concernsReader: planner.concernsReader).map(\.text)
    }

    /// The usual schema is offered first, and each choice is planned without
    /// asking the server again.
    @Test func everyChoiceIsPlannedAtOnce() async throws {
        let record = Record(), model = await prepared(record)
        #expect(model.place == Self.schema("public"))
        #expect(model.preset == .readOnly)
        model.choose(Self.schema("sales"))
        let readOnly = try #require(model.change).statements
        #expect(readOnly.first == #"REVOKE INSERT ON ALL TABLES IN SCHEMA "sales" FROM "app""#)
        model.include(later: true)
        #expect(try #require(model.change).statements.contains { $0.hasPrefix("ALTER DEFAULT PRIVILEGES") })
        // Later tables are nothing to choose where access is taken away.
        model.choose(.noAccess)
        #expect(try #require(model.change).request.includesLater == false)
        #expect(record.reads.withLock { $0 } == 1)
        #expect(record.sent.withLock { $0 }.isEmpty)
    }

    @Test func theAccessIsReadAgainAfterTheChange() async throws {
        let record = Record(), model = await prepared(record)
        model.choose(Self.schema("sales"))
        let planned = try #require(model.change).statements
        await model.apply()
        #expect(record.sent.withLock { $0 } == [planned])
        #expect(record.reads.withLock { $0 } == 2)
        #expect(model.report == .done && model.hasSent && !model.isApplying)
        #expect(model.place == Self.schema("sales"))
        // The report is about that change, not about the next one.
        model.choose(.readWrite)
        #expect(model.report == nil)
    }

    /// The statements that took effect are listed, and the server is asked
    /// what is so now.
    @Test func aFailureListsWhatTookEffectAndReadsAgain() async throws {
        let failure = StatementFailure(index: 1, line: nil, error: DriverError.queryFailed(message: "refused by the server", code: nil))
        let partial = PartialApplyError(
            applied: ["REVOKE 1"], failedStatement: "GRANT 2", notRun: ["GRANT 3"], total: 3, failedAt: failure, failedMayBeApplied: false
        )
        let record = Record(), model = await prepared(record) { throw partial }
        model.choose(Self.schema("sales"))
        await model.apply()
        guard case .failed(let message)? = model.report else {
            Issue.record("The failure is not reported")
            return
        }
        for part in ["REVOKE 1", "GRANT 2", "GRANT 3", "refused by the server"] { #expect(message.contains(part), "\(message)") }
        #expect(record.sent.withLock { $0 }.count == 1)
        #expect(record.reads.withLock { $0 } == 2)
        #expect(model.hasSent)
    }

    @Test func aDeclinedQuestionChangesNothing() async {
        let record = Record(), model = await prepared(record) { false }
        model.choose(Self.schema("sales"))
        await model.apply()
        #expect(model.report == nil && !model.hasSent && model.canApply)
        #expect(record.reads.withLock { $0 } == 1)
    }

    // MARK: What it says

    /// Access is not said to be gone while a role still gives it.
    @Test func theRoleThatKeepsAccessIsNamed() async throws {
        let model = await prepared(Record())
        model.choose(Self.schema("sales"))
        model.choose(.noAccess)
        let said = try texts(model)
        let kept = L("the table “\("sales.customers")”")
        #expect(said.contains(L("It keeps access, because this stays:")))
        #expect(said.contains { $0.contains(kept) && $0.contains(L("Through the role \("staff")")) })
        #expect(!said.contains(L("Afterwards nothing gives it access to these rows.")))
    }

    @Test func theMissingPrivilegeIsNamed() async throws {
        let model = await prepared(Record(), Self.planner(isGrantable: false))
        model.choose(Self.schema("sales"))
        #expect(!model.canApply)
        let said = try texts(model)
        #expect(said.count == 1)
        #expect(said.first?.contains(#"SELECT ON ALL TABLES IN SCHEMA "sales" WITH GRANT OPTION"#) == true)
        #expect(said.first?.contains("admin") == true)
    }

    @Test func losingOnesOwnAccessIsAWarning() async throws {
        let warning = L("You are signed in with this account, or have rights through it. What is taken away stops working for this connection as well, and you may not be able to give it back to yourself.")
        let own = await prepared(Record(), Self.planner(reader: "app"))
        own.choose(Self.schema("sales"))
        own.choose(.noAccess)
        #expect(try texts(own).first == warning)
        let other = await prepared(Record())
        other.choose(Self.schema("sales"))
        other.choose(.noAccess)
        #expect(try !texts(other).contains(warning))
        // Nothing is lost by getting more.
        own.choose(.readWrite)
        #expect(try !texts(own).contains(warning))
    }

    /// Whether later tables are included is always said on PostgreSQL, with
    /// whose they are.
    @Test func laterTablesAreSaid() async throws {
        let byPublic = LaterGrant(maker: AccountName("boss"), schema: nil, holder: Self.everyone, privileges: ["SELECT"])
        let model = await prepared(Record(), Self.planner(later: [byPublic]))
        model.choose(Self.schema("sales"))
        #expect(try texts(model).contains(L("Tables that are made later are not included.")))
        model.include(later: true)
        #expect(try texts(model).contains(L("Included are the tables that \("“admin”, “boss”") will make here.")))
        model.choose(.noAccess)
        #expect(try texts(model).contains { $0.contains(L("New tables of “\("boss")” still come with \("SELECT")")) && $0.contains("PUBLIC") })
    }

    @Test func administratorsAreNotLimited() async throws {
        let admin = AccountInfo(AccountName("root", host: "%"), isAdministrator: true), place = AccessObject(.database, database: "shop")
        let scope = AccessScope(reader: admin.name, product: .mariadb)
        let facts = AccessChangeFacts(places: [place], passable: [AccessGrant(admin.name, ["SELECT", "INSERT"], on: place, isGrantable: true)])
        let grants = [AccessGrant(admin.name, ["SELECT"], on: .server), AccessGrant(admin.name, ["INSERT"], on: place)]
        let planner = AccessChangePlanner(
            account: admin, scope: scope,
            basis: AccessChangeBasis(accounts: [admin], memberships: [], grants: grants, active: [admin.name], facts: facts),
            dialect: MySQLDialect()
        )
        let model = await prepared(Record(), planner)
        #expect(model.place == place)
        model.choose(.noAccess)
        let said = try texts(model)
        #expect(said.contains(L("It is an administrator, so it can do everything, whatever is changed here.")))
        #expect(said.contains { $0.contains(L("the whole server")) })
    }

    /// Privileges on thousands of tables are one line for each way.
    @Test func aWayIsSaidOnce() {
        let grants = (0..<500).map { AccessGrant(Self.staff, ["SELECT"], on: Self.table("sales", "t\($0)")) }
        let lines = AccessChangeText.state(Self.planner(extra: grants).access(to: Self.schema("sales")))
        #expect(lines.count == 2)
        #expect(lines.contains { $0.text.contains(L("\(501) tables or columns")) })
    }

    @Test func rolesAreNotOffered() {
        #expect(UserAccessText.accessRefusal(AccountInfo(Self.staff, kind: .role)) != nil)
        #expect(UserAccessText.accessRefusal(Self.app) == nil)
    }

    // MARK: In the workspace

    /// Reads on the side connection, writes on the session.
    @Test func theWorkspaceReadsApartFromTheSession() async throws {
        let vm = try WorkspaceViewModel(storePath: NSTemporaryDirectory() + "berry-access-\(UUID().uuidString).sqlite")
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .postgres, name: "Users \(UUID().uuidString)", username: "admin", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, userManagement: true), dialect: PostgresDialect(),
            driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: false
        )
        vm.session = session
        let facts: [RecordedConnection.Reply] = [
            .rows("has_schema_privilege", columns: ["schema", "grantable"], rows: [[.null, .bool(true)], [.text("sales"), .bool(true)]]),
            .rows("pg_default_acl", columns: ["maker"], rows: []),
            .rows("has_table_privilege", columns: ["schema", "name", "is_sequence", "owner", "acts_as_owner", "reads", "writes"], rows: [
                [.text("sales"), .text("orders"), .bool(false), .text("postgres"), .bool(true), .bool(true), .bool(true)],
            ]),
        ]
        let side = RecordedConnection(matching: .contains, replies: facts + UserAccessCatalog.postgres)
        vm.accountConnections = UserAccessCatalog.connections(to: side, named: session.config.name)

        let scope = AccessScope(reader: AccountName("admin"), database: "shop", everyone: [Self.everyone], product: .postgres(version: 170_000))
        let model = try #require(vm.accessChange(of: Self.app, in: AccountListing(scope: scope, accounts: [Self.app]), presenter: nil))
        await model.prepare()
        #expect(model.place == Self.schema("sales"))
        let planned = try #require(model.change).statements
        #expect(planned == [
            #"REVOKE INSERT, UPDATE ON ALL TABLES IN SCHEMA "sales" FROM "app""#, #"GRANT USAGE ON SCHEMA "sales" TO "app""#,
            #"GRANT SELECT ON ALL TABLES IN SCHEMA "sales" TO "app""#,
        ])
        await model.apply()
        #expect(model.report == .done)
        #expect(connection.statements.filter { $0.hasPrefix("GRANT") || $0.hasPrefix("REVOKE") } == planned)
        #expect(!side.statements.contains { $0.hasPrefix("GRANT") || $0.hasPrefix("REVOKE") })
    }

    // MARK: Pictures

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let size = CGSize(width: 560, height: 700)
        func write(_ name: String, _ model: AccessChangeModel, looks: [ViewSnapshot.Look]? = nil) async throws {
            let sheet = AccessChangeSheet(session: nil, model: model, onClose: {})
            if let looks {
                try await ViewSnapshot.write(name, size: size, looks: looks, sheet)
            } else {
                try await ViewSnapshot.write(name, size: size, sheet)
            }
        }
        let readOnly = await prepared(Record())
        readOnly.choose(Self.schema("sales"))
        readOnly.include(later: true)
        try await write("access-change", readOnly)
        let kept = await prepared(Record(), Self.planner(reader: "app"))
        kept.choose(Self.schema("sales"))
        kept.choose(.noAccess)
        try await write("access-change-kept", kept)
        let refused = await prepared(Record(), Self.planner(isGrantable: false))
        refused.choose(Self.schema("sales"))
        try await write("access-change-missing", refused, looks: [.light])
        let failed = await prepared(Record()) { throw DriverError.queryFailed(message: "permission denied for table orders", code: nil) }
        failed.choose(Self.schema("sales"))
        await failed.apply()
        try await write("access-change-failed", failed, looks: [.light])
    }
}
