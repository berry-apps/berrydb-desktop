import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// Which privileges of MySQL and MariaDB are a risk, and on which server.
@Suite("Rules of MySQL and MariaDB")
struct MySQLRiskRulesTests {
    private typealias Kind = AccessRisk.Kind

    private static let mysql = AccessScope.Product.mysql(matchesWildcards: true), revoking = AccessScope.Product.mysql(matchesWildcards: false)
    private static let root = AccountName("root", host: "localhost"), app = AccountName("app", host: "%")
    private static let boss = AccountName("boss", host: "%"), staff = AccountName("staff", host: "%")
    private static let nobody = AccountName("", host: "localhost")
    private static let mysqlDatabase = AccessObject(.database, database: "mysql"), shop = AccessObject(.database, database: "shop")

    private static func grant(_ holder: AccountName, _ privileges: String..., on object: AccessObject = .server) -> AccessGrant {
        AccessGrant(holder, privileges, on: object)
    }

    private static func table(_ name: String, in database: String = "mysql", column: String? = nil) -> AccessObject {
        AccessObject(column == nil ? .table : .column, database: database, name: name, column: column)
    }

    private static func role(_ name: AccountName, isAdministrator: Bool = false) -> AccountInfo {
        AccountInfo(name, kind: .role, isAdministrator: isAdministrator, canSignIn: false)
    }

    /// `root` is an administrator and, unless `isRootOpen`, a system account.
    /// The rules are those that the product names.
    private static func review(
        _ grants: [AccessGrant], on product: AccessScope.Product = mysql, version: String? = "8.4.11", isRootOpen: Bool = false,
        accounts: [AccountInfo] = [AccountInfo(app)], in memberships: [RoleMembership] = [], everyone: [AccountName] = [],
        everyoneIsActive: Bool = true, counted: [HeldGrant] = []
    ) -> AccessReview {
        let scope = AccessScope(reader: root, everyone: everyone, everyoneIsActive: everyoneIsActive, product: product)
        let all = isRootOpen ? grants : grants + [grant(root, "SYSTEM_USER")]
        let listed = [AccountInfo(root, isAdministrator: true)] + accounts
        let signIn = listed.map { SignInFacts($0.name, hasEmptyPassword: false, expiry: .after(days: 90)) }
        return AccessReview(
            listing: AccountListing(scope: scope, accounts: listed), memberships: memberships,
            held: HeldAccess(grants: all.map { HeldGrant($0) } + counted, signIn: signIn, version: version),
            rules: AccessRules(owningCovers: [], denials: .ownServerGrant), readAt: Date(timeIntervalSince1970: 0)
        )
    }

    /// The kinds that `grants` give to `app`.
    private static func kinds(
        _ grants: AccessGrant..., on product: AccessScope.Product = mysql, version: String? = "8.4.11", isRootOpen: Bool = false
    ) -> [Kind] {
        review(grants, on: product, version: version, isRootOpen: isRootOpen).risks.filter { $0.account == app }.map(\.kind)
    }

    // MARK: Outcomes

    @Test(arguments: [mysql, .mariadb])
    func aServerWithoutRisksHasLookedForEachKind(product: AccessScope.Product) {
        let review = Self.review([Self.grant(Self.app, "SELECT", "INSERT", on: Self.shop)], on: product)
        #expect(review.risks.map(\.kind) == [.administrator])
        for kind in Kind.allCases where kind != .administrator {
            let isAbsent = kind == .passesRowSecurity || kind == .orphaned
            #expect(review.outcomes[kind] == (isAbsent ? .engineHasNone : .nothingFound), "\(kind)")
        }
    }

