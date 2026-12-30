import BerryDriverKit
import Testing

@testable import BerryCore

@Suite("User access: following roles")
struct UserAccessResolverTests {
    private static let everyone = AccountName("PUBLIC", isEveryone: true)
    private let app = AccountInfo(AccountName("app"))
    private let shop = AccessObject(.database, database: "shop")
    private let sales = AccessObject(.schema, database: "shop", schema: "sales")
    private let orders = AccessObject(.table, database: "shop", schema: "sales", name: "orders")

    private func postgres(_ accounts: [AccountInfo], _ memberships: [RoleMembership]) -> AccessResolver {
        AccessResolver(
            scope: AccessScope(
                reader: AccountName("postgres"), database: "shop", everyone: [Self.everyone], product: .postgres(version: 170_000)
            ),
            rules: AccessRules(owningCovers: [.table], gates: [.schema: "USAGE", .database: "CONNECT"], administratorIsInherited: false),
            accounts: accounts, memberships: memberships
        )
    }

    private func sqlServer(_ accounts: [AccountInfo], _ memberships: [RoleMembership] = []) -> AccessResolver {
        AccessResolver(
            scope: AccessScope(reader: AccountName("sa"), database: "shop", product: .sqlServer),
            rules: AccessRules(owningCovers: [.database, .schema, .table]), accounts: accounts, memberships: memberships
        )
    }

    private func role(_ name: String, isAdministrator: Bool = false) -> AccountInfo {
        AccountInfo(AccountName(name), kind: .role, isAdministrator: isAdministrator, canSignIn: false)
    }

    private var openGates: [AccessGrant] {
        [AccessGrant(Self.everyone, ["CONNECT"], on: shop), AccessGrant(Self.everyone, ["USAGE"], on: sales)]
    }

    @Test func aRoleInARoleIsListedWithItsPath() throws {
        let staff = role("staff"), readers = role("readers")
        let resolver = postgres([app, staff, readers], [
            RoleMembership(app.name, in: staff.name), RoleMembership(staff.name, in: readers.name),
        ])
        #expect(Set(resolver.holders(for: app.name)) == [app.name, staff.name, readers.name, Self.everyone])

        let access = resolver.access(of: app, grants: openGates + [AccessGrant(readers.name, ["SELECT"], on: orders)])
        let table = try #require(access.objects.first { $0.object == orders })
        #expect(table.entries.map(\.path) == [[staff.name, readers.name]])
        #expect(table.effective == ["SELECT"])
        #expect(table.missingGate == nil)
        #expect(access.roles.map(\.path) == [[staff.name], [staff.name, readers.name]])
        #expect(resolver.access(of: readers, grants: []).members.map(\.path) == [[staff.name], [staff.name, app.name]])
    }

    @Test func aCircleOfRolesEnds() {
        let one = role("one"), two = role("two")
        let resolver = postgres([one, two], [RoleMembership(one.name, in: two.name), RoleMembership(two.name, in: one.name)])
        #expect(resolver.roles(of: one.name).map(\.path) == [[two.name]])
        #expect(resolver.members(of: one.name).map(\.path) == [[two.name]])
    }

    /// An active way counts even when an inactive one is shorter.
    @Test func aRoleThatTakesSetRoleDoesNotCount() throws {
        let asked = role("asked"), staff = role("staff")
        let inactive = RoleMembership(app.name, in: asked.name, isActive: false)
        let grants = openGates + [AccessGrant(asked.name, ["SELECT"], on: orders)]

        let one = postgres([app, asked, staff], [inactive]).access(of: app, grants: grants)
        let table = try #require(one.objects.first { $0.object == orders })
        #expect(table.effective.isEmpty)
        #expect(table.entries.map(\.isActive) == [false])

        let both = postgres([app, asked, staff], [
            inactive, RoleMembership(app.name, in: staff.name), RoleMembership(staff.name, in: asked.name),
        ]).access(of: app, grants: grants)
        #expect(both.objects.first { $0.object == orders }?.effective == ["SELECT"])
    }

    @Test func privilegesOfEverybodyAreMarked() throws {
        let access = postgres([app], []).access(of: app, grants: openGates + [AccessGrant(Self.everyone, ["SELECT"], on: orders)])
        let entry = try #require(access.objects.first { $0.object == orders }?.entries.first)
        #expect(entry.isEveryone)
        #expect(entry.roles.isEmpty)
    }

