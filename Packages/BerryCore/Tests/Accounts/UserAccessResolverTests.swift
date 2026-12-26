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

    /// Ten thousand objects for one account are weighed in one pass over
    /// each: the work does not multiply.
    @Test func manyObjectsKeepTheirOwnEntries() {
        let grants = openGates + (0..<10_000).map {
            AccessGrant(app.name, ["SELECT"], on: AccessObject(.table, database: "shop", schema: "sales", name: "t\($0)"))
        }
        let access = postgres([app], []).access(of: app, grants: grants)
        #expect(access.objects.count == 10_002)
        #expect(access.objects.allSatisfy { $0.entries.count == 1 && $0.missingGate == nil })
    }
}
