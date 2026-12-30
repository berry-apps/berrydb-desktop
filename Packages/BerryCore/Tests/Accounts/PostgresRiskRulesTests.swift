import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Risks on PostgreSQL")
struct PostgresRiskRulesTests {
    private typealias Kind = AccessRisk.Kind

    private static let app = AccountName("app"), staff = AccountName("staff"), boss = AccountName("boss")
    private static let everyone = AccountName("PUBLIC", isEveryone: true)
    private static let accounts = [
        AccountInfo(app), AccountInfo(staff, kind: .role, canSignIn: false), AccountInfo(boss, isAdministrator: true),
        AccountInfo(AccountName("pg_read_server_files"), kind: .role, canSignIn: false),
        AccountInfo(AccountName("pg_read_all_data"), kind: .role, canSignIn: false),
    ]
    private static let orders = AccessObject(.table, database: "shop", schema: "sales")

    private static func review(
        _ grants: [AccessGrant] = [], in memberships: [RoleMembership] = [], held: HeldAccess = HeldAccess(), version: Int = 170_000
    ) -> AccessReview {
        var held = held
        held.grants += grants.map { HeldGrant($0) }
        let scope = AccessScope(reader: boss, database: "shop", everyone: [everyone], product: .postgres(version: version))
        return AccessReview(
            listing: AccountListing(scope: scope, accounts: accounts), memberships: memberships, held: held,
            rules: AccessRules(owningCovers: [.table], administratorIsInherited: false), readAt: Date(timeIntervalSince1970: 0)
        )
    }

    /// What was found besides `boss`, the superuser that is always there.
    private static func risks(
        _ grants: [AccessGrant] = [], in memberships: [RoleMembership] = [], held: HeldAccess = HeldAccess(), version: Int = 170_000
    ) -> [AccessRisk] {
        review(grants, in: memberships, held: held, version: version).risks.filter { $0.account != boss }
    }

    private static func function(_ name: String, in schema: String = "pg_catalog") -> AccessObject {
        AccessObject(.routine, database: "shop", schema: schema, name: name, column: "(text)")
    }

    // MARK: Roles

    @Test func aSuperuserIsAnAdministrator() {
        let review = Self.review()
        #expect(review.risks.filter { $0.kind == .administrator }.map(\.account) == [Self.boss])
        #expect(review.outcomes[.canBecomeAdministrator] == .nothingFound)
    }

    @Test(arguments: [
        ("pg_read_server_files", [AccessRisk.Kind.canBecomeAdministrator, .reachesFiles]),
        ("pg_write_server_files", [.canBecomeAdministrator, .reachesFiles]),
        ("pg_execute_server_program", [.canBecomeAdministrator, .runsPrograms]), ("pg_read_all_data", [.canBecomeAdministrator]),
        ("pg_monitor", []), ("pg_write_all_data", []),
    ])
    func aPredefinedRoleReachesTheServer(name: String, kinds: [AccessRisk.Kind]) {
        let role = AccountName(name)
        let risks = Self.risks(in: [RoleMembership(Self.app, in: role)])
        #expect(risks.map(\.kind) == kinds)
        #expect(risks.filter { $0.account != Self.app || $0.path != [role] || !$0.isActive }.isEmpty)
        #expect(risks.allSatisfy { $0.object?.name == name && $0.privilege == nil })
    }

    @Test func aPredefinedRoleWithoutMembersIsNoRisk() {
        #expect(Self.risks().isEmpty)
    }

    /// Two roles are two things to take back.
    @Test func eachPredefinedRoleIsShown() {
        let roles = ["pg_read_server_files", "pg_write_server_files"].map { AccountName($0) }
        let risks = Self.risks(in: roles.map { RoleMembership(Self.app, in: $0) }).filter { $0.kind == .reachesFiles }
        #expect(risks.map(\.path) == roles.map { [$0] })
    }

    /// ADMIN without INHERIT and SET gives nothing until the member grants
    /// the role to itself.
    @Test func aRoleThatAnAccountMayGiveItselfIsAWay() {
        let role = AccountName("pg_execute_server_program")
        let only = RoleMembership(Self.app, in: role, isActive: false, isGrantable: true, allowsSetRole: false)
        let risks = Self.risks(held: HeldAccess(grantableRoles: [only]))
        #expect(risks.map(\.kind) == [.canBecomeAdministrator, .runsPrograms])
        #expect(risks.filter { $0.path != [role] || $0.isActive }.isEmpty)
    }