    @Test func aMissingGateIsNamed() throws {
        let grants = [AccessGrant(Self.everyone, ["CONNECT"], on: shop), AccessGrant(app.name, ["SELECT"], on: orders)]
        let resolver = postgres([app], [])
        let access = resolver.access(of: app, grants: grants)
        #expect(access.objects.first { $0.object == orders }?.missingGate == AccessGate(privilege: "USAGE", object: sales))
        let table = try #require(resolver.access(to: orders, grants: grants).first)
        #expect(table.verbs.isEmpty)
        #expect(table.missingGate?.object == sales)
    }

    @Test func aSuperuserIsShownAsOne() {
        let admins = role("admins", isAdministrator: true)
        let boss = AccountInfo(AccountName("boss"), isAdministrator: true)
        let membership = [RoleMembership(app.name, in: admins.name)]
        #expect(postgres([boss], []).access(of: boss, grants: []).administrator == .itself)
        // PostgreSQL hands the attribute on only through SET ROLE.
        #expect(postgres([app, admins], membership).access(of: app, grants: []).administrator == .possible([admins.name]))
        #expect(sqlServer([app, admins], membership).access(of: app, grants: []).administrator == .through([admins.name]))
        #expect(postgres([boss], []).access(to: orders, grants: []).first?.verbs == Set(AccessVerb.allCases))
        #expect(postgres([app, admins], membership).access(to: orders, grants: []).first?.verbs == [])
    }

    // MARK: Denials

    private var user: AccountName { AccountName("app", database: "shop") }

    @Test func aDenialWinsOverAGrant() throws {
        let denied = AccountName("no", database: "shop")
        let resolver = sqlServer([app], [
            RoleMembership(app.name, in: user), RoleMembership(user, in: denied),
        ])
        let grants = [
            AccessGrant(user, ["INSERT", "SELECT"], on: orders), AccessGrant(denied, ["SELECT"], on: sales, kind: .denied),
        ]
        let table = try #require(resolver.access(of: app, grants: grants).objects.first { $0.object == orders })
        #expect(table.effective == ["INSERT"])
        let reach = try #require(resolver.access(to: orders, grants: grants).first)
        #expect(reach.verbs == [.insert])
        #expect(reach.entries.contains { $0.grant.kind == .denied && $0.roles == [denied] })
        // The user of a login is the login itself, not a role.
        #expect(reach.entries.contains { $0.grant.privileges == ["INSERT", "SELECT"] && $0.roles.isEmpty })
    }

    /// The one exception SQL Server documents: a DENY on a table does not
    /// beat a GRANT on its column.
    @Test func aDenialOnATableLeavesAGrantOnItsColumn() throws {
        var column = orders
        (column.level, column.column) = (.column, "total")
        let resolver = sqlServer([app], [RoleMembership(app.name, in: user)])
        let table = AccessGrant(user, ["SELECT"], on: orders, kind: .denied), granted = AccessGrant(user, ["SELECT"], on: column)
        let reach = try #require(resolver.access(to: orders, grants: [table, granted]).first)
        #expect(reach.verbs.isEmpty)
        #expect(reach.columnVerbs == [.read])
        let schema = AccessGrant(user, ["SELECT"], on: sales, kind: .denied)
        #expect(resolver.access(to: orders, grants: [schema, granted]).first?.columnVerbs == [])
    }

    /// An object that is listed because of a denial alone still has what its
    /// schema gives.
    @Test func aDenialLeavesWhatTheSchemaGives() throws {
        let resolver = sqlServer([app], [RoleMembership(app.name, in: user)])
        let grants = [AccessGrant(user, ["INSERT", "SELECT"], on: sales), AccessGrant(user, ["SELECT"], on: orders, kind: .denied)]
        let table = try #require(resolver.access(of: app, grants: grants).objects.first { $0.object == orders })
        #expect(table.effective == ["INSERT"])
        #expect(table.fromAbove.map(\.grant.object) == [sales])
        #expect(table.fromAbove.map(\.grant.privileges) == [["INSERT"]])
        #expect(resolver.access(to: orders, grants: grants).first?.verbs == [.insert])
    }

