import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Risks on SQL Server")
struct SQLServerRiskRulesTests {
    private typealias Kind = AccessRisk.Kind

    private static let app = AccountName("app"), boss = AccountName("boss"), ann = AccountName("ann")
    private static let user = AccountName("app", database: "shop"), owners = AccountName("db_owner", database: "shop")
    private static let shop = AccessObject(.database, database: "shop"), master = AccessObject(.database, database: "master")
    private static let everyone = AccountName("public", isEveryone: true), users = AccountName("public", database: "shop", isEveryone: true)
    private static let guest = AccountName("guest", database: "shop")
    private static let shell = AccessObject(.routine, database: "master", schema: "sys", name: "xp_cmdshell")
    private static let sysadmin = AccountName("sysadmin")

    private static func role(_ name: String, in database: String? = nil, isAdministrator: Bool = false) -> AccountInfo {
        // Those of the Integration Services in `msdb` are not.
        let isFixed = name.hasPrefix("db_") && !name.hasPrefix("db_ssis") || ["sysadmin", "securityadmin"].contains(name)
        return AccountInfo(
            AccountName(name, database: database), kind: .role, isAdministrator: isAdministrator, canSignIn: false, isPermanent: isFixed
        )
    }

    private static let accounts = [
        AccountInfo(app), AccountInfo(ann), AccountInfo(boss, isAdministrator: true), role("sysadmin", isAdministrator: true),
        role("securityadmin"), role("operators"), role("db_owner", in: "shop"), role("db_ddladmin", in: "shop"), role("staff", in: "shop"),
    ]

    private static func review(
        _ grants: [AccessGrant] = [], in memberships: [RoleMembership] = [], held: HeldAccess = HeldAccess(), database: String = "shop",
        on product: AccessScope.Product = .sqlServer, more: [AccountInfo] = []
    ) -> AccessReview {
        var held = held
        held.grants += grants.map { HeldGrant($0) }
        let scope = AccessScope(reader: boss, database: database, everyone: product == .sqlServer ? [everyone] : [], product: product)
        return AccessReview(
            listing: AccountListing(scope: scope, accounts: accounts + more),
            memberships: [RoleMembership(boss, in: sysadmin), RoleMembership(app, in: user)] + memberships, held: held,
            rules: AccessRules(owningCovers: [.database, .schema, .table]), readAt: Date(timeIntervalSince1970: 0)
        )
    }

    /// What was found besides `boss`, who is in `sysadmin`.
    private static func risks(
        _ grants: [AccessGrant] = [], in memberships: [RoleMembership] = [], held: HeldAccess = HeldAccess(), database: String = "shop",
        on product: AccessScope.Product = .sqlServer, more: [AccountInfo] = []
    ) -> [AccessRisk] {
        review(grants, in: memberships, held: held, database: database, on: product, more: more).risks.filter { $0.account != boss }
    }

    private static func principal(_ name: String, _ word: String, in database: String? = nil) -> AccessObject {
        AccessObject(.principal, database: database, name: name, classWord: word)
    }

    // MARK: Permissions on the server

    @Test(arguments: [
        ("CONTROL SERVER", AccessRisk.Kind.administrator), ("IMPERSONATE ANY LOGIN", .canBecomeAdministrator),
        ("ALTER ANY LOGIN", .changesAccounts), ("ADMINISTER BULK OPERATIONS", .reachesFiles), ("UNSAFE ASSEMBLY", .runsPrograms),
        ("EXTERNAL ACCESS ASSEMBLY", .runsPrograms),
    ])
    func aPermissionOnTheServerReachesFar(privilege: String, kind: AccessRisk.Kind) {
        let risks = Self.risks([AccessGrant(Self.app, [privilege, "VIEW SERVER STATE"], on: .server)])
        #expect(risks.map(\.kind) == [kind])
        #expect(risks.map(\.privilege) == [privilege] && risks.map(\.reach) == [.server])
        #expect(Self.risks([AccessGrant(Self.app, [privilege], on: .server, kind: .denied)]).isEmpty)
    }

    // MARK: Fixed roles