    /// What `mysql_system_users.sql` grants on MySQL 8.4.
    @Test func theAccountsOfTheServerAreNoRisk() {
        func ofServer(_ name: String, canSignIn: Bool = false) -> AccountInfo {
            AccountInfo(AccountName(name, host: "localhost"), canSignIn: canSignIn, isSystem: true)
        }
        let session = ofServer("mysql.session"), schema = ofServer("mysql.infoschema")
        let grants = [
            Self.grant(session.name, "SELECT", on: Self.table("user")),
            Self.grant(session.name, "SELECT", on: AccessObject(.database, database: "performance_schema")),
            Self.grant(
                session.name, "SUPER", "SHUTDOWN", "SYSTEM_VARIABLES_ADMIN", "SESSION_VARIABLES_ADMIN", "AUTHENTICATION_POLICY_ADMIN",
                "PERSIST_RO_VARIABLES_ADMIN", "CLONE_ADMIN", "BACKUP_ADMIN", "CONNECTION_ADMIN", "SYSTEM_USER", "AUDIT_ABORT_EXEMPT", "FIREWALL_EXEMPT"
            ),
            Self.grant(schema.name, "SELECT", "SYSTEM_USER", "AUDIT_ABORT_EXEMPT", "FIREWALL_EXEMPT"),
        ]
        let fresh = Self.review(grants, accounts: [session, schema])
        #expect(fresh.risks.map(\.account) == [Self.root])
        #expect(fresh.outcomes[.canBecomeAdministrator] == .nothingFound && fresh.outcomes[.changesAccounts] == .nothingFound)

        // One that was unlocked is open to whoever has its password.
        let unlocked = Self.review(grants, accounts: [ofServer("mysql.session", canSignIn: true)])
        #expect(unlocked.risks.filter { $0.account == session.name }.map(\.kind) == [.canBecomeAdministrator, .changesAccounts])

        let sys = ofServer("mysql.sys")
        #expect(Self.review([Self.grant(sys.name, "SUPER", "SYSTEM_USER")], accounts: [sys]).risks.map(\.account) == [Self.root])
    }

    /// A person can unlock it again.
    @Test func anAccountThatAPersonLockedCounts() {
        let review = Self.review([Self.grant(Self.boss, "SUPER", "SYSTEM_USER")], accounts: [AccountInfo(Self.boss, canSignIn: false)])
        #expect(review.risks.filter { $0.account == Self.boss }.map(\.kind) == [.canBecomeAdministrator, .changesAccounts])
    }

    // MARK: Administrators

    /// SUPER alone gives no right to data.
    @Test(arguments: [mysql, .mariadb])
    func anAdministratorIsOneByAllItsRights(product: AccessScope.Product) {
        let review = Self.review(
            [Self.grant(Self.root, "SUPER", "CREATE USER", "INSERT", "FILE"), Self.grant(Self.app, "SUPER")], on: product, version: nil
        )
        #expect(review.risks.filter { $0.account == Self.root }.map(\.kind) == [.administrator])
        #expect(review.risks.filter { $0.kind == .administrator }.map(\.account) == [Self.root])
    }

    /// MariaDB can deny what an administrator does without. A partial revoke
    /// always takes something back.
    @Test(arguments: [
        ("SHUTDOWN", .server, true), ("SELECT", shop, true), ("SELECT", AccessObject(.database, database: "my%"), true),
        ("CREATE USER", .server, false), ("SELECT", .server, false), ("UPDATE", mysqlDatabase, false),
    ] as [(String, AccessObject, Bool)])
    func aDenialOfAnotherPrivilegeLeavesAnAdministrator(privilege: String, place: AccessObject, isAdministrator: Bool) {
        func found(_ product: AccessScope.Product) -> Bool {
            let denial = AccessGrant(Self.boss, [privilege], on: place, kind: .denied)
            return Self.review([denial], on: product, accounts: [AccountInfo(Self.boss, isAdministrator: true)]).risks
                .contains { $0.kind == .administrator && $0.account == Self.boss }
        }
        #expect(found(.mariadb) == isAdministrator)
        #expect(!found(Self.revoking))
    }

    // MARK: Writing to the grant tables