    /// "read" alone would hide the first thing an audit asks about.
    @Test func aDeniedColumnIsPartOfTheAnswer() throws {
        var salary = orders
        (salary.level, salary.column) = (.column, "salary")
        let resolver = sqlServer([app], [RoleMembership(app.name, in: user)])
        let grants = [AccessGrant(user, ["INSERT", "SELECT"], on: orders), AccessGrant(user, ["SELECT"], on: salary, kind: .denied)]
        let reach = try #require(resolver.access(to: orders, grants: grants).first)
        #expect(reach.verbs == [.read, .insert])
        #expect(reach.deniedColumnVerbs == [.read])
        #expect(resolver.access(of: app, grants: grants).objects.first { $0.object == salary }?.effective == ["INSERT"])
    }

    @Test func aRightThatEmptiesATableDeletesItsRows() throws {
        let rules = AccessRules(owningCovers: [], emptiesTables: ["ALTER"])
        let resolver = AccessResolver(
            scope: AccessScope(reader: AccountName("sa"), database: "shop", product: .sqlServer), rules: rules, accounts: [app],
            memberships: [RoleMembership(app.name, in: user)]
        )
        let grants = [AccessGrant(user, ["ALTER"], on: orders), AccessGrant(user, ["DELETE"], on: orders, kind: .denied)]
        #expect(resolver.access(to: orders, grants: grants).first?.verbs == [.delete])
    }

    // MARK: Restrictions of MySQL

    private func mysql(_ accounts: [AccountInfo], _ memberships: [RoleMembership] = []) -> AccessResolver {
        AccessResolver(
            scope: AccessScope(reader: AccountName("root", host: "%"), product: .mysql(matchesWildcards: false)),
            rules: AccessRules(owningCovers: [], denials: .ownServerGrant, emptiesTables: ["DROP"]), accounts: accounts,
            memberships: memberships
        )
    }

    /// A restriction limits an administrator like anybody else, and leaves
    /// the privileges it does not name.
    @Test func aRestrictionLimitsAnAdministrator() throws {
        let boss = AccountInfo(AccountName("boss", host: "%"), isAdministrator: true)
        let hr = AccessObject(.database, database: "hr"), staff = AccessObject(.table, database: "hr", name: "staff")
        let grants = [
            AccessGrant(boss.name, ["DELETE", "INSERT", "SELECT", "SUPER", "UPDATE"], on: .server),
            AccessGrant(boss.name, ["SELECT", "UPDATE"], on: hr, kind: .denied),
        ]
        let access = mysql([boss]).access(of: boss, grants: grants)
        #expect(access.administrator == nil)
        #expect(access.objects.first { $0.object == hr }?.effective == ["DELETE", "INSERT"])
        #expect(mysql([boss]).access(to: staff, grants: grants).first?.verbs == [.insert, .delete])
        #expect(mysql([boss]).access(of: boss, grants: [grants[0]]).administrator == .itself)
    }

    /// It takes the holder's privilege on the whole server away, not what a
    /// role or a grant inside the database gives.
    @Test func aRestrictionLeavesOtherWays() throws {
        let one = AccountInfo(AccountName("one", host: "%")), two = AccountInfo(AccountName("two", host: "%"))
        let readers = AccountName("readers", host: "%")
        let staff = AccessObject(.table, database: "hr", name: "staff"), hr = AccessObject(.database, database: "hr")
        var grants = [AccessGrant(one.name, ["SELECT"], on: staff), AccessGrant(readers, ["SELECT"], on: .server)]
        for name in [one.name, two.name] {
            grants.append(AccessGrant(name, ["SELECT"], on: .server))
            grants.append(AccessGrant(name, ["SELECT"], on: hr, kind: .denied))
        }
        let resolver = mysql([one, two], [RoleMembership(two.name, in: readers)])
        #expect(resolver.access(to: staff, grants: grants).map(\.verbs) == [[.read], [.read]])
        #expect(mysql([two]).access(to: staff, grants: grants).map(\.verbs) == [[]])
    }

    /// The database of a grant is a pattern in the view of one account too.
    @Test func aPatternReachesTheTablesOfItsDatabases() throws {
        let resolver = AccessResolver(
            scope: AccessScope(reader: AccountName("root", host: "%"), product: .mysql(matchesWildcards: true)),
            rules: AccessRules(owningCovers: []), accounts: [app], memberships: []
        )
        let table = AccessObject(.table, database: "shop_1", name: "orders")
        let access = resolver.access(of: app, grants: [
            AccessGrant(app.name, ["SELECT"], on: AccessObject(.database, database: "shop%")), AccessGrant(app.name, ["INSERT"], on: table),
        ])
        #expect(access.objects.first { $0.object == table }?.effective == ["INSERT", "SELECT"])
    }