    @Test func anAdministratorOfSecurityCanBecomeOneOfTheServer() {
        let role = AccountName("securityadmin")
        let risks = Self.risks([AccessGrant(role, ["ALTER ANY LOGIN"], on: .server)], in: [RoleMembership(Self.app, in: role)])
        #expect(risks.map(\.kind) == [.canBecomeAdministrator, .changesAccounts])
        #expect(risks.first?.object == Self.principal("securityadmin", "SERVER ROLE") && risks.first?.path == [role])
        // Nobody else is in it.
        #expect(Self.risks([AccessGrant(role, ["ALTER ANY LOGIN"], on: .server)]).isEmpty)
    }

    @Test(arguments: ["bulkadmin", "##MS_DatabaseManager##"])
    func aServerRoleCanLeadFurther(name: String) {
        #expect(Self.risks(in: [RoleMembership(Self.app, in: AccountName(name))]).map(\.kind) == [.canBecomeAdministrator])
    }

    @Test(arguments: ["db_securityadmin", "db_ddladmin"])
    func aDatabaseRoleCanLeadFurther(name: String) {
        let risks = Self.risks(in: [RoleMembership(Self.user, in: AccountName(name, database: "shop"))])
        #expect(risks.map(\.kind) == [.canBecomeAdministrator])
        #expect(risks.map(\.account) == [Self.app] && risks.map(\.reach) == [Self.shop])
    }

    /// A user that `msdb` comes with is in one of them and leads nobody there.
    @Test(arguments: ["db_ssisadmin", "dc_admin", "db_datawriter"])
    func aRoleOfMsdbCanLeadToTheServer(name: String) {
        func inside(_ database: String) -> [AccessRisk] {
            let user = AccountName("app_user", database: database), role = AccountName(name, database: database)
            let collector = AccountName("MS_DataCollectorInternalUser", database: database)
            let installed = AccountInfo(collector, kind: .databaseUser(orphaned: false), canSignIn: false)
            return Self.risks(
                in: [RoleMembership(Self.app, in: user), RoleMembership(user, in: role), RoleMembership(collector, in: role)],
                database: database, more: [installed]
            )
        }
        let risks = inside("msdb")
        #expect(risks.map(\.kind) == [.canBecomeAdministrator] && risks.map(\.account) == [Self.app])
        #expect(risks.map(\.reach) == [.server] && risks.map(\.object) == [Self.principal(name, "ROLE", in: "msdb")])
        #expect(inside("shop").isEmpty)
    }

    /// Of all users that cannot sign in, only the one that `msdb` comes with is
    /// left out, and who can act as that one gets as far as its role.
    @Test func theUserThatMsdbComesWithIsAWayForOthers() {
        func inside(_ name: String) -> AccountName { AccountName(name, database: "msdb") }
        func user(_ name: String) -> AccountInfo { AccountInfo(inside(name), kind: .databaseUser(orphaned: false), canSignIn: false) }
        let collector = user("MS_DataCollectorInternalUser"), made = user("made"), role = inside("dc_admin")
        func risks(_ grants: [AccessGrant] = [], in memberships: [RoleMembership] = []) -> [AccessRisk] {
            Self.risks(
                grants, in: [RoleMembership(collector.name, in: role), RoleMembership(Self.ann, in: inside("ann"))] + memberships, database: "msdb",
                more: [collector, made, Self.role("dc_admin", in: "msdb")]
            )
        }
        #expect(risks().isEmpty)
        #expect(risks(in: [RoleMembership(made.name, in: role)]).map(\.account) == [made.name])
        for (privilege, word, name) in [("IMPERSONATE", "USER", collector.name.name), ("ALTER", "ROLE", "dc_admin")] {
            let ways = risks([AccessGrant(inside("ann"), [privilege], on: Self.principal(name, word, in: "msdb"))])
            #expect(ways.map(\.kind) == [.canBecomeAdministrator] && ways.map(\.account) == [Self.ann], "\(privilege)")
            #expect(ways.map(\.privilege) == [privilege] && ways.map(\.reach) == [.server])
        }
        // This one only changes its default schema.
        #expect(risks([AccessGrant(inside("ann"), ["ALTER"], on: Self.principal(collector.name.name, "USER", in: "msdb"))]).isEmpty)
    }