    @Test(arguments: [mysql, .mariadb], ["INSERT", "UPDATE"])
    func whoWritesToTheGrantTablesCanBecomeAnAdministrator(product: AccessScope.Product, privilege: String) {
        let places = [
            AccessObject.server, Self.mysqlDatabase, AccessObject(.database, database: "my%"), Self.table("user"), Self.table("db"),
            Self.table("user", column: "authentication_string"),
        ]
        for place in places {
            #expect(Self.kinds(Self.grant(Self.app, privilege, on: place), on: product).contains(.canBecomeAdministrator), "\(place)")
        }
        let harmless = [Self.shop, Self.table("time_zone"), Self.table("user", in: "shop"), AccessObject(.table, database: "shop")]
        for place in harmless {
            #expect(Self.kinds(Self.grant(Self.app, privilege, on: place), on: product).isEmpty, "\(place)")
        }
        #expect(Self.kinds(Self.grant(Self.app, "SELECT", "DELETE"), on: product).isEmpty)
    }

    /// What a partial revoke takes back is the account's own right on the
    /// whole server. A right on the database, or one of a role, stays.
    @Test func aPartialRevokeStopsWhatItNames() {
        func revoke(_ privileges: String..., in database: String = "mysql") -> AccessGrant {
            AccessGrant(Self.app, privileges, on: AccessObject(.database, database: database), kind: .denied)
        }
        let writes = Self.grant(Self.app, "INSERT", "UPDATE")
        #expect(Self.kinds(writes, revoke("INSERT", "UPDATE"), on: Self.revoking).isEmpty)
        #expect(Self.kinds(writes, revoke("INSERT"), on: Self.revoking) == [.canBecomeAdministrator])
        #expect(Self.kinds(writes, revoke("INSERT", "UPDATE", in: "shop"), on: Self.revoking).contains(.canBecomeAdministrator))
        let byRole = Self.review(
            [writes, revoke("INSERT", "UPDATE"), Self.grant(Self.staff, "UPDATE")], on: Self.revoking,
            accounts: [AccountInfo(Self.app), Self.role(Self.staff)], in: [RoleMembership(Self.app, in: Self.staff)]
        )
        #expect(byRole.risks.filter { $0.kind == .canBecomeAdministrator }.map(\.path) == [[Self.staff]])
        // Under partial revokes a wildcard is an ordinary character.
        #expect(Self.kinds(Self.grant(Self.app, "UPDATE", on: AccessObject(.database, database: "my%")), on: Self.revoking).isEmpty)
    }

    // MARK: Changing and acting as other accounts

    /// Without SYSTEM_USER, which MariaDB and MySQL before 8.0.16 do not have,
    /// every account can be changed.
    @Test(arguments: [(mysql, "5.7.44"), (mysql, "8.0.15"), (mysql, nil), (.mariadb, "11.8.9-MariaDB"), (.mariadb, nil)]
        as [(AccessScope.Product, String?)])
    func createUserReachesAnUnprotectedAdministrator(product: AccessScope.Product, version: String?) {
        let found = Self.kinds(Self.grant(Self.app, "CREATE USER"), on: product, version: version, isRootOpen: true)
        #expect(found == [.canBecomeAdministrator, .changesAccounts])
    }

    @Test(arguments: ["CREATE USER", "ROLE_ADMIN", "SUPER", "SET_ANY_DEFINER", "SET_USER_ID"])
    func aSystemAccountIsOutOfReachForOthers(privilege: String) {
        let changes: [Kind] = ["CREATE USER", "ROLE_ADMIN", "SUPER"].contains(privilege) ? [.changesAccounts] : []
        #expect(Self.kinds(Self.grant(Self.app, privilege)) == changes)
        #expect(Self.kinds(Self.grant(Self.app, privilege), isRootOpen: true) == [.canBecomeAdministrator] + changes)
        #expect(Self.kinds(Self.grant(Self.app, privilege, "SYSTEM_USER")) == [.canBecomeAdministrator] + changes)
    }

    /// The role protects a session, and not the account.
    @Test func aRoleDoesNotProtectItsMembers() {
        let dba = AccountName("dba", host: "%")
        let review = Self.review(
            [Self.grant(dba, "SYSTEM_USER"), Self.grant(Self.app, "CREATE USER")],
            accounts: [AccountInfo(Self.app), AccountInfo(Self.boss), Self.role(dba, isAdministrator: true)], in: [RoleMembership(Self.boss, in: dba)]
        )
        #expect(review.risks.filter { $0.kind == .canBecomeAdministrator }.map(\.account) == [Self.app])
    }