    /// Under partial revokes a wildcard is an ordinary character.
    @Test func aNameWithAWildcardIsAPatternUnlessItIsEscaped() {
        func isPattern(_ name: String, _ product: AccessScope.Product) -> Bool {
            AccessScope(reader: AccountName("root"), product: product).isPattern(name)
        }
        for product in [AccessScope.Product.mysql(matchesWildcards: true), .mariadb] {
            for name in ["my_shop", "shop%", #"my\_shop_1"#, #"my\\_shop"#] { #expect(isPattern(name, product), "\(name)") }
            for name in ["shop", #"my\_shop"#, #"shop\%"#] { #expect(!isPattern(name, product), "\(name)") }
        }
        for product in [AccessScope.Product.mysql(matchesWildcards: false), .sqlServer, .postgres(version: 170_000)] {
            #expect(!isPattern("my_shop", product))
        }
    }

    /// A user of Azure SQL Database, or a contained one, has no login. The
    /// first step of its way is a role and not its own user.
    @Test(arguments: [AccessScope.Product.sqlServer, .azureSQLDatabase])
    func aUserOfADatabaseHasItsRightsByARole(product: AccessScope.Product) throws {
        let ann = AccountInfo(AccountName("ann", database: "shop")), everyone = AccountName("public", database: "shop", isEveryone: true)
        let owners = AccountInfo(AccountName("db_owner", database: "shop"), kind: .role, canSignIn: false)
        let resolver = AccessResolver(
            scope: AccessScope(reader: ann.name, database: "shop", product: product), rules: AccessRules(owningCovers: [.database, .schema, .table]),
            accounts: [ann, owners], memberships: [RoleMembership(ann.name, in: owners.name), RoleMembership(ann.name, in: everyone)]
        )
        let access = resolver.access(of: ann, grants: [
            AccessGrant(owners.name, ["CONTROL"], on: shop), AccessGrant(ann.name, ["CONNECT"], on: shop),
        ])
        #expect(access.roles.map(\.name) == [owners.name] && access.databaseUser == nil)
        let entries = try #require(access.objects.first { $0.object == shop }).entries
        #expect(entries.first { $0.grant.holder == owners.name }?.roles == [owners.name])
        #expect(entries.first { $0.grant.holder == ann.name }?.roles == [])
        // The role lists it by its name.
        let members = resolver.access(of: owners, grants: []).members
        #expect(members.map { AccessEntry.shownRoles($0.path, of: owners.name) } == [[ann.name]])
    }

    /// A login and its user are one line. A user without a login, and `guest`,
    /// which many logins share, are lines of their own.
    @Test func aRoleOfADatabaseListsEachPersonOnce() {
        func inShop(_ name: String) -> AccountName { AccountName(name, database: "shop") }
        let ann = AccountName("ann"), ben = AccountName("ben"), cat = AccountName("cat")
        let readers = AccountInfo(inShop("db_datareader"), kind: .role, canSignIn: false)
        let staff = AccountInfo(inShop("staff"), kind: .role, canSignIn: false)
        let resolver = AccessResolver(
            scope: AccessScope(reader: ann, database: "shop", product: .sqlServer), rules: AccessRules(owningCovers: [.database, .schema, .table]),
            accounts: [AccountInfo(ann), AccountInfo(ben), AccountInfo(cat), readers, staff], memberships: [
                RoleMembership(ann, in: inShop("ann_user")), RoleMembership(inShop("ann_user"), in: readers.name),
                RoleMembership(staff.name, in: readers.name), RoleMembership(ben, in: inShop("ben")), RoleMembership(inShop("ben"), in: staff.name),
                RoleMembership(inShop("kiosk"), in: readers.name),
                RoleMembership(cat, in: inShop("guest")), RoleMembership(inShop("guest"), in: readers.name),
            ]
        )
        let members = resolver.access(of: readers, grants: []).members
        #expect(Set(members.map(\.path)) == [
            [ann], [staff.name], [staff.name, ben], [inShop("kiosk")], [inShop("guest")], [inShop("guest"), cat],
        ])
        #expect(members.count == 6)
    }