    @Test func otherRolesAreNoRisk() {
        let roles = [AccountName("dbcreator"), AccountName("processadmin")].map { RoleMembership(Self.app, in: $0) }
        #expect(Self.risks(in: roles + [RoleMembership(Self.user, in: AccountName("db_datareader", database: "shop"))]).isEmpty)
    }

    // MARK: One database

    @Test func theAdministratorOfADatabaseIsOne() {
        let risks = Self.risks([AccessGrant(Self.owners, ["CONTROL"], on: Self.shop)], in: [RoleMembership(Self.user, in: Self.owners)])
        #expect(risks.map(\.kind) == [.administrator])
        #expect(risks.map(\.account) == [Self.app] && risks.map(\.reach) == [Self.shop])
        let dbo = AccountName("dbo", database: "shop")
        let owner = Self.risks([AccessGrant(dbo, [], on: Self.shop, kind: .owned)], in: [RoleMembership(Self.ann, in: dbo)])
        #expect(owner.map(\.kind) == [.administrator] && owner.map(\.account) == [Self.ann])
        #expect(risks.map(\.isOwned) == [false] && owner.map(\.isOwned) == [true])
    }

    @Test func takingADatabaseMakesAnAdministratorOfIt() {
        let risks = Self.risks([AccessGrant(Self.user, ["TAKE OWNERSHIP"], on: Self.shop)])
        #expect(risks.map(\.kind) == [.canBecomeAdministrator] && risks.map(\.reach) == [Self.shop])
    }

    @Test func aPolicyForRowsCanBeSwitchedOff() {
        let risks = Self.risks([AccessGrant(Self.user, ["ALTER ANY SECURITY POLICY"], on: Self.shop)])
        #expect(risks.map(\.kind) == [.passesRowSecurity] && risks.map(\.account) == [Self.app])
    }

    // MARK: Taking the place of another

    @Test func impersonatingAnAdministratorIsAWay() {
        let grant = AccessGrant(Self.app, ["IMPERSONATE"], on: Self.principal("boss", "LOGIN"))
        #expect(Self.risks([grant]).map(\.kind) == [.canBecomeAdministrator])
        #expect(Self.risks([AccessGrant(Self.app, ["IMPERSONATE"], on: Self.principal("ann", "LOGIN"))]).isEmpty)
        #expect(Self.risks([AccessGrant(Self.app, ["VIEW DEFINITION"], on: Self.principal("boss", "LOGIN"))]).isEmpty)
    }

    /// `app` can be `ann`, and `ann` can be `boss`.
    @Test func impersonatingOverTwoStepsIsAWay() {
        let risks = Self.risks([
            AccessGrant(Self.app, ["IMPERSONATE"], on: Self.principal("ann", "LOGIN")),
            AccessGrant(Self.ann, ["IMPERSONATE"], on: Self.principal("boss", "LOGIN")),
        ])
        #expect(Set(risks.map(\.account)) == [Self.app, Self.ann])
        #expect(risks.filter { $0.kind != .canBecomeAdministrator || $0.reach != .server }.isEmpty)
    }

    @Test func aCircleOfImpersonationsEnds() {
        let risks = Self.risks([
            AccessGrant(Self.app, ["IMPERSONATE"], on: Self.principal("ann", "LOGIN")),
            AccessGrant(Self.ann, ["IMPERSONATE"], on: Self.principal("app", "LOGIN")),
        ])
        #expect(risks.isEmpty)
    }

    /// The owner of a role adds itself to it.
    @Test func owningARoleOfAdministratorsIsAWay() {
        let staff = AccountName("staff", database: "shop")
        let risks = Self.risks(
            [
                AccessGrant(Self.owners, ["CONTROL"], on: Self.shop),
                AccessGrant(Self.user, [], on: Self.principal("staff", "ROLE", in: "shop"), kind: .owned),
            ],
            in: [RoleMembership(staff, in: Self.owners)]
        )
        #expect(risks.map(\.kind) == [.canBecomeAdministrator])
        #expect(risks.map(\.account) == [Self.app] && risks.map(\.reach) == [Self.shop])
        #expect(risks.map(\.privilege) == ["CONTROL"])
    }