    /// Its attributes are there after SET ROLE, which the grant can allow.
    @Test func theAttributesOfARoleThatAnAccountMayGiveItselfAreAWay() {
        let only = RoleMembership(Self.app, in: Self.staff, isActive: false, isGrantable: true, allowsSetRole: false)
        let risks = Self.risks([AccessGrant(Self.staff, ["BYPASSRLS"], on: .server)], held: HeldAccess(grantableRoles: [only]))
        #expect(risks.map(\.kind) == [.passesRowSecurity] && risks.map(\.isActive) == [false])
    }

    /// One that inherits and may not `SET ROLE` has the privileges of the role
    /// and not its attributes, until it grants itself the rest.
    @Test(arguments: [true, false])
    func anInheritedRoleThatAnAccountMayGiveItselfIsAWay(isGrantable: Bool) {
        let member = RoleMembership(Self.app, in: Self.staff, isGrantable: isGrantable, allowsSetRole: false)
        let risks = Self.risks([AccessGrant(Self.staff, ["REPLICATION"], on: .server)], in: [member])
        #expect(risks.map(\.kind) == (isGrantable ? [.reachesFiles] : []))
        #expect(risks.map(\.isActive) == (isGrantable ? [false] : []))
        // What it inherits is active all the same.
        let server = RoleMembership(Self.app, in: AccountName("pg_read_server_files"), isGrantable: isGrantable, allowsSetRole: false)
        #expect(Self.risks(in: [server]).map(\.isActive) == [true, true])
    }

    /// The server lets only a superuser grant the role of one.
    @Test func theRoleOfASuperuserIsNoWay() {
        let only = RoleMembership(Self.app, in: Self.boss, isActive: false, isGrantable: true, allowsSetRole: false)
        #expect(Self.risks(held: HeldAccess(grantableRoles: [only])).isEmpty)
    }

    // MARK: Attributes

    @Test(arguments: [(159_999, [AccessRisk.Kind.canBecomeAdministrator, .changesAccounts]), (160_000, [.changesAccounts])])
    func creatingRolesWasNearlyEverythingBeforeVersion16(version: Int, kinds: [AccessRisk.Kind]) {
        let risks = Self.risks([AccessGrant(Self.app, ["CREATEROLE", "CREATEDB"], on: .server)], version: version)
        #expect(risks.map(\.kind) == kinds)
        #expect(risks.filter { $0.privilege != "CREATEROLE" }.isEmpty)
    }

    @Test func aReplicaHasAllFiles() {
        #expect(Self.risks([AccessGrant(Self.app, ["REPLICATION"], on: .server)]).map(\.kind) == [.reachesFiles])
    }

    @Test func anAttributeIsNotInherited() {
        let grant = AccessGrant(Self.staff, ["BYPASSRLS"], on: .server)
        let risks = Self.risks([grant], in: [RoleMembership(Self.app, in: Self.staff)])
        #expect(risks.map(\.kind) == [.passesRowSecurity])
        #expect(risks.map(\.account) == [Self.app] && risks.map(\.isActive) == [false])
        #expect(Self.risks([grant], in: [RoleMembership(Self.app, in: Self.staff, allowsSetRole: false)]).isEmpty)
    }

    // MARK: Settings and functions

    @Test(arguments: [
        ("archive_command", "ALTER SYSTEM", [AccessRisk.Kind.canBecomeAdministrator, .runsPrograms]),
        ("shared_preload_libraries", "ALTER SYSTEM", [.runsPrograms]), ("archive_command", "SET", []), ("work_mem", "ALTER SYSTEM", []),
    ])
    func aSettingCanNameAProgram(name: String, privilege: String, kinds: [AccessRisk.Kind]) {
        let setting = AccessObject(.server, name: name, classWord: "PARAMETER")
        #expect(Self.risks([AccessGrant(Self.app, [privilege], on: setting)]).map(\.kind) == kinds)
    }

    @Test(arguments: [
        ("pg_catalog", "pg_read_file", [AccessRisk.Kind.reachesFiles]), ("pg_catalog", "pg_file_write", [.reachesFiles]),
        ("pg_catalog", "lo_import", [.canBecomeAdministrator, .reachesFiles]),
        ("pg_catalog", "lo_export", [.canBecomeAdministrator, .reachesFiles]),
        ("extensions", "dblink_connect_u", [.canBecomeAdministrator]), ("sales", "pg_read_file", []),
    ])
    func aFunctionCanLeaveTheDatabase(schema: String, name: String, kinds: [AccessRisk.Kind]) {
        let risks = Self.risks([AccessGrant(Self.app, ["EXECUTE"], on: Self.function(name, in: schema))])
        #expect(risks.map(\.kind) == kinds)
        #expect(risks.filter { $0.reach != .server }.isEmpty)
    }

    // MARK: Passwords