    /// An account that can sign in is a role for those it was granted to.
    @Test func membersAreListedWhateverTheKind() {
        let group = AccountInfo(AccountName("group"))
        let resolver = postgres([app, group], [RoleMembership(app.name, in: group.name)])
        #expect(resolver.access(of: group, grants: []).members.map(\.path) == [[app.name]])
    }

    /// A superuser role cannot be reached by a membership that does not
    /// allow `SET ROLE`, however it is inherited.
    @Test func becomingASuperuserTakesSetRoleAtEachStep() {
        let admins = role("admins", isAdministrator: true), staff = role("staff")
        func resolver(_ first: Bool?, _ second: Bool?) -> AccessResolver {
            postgres([app, admins, staff], [
                RoleMembership(app.name, in: staff.name, allowsSetRole: first),
                RoleMembership(staff.name, in: admins.name, allowsSetRole: second),
            ])
        }
        #expect(resolver(true, true).access(of: app, grants: []).administrator == .possible([staff.name, admins.name]))
        #expect(resolver(nil, nil).access(of: app, grants: []).administrator == .possible([staff.name, admins.name]))
        #expect(resolver(true, false).access(of: app, grants: []).administrator == nil)
        #expect(resolver(false, true).access(of: app, grants: []).administrator == nil)
    }

    /// Nothing counts before `SET ROLE`, and afterwards only what the role
    /// has: an open schema of the account's own is no help to it.
    @Test func aTableThatOpensWithSetRoleIsMarked() throws {
        let staff = role("staff"), readers = role("readers"), admins = role("admins", isAdministrator: true)
        let connect = AccessGrant(Self.everyone, ["CONNECT"], on: shop), select = AccessGrant(readers.name, ["SELECT"], on: orders)
        func reach(_ isActive: Bool, _ usage: AccountName) throws -> TableAccess {
            let resolver = postgres([app, staff, readers], [
                RoleMembership(app.name, in: staff.name, isActive: isActive), RoleMembership(staff.name, in: readers.name),
            ])
            return try #require(resolver.access(to: orders, grants: [connect, select, AccessGrant(usage, ["USAGE"], on: sales)]).first)
        }
        let later = try reach(false, readers.name), now = try reach(true, readers.name), kept = try reach(false, app.name)
        #expect(later.verbs.isEmpty && later.needsSetRole)
        #expect(now.verbs == [.read] && !now.needsSetRole)
        #expect(kept.verbs.isEmpty && !kept.needsSetRole)
        let possible = postgres([app, admins], [RoleMembership(app.name, in: admins.name)]).access(to: orders, grants: [])
        #expect(possible.map(\.needsSetRole) == [true])
    }

    @Test func anOwnerIsNotDenied() throws {
        let resolver = sqlServer([app], [RoleMembership(app.name, in: user)])
        let grants = [
            AccessGrant(user, [], on: sales, kind: .owned), AccessGrant(user, ["SELECT"], on: orders, kind: .denied),
        ]
        #expect(resolver.access(to: orders, grants: grants).first?.verbs == Set(AccessVerb.allCases))
    }

    /// `é` written in one scalar or in two is the same text to Swift and two
    /// accounts to a server.
    @Test func namesAreComparedByTheirBytes() {
        let one = AccountName("caf\u{E9}"), two = AccountName("cafe\u{301}")
        #expect(one != two)
        #expect(Set([one, two]).count == 2)
        #expect(AccountName("app", host: "%") != AccountName("app", host: "localhost"))
    }

    /// Each of ten thousand objects is weighed against those above it alone,
    /// also when there is a denial.
    @Test(arguments: [false, true])
    func manyObjectsKeepTheirOwnEntries(withDenial: Bool) {
        var grants = openGates
        for number in 0..<10_000 {
            let table = AccessObject(.table, database: "shop", schema: "sales", name: "t\(number)")
            grants.append(AccessGrant(app.name, ["SELECT"], on: table))
        }
        if withDenial {
            let one = AccessObject(.table, database: "shop", schema: "sales", name: "t0")
            grants.append(AccessGrant(app.name, ["SELECT"], on: one, kind: .denied))
        }
        let access = postgres([app], []).access(of: app, grants: grants)
        #expect(access.objects.count == 10_002)
        #expect(access.objects.allSatisfy { $0.missingGate == nil })
        let readable = access.objects.filter { $0.effective == ["SELECT"] }
        #expect(readable.count == (withDenial ? 9_999 : 10_000))
    }
}