    @Test func alteringARoleWithEveryRightIsAWay() {
        let grants = [
            AccessGrant(AccountName("operators"), ["CONTROL SERVER"], on: .server),
            AccessGrant(Self.app, ["ALTER"], on: Self.principal("operators", "SERVER ROLE")),
        ]
        #expect(Self.risks(grants).map(\.kind) == [.canBecomeAdministrator])
        // ALTER on a login does not let anybody be it.
        #expect(Self.risks([AccessGrant(Self.app, ["ALTER"], on: Self.principal("boss", "LOGIN"))]).isEmpty)
    }

    /// It adds itself to any role that is not fixed.
    @Test func alteringEveryServerRoleIsAWay() {
        let alters = AccessGrant(Self.app, ["ALTER ANY SERVER ROLE"], on: .server)
        let operators = AccessGrant(AccountName("operators"), ["CONTROL SERVER"], on: .server)
        let risks = Self.risks([alters, operators])
        #expect(risks.map(\.kind) == [.canBecomeAdministrator] && risks.map(\.account) == [Self.app])
        #expect(risks.map(\.privilege) == ["ALTER ANY SERVER ROLE"] && risks.map(\.reach) == [.server])
        // `sysadmin` is the only other one, and is fixed.
        #expect(Self.risks([alters]).isEmpty)
        // Who can be `app` gets there too.
        let further = Self.risks([alters, operators, AccessGrant(Self.ann, ["IMPERSONATE"], on: Self.principal("app", "LOGIN"))])
        #expect(further.map(\.account) == [Self.ann, Self.app])
    }

    @Test(arguments: ["ALTER ANY ROLE", "ALTER"], [AccessScope.Product.sqlServer, .azureSQLDatabase])
    func alteringEveryRoleOfADatabaseIsAWay(privilege: String, product: AccessScope.Product) {
        let alters = AccessGrant(Self.user, [privilege], on: Self.shop), owners = AccessGrant(Self.owners, ["CONTROL"], on: Self.shop)
        let staff = AccountName("staff", database: "shop")
        for (grants, memberships) in [
            ([AccessGrant(staff, ["CONTROL"], on: Self.shop)], []), ([owners], [RoleMembership(staff, in: Self.owners)]),
        ] as [([AccessGrant], [RoleMembership])] {
            let risks = Self.risks(grants + [alters], in: memberships, on: product)
            #expect(risks.map(\.kind) == [.canBecomeAdministrator] && risks.map(\.account) == [Self.app])
            #expect(risks.map(\.privilege) == [privilege] && risks.map(\.reach) == [Self.shop])
        }
        #expect(Self.risks([owners, alters], on: product).isEmpty)
    }

    /// Its name says it already.
    @Test func anAdministratorOfSecurityInADatabaseIsListedOnce() {
        let role = AccountName("db_securityadmin", database: "shop")
        let grants = [
            AccessGrant(role, ["ALTER ANY ROLE", "VIEW DEFINITION"], on: Self.shop),
            AccessGrant(AccountName("staff", database: "shop"), ["CONTROL"], on: Self.shop),
        ]
        let risks = Self.risks(grants, in: [RoleMembership(Self.user, in: role)], more: [Self.role("db_securityadmin", in: "shop")])
        #expect(risks.map(\.object) == [Self.principal("db_securityadmin", "ROLE", in: "shop")])
    }

    // MARK: TRUSTWORTHY

    @Test func aTrustedDatabaseLeadsToTheServer() {
        let grants = [AccessGrant(Self.owners, ["CONTROL"], on: Self.shop)], member = [RoleMembership(Self.user, in: Self.owners)]
        func further(_ isOwnerAdministrator: Bool?) -> [AccessRisk] {
            let held = HeldAccess(trustedDatabases: [TrustedDatabase("shop", isOwnerAdministrator: isOwnerAdministrator)])
            return Self.risks(grants, in: member, held: held).filter { $0.kind == .canBecomeAdministrator }
        }
        #expect(further(true).map(\.account) == [Self.app])
        #expect(further(true).map(\.reach) == [.server] && further(true).map(\.object) == [Self.shop])
        #expect(further(false).isEmpty && further(nil).isEmpty)
    }