    /// It would get what it has already. Another administrator that is no
    /// system account is one to become.
    @Test(arguments: ["CREATE USER", "PROXY"])
    func aLimitedAdministratorDoesNotBecomeOneThroughItself(privilege: String) {
        let object = privilege == "PROXY" ? AccessObject(.principal, name: Self.boss.text, classWord: "USER") : .server
        let limits = AccessGrant(Self.boss, ["INSERT", "UPDATE"], on: Self.mysqlDatabase, kind: .denied)
        func found(_ others: AccountInfo..., grants: [AccessGrant] = [], in memberships: [RoleMembership] = []) -> [AccountName] {
            Self.review(
                [Self.grant(Self.boss, privilege, on: object), limits] + grants, on: Self.revoking,
                accounts: [AccountInfo(Self.boss, isAdministrator: true)] + others, in: memberships
            ).risks.filter { $0.kind == .canBecomeAdministrator }.map(\.account)
        }
        #expect(found().isEmpty)
        #expect(found(AccountInfo(Self.app), grants: [Self.grant(Self.app, privilege, on: object)]) == [Self.app])
        if privilege == "CREATE USER" {
            #expect(found(AccountInfo(Self.app, isAdministrator: true)) == [Self.boss])
            #expect(found(grants: [Self.grant(Self.boss, "SYSTEM_USER")]) == [Self.boss])
        }
    }

    /// Neither do the members of a role that is limited.
    @Test func theMembersOfALimitedRoleDoNotBecomeOneThroughIt() {
        let review = Self.review(
            [Self.grant(Self.staff, "CREATE USER"), AccessGrant(Self.staff, ["UPDATE"], on: Self.mysqlDatabase, kind: .denied)],
            on: Self.revoking, accounts: [AccountInfo(Self.app), AccountInfo(Self.boss), Self.role(Self.staff, isAdministrator: true)],
            in: [RoleMembership(Self.app, in: Self.staff), RoleMembership(Self.boss, in: Self.staff)]
        )
        #expect(review.risks.filter { $0.kind == .canBecomeAdministrator }.isEmpty)
        #expect(review.risks.filter { $0.kind == .changesAccounts }.map(\.account) == [Self.app, Self.boss])
    }

    /// One to everybody beats a grant on any level. One on a pattern can be
    /// passed over for a grant that fits better.
    @Test func whatMariaDBDeniesIsNoRisk() {
        let everyone = AccountName("PUBLIC", host: "", isEveryone: true)
        func deny(_ holder: AccountName, _ privileges: String..., on object: AccessObject = .server) -> AccessGrant {
            AccessGrant(holder, privileges, on: object, kind: .denied)
        }
        func found(_ grants: AccessGrant...) -> [Kind] {
            Self.review(grants, on: .mariadb, version: "13.1.2-MariaDB", everyone: [everyone]).risks.filter { $0.account != Self.root }.map(\.kind)
        }
        let file = Self.grant(Self.app, "FILE", "PROCESS"), writes = Self.grant(Self.app, "UPDATE")
        #expect(found(file) == [.reachesFiles])
        #expect(found(file, deny(Self.app, "FILE")).isEmpty)
        #expect(found(file, deny(everyone, "FILE")).isEmpty)
        #expect(found(file, deny(Self.boss, "FILE")) == [.reachesFiles])
        #expect(found(Self.grant(everyone, "SELECT", on: Self.shop), deny(everyone, "SELECT")).isEmpty)
        #expect(found(Self.grant(Self.app, "UPDATE", on: Self.table("user")), deny(everyone, "UPDATE")).isEmpty)
        #expect(found(writes, deny(Self.app, "UPDATE", on: Self.mysqlDatabase)).isEmpty)
        #expect(found(writes, deny(Self.app, "UPDATE", on: AccessObject(.database, database: "my%"))) == [.canBecomeAdministrator])
    }