    @Test func theHashesOfAllPasswordsLeadFurther() {
        func read(_ table: String, _ column: String? = nil, _ privilege: String = "SELECT") -> [AccessRisk.Kind] {
            let object = AccessObject(column == nil ? .table : .column, database: "shop", schema: "pg_catalog", name: table, column: column)
            return Self.risks([AccessGrant(Self.app, [privilege], on: object)]).map(\.kind)
        }
        #expect(read("pg_authid") == [.canBecomeAdministrator])
        #expect(read("pg_authid", "rolpassword") == [.canBecomeAdministrator])
        #expect(read("pg_shadow", "passwd") == [.canBecomeAdministrator])
        #expect(read("pg_authid", "rolname").isEmpty)
        #expect(read("pg_statistic").isEmpty)
        // The server does not let anybody but a superuser write there.
        #expect(read("pg_authid", nil, "UPDATE").isEmpty)
    }

    // MARK: Everybody

    @Test func whatEverybodyMayChangeIsOpen() {
        let risks = Self.risks([AccessGrant(Self.everyone, ["DELETE", "INSERT", "SELECT"], on: Self.orders)])
        #expect(risks.map(\.kind) == [.openToEveryone])
        #expect(risks.map(\.privilege) == ["DELETE, INSERT"])
        #expect(risks.map(\.holder) == [.everyone])
        #expect(risks.map(\.reach) == [AccessObject(.database, database: "shop")])
    }

    /// The server counts the tables of each owner, and those with another list
    /// of privileges, in rows of their own.
    @Test func howManyTablesAreOpenIsCounted() {
        func counted(_ privileges: [String], _ count: Int, _ example: String) -> HeldGrant {
            HeldGrant(AccessGrant(Self.everyone, privileges, on: Self.orders), count: count, example: example)
        }
        let risks = Self.risks(held: HeldAccess(grants: [
            counted(["INSERT"], 3, "orders"), counted(["INSERT", "SELECT"], 2, "bills"), counted(["DELETE"], 1, "carts"),
        ]))
        #expect(risks.map(\.privilege) == ["DELETE", "INSERT"])
        #expect(risks.map(\.counted) == [AccessRisk.Counted(count: 1, example: "carts"), AccessRisk.Counted(count: 5, example: "bills")])
        #expect(Self.risks([AccessGrant(Self.everyone, ["INSERT"], on: Self.orders)]).map(\.counted) == [nil])
    }

    @Test func makingThingsInASchemaIsOpen() {
        let schema = AccessObject(.schema, database: "shop", schema: "public")
        #expect(Self.risks([AccessGrant(Self.everyone, ["CREATE", "USAGE"], on: schema)]).map(\.privilege) == ["CREATE"])
    }

    @Test func tablesThatWillBeOpenAreOpen() {
        func risks(_ privilege: String, isForSequences: Bool = false) -> [AccessRisk] {
            Self.risks(held: HeldAccess(later: [
                LaterGrant(maker: Self.staff, schema: "sales", holder: Self.everyone, privileges: [privilege], isForSequences: isForSequences),
            ]))
        }
        #expect(risks("INSERT").map(\.object) == [AccessObject(.schema, database: "shop", schema: "sales")])
        #expect(risks("SELECT").isEmpty && risks("UPDATE", isForSequences: true).isEmpty)
    }

    @Test func whatPublicHasByDefaultIsNoRisk() {
        let grants = [
            AccessGrant(Self.everyone, ["CONNECT", "TEMPORARY"], on: AccessObject(.database, database: "shop")),
            AccessGrant(Self.everyone, ["EXECUTE"], on: AccessObject(.routine, database: "shop", schema: "sales")),
            AccessGrant(Self.everyone, ["USAGE"], on: AccessObject(.schema, database: "shop", schema: "public")),
        ]
        #expect(Self.risks(grants).isEmpty)
    }

    /// One that others may write to is not open to everybody.
    @Test func aGrantToOneRoleIsNotOpen() {
        #expect(Self.risks([AccessGrant(Self.app, ["DELETE", "INSERT"], on: Self.orders)]).isEmpty)
    }

    // MARK: Outcomes

    @Test func everyRuleAboutPrivilegesIsLookedFor() {
        let outcomes = Self.review().outcomes
        for kind in Kind.allCases where kind.isAboutPrivileges && kind != .administrator {
            #expect(outcomes[kind] == .nothingFound, "\(kind)")
        }
    }

    @Test func theUsersOfTheProviderAreMarked() {
        let rules = PostgresRiskRules(version: 170_000)
        #expect(rules.isProviders(AccountName("cloudsqladmin")) && !rules.isProviders(Self.boss))
    }
}