    /// Who is in the role of a database that is not open is not known.
    @Test func theAdministratorsOfAnotherTrustedDatabaseAreNotKnown() {
        let trusted = ["crm", "msdb"].map { TrustedDatabase($0, isOwnerAdministrator: true) }
        let risks = Self.risks(held: HeldAccess(trustedDatabases: trusted))
        #expect(risks.map(\.account) == [AccountName("db_owner", database: "crm")])
        #expect(risks.map(\.holder) == [.unlisted])
    }

    @Test func msdbCountsWithAnAdministratorOfItsOwn() {
        let held = HeldAccess(trustedDatabases: [TrustedDatabase("msdb", isOwnerAdministrator: true)])
        let msdb = AccessObject(.database, database: "msdb"), dbo = AccountName("dbo", database: "msdb")
        let user = AccountName("ann", database: "msdb")
        let installed = [AccessGrant(dbo, [], on: msdb, kind: .owned)], owner = [RoleMembership(Self.boss, in: dbo)]
        #expect(Self.risks(installed, in: owner, held: held, database: "msdb").isEmpty)
        let more = Self.risks(
            installed + [AccessGrant(user, ["CONTROL"], on: msdb)], in: owner + [RoleMembership(Self.ann, in: user)], held: held, database: "msdb"
        )
        #expect(more.map(\.kind) == [.administrator, .canBecomeAdministrator])
        #expect(more.filter { $0.account != Self.ann }.isEmpty)
    }

    // MARK: Programs

    @Test func startingProgramsComesInTwoShapes() {
        let ole = AccessObject(.routine, database: "master", schema: "sys", name: "sp_OACreate")
        for object in [Self.shell, ole, Self.master] {
            #expect(Self.risks([AccessGrant(Self.app, ["EXECUTE"], on: object)]).map(\.kind) == [.runsPrograms])
        }
        #expect(Self.risks([AccessGrant(Self.app, ["CONTROL"], on: Self.master)]).map(\.kind) == [.administrator, .runsPrograms])
        #expect(Self.risks([AccessGrant(Self.user, ["EXECUTE"], on: Self.shop)]).isEmpty)
    }

    /// Switched off is said, and is still a risk. An assembly has nothing to do
    /// with these settings.
    @Test func programsCanBeSwitchedOff() {
        let grants = [AccessGrant(Self.app, ["EXECUTE"], on: Self.shell), AccessGrant(Self.ann, ["UNSAFE ASSEMBLY"], on: .server)]
        let isOff = Self.risks(grants, held: HeldAccess(canStartPrograms: false))
        #expect(isOff.filter(\.isSwitchedOff).map(\.account) == [Self.app] && isOff.count == 2)
        for state in [true, nil] as [Bool?] {
            #expect(Self.risks(grants, held: HeldAccess(canStartPrograms: state)).filter(\.isSwitchedOff).isEmpty)
        }
    }

    /// On Linux the owner of `master` has no such programs to start.
    @Test func aServerWithoutTheseProgramsStartsNone() {
        let held = HeldAccess(gaps: [AccessGap(.programs, .reason(.engineHasNone))])
        #expect(Self.risks([AccessGrant(Self.app, ["CONTROL"], on: Self.master)], held: held).map(\.kind) == [.administrator])
    }

    @Test func aScriptIsAProgram() {
        let risks = Self.risks([AccessGrant(Self.user, ["EXECUTE ANY EXTERNAL SCRIPT"], on: Self.shop)])
        #expect(risks.map(\.kind) == [.runsPrograms] && risks.map(\.reach) == [.server])
        #expect(risks.map(\.needsExternalScripts) == [true])
        #expect(Self.risks([AccessGrant(Self.app, ["EXECUTE"], on: Self.shell)]).map(\.needsExternalScripts) == [false])
    }

    // MARK: Everybody

    @Test func whatPublicHasFromTheStartIsNoRisk() {
        let keys = ["VIEW ANY COLUMN MASTER KEY DEFINITION", "VIEW ANY COLUMN ENCRYPTION KEY DEFINITION"]
        let grants = [AccessGrant(Self.everyone, ["VIEW ANY DATABASE"], on: .server), AccessGrant(Self.users, keys, on: Self.shop)]
        #expect(Self.risks(grants).isEmpty)
        // Azure SQL Database gives the second to nobody.
        #expect(Self.risks([grants[1]], on: .azureSQLDatabase).map(\.kind) == [.openToEveryone])
    }

