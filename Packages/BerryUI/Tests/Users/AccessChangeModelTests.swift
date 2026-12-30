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
        reader: String = "admin", isGrantable: Bool = true, own: [String] = ["INSERT", "SELECT"], ownGrantor: AccountName? = nil,
        extra: [AccessGrant] = [], later: [LaterGrant] = [], isOwner: Bool = true, members: [AccountName] = [], sequences: [String] = []
    ) -> AccessChangePlanner {
        let scope = AccessScope(reader: AccountName(reader), database: "shop", everyone: [everyone], product: .postgres(version: 170_000))
        let usage = [schema("public"), schema("sales")].map { AccessGrant(scope.reader, ["USAGE"], on: $0, isGrantable: true) }
        let owner = AccountName("boss")
        let facts = AccessChangeFacts(
            places: [shop, schema("finance"), schema("public"), schema("sales")], passable: isGrantable ? usage : [],
            relations: [
                AccessChangeFacts.Relation(
                    schema: "sales", name: "orders", owner: owner, isReadGrantable: isGrantable, isWriteGrantable: isGrantable,
                    revokesAsOwner: isOwner
                ),
                AccessChangeFacts.Relation(
                    schema: "sales", name: "customers", owner: owner, isReadGrantable: isGrantable, isWriteGrantable: isGrantable
                ),
            ] + sequences.map { AccessChangeFacts.Relation(schema: "sales", name: $0, isSequence: true, owner: owner) }, later: later, ownedPlaces: isOwner ? [shop, schema("finance"), schema("public"), schema("sales")] : []
        )
        let grants = [
            AccessGrant(everyone, ["CONNECT", "TEMPORARY"], on: shop), AccessGrant(app.name, own, on: table("sales", "orders"), grantor: ownGrantor),
            AccessGrant(staff, ["USAGE"], on: schema("sales")), AccessGrant(staff, ["SELECT"], on: table("sales", "customers")),
        ]
        let memberships = [RoleMembership(app.name, in: staff)] + members.map { RoleMembership($0, in: app.name) }
        let basis = AccessChangeBasis(
            accounts: [app], memberships: memberships, grants: grants + extra,
            active: [app.name, staff, everyone], facts: facts
        )
        return AccessChangePlanner(account: app, scope: scope, basis: basis, dialect: PostgresDialect())
    }

    private func prepared(
        _ record: Record, _ planner: AccessChangePlanner = Self.planner(), afterwards: AccessChangePlanner? = nil,
        send: @escaping @Sendable () throws -> Bool = { true }
    ) async -> AccessChangeModel {
        let model = AccessChangeModel(accountText: "app", database: "shop") {
            let isFirst = record.reads.withLock { reads -> Bool in
                reads += 1
                return reads == 1
            }
            return isFirst ? planner : afterwards ?? planner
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
        let record = Record(), model = await prepared(record, afterwards: Self.planner(own: ["SELECT"]))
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

    /// A REVOKE that took nothing back is no error, so the change is not
    /// called done when the account still has the access.
    @Test func accessThatIsLeftIsNotCalledDone() async throws {
        let lead = AccountName("lead"), record = Record()
        let model = await prepared(record, afterwards: Self.planner(own: ["INSERT"], ownGrantor: lead))
        model.choose(Self.schema("sales"))
        await model.apply()
        guard case .differs(let difference)? = model.report else {
            Issue.record("The access that is left is not reported")
            return
        }
        #expect(difference.kept.map(\.entry.grant.grantor) == [lead])
        #expect(difference.lacking.isEmpty)
        let said = AccessChangeText.difference(difference)
        #expect(said.first?.weight == .warning)
        #expect(said.contains { $0.text.contains("INSERT") && $0.text.contains(L("granted by “\("lead")”")) })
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

    /// What is given is what the statements grant, thousands of tables as a
    /// number.
    @Test func whatIsGivenIsSaid() async throws {
        let model = await prepared(Record(), Self.planner(sequences: ["orders_id_seq"]))
        let schema = L("the schema “\("sales")”"), usage = L("\("USAGE") on \(schema)")
        func tables(_ words: String) -> String { L("\(words) on \(L("\(2) tables or views in \(schema)"))") }
        model.choose(Self.schema("sales"))
        #expect(try texts(model).contains(L("Gives: \([usage, tables("SELECT")].joined(separator: "; "))")))
        model.choose(.readWrite)
        let sequence = L("\("USAGE, SELECT") on \(L("the sequence “\("sales.orders_id_seq")”"))")
        let parts = [usage, tables("SELECT, INSERT, UPDATE, DELETE"), sequence]
        #expect(try texts(model).contains(L("Gives: \(parts.joined(separator: "; "))")))
        model.choose(.noAccess)
        let start = L("Gives: \("")")
        #expect(try texts(model).filter { $0.hasPrefix(start) }.isEmpty)
        // The grant itself names the database as a pattern.
        let given = L("\("SELECT, SHOW VIEW, INSERT, UPDATE, DELETE") on \(L("the database “\("my_shop")”"))")
        #expect(textsOnMySQL([#"my\_shop"#: ["SELECT"]], .readWrite).contains(L("Gives: \(given)")))
    }

    /// What stays and is no access by itself is said, and so is who else the
    /// change reaches.
    @Test func whatLeadsToTheRowsIsNamed() async throws {
        let routine = AccessObject(.routine, database: "shop", schema: "sales", name: "pay_all")
        let planner = Self.planner(extra: [
            AccessGrant(Self.app.name, ["EXECUTE"], on: routine), AccessGrant(Self.app.name, ["CREATE"], on: Self.shop),
            AccessGrant(Self.app.name, ["SELECT"], on: Self.table("sales", "customers"), isGrantable: true),
            // The reader cannot open this schema to it.
            AccessGrant(Self.app.name, ["USAGE"], on: Self.schema("finance")),
        ], members: [AccountName("report")])
        let model = await prepared(Record(), planner)
        let runs = L("It may still run these routines. One that runs with the rights of its owner can reach the rows: \("pay_all")")
        let passesOn = L("It may still give others what it keeps here: \("SELECT")")
        let makes = L("It may still make schemas in this database, with tables of its own.")
        model.choose(Self.schema("sales"))
        let inSchema = try texts(model)
        #expect(inSchema.contains(runs) && inSchema.contains(passesOn) && !inSchema.contains(makes))
        #expect(inSchema.contains(L("It is also a role for others, and the change reaches them: \("report")")))
        model.choose(Self.shop)
        #expect(try texts(model).contains(makes))
        model.choose(Self.schema("sales"))
        model.choose(.noAccess)
        let none = try texts(model)
        #expect(none.contains(runs) && !none.contains(passesOn) && !none.contains(makes))
    }

    /// Nothing is said to be gone that another role granted, and that role
    /// is named.
    @Test func whatAnotherRoleGrantedIsNamedWithIt() async throws {
        let grantedByLead = Self.planner(own: ["INSERT"], ownGrantor: AccountName("lead"))
        let model = await prepared(Record(), grantedByLead)
        model.choose(Self.schema("sales"))
        let said = try texts(model)
        #expect(said.contains(L("It can still change rows, because this stays:")))
        #expect(said.contains { $0.contains("INSERT") && $0.contains(L("granted by “\("lead")”")) })
        #expect(!said.contains(L("Afterwards it can read and not change rows.")))
        // Where the reader does not act as the owner, neither is certain.
        let perhaps = await prepared(Record(), Self.planner(isOwner: false))
        perhaps.choose(Self.schema("sales"))
        let open = try texts(perhaps)
        #expect(open.contains(L("This may stay. The server takes back only what you granted, or what the owner did if you act for it:")))
        #expect(!open.contains(L("Afterwards it can read and not change rows.")))
        #expect(!open.contains(L("It can still change rows, because this stays:")))
    }

    /// What the sheet says on MySQL about an account that has `grants`.
    private func textsOnMySQL(
        _ grants: [String: [String]], _ preset: AccessPreset, reader: String = "root", _ product: AccessScope.Product = .mysql(matchesWildcards: true)
    ) -> [String] {
        let scope = AccessScope(reader: AccountName(reader, host: "%"), product: product)
        let place = AccessObject(.database, database: "my_shop"), account = AccountInfo(AccountName("app", host: "%"))
        let words = ["SELECT", "SHOW VIEW", "INSERT", "UPDATE", "DELETE"]
        let facts = AccessChangeFacts(places: [place], passable: [AccessGrant(scope.reader, words, on: place, isGrantable: true)])
        let held = grants.sorted { $0.key < $1.key }.map { pattern, words in
            AccessGrant(account.name, words, on: AccessObject(.database, database: pattern))
        }
        let basis = AccessChangeBasis(accounts: [account], memberships: [], grants: held, active: [account.name], facts: facts)
        let planner = AccessChangePlanner(account: account, scope: scope, basis: basis, dialect: MySQLDialect())
        let change = planner.change(preset, in: place)
        return AccessChangeText.effects(change, scope: scope, concernsReader: planner.concernsReader).map(\.text)
    }

    /// The text of a grant that is there is used again, and with `_` as it is
    /// it stands for other databases too.
    @Test func aGrantThatIsAPatternIsSaidToHoldElsewhere() {
        let elsewhere = L("This also holds in other databases whose name fits “\("my_shop")”, because the server reads it as a pattern.")
        for preset in AccessPreset.allCases {
            let held = preset == .readWrite ? ["SELECT"] : ["SELECT", "INSERT"]
            for product in [AccessScope.Product.mysql(matchesWildcards: true), .mariadb] {
                #expect(textsOnMySQL(["my_shop": held], preset, product).contains(elsewhere), "\(preset)")
                #expect(!textsOnMySQL([#"my\_shop"#: held], preset, product).contains(elsewhere), "\(preset)")
            }
            #expect(!textsOnMySQL(["my_shop": held], preset, .mysql(matchesWildcards: false)).contains(elsewhere), "\(preset)")
        }
        // The grant that is made new is for this database alone.
        #expect(!textsOnMySQL([:], .readWrite).contains(elsewhere))
    }

    /// Access that the change itself opens is not listed as access that
    /// stays, and the end is not called an end of all access.
    @Test func aWiderGrantThatComesIntoUseIsNamed() {
        let opened = L("This database loses its own grant. The server then uses the one on “\("my%")” here, so the account can do what that one allows: \("SELECT, INSERT")")
        let stays = L("It keeps access, because this stays:"), gone = L("Afterwards nothing gives it access to these rows.")
        let both = textsOnMySQL([#"my\_shop"#: ["SELECT"], "my%": ["SELECT", "INSERT"]], .noAccess)
        #expect(both.contains(opened) && !both.contains(stays) && !both.contains(gone))
        let narrow = textsOnMySQL([#"my\_shop"#: ["SELECT"]], .noAccess)
        #expect(narrow.contains(gone) && !narrow.contains(opened))
        let wide = textsOnMySQL(["my%": ["SELECT", "INSERT"]], .noAccess)
        #expect(wide.contains(stays) && !wide.contains(opened))
    }

    /// Reading only gives the database a grant of its own, and the wider one
    /// no longer lets the account change rows there.
    @Test func readOnlyBesideAWiderGrantIsNamed() {
        let ended = L("This database gets a grant of its own. The server then ignores the one on “\("my%")” here, and these stop working: \("INSERT")")
        let still = L("It can still change rows, because this stays:"), reads = L("Afterwards it can read and not change rows.")
        let said = textsOnMySQL(["my%": ["SELECT", "INSERT"]], .readOnly)
        #expect(said.contains(ended) && said.contains(reads) && !said.contains(still))
        #expect(!said.contains(AccessChangeText.ownLoss))
        #expect(textsOnMySQL(["my%": ["SELECT", "INSERT"]], .readOnly, reader: "app").first == AccessChangeText.ownLoss)
        // A pattern that only lets it read takes nothing away with it.
        let beside = textsOnMySQL(["my%": ["SELECT"]], .readOnly)
        #expect(beside.contains(reads) && !beside.contains(ended))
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
            .rows("has_schema_privilege", columns: ["schema", "grantable", "revokes_as_owner"], rows: [
                [.null, .bool(true), .bool(true)], [.text("sales"), .bool(true), .bool(true)],
            ]),
            .rows("pg_default_acl", columns: ["maker"], rows: []),
            .rows("has_table_privilege", columns: ["schema", "name", "is_sequence", "owner", "acts_as_owner", "reads", "writes", "revokes_as_owner"], rows: [
                [.text("sales"), .text("orders"), .bool(false), .text("postgres"), .bool(true), .bool(true), .bool(true), .bool(true)],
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
        // The scripted catalog has the old access for ever.
        if case .differs(let difference)? = model.report {
            #expect(difference.kept.map(\.entry.grant.privileges) == [["INSERT", "UPDATE"]])
        } else {
            Issue.record("The access that is left is not reported")
        }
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
        let left = await prepared(Record(), afterwards: Self.planner(own: ["INSERT"], ownGrantor: AccountName("lead")))
        left.choose(Self.schema("sales"))
        await left.apply()
        try await write("access-change-left", left)
    }
}