    /// A partial revoke is one for its holder alone.
    @Test func whatPublicIsDeniedOnTheGrantTablesNobodyHas() {
        func found(_ grant: AccessGrant, _ everyone: AccountName, on product: AccessScope.Product) -> [Kind] {
            let denial = AccessGrant(everyone, ["UPDATE"], on: Self.mysqlDatabase, kind: .denied)
            return Self.review([grant, denial], on: product, everyone: [everyone]).risks.filter { $0.account == Self.app }.map(\.kind)
        }
        let everyone = AccountName("PUBLIC", host: "", isEveryone: true), role = AccountName("staff", host: "%", isEveryone: true)
        for place in [AccessObject.server, Self.mysqlDatabase] {
            #expect(found(Self.grant(Self.app, "UPDATE", on: place), everyone, on: .mariadb).isEmpty)
        }
        #expect(found(Self.grant(Self.app, "INSERT"), everyone, on: .mariadb) == [.canBecomeAdministrator, .runsPrograms])
        #expect(found(Self.grant(Self.app, "UPDATE"), role, on: Self.revoking) == [.canBecomeAdministrator])
    }

    /// The first reaches every account, and the second `app` at each host.
    @Test func aDenialToTheHolderLeavesWhatOthersHaveByItsGrant() {
        func found(_ holder: AccountName) -> [Kind] {
            let others = [AccountInfo(Self.app), AccountInfo(AccountName("app", host: "localhost"))]
            let denial = AccessGrant(holder, ["UPDATE"], on: .server, kind: .denied)
            return Self.review([Self.grant(holder, "UPDATE", on: Self.mysqlDatabase), denial], on: .mariadb, accounts: others).risks
                .filter { $0.account != Self.root }.map(\.kind)
        }
        #expect(Set(found(AccountName("", host: "%"))) == [.canBecomeAdministrator, .openToEveryone])
        #expect(found(Self.app) == [.canBecomeAdministrator])
    }

    /// One of the two privileges can come from a role, and both from one.
    @Test(arguments: [true, false])
    func twoPrivilegesFromTwoPlacesCount(isActive: Bool) {
        let accounts = [AccountInfo(Self.app), AccountInfo(Self.boss), Self.role(Self.staff)]
        let member = [RoleMembership(Self.app, in: Self.staff, isActive: isActive)]
        func found(_ grants: AccessGrant...) -> [AccessRisk] {
            Self.review(grants, accounts: accounts, in: member).risks.filter { $0.kind == .canBecomeAdministrator }
        }
        let split = found(Self.grant(Self.app, "CREATE USER"), Self.grant(Self.staff, "SYSTEM_USER"), Self.grant(Self.boss, "CREATE USER"))
        #expect(split.map(\.account) == [Self.app])
        #expect(split.map(\.path) == [[]] && split.map(\.isActive) == [isActive])
        let whole = found(Self.grant(Self.staff, "CREATE USER", "SYSTEM_USER"))
        #expect(whole.map(\.account) == [Self.app])
        #expect(whole.map(\.path) == [[Self.staff]] && whole.map(\.isActive) == [isActive])
    }

    @Test func whatEverybodyHasCountsWithAnAccountsOwn() {
        let everyone = AccountName("staff", host: "%", isEveryone: true)
        let review = Self.review(
            [Self.grant(everyone, "CREATE USER"), Self.grant(Self.app, "SYSTEM_USER")], accounts: [AccountInfo(Self.app), Self.role(everyone)],
            everyone: [everyone]
        )
        #expect(review.risks.filter { $0.kind == .canBecomeAdministrator }.map(\.account) == [Self.app])
    }

    @Test func mariaDBHasSetUserOfItsOwn() {
        let found = Self.kinds(Self.grant(Self.app, "SET USER"), on: .mariadb, version: "11.8.9-MariaDB", isRootOpen: true)
        #expect(found == [.canBecomeAdministrator])
    }