    /// What is read of a server on which nobody granted anything (observed on
    /// SQL Server 2022), with each role in the list of accounts. The reading
    /// leaves out the certificates and what `public` has on objects that come
    /// with the server.
    @Test(arguments: ["master", "msdb", "tempdb", "shop"])
    func nothingIsFoundOnAFreshServer(database: String) {
        func inside(_ name: String) -> AccountName { AccountName(name, database: database) }
        let object = AccessObject(.database, database: database)
        let keys = ["VIEW ANY COLUMN MASTER KEY DEFINITION", "VIEW ANY COLUMN ENCRYPTION KEY DEFINITION"]
        var grants = [
            AccessGrant(Self.everyone, ["VIEW ANY DATABASE"], on: .server), AccessGrant(Self.sysadmin, ["CONTROL SERVER"], on: .server),
            AccessGrant(AccountName("public", database: database, isEveryone: true), keys, on: object),
            AccessGrant(inside("dbo"), [], on: object, kind: .owned), AccessGrant(inside("db_owner"), ["CONTROL"], on: object),
            AccessGrant(inside("db_securityadmin"), ["ALTER ANY ROLE", "VIEW DEFINITION"], on: object),
            AccessGrant(inside("db_datareader"), ["SELECT"], on: object),
        ]
        if database != "shop" { grants.append(AccessGrant(inside("guest"), ["CONNECT"], on: object)) }
        var memberships = [RoleMembership(Self.boss, in: inside("dbo")), RoleMembership(inside("dbo"), in: inside("db_owner"))]
        var more = [AccountInfo(AccountName("##MS_PolicyEventProcessingLogin##"), canSignIn: false, isSystem: true)]
            + ["db_owner", "db_securityadmin", "db_datareader"].map { Self.role($0, in: database) }
        if database == "msdb" {
            let collector = inside("MS_DataCollectorInternalUser"), policy = inside("##MS_PolicyEventProcessingLogin##")
            more.append(AccountInfo(collector, kind: .databaseUser(orphaned: false), canSignIn: false))
            more += [
                "dc_admin", "dc_operator", "dc_proxy", "db_ssisadmin", "db_ssisltduser", "db_ssisoperator", "SQLAgentUserRole",
                "PolicyAdministratorRole",
            ].map { Self.role($0, in: database) }
            memberships += ["dc_admin", "db_ssisoperator", "SQLAgentUserRole"].map { RoleMembership(collector, in: inside($0)) }
            memberships += [
                RoleMembership(more[0].name, in: policy), RoleMembership(policy, in: inside("PolicyAdministratorRole")),
                RoleMembership(inside("dc_admin"), in: inside("dc_operator")),
            ]
            memberships += ["dc_operator", "dc_proxy"].flatMap { member in
                ["db_ssisltduser", "db_ssisoperator"].map { RoleMembership(inside(member), in: inside($0)) }
            }
        }
        let held = HeldAccess(trustedDatabases: [TrustedDatabase("msdb", isOwnerAdministrator: true)], canStartPrograms: false)
        let review = Self.review(grants, in: memberships, held: held, database: database, more: more)
        #expect(review.risks.map(\.kind) == [.administrator] && review.risks.map(\.account) == [Self.boss])
        for kind in Kind.allCases where kind.isAboutPrivileges && kind != .administrator {
            #expect(review.outcomes[kind] == .nothingFound, "\(kind)")
        }
    }

    @Test func whatPublicWasGivenIsOpen() {
        let tables = AccessObject(.table, database: "shop", schema: "dbo")
        let risks = Self.risks([
            AccessGrant(Self.users, ["SELECT"], on: tables), AccessGrant(Self.everyone, ["VIEW ANY DATABASE", "VIEW SERVER STATE"], on: .server),
        ])
        #expect(risks.map(\.kind) == [.openToEveryone, .openToEveryone])
        #expect(Set(risks.map(\.privilege)) == ["SELECT", "VIEW SERVER STATE"])
        #expect(risks.filter { $0.holder != .everyone }.isEmpty)
    }

    /// What may be passed on is counted in a row of its own.
    @Test func howManyTablesAreOpenIsCounted() {
        let tables = AccessObject(.table, database: "shop", schema: "dbo")
        let grants = [
            HeldGrant(AccessGrant(Self.users, ["SELECT"], on: tables), count: 4, example: "orders"),
            HeldGrant(AccessGrant(Self.users, ["SELECT"], on: tables, isGrantable: true), count: 1, example: "bills"),
        ]
        let risks = Self.risks(held: HeldAccess(grants: grants))
        #expect(risks.map(\.counted) == [AccessRisk.Counted(count: 5, example: "bills")])
        #expect(risks.map(\.privilege) == ["SELECT"] && risks.map(\.object) == [tables])
    }

    /// However many logins have no user of their own, it is one line.
    @Test func aGuestThatMayEnterIsEverybody() {
        let grants = [AccessGrant(Self.guest, ["CONNECT"], on: Self.shop)]
        let risks = Self.risks(grants, in: [RoleMembership(Self.ann, in: Self.guest)])
        #expect(risks.map(\.kind) == [.openToEveryone] && risks.map(\.holder) == [.everyone])
        // What it holds in a database that it cannot enter is of no use.
        let tables = AccessObject(.table, database: "shop", schema: "dbo")
        #expect(Self.risks([AccessGrant(Self.guest, ["SELECT"], on: tables)]).isEmpty)
    }

    @Test func aGuestIsAlwaysInTheDatabasesOfTheServer() {
        let guest = AccountName("guest", database: "master")
        #expect(Self.risks([AccessGrant(guest, ["CONNECT"], on: Self.master)], database: "master").isEmpty)
        let given = Self.risks([AccessGrant(guest, ["CONNECT", "EXECUTE"], on: Self.master)]).filter { $0.kind == .openToEveryone }
        #expect(given.map(\.privilege) == ["EXECUTE"])
    }

    /// What a role holds that it is in is everybody's as well.
    @Test func aRoleThatTheGuestIsInIsOpen() {
        func open(_ database: String, _ roles: [String]) -> [AccessRisk] {
            func inside(_ name: String) -> AccountName { AccountName(name, database: database) }
            let object = AccessObject(.database, database: database)
            let grants = [
                AccessGrant(inside("db_datareader"), ["SELECT"], on: object),
                AccessGrant(inside("db_denydatawriter"), ["INSERT", "UPDATE", "DELETE"], on: object, kind: .denied),
            ]
            return Self.risks(grants, in: zip(["guest"] + roles, roles).map { RoleMembership(inside($0), in: inside($1)) }, database: database)
        }
        for roles in [["db_datareader"], ["staff", "db_datareader"]] {
            let risks = open("msdb", roles)
            #expect(risks.map(\.kind) == [.openToEveryone] && risks.map(\.holder) == [.everyone])
            #expect(risks.map(\.object) == [Self.principal("db_datareader", "ROLE", in: "msdb")])
        }
        #expect(open("msdb", ["db_denydatawriter"]).isEmpty)
        // It may not enter this one.
        #expect(open("shop", ["db_datareader"]).isEmpty)
    }

    // MARK: Outcomes

    @Test func everyRuleAboutPrivilegesIsLookedFor() {
        let outcomes = Self.review().outcomes
        for kind in Kind.allCases where kind.isAboutPrivileges && kind != .administrator {
            #expect(outcomes[kind] == .nothingFound, "\(kind)")
        }
    }

    /// 10,000 users, each of whom may impersonate the next.
    @Test func aLongChainIsFollowedInOneGo() {
        let logins = (0..<10_000).map { "login\($0)" }
        let grants = zip(logins, logins.dropFirst() + ["boss"]).map {
            AccessGrant(AccountName($0), ["IMPERSONATE"], on: Self.principal($1, "LOGIN"))
        }
        var count = 0
        let time = ContinuousClock().measure { count = Self.risks(grants).count }
        #expect(count == 10_000)
        #expect(time < .seconds(60))
    }
}