    /// SET USER left SUPER with 11.0. MySQL grants roles from 8.0 on.
    @Test(arguments: [
        (.mariadb, "10.11.6-MariaDB", [.canBecomeAdministrator]), (.mariadb, "5.5.5-10.11.6-MariaDB", [.canBecomeAdministrator]),
        (.mariadb, nil, [.canBecomeAdministrator]), (.mariadb, "11.0.2-MariaDB", []), (.mariadb, "5.5.5-11.4.2-MariaDB", []),
        (mysql, "5.7.44", [.canBecomeAdministrator]), (mysql, "8.0.11", [.canBecomeAdministrator, .changesAccounts]),
        (mysql, nil, [.canBecomeAdministrator, .changesAccounts]),
    ] as [(AccessScope.Product, String?, [AccessRisk.Kind])])
    func superDependsOnTheVersion(product: AccessScope.Product, version: String?, expected: [AccessRisk.Kind]) {
        #expect(Self.kinds(Self.grant(Self.app, "SUPER"), on: product, version: version, isRootOpen: true) == expected)
    }

    @Test(arguments: [mysql, .mariadb])
    func whoCanActAsAnAdministratorCanBecomeOne(product: AccessScope.Product) {
        func proxy(_ name: String) -> [Kind] {
            Self.kinds(Self.grant(Self.app, "PROXY", on: AccessObject(.principal, name: name, classWord: "USER")), on: product)
        }
        for name in ["root@localhost", "", "@%"] { #expect(proxy(name) == [.canBecomeAdministrator], "\(name)") }
        #expect(proxy("boss@%").isEmpty)
    }

    // MARK: Files and programs

    @Test(arguments: [mysql, .mariadb])
    func fileReachesTheFilesOfTheServer(product: AccessScope.Product) {
        #expect(Self.kinds(Self.grant(Self.app, "FILE"), on: product) == [.reachesFiles])
    }

    /// A library is loaded once a row names it.
    @Test(arguments: [mysql, .mariadb])
    func whoRegistersALibraryRunsPrograms(product: AccessScope.Product) {
        for place in [AccessObject.server, Self.mysqlDatabase] {
            #expect(Self.kinds(Self.grant(Self.app, "INSERT", on: place), on: product) == [.canBecomeAdministrator, .runsPrograms])
        }
        for name in ["func", "plugin", "component"] {
            #expect(Self.kinds(Self.grant(Self.app, "INSERT", on: Self.table(name)), on: product) == [.runsPrograms], "\(name)")
        }
        #expect(Self.kinds(Self.grant(Self.app, "UPDATE"), on: product) == [.canBecomeAdministrator])
        #expect(Self.kinds(Self.grant(Self.app, "INSERT", on: Self.table("user")), on: product) == [.canBecomeAdministrator])
    }

    // MARK: Open to everyone

    @Test(arguments: [mysql, .mariadb])
    func anAccountWithoutANameIsOpenToEveryone(product: AccessScope.Product) {
        func found(_ account: AccountInfo) -> [Kind] {
            Self.review([], on: product, accounts: [account]).risks.filter { $0.account == account.name }.map(\.kind)
        }
        #expect(found(AccountInfo(Self.nobody)) == [.openToEveryone])
        #expect(found(AccountInfo(Self.nobody, isAdministrator: true)) == [.administrator, .openToEveryone])
        #expect(found(AccountInfo(Self.nobody, canSignIn: false)).isEmpty)
    }

    /// It holds for every account, also where none has the empty name.
    @Test(arguments: [mysql, .mariadb])
    func aDatabaseGrantedToAnEmptyNameIsOpenToEveryone(product: AccessScope.Product) {
        let test = AccessObject(.database, database: "test")
        let review = Self.review([Self.grant(Self.nobody, "INSERT", on: test)], on: product)
        let open = review.risks.filter { $0.kind == .openToEveryone }
        #expect(open.map(\.holder) == [.everyone] && open.map(\.object) == [test])
        #expect(open.map(\.account.name) == [""] && open.map(\.privilege) == ["INSERT"])
    }

    @Test(arguments: [true, false])
    func whatAMandatoryRoleHasIsOpenToEveryone(isActive: Bool) {
        let everyone = AccountName("staff", host: "%", isEveryone: true), inner = AccountName("inner", host: "%")
        let review = Self.review(
            [Self.grant(everyone, "SELECT", on: Self.shop), Self.grant(inner, "FILE")],
            accounts: [AccountInfo(Self.app), Self.role(everyone), Self.role(inner)], in: [RoleMembership(everyone, in: inner)],
            everyone: [everyone], everyoneIsActive: isActive
        )
        let open = review.risks.filter { $0.kind != .administrator }
        #expect(open.map(\.kind) == [.reachesFiles, .openToEveryone, .openToEveryone])
        #expect(open.map(\.account) == [everyone, everyone, everyone])
        #expect(open.map(\.privilege) == ["FILE", "FILE", "SELECT"])
        #expect(open.map(\.isActive) == [isActive, isActive, isActive])
    }

    /// Two rows about one object are one entry.
    @Test func whatPublicHasOnMariaDBIsOpenToEveryone() {
        let everyone = AccountName("PUBLIC", host: "", isEveryone: true)
        let grants = [
            Self.grant(everyone, "SELECT", "INSERT", on: Self.shop), Self.grant(everyone, "UPDATE", on: Self.shop),
            Self.grant(everyone, "SELECT", on: Self.table("orders", in: "shop")),
        ]
        let open = Self.review(grants, on: .mariadb, everyone: [everyone]).risks.filter { $0.kind == .openToEveryone }
        #expect(open.map(\.holder) == [.everyone, .everyone])
        #expect(open.map(\.privilege) == ["SELECT", "SELECT, INSERT, UPDATE"])
        #expect(open.map(\.reach) == [Self.shop, Self.shop])
    }

    /// Two privileges that are counted need not be on the same tables.
    @Test func howManyTablesAreOpenIsCounted() {
        let everyone = AccountName("PUBLIC", host: "", isEveryone: true), tables = AccessObject(.table, database: "shop")
        func counted(_ privilege: String, _ count: Int, _ example: String, isGrantable: Bool = false) -> HeldGrant {
            HeldGrant(AccessGrant(everyone, [privilege], on: tables, isGrantable: isGrantable), count: count, example: example)
        }
        let open = Self.review(
            [], on: .mariadb, everyone: [everyone],
            counted: [counted("INSERT", 2, "orders"), counted("SELECT", 7, "bills"), counted("INSERT", 1, "carts", isGrantable: true)]
        ).risks.filter { $0.kind == .openToEveryone }
        #expect(open.map(\.privilege) == ["INSERT", "SELECT"])
        #expect(open.map(\.counted) == [AccessRisk.Counted(count: 3, example: "carts"), AccessRisk.Counted(count: 7, example: "bills")])
    }

    // MARK: Accounts of a provider

    /// The name of `root` is that of an own account elsewhere.
    @Test func anAccountOfAProviderIsMarkedAndListed() {
        let provider = AccountName("rdsadmin", host: "localhost")
        let review = Self.review([], accounts: [AccountInfo(provider, isAdministrator: true)])
        #expect(review.risks.map(\.account) == [provider, Self.root])
        #expect(review.risks.map(\.isProviders) == [true, false])
    }

    // MARK: Size

    /// One name at each address.
    @Test func aLargeServerIsWeighedInOneGo() {
        let roles = (0..<200).map { AccountName("role\($0)", host: "%") }
        let users = (0..<10_000).map { AccountName("app", host: "10.0.\($0 / 250).\($0 % 250)") }
        let memberships = users.enumerated().map { RoleMembership($1, in: roles[$0 % 200]) }
        let onRoles = roles.map { Self.grant($0, "CREATE USER") }, ofUsers = users.map { Self.grant($0, "SYSTEM_USER") }
        let onTables = (0..<40_000).map { Self.grant(users[$0 % 10_000], "SELECT", on: Self.table("t\($0)", in: "shop")) }
        var count = 0
        let time = ContinuousClock().measure {
            count = Self.review(
                onRoles + ofUsers + onTables, accounts: roles.map { Self.role($0) } + users.map { AccountInfo($0) }, in: memberships
            ).risks.filter { $0.kind == .canBecomeAdministrator }.count
        }
        #expect(count == 10_000)
        #expect(time < .seconds(60))
    }
}
