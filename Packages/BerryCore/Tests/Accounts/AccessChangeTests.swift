import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Access given and taken back: the statements, what is left afterwards and
/// what the server is sent.
@Suite("Access change")
struct AccessChangeTests {
    private static let app = AccountInfo(AccountName("app"))
    private static let publicRole = AccountName("PUBLIC", isEveryone: true)
    private static let shop = AccessObject(.database, database: "shop")
    private static let sales = AccessObject(.schema, database: "shop", schema: "sales")
    private static let orders = AccessObject(.table, database: "shop", schema: "sales", name: "orders")
    private static let boss = AccountName("boss")

    // MARK: PostgreSQL

    private static let salesFacts = AccessChangeFacts(
        places: [shop, AccessObject(.schema, database: "shop", schema: "finance"), sales],
        passable: [
            AccessGrant(AccountName("admin"), ["CONNECT"], on: shop, isGrantable: true),
            AccessGrant(AccountName("admin"), ["USAGE"], on: sales, isGrantable: true),
        ],
        relations: [
            AccessChangeFacts.Relation(schema: "sales", name: "orders", owner: boss),
            AccessChangeFacts.Relation(schema: "sales", name: "orders_id_seq", isSequence: true, owner: boss),
        ], ownedPlaces: [shop, sales, AccessObject(.schema, database: "shop", schema: "finance")]
    )

    private static func postgres(
        _ grants: [AccessGrant], memberships: [RoleMembership] = [], facts: AccessChangeFacts = salesFacts, reader: String = "admin"
    ) -> AccessChangePlanner {
        let scope = AccessScope(
            reader: AccountName(reader), database: "shop", everyone: [publicRole], product: .postgres(version: 170_000)
        )
        let everybody = AccessGrant(publicRole, ["CONNECT", "TEMPORARY"], on: shop)
        let active = Set([app.name, publicRole] + memberships.filter(\.isActive).map(\.role))
        let basis = AccessChangeBasis(
            accounts: [app], memberships: memberships, grants: [everybody] + grants, active: active, facts: facts
        )
        return AccessChangePlanner(account: app, scope: scope, basis: basis, dialect: PostgresDialect())
    }

    /// The first acceptance rule: it reads, and what changed rows is gone.
    @Test func readOnlyTakesWhatChangesRows() {
        let sequence = AccessObject(.table, database: "shop", schema: "sales", name: "orders_id_seq")
        let planner = Self.postgres([
            AccessGrant(Self.app.name, ["INSERT", "UPDATE"], on: Self.orders), AccessGrant(Self.app.name, ["USAGE"], on: sequence),
        ])
        let change = planner.change(.readOnly, in: Self.sales)
        #expect(change.statements == [
            #"REVOKE INSERT, UPDATE ON ALL TABLES IN SCHEMA "sales" FROM "app""#,
            #"REVOKE USAGE ON ALL SEQUENCES IN SCHEMA "sales" FROM "app""#,
            #"GRANT USAGE ON SCHEMA "sales" TO "app""#,
            #"GRANT SELECT ON ALL TABLES IN SCHEMA "sales" TO "app""#,
        ])
        #expect(change.before.sources.map(\.verbs) == [[.insert, .update]])
        #expect(change.after.sources.map(\.verbs) == [[.read]])
        #expect(change.canApply && change.takesAccess)
    }

    @Test func writingGetsTheSequencesToo() {
        let change = Self.postgres([]).change(.readWrite, in: Self.sales)
        #expect(change.statements == [
            #"GRANT USAGE ON SCHEMA "sales" TO "app""#,
            #"GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA "sales" TO "app""#,
            #"GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA "sales" TO "app""#,
        ])
        #expect(change.after.sources(beyond: [.read]).map(\.verbs) == [Set(AccessVerb.allCases)])
        #expect(!change.takesAccess)
    }

    /// What a role gives stays, and is named with the role.
    @Test func accessThroughARoleIsKeptAndNamed() {
        let staff = AccountName("staff")
        let planner = Self.postgres([
            AccessGrant(staff, ["SELECT"], on: Self.orders), AccessGrant(Self.app.name, ["SELECT"], on: Self.orders),
            AccessGrant(Self.app.name, ["USAGE"], on: Self.sales),
        ], memberships: [RoleMembership(Self.app.name, in: staff)])
        let change = planner.change(.noAccess, in: Self.sales)
        #expect(change.statements == [
            #"REVOKE SELECT ON ALL TABLES IN SCHEMA "sales" FROM "app""#, #"REVOKE USAGE ON SCHEMA "sales" FROM "app""#,
        ])
        #expect(change.after.sources(beyond: []).map(\.entry.roles) == [[staff]])

        // One that takes a `SET ROLE` first is still a way in.
        let inactive = Self.postgres(
            [AccessGrant(staff, ["SELECT"], on: Self.orders)], memberships: [RoleMembership(Self.app.name, in: staff, isActive: false)]
        ).change(.noAccess, in: Self.sales)
        #expect(inactive.after.sources.map(\.entry.isActive) == [false])
        #expect(inactive.statements.isEmpty && !inactive.canApply)
    }

    @Test func ownersAndPublicKeepTheirAccess() {
        let change = Self.postgres([
            AccessGrant(Self.app.name, [], on: Self.orders, kind: .owned), AccessGrant(Self.publicRole, ["SELECT"], on: Self.orders),
        ]).change(.noAccess, in: Self.sales)
        #expect(change.after.sources.count == 2)
        #expect(change.after.sources.contains { $0.entry.grant.kind == .owned })
        #expect(change.after.sources.contains { $0.entry.isEveryone })
    }

    @Test func whatIsThereAlreadyIsNotSentAgain() {
        let change = Self.postgres([
            AccessGrant(Self.app.name, ["USAGE"], on: Self.sales), AccessGrant(Self.app.name, ["SELECT"], on: Self.orders),
        ]).change(.readOnly, in: Self.sales)
        #expect(change.statements.isEmpty && !change.canApply)
    }

    private static let ordersSequence = AccessObject(.table, database: "shop", schema: "sales", name: "orders_id_seq")

    /// All that "Read and write" gives.
    private static let writer = [
        AccessGrant(app.name, ["USAGE"], on: sales), AccessGrant(app.name, ["DELETE", "INSERT", "SELECT", "UPDATE"], on: orders),
        AccessGrant(app.name, ["SELECT", "USAGE"], on: ordersSequence),
    ]

    /// An account that writes keeps writing: what it holds is neither taken
    /// nor sent again.
    @Test func readAndWriteTakesNothingFromAWriter() {
        let planner = Self.postgres(Self.writer)
        let same = planner.change(.readWrite, in: Self.sales)
        #expect(same.statements.isEmpty && !same.takesAccess)
        #expect(same.lacking.isEmpty)
        let later = planner.change(.readWrite, in: Self.sales, includesLater: true)
        #expect(later.statements.count == 4)
        #expect(later.statements.allSatisfy { $0.hasPrefix("ALTER DEFAULT PRIVILEGES") && $0.contains(" GRANT ") })
        #expect(!later.takesAccess)
    }

    /// More than the preset gives is left too, on an account that lacks a
    /// part of it.
    @Test func readAndWriteLeavesWhatGoesFurther() {
        let change = Self.postgres([
            AccessGrant(Self.app.name, ["CREATE", "USAGE"], on: Self.sales),
            AccessGrant(Self.app.name, ["INSERT", "SELECT", "TRIGGER", "TRUNCATE"], on: Self.orders),
            AccessGrant(Self.app.name, ["SELECT", "USAGE"], on: Self.ordersSequence),
        ]).change(.readWrite, in: Self.sales)
        #expect(change.statements == [#"GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA "sales" TO "app""#])
        #expect(!change.takesAccess && change.lacking.isEmpty)
    }

    @Test func readOnlyAndNoAccessOfAWriter() {
        let planner = Self.postgres(Self.writer)
        let readOnly = planner.change(.readOnly, in: Self.sales)
        #expect(readOnly.statements == [
            #"REVOKE DELETE, INSERT, UPDATE ON ALL TABLES IN SCHEMA "sales" FROM "app""#,
            #"REVOKE USAGE ON ALL SEQUENCES IN SCHEMA "sales" FROM "app""#,
        ])
        #expect(readOnly.lacking.isEmpty)
        let none = planner.change(.noAccess, in: Self.sales)
        #expect(none.statements == [
            #"REVOKE DELETE, INSERT, SELECT, UPDATE ON ALL TABLES IN SCHEMA "sales" FROM "app""#,
            #"REVOKE SELECT, USAGE ON ALL SEQUENCES IN SCHEMA "sales" FROM "app""#, #"REVOKE USAGE ON SCHEMA "sales" FROM "app""#,
        ])
        #expect(none.after.sources.isEmpty)
    }

    /// Nothing is sent that the server would refuse, or answer with a warning
    /// alone.
    @Test func aReaderWithoutTheRightIsToldWhichIsMissing() {
        var facts = Self.salesFacts
        facts.passable = []
        facts.relations = facts.relations.map { relation in
            var relation = relation
            (relation.isReadGrantable, relation.isWriteGrantable) = (false, false)
            return relation
        }
        let change = Self.postgres([], facts: facts).change(.readOnly, in: Self.sales)
        #expect(change.proposal.missing == [
            #"USAGE ON SCHEMA "sales" WITH GRANT OPTION"#, #"SELECT ON ALL TABLES IN SCHEMA "sales" WITH GRANT OPTION"#,
        ])
        #expect(!change.canApply)
    }

    @Test func tablesOfOthersAreLeftOutAndCounted() {
        let extensionOwner = AccountName("postgres")
        var facts = Self.salesFacts
        facts.relations.append(AccessChangeFacts.Relation(
            schema: "sales", name: "spatial", owner: extensionOwner, ownerIsReader: false, isReadGrantable: false, isWriteGrantable: false
        ))
        let change = Self.postgres([], facts: facts).change(.readOnly, in: Self.sales, includesLater: true)
        #expect(change.statements.contains(#"GRANT SELECT ON TABLE "sales"."orders" TO "app""#))
        #expect(change.proposal.leftOut == [extensionOwner: 1])
        #expect(change.proposal.uncoveredMakers == [extensionOwner])
        #expect(change.canApply)
    }

    @Test func laterTablesAreCoveredForEachOwner() {
        let planner = Self.postgres([])
        let start = #"ALTER DEFAULT PRIVILEGES FOR ROLE "#, target = #" IN SCHEMA "sales" GRANT "#
        let without = planner.change(.readWrite, in: Self.sales)
        #expect(!without.statements.contains { $0.hasPrefix(start) })
        let with = planner.change(.readWrite, in: Self.sales, includesLater: true)
        #expect(with.statements.filter { $0.hasPrefix(start) } == [
            start + #""admin""# + target + #"SELECT, INSERT, UPDATE, DELETE ON TABLES TO "app""#,
            start + #""admin""# + target + #"USAGE, SELECT ON SEQUENCES TO "app""#,
            start + #""boss""# + target + #"SELECT, INSERT, UPDATE, DELETE ON TABLES TO "app""#,
            start + #""boss""# + target + #"USAGE, SELECT ON SEQUENCES TO "app""#,
        ])
        #expect(with.proposal.coveredMakers == [AccountName("admin"), Self.boss])
    }

    /// An account whose access is taken away must not get it back with the
    /// next table, or that has to be said.
    @Test func defaultPrivilegesAreTakenBackToo() {
        var facts = Self.salesFacts
        let onEverySchema = LaterGrant(maker: Self.boss, schema: nil, holder: Self.app.name, privileges: ["SELECT"])
        let ofEverybody = LaterGrant(maker: Self.boss, schema: "sales", holder: Self.publicRole, privileges: ["SELECT"])
        facts.later = [
            LaterGrant(maker: Self.boss, schema: "sales", holder: Self.app.name, privileges: ["INSERT", "SELECT"]), onEverySchema, ofEverybody,
        ]
        let planner = Self.postgres([], facts: facts)
        let start = #"ALTER DEFAULT PRIVILEGES FOR ROLE "boss""#
        let none = planner.change(.noAccess, in: Self.sales)
        #expect(none.statements == [start + #" IN SCHEMA "sales" REVOKE INSERT, SELECT ON TABLES FROM "app""#])
        // The one for every schema is about more than this one.
        #expect(none.proposal.keptLater == [onEverySchema, ofEverybody])
        let everywhere = planner.change(.noAccess, in: Self.shop)
        #expect(everywhere.statements.contains(start + #" REVOKE SELECT ON TABLES FROM "app""#))
        #expect(everywhere.proposal.keptLater == [ofEverybody])
        #expect(planner.change(.readOnly, in: Self.sales).statements.contains(
            start + #" IN SCHEMA "sales" REVOKE INSERT ON TABLES FROM "app""#
        ))
    }

    /// Default privileges are taken from the account as well.
    @Test func takingLaterTablesTakesAccess() {
        var facts = Self.salesFacts
        facts.later = [LaterGrant(maker: Self.boss, schema: "sales", holder: Self.app.name, privileges: ["INSERT", "SELECT"])]
        let change = Self.postgres([], facts: facts).change(.readOnly, in: Self.sales)
        #expect(change.takesAccess)
        #expect(change.proposal.takenLater.map(\.privileges) == [["INSERT"]])
        #expect(change.proposal.keptLater.map(\.privileges) == [["SELECT"]])
    }

    /// The change of an account that is a role for others is theirs too.
    @Test func membersOfTheAccountAreNamed() {
        let member = AccountName("report"), further = AccountName("night")
        let planner = Self.postgres([AccessGrant(Self.app.name, ["INSERT"], on: Self.orders)], memberships: [
            RoleMembership(member, in: Self.app.name), RoleMembership(further, in: member),
        ])
        #expect(planner.change(.readOnly, in: Self.sales).members == [member, further])
        #expect(Self.sqlServer(memberships: [Self.appIsUser]).change(.readOnly, in: Self.sales).members.isEmpty)
    }

    // MARK: Who granted it

    /// A REVOKE as the owner leaves what another role granted
    /// (https://www.postgresql.org/docs/current/sql-revoke.html#SQL-REVOKE-NOTES).
    @Test func whatAnotherRoleGrantedStays() {
        let lead = AccountName("lead")
        let byLead = AccessGrant(Self.app.name, ["SELECT"], on: Self.orders, grantor: lead)
        let only = Self.postgres([byLead]).change(.noAccess, in: Self.sales)
        #expect(only.statements.isEmpty && !only.canApply)
        #expect(only.staying.certain.map(\.entry.grant) == [byLead] && only.staying.doubtful.isEmpty)
        let both = Self.postgres([AccessGrant(Self.app.name, ["INSERT", "SELECT"], on: Self.orders), byLead])
        let none = both.change(.noAccess, in: Self.sales)
        #expect(none.statements == [#"REVOKE INSERT, SELECT ON ALL TABLES IN SCHEMA "sales" FROM "app""#])
        #expect(none.after.sources.map(\.entry.grant) == [byLead])
        #expect(both.change(.readOnly, in: Self.sales).staying.certain.isEmpty)
        // The same for the right to use the schema.
        let usage = AccessGrant(Self.app.name, ["USAGE"], on: Self.sales, grantor: lead)
        #expect(Self.postgres([usage]).change(.noAccess, in: Self.sales).statements.isEmpty)
    }

    /// A reader who does not act as the owner alone may take it back or not.
    @Test func aRevokeByAnotherThanTheOwnerIsNoCertainty() {
        var facts = Self.salesFacts
        facts.ownedPlaces = []
        facts.relations = facts.relations.map { relation in
            var relation = relation
            relation.revokesAsOwner = false
            return relation
        }
        let change = Self.postgres([
            AccessGrant(Self.app.name, ["SELECT", "UPDATE"], on: Self.orders), AccessGrant(Self.app.name, ["USAGE"], on: Self.sales),
        ], facts: facts).change(.readOnly, in: Self.sales)
        #expect(change.statements == [#"REVOKE UPDATE ON ALL TABLES IN SCHEMA "sales" FROM "app""#])
        #expect(change.proposal.edits.allSatisfy(\.takes.isEmpty) && change.takesAccess)
        #expect(change.staying.certain.isEmpty)
        #expect(change.staying.doubtful.map(\.verbs) == [[.read, .update]])
    }

    /// The forecast is held against what the server has afterwards.
    @Test func moreThanWasForecastIsADifference() {
        let planner = Self.postgres([AccessGrant(Self.app.name, ["INSERT", "SELECT"], on: Self.orders)])
        let change = planner.change(.readOnly, in: Self.sales)
        #expect(change.difference(from: change.after) == nil)
        // As the server lists it: other words, and a grantor.
        let asPlanned = Self.postgres([AccessGrant(Self.app.name, ["REFERENCES", "SELECT"], on: Self.orders, isGrantable: true)])
        #expect(change.difference(from: asPlanned.access(to: Self.sales)) == nil)
        let unchanged = change.difference(from: planner.access(to: Self.sales))
        #expect(unchanged?.kept.map(\.verbs) == [[.read, .insert]])
        #expect(unchanged?.lacking.isEmpty == true)
        let nothing = change.difference(from: Self.postgres([]).access(to: Self.sales))
        #expect(nothing?.kept.isEmpty == true && nothing?.lacking == [.read])
        // What was said to stay is no news.
        let byLead = AccessGrant(Self.app.name, ["INSERT"], on: Self.orders, grantor: AccountName("lead"))
        let kept = Self.postgres([byLead, AccessGrant(Self.app.name, ["DELETE"], on: Self.orders)])
        #expect(kept.change(.noAccess, in: Self.sales).difference(from: Self.postgres([byLead]).access(to: Self.sales)) == nil)
    }

    /// The Users screen lists a privilege once, whoever gave it.
    @Test func grantorsAreLeftOutOfTheList() {
        let grants = [
            AccessGrant(Self.app.name, ["INSERT", "SELECT"], on: Self.orders),
            AccessGrant(Self.app.name, ["SELECT", "UPDATE"], on: Self.orders, grantor: AccountName("lead")),
        ]
        #expect(AccessGrant.withoutGrantors(grants) == [AccessGrant(Self.app.name, ["INSERT", "SELECT", "UPDATE"], on: Self.orders)])
    }

    @Test func sqlServerIsSureOfWhatTheOwnerGranted() {
        let user = Self.inShop("app"), lead = Self.inShop("lead")
        let byOwner = AccessGrant(user, ["INSERT"], on: Self.orders)
        let byLead = AccessGrant(user, ["INSERT"], on: Self.orders, grantor: lead)
        let revoke = "REVOKE INSERT ON OBJECT::[sales].[orders] FROM [app]"
        let sure = Self.sqlServer([byOwner], memberships: [Self.appIsUser]).change(.noAccess, in: Self.sales)
        #expect(sure.statements == [revoke] && sure.after.sources.isEmpty)
        // One statement for both, of which one may stay.
        let both = Self.sqlServer([byLead, byOwner], memberships: [Self.appIsUser]).change(.noAccess, in: Self.sales)
        #expect(both.statements == [revoke])
        #expect(both.staying.certain.isEmpty && both.staying.doubtful.map(\.entry.grant) == [byLead])
        let another = Self.sqlServer([byOwner], memberships: [Self.appIsUser], isOwner: false).change(.noAccess, in: Self.sales)
        #expect(another.statements == [revoke] && another.staying.doubtful.map(\.entry.grant) == [byOwner])
        // One of the two may be passed on, and it is not the first.
        let passable = AccessGrant(user, ["INSERT"], on: Self.orders, isGrantable: true)
        let mixed = Self.sqlServer([byLead, passable], memberships: [Self.appIsUser]).change(.noAccess, in: Self.sales)
        #expect(mixed.statements == [revoke + " CASCADE"])
        // Another permission on the same table is no reason for it.
        let reading = AccessGrant(user, ["SELECT"], on: Self.orders, isGrantable: true)
        let apart = Self.sqlServer([byOwner, reading], memberships: [Self.appIsUser]).change(.readOnly, in: Self.sales)
        #expect(apart.statements.first == revoke)
    }

    // MARK: MySQL and MariaDB

    private static let ann = AccountInfo(AccountName("o'ann", host: "10.%"))

    private static func mysql(
        _ grants: [AccessGrant], database: String = "my_shop", product: AccessScope.Product = .mysql(matchesWildcards: true),
        passable: [String] = ["SELECT", "SHOW VIEW", "INSERT", "UPDATE", "DELETE", "DROP"], memberships: [RoleMembership] = []
    ) -> AccessChangePlanner {
        let scope = AccessScope(reader: AccountName("root", host: "%"), product: product)
        let place = AccessObject(.database, database: database)
        let facts = AccessChangeFacts(
            places: [place], passable: passable.isEmpty ? [] : [AccessGrant(scope.reader, passable, on: place, isGrantable: true)]
        )
        let active = Set([ann.name] + memberships.filter(\.isActive).map(\.role))
        return AccessChangePlanner(
            account: ann, scope: scope,
            basis: AccessChangeBasis(accounts: [ann], memberships: memberships, grants: grants, active: active, facts: facts),
            dialect: MySQLDialect()
        )
    }

    private static func on(_ database: String) -> AccessObject { AccessObject(.database, database: database) }
    /// The account as the dialect writes it, taken from a statement of its.
    private static var annText: String {
        let sql = MySQLDialect().dropUserSQL(username: ann.name.name, host: ann.name.host) ?? ""
        return String(sql.dropFirst("DROP USER ".count))
    }

    /// `_` in the name of a database stands for any character in a grant.
    @Test func mysqlNamesTheOneDatabase() {
        let place = Self.on("my_shop")
        let change = Self.mysql([]).change(.readOnly, in: place)
        #expect(change.statements == [#"GRANT SELECT, SHOW VIEW ON `my\_shop`.* TO \#(Self.annText)"#])
        #expect(change.after.sources.map(\.verbs) == [[.read]])
        let literal = Self.mysql([], product: .mysql(matchesWildcards: false)).change(.readOnly, in: place)
        #expect(literal.statements == ["GRANT SELECT, SHOW VIEW ON `my_shop`.* TO \(Self.annText)"])
    }

    /// A grant that is there is taken by its own text, and used again.
    @Test func mysqlKeepsTheTextOfAGrant() {
        let place = Self.on("my_shop"), ann = Self.ann.name
        let column = AccessObject(.column, database: "my_shop", name: "orders", column: "total")
        let table = AccessObject(.table, database: "my_shop", name: "orders")
        let planner = Self.mysql([
            AccessGrant(ann, ["SELECT", "INSERT", "DROP"], on: place, isGrantable: true), AccessGrant(ann, ["DELETE"], on: table),
            AccessGrant(ann, ["UPDATE"], on: column),
        ])
        #expect(planner.change(.readOnly, in: place).statements == [
            "REVOKE UPDATE (`total`) ON `my_shop`.`orders` FROM \(Self.annText)", "REVOKE DELETE ON `my_shop`.`orders` FROM \(Self.annText)",
            "REVOKE INSERT, DROP ON `my_shop`.* FROM \(Self.annText)", "GRANT SELECT, SHOW VIEW ON `my_shop`.* TO \(Self.annText)",
        ])
        let none = planner.change(.noAccess, in: place)
        #expect(none.statements.last == "REVOKE SELECT, INSERT, DROP, GRANT OPTION ON `my_shop`.* FROM \(Self.annText)")
        #expect(none.after.sources.isEmpty)
    }

    @Test func mysqlTakesTheGrantOptionBackOnce() {
        let place = Self.on("my_shop")
        let option = AccessGrant(Self.ann.name, ["GRANT OPTION"], on: place, isGrantable: true)
        let change = Self.mysql([option]).change(.noAccess, in: place)
        #expect(change.statements == ["REVOKE GRANT OPTION ON `my_shop`.* FROM \(Self.annText)"])
        #expect(change.canApply)
        #expect(Self.mysql([option], passable: []).change(.noAccess, in: place).proposal.missing == ["GRANT OPTION ON `my_shop`.*"])
    }

    @Test func mysqlPresetsOfAWriter() {
        let place = Self.on("my_shop"), ann = Self.ann.name
        let planner = Self.mysql([AccessGrant(ann, ["SELECT", "INSERT", "UPDATE", "DELETE", "DROP", "EXECUTE", "SHOW VIEW"], on: place)])
        let write = planner.change(.readWrite, in: place)
        #expect(write.statements.isEmpty && !write.takesAccess && write.lacking.isEmpty)
        let readOnly = planner.change(.readOnly, in: place)
        #expect(readOnly.statements == ["REVOKE INSERT, UPDATE, DELETE, DROP ON `my_shop`.* FROM \(Self.annText)"])
        #expect(readOnly.after.sources.map(\.verbs) == [[.read]])
        // One word is missing, and the others are not taken to give it.
        let part = Self.mysql([AccessGrant(ann, ["SELECT", "INSERT", "DROP", "SHOW VIEW"], on: place)]).change(.readWrite, in: place)
        #expect(part.statements == ["GRANT SELECT, SHOW VIEW, INSERT, UPDATE, DELETE ON `my_shop`.* TO \(Self.annText)"])
        #expect(!part.takesAccess)
    }

    /// A pattern or a privilege on the whole server is about more than this
    /// database. It is left and named.
    @Test func mysqlLeavesWhatReachesFurther() {
        let place = Self.on("my_shop"), ann = Self.ann.name
        let planner = Self.mysql([AccessGrant(ann, ["SELECT"], on: Self.on("my%")), AccessGrant(ann, ["INSERT"], on: .server)])
        let change = planner.change(.noAccess, in: place)
        #expect(change.statements.isEmpty)
        #expect(change.after.sources.map(\.entry.grant.object) == [Self.on("my%"), .server])
        #expect(change.proposal.uncovered.isEmpty)
        #expect(change.staying.certain.map(\.entry.grant.object) == [Self.on("my%"), .server])
    }

    /// The server used the grant for the database alone. Without it the wider
    /// one is in use there, which is new and not something that stays.
    @Test func mysqlNamesTheWiderGrantThatComesIntoUse() {
        let place = Self.on("my_shop"), ann = Self.ann.name
        let narrow = AccessGrant(ann, ["SELECT"], on: Self.on(#"my\_shop"#))
        let wide = AccessGrant(ann, ["SELECT", "INSERT", "UPDATE", "DELETE", "DROP"], on: Self.on("my%"))
        let elsewhere = AccessGrant(ann, ["DROP"], on: Self.on("other%"))
        for product in [AccessScope.Product.mysql(matchesWildcards: true), .mariadb] {
            let change = Self.mysql([narrow, wide, elsewhere], product: product).change(.noAccess, in: place)
            #expect(change.statements == [#"REVOKE SELECT ON `my\_shop`.* FROM \#(Self.annText)"#])
            #expect(change.proposal.uncovered == [wide])
            #expect(change.staying.certain.isEmpty && change.staying.doubtful.isEmpty)
            // The catalog lists it as before, which is no surprise.
            #expect(change.difference(from: change.after) == nil)
        }
        #expect(Self.mysql([narrow]).change(.noAccess, in: place).proposal.uncovered.isEmpty)
        #expect(Self.mysql([narrow, wide]).change(.readOnly, in: place).proposal.uncovered.isEmpty)
        // Nothing is sent, so nothing comes into use.
        let refused = Self.mysql([narrow, wide], passable: []).change(.noAccess, in: place)
        #expect(!refused.canApply && refused.proposal.uncovered.isEmpty)
    }

    /// The server uses the grant for one database instead of a wider one, so
    /// what the wider one gave is given again with it.
    @Test func mysqlCarriesAWiderGrantOver() {
        let place = Self.on("my_shop"), ann = Self.ann.name
        let passable = ["SELECT", "SHOW VIEW", "INSERT", "UPDATE", "DELETE", "CREATE", "EXECUTE"]
        let wide = AccessGrant(ann, ["SELECT", "INSERT", "CREATE", "EXECUTE"], on: Self.on("my%"))
        let write = Self.mysql([wide], passable: passable).change(.readWrite, in: place)
        #expect(write.statements == [
            #"GRANT SELECT, SHOW VIEW, INSERT, UPDATE, DELETE, CREATE, EXECUTE ON `my\_shop`.* TO \#(Self.annText)"#,
        ])
        #expect(write.proposal.replaced.isEmpty && !write.takesAccess)
        // What is to be taken is not carried over, and running routines is.
        let readOnly = Self.mysql([wide], passable: passable).change(.readOnly, in: place)
        #expect(readOnly.statements == [#"GRANT SELECT, SHOW VIEW, EXECUTE ON `my\_shop`.* TO \#(Self.annText)"#])
        // The wider grant is out of use here then, which ends the changing.
        #expect(readOnly.proposal.replaced == [AccessGrant(ann, ["INSERT", "CREATE"], on: Self.on("my%"))] && readOnly.takesAccess)
        #expect(readOnly.staying.certain.isEmpty && readOnly.staying.doubtful.isEmpty)
        #expect(readOnly.own.map(\.object) == [Self.on(#"my\_shop"#)])
        #expect(readOnly.difference(from: readOnly.after) == nil)

        // Not every reader may pass it on, and not every pattern is in use.
        let lost = Self.mysql([wide]).change(.readWrite, in: place)
        #expect(lost.proposal.replaced == [AccessGrant(ann, ["CREATE", "EXECUTE"], on: Self.on("my%"))] && lost.takesAccess)
        let other = AccessGrant(ann, ["DROP"], on: Self.on("m%"), isGrantable: true)
        let two = Self.mysql([wide, other], passable: passable + ["DROP"]).change(.readWrite, in: place)
        #expect(two.statements == [#"GRANT SELECT, SHOW VIEW, INSERT, UPDATE, DELETE ON `my\_shop`.* TO \#(Self.annText)"#])
        #expect(two.proposal.replaced.map(\.privileges) == [["CREATE", "EXECUTE"], ["DROP", "GRANT OPTION"]])
    }

    /// A pattern that gives all of it needs no grant beside it, and nor does
    /// a database that has one already.
    @Test func mysqlLeavesAPatternThatIsEnough() {
        let place = Self.on("my_shop"), ann = Self.ann.name
        let writing = AccessGrant(ann, ["SELECT", "SHOW VIEW", "INSERT", "UPDATE", "DELETE", "CREATE"], on: Self.on("my%"))
        #expect(Self.mysql([writing]).change(.readWrite, in: place).statements.isEmpty)
        let narrow = AccessGrant(ann, ["SELECT"], on: Self.on(#"my\_shop"#))
        let beside = Self.mysql([writing, narrow]).change(.readWrite, in: place)
        #expect(beside.statements == [#"GRANT SELECT, SHOW VIEW, INSERT, UPDATE, DELETE ON `my\_shop`.* TO \#(Self.annText)"#])
        #expect(beside.proposal.replaced.isEmpty)
    }

    /// The text of a grant is another one than the name of its database.
    @Test func mysqlGrantsOfTheDatabaseAreItsOwn() {
        let grant = AccessGrant(Self.ann.name, ["SELECT"], on: Self.on(#"my\_shop"#), isGrantable: true)
        let elsewhere = AccessGrant(Self.ann.name, ["SELECT"], on: Self.on(#"my\_other"#), isGrantable: true)
        #expect(Self.mysql([grant, elsewhere]).change(.readOnly, in: Self.on("my_shop")).own.first == grant)
    }

    @Test func anAccountWithAnEmptyHostIsRefused() {
        let place = Self.on("my_shop"), account = AccountInfo(AccountName("app", host: ""))
        for product in [AccessScope.Product.mysql(matchesWildcards: true), .mariadb] {
            let scope = AccessScope(reader: AccountName("root", host: "%"), product: product)
            let basis = AccessChangeBasis(
                accounts: [account], memberships: [], grants: [AccessGrant(account.name, ["SELECT"], on: place)], active: [account.name],
                facts: AccessChangeFacts(places: [place], passable: [AccessGrant(scope.reader, ["SELECT"], on: place, isGrantable: true)])
            )
            let planner = AccessChangePlanner(account: account, scope: scope, basis: basis, dialect: MySQLDialect())
            for preset in AccessPreset.allCases {
                let change = planner.change(preset, in: place)
                #expect(change.proposal.refusal == .hostIsEmpty && change.statements.isEmpty && !change.canApply)
            }
        }
    }

    /// With partial revokes a REVOKE on the database limits it.
    @Test func partialRevokesLimitAPrivilegeOnTheServer() {
        let place = Self.on("my_shop"), ann = Self.ann.name
        let planner = Self.mysql(
            [AccessGrant(ann, ["SELECT", "INSERT", "RELOAD"], on: .server)], product: .mysql(matchesWildcards: false)
        )
        let none = planner.change(.noAccess, in: place)
        #expect(none.statements == ["REVOKE SELECT, INSERT ON `my_shop`.* FROM \(Self.annText)"])
        #expect(none.after.sources.isEmpty)
        let readOnly = planner.change(.readOnly, in: place)
        #expect(readOnly.statements.first == "REVOKE INSERT ON `my_shop`.* FROM \(Self.annText)")
        #expect(readOnly.after.sources(beyond: [.read]).isEmpty)
    }

    @Test func mysqlNamesTheMissingGrantOption() {
        let place = Self.on("my_shop")
        let nothing = Self.mysql([], passable: []).change(.readOnly, in: place)
        #expect(nothing.proposal.missing == ["GRANT OPTION ON `my_shop`.*"])
        let onlyReading = Self.mysql([], passable: ["SELECT", "SHOW VIEW"]).change(.readWrite, in: place)
        #expect(onlyReading.proposal.missing == ["INSERT, UPDATE, DELETE, GRANT OPTION ON `my_shop`.*"])
        #expect(!onlyReading.canApply)
    }

    // MARK: SQL Server

    private static func inShop(_ name: String) -> AccountName { AccountName(name, database: "shop") }

    private static func sqlServer(
        _ grants: [AccessGrant] = [], memberships: [RoleMembership] = [], account: AccountInfo = app, accounts: [AccountInfo] = [app],
        passable: [AccessGrant]? = nil, unknown: Set<String> = [], isOwner: Bool = true
    ) -> AccessChangePlanner {
        let scope = AccessScope(
            reader: AccountName("sa"), database: "shop", everyone: [AccountName("public", isEveryone: true)], product: .sqlServer
        )
        // What the server's fixed roles hold is read with every change.
        let fixed = [
            AccessGrant(inShop("db_datareader"), ["SELECT"], on: shop),
            AccessGrant(inShop("db_datawriter"), ["INSERT", "UPDATE", "DELETE"], on: shop),
            AccessGrant(inShop("db_denydatawriter"), ["INSERT", "UPDATE", "DELETE"], on: shop, kind: .denied),
        ]
        let facts = AccessChangeFacts(
            places: [shop, sales], passable: passable ?? [AccessGrant(scope.reader, ["db_owner"], on: shop, isGrantable: true)],
            unknown: unknown, ownedPlaces: isOwner ? [shop] : []
        )
        return AccessChangePlanner(
            account: account, scope: scope,
            basis: AccessChangeBasis(
                accounts: accounts, memberships: memberships, grants: fixed + grants, active: [account.name], facts: facts
            ), dialect: SQLServerDialect()
        )
    }

    private static let appIsUser = RoleMembership(app.name, in: inShop("app"))

    @Test func aLoginGetsAUserFirst() {
        let change = Self.sqlServer().change(.readOnly, in: Self.shop)
        #expect(change.statements == ["CREATE USER [app] FOR LOGIN [app]", "ALTER ROLE [db_datareader] ADD MEMBER [app]"])
        #expect(change.after.sources.map(\.verbs) == [[.read]])
        #expect(change.after.sources.map(\.entry.roles) == [[Self.inShop("db_datareader")]])
        // Without a user it has nothing of its own to lose.
        #expect(Self.sqlServer().change(.noAccess, in: Self.shop).statements.isEmpty)
    }

    /// What a user without a login has by a role is not its own.
    @Test func theRightsOfARoleAreNotThoseOfItsMember() {
        let ann = AccountInfo(Self.inShop("ann")), owners = Self.inShop("db_owner")
        let grants = [
            AccessGrant(owners, ["CONTROL"], on: Self.shop, isGrantable: true), AccessGrant(ann.name, ["EXECUTE"], on: Self.shop),
        ]
        let change = Self.sqlServer(grants, memberships: [RoleMembership(ann.name, in: owners)], account: ann, accounts: [ann])
            .change(.readOnly, in: Self.shop)
        #expect(change.own.map(\.holder) == [ann.name])
        #expect(change.after.sources(beyond: [.read]).map(\.entry.roles) == [[owners]])
    }

    @Test func readOnlyLeavesTheWritersRole() {
        let user = Self.inShop("app")
        let change = Self.sqlServer(
            [AccessGrant(user, ["CONNECT", "DELETE", "EXECUTE"], on: Self.shop), AccessGrant(user, ["UPDATE"], on: Self.orders, isGrantable: true)],
            memberships: [Self.appIsUser, RoleMembership(user, in: Self.inShop("db_datawriter"))]
        ).change(.readOnly, in: Self.shop)
        #expect(change.statements == [
            "ALTER ROLE [db_datareader] ADD MEMBER [app]", "ALTER ROLE [db_datawriter] DROP MEMBER [app]", "REVOKE DELETE FROM [app]",
            "REVOKE UPDATE ON OBJECT::[sales].[orders] FROM [app] CASCADE",
        ])
        #expect(change.after.sources(beyond: [.read]).isEmpty)
    }

    @Test func aSchemaIsOpenedWithPermissions() {
        let user = Self.inShop("app")
        let planner = Self.sqlServer(
            [AccessGrant(user, ["INSERT"], on: Self.sales, kind: .denied)],
            memberships: [Self.appIsUser, RoleMembership(user, in: Self.inShop("db_denydatawriter"))]
        )
        let change = planner.change(.readWrite, in: Self.sales)
        #expect(change.statements == ["GRANT SELECT, INSERT, UPDATE, DELETE ON SCHEMA::[sales] TO [app]"])
        #expect(change.proposal.edits.flatMap(\.takes).map(\.kind) == [.denied])
        // The role that denies stays, so it does not write in the end.
        #expect(change.after.denials.map(\.roles) == [[Self.inShop("db_denydatawriter")]])
        #expect(change.after.sources.allSatisfy { $0.verbs == [.read] })
        #expect(change.lacking == [.insert, .update, .delete])
        // A role on the whole database is not left for one schema.
        let reading = Self.sqlServer(memberships: [Self.appIsUser, RoleMembership(user, in: Self.inShop("db_datareader"))])
        #expect(reading.change(.noAccess, in: Self.sales).after.sources.map(\.entry.roles) == [[Self.inShop("db_datareader")]])
    }

    @Test func sqlServerPresetsOfAWriter() {
        let user = Self.inShop("app"), writing = ["SELECT", "INSERT", "UPDATE", "DELETE", "ALTER"]
        let planner = Self.sqlServer([AccessGrant(user, writing, on: Self.sales)], memberships: [Self.appIsUser])
        let write = planner.change(.readWrite, in: Self.sales)
        #expect(write.statements.isEmpty && !write.takesAccess && write.lacking.isEmpty)
        #expect(planner.change(.readOnly, in: Self.sales).statements == [
            "REVOKE INSERT, UPDATE, DELETE, ALTER ON SCHEMA::[sales] FROM [app]",
        ])
        // The roles that read and write are kept with the preset for both.
        let roles = ["db_datareader", "db_datawriter"].map { RoleMembership(user, in: Self.inShop($0)) }
        let inRoles = Self.sqlServer(
            [AccessGrant(user, ["ALTER"], on: Self.shop)], memberships: [Self.appIsUser] + roles
        ).change(.readWrite, in: Self.shop)
        #expect(inRoles.statements.isEmpty && inRoles.lacking.isEmpty)
    }

    /// CONTROL includes the right to read, so the right to read is given
    /// where CONTROL is taken.
    @Test func readOnlyKeepsReadingWhereControlIsTaken() {
        let planner = Self.sqlServer([AccessGrant(Self.inShop("app"), ["CONTROL"], on: Self.sales)], memberships: [Self.appIsUser])
        let readOnly = planner.change(.readOnly, in: Self.sales)
        #expect(readOnly.statements == ["REVOKE CONTROL ON SCHEMA::[sales] FROM [app]", "GRANT SELECT ON SCHEMA::[sales] TO [app]"])
        #expect(readOnly.lacking.isEmpty)
        #expect(!planner.change(.readWrite, in: Self.sales).takesAccess)
    }

    @Test func theOwnerAndATakenNameAreRefused() {
        let owner = Self.sqlServer(memberships: [RoleMembership(Self.app.name, in: Self.inShop("dbo"))]).change(.noAccess, in: Self.shop)
        #expect(owner.proposal.refusal == .ownsDatabase)
        let orphan = AccountInfo(Self.inShop("App"), kind: .databaseUser(orphaned: true), canSignIn: false)
        let taken = Self.sqlServer(accounts: [Self.app, orphan]).change(.readOnly, in: Self.shop)
        #expect(taken.proposal.refusal == .nameIsTaken("app"))
        #expect(!owner.canApply && !taken.canApply)
        // A guest of the database has no user of its own.
        let guest = Self.sqlServer(memberships: [RoleMembership(Self.app.name, in: Self.inShop("guest"))])
        #expect(guest.change(.readOnly, in: Self.shop).statements.first == "CREATE USER [app] FOR LOGIN [app]")
    }

    /// A right the server did not answer about is left to the server.
    @Test func sqlServerNamesTheMissingRight() {
        let refused = Self.sqlServer(memberships: [Self.appIsUser], passable: [])
        #expect(refused.change(.readOnly, in: Self.shop).proposal.missing == ["db_owner"])
        #expect(refused.change(.readOnly, in: Self.sales).proposal.missing == ["CONTROL ON SCHEMA::[sales]"])
        #expect(Self.sqlServer(passable: []).change(.readOnly, in: Self.sales).proposal.missing == ["ALTER ANY USER ON DATABASE::[shop]"])
        let unknown = Self.sqlServer(memberships: [Self.appIsUser], passable: [], unknown: ["db_owner"])
        #expect(unknown.change(.readOnly, in: Self.shop).canApply)
    }

    // MARK: All engines

    /// Never ALL: it differs between versions and takes more than was asked.
    /// Every statement is one that asks for approval on production.
    @Test func everyStatementNamesItsPrivileges() {
        let ann = Self.ann.name, user = Self.inShop("app")
        let planners: [(AccessChangePlanner, AccessObject, DriverID)] = [
            (Self.postgres([AccessGrant(Self.app.name, ["SELECT", "TRUNCATE"], on: Self.orders)]), Self.sales, .postgres),
            (Self.mysql([AccessGrant(ann, ["SELECT", "DROP"], on: Self.on("my_shop"))]), Self.on("my_shop"), .mysql),
            (Self.sqlServer([AccessGrant(user, ["SELECT", "ALTER"], on: Self.sales)], memberships: [Self.appIsUser]), Self.sales, .sqlserver),
        ]
        for (planner, place, driver) in planners {
            for preset in AccessPreset.allCases {
                let statements = planner.change(preset, in: place, includesLater: true).statements
                #expect(!statements.isEmpty)
                for sql in statements {
                    #expect(!sql.contains("ALL PRIVILEGES") && !sql.hasPrefix("GRANT ALL") && !sql.hasPrefix("REVOKE ALL"), "\(sql)")
                    #expect(DangerGuard.classify(sql, driver: driver).map(\.effect) == [.privilege], "\(sql)")
                }
            }
        }
    }

    /// A default privilege is given or taken, and no table is emptied.
    @Test func takingBackTruncateLosesNoData() {
        let sql = #"ALTER DEFAULT PRIVILEGES FOR ROLE "boss" IN SCHEMA "sales" REVOKE TRUNCATE ON TABLES FROM "app""#
        #expect(DangerGuard.classify(sql, driver: .postgres).map(\.effect) == [.privilege])
    }

    /// The connection's own account, and one the reader is a member of.
    @Test func aChangeOfOnesOwnAccessIsKnown() {
        #expect(Self.postgres([], reader: "app").concernsReader)
        #expect(!Self.postgres([]).concernsReader)
        #expect(Self.postgres([], memberships: [RoleMembership(AccountName("admin"), in: Self.app.name)]).concernsReader)
    }

    // MARK: What is read

    @Test func postgresFactsAreRead() async throws {
        let catalog = ScriptedCatalog([
            ("has_schema_privilege", ActivityRows(
                columns: ["schema", "grantable", "revokes_as_owner"],
                rows: [[.null, .bool(true), .bool(false)], [.text("sales"), .bool(false), .bool(true)]]
            )),
            ("pg_default_acl", ActivityRows(
                columns: ["maker", "schema", "is_sequence", "holder", "changeable", "privileges"],
                rows: [[.text("boss"), .null, .bool(true), .null, .bool(false), .text("SELECT,USAGE")]]
            )),
            ("has_table_privilege", ActivityRows(
                columns: ["schema", "name", "is_sequence", "owner", "acts_as_owner", "reads", "writes"],
                rows: [[.text("sales"), .text("orders"), .bool(false), .text("boss"), .bool(false), .bool(true), .bool(false)]]
            )),
        ])
        let scope = AccessScope(reader: AccountName("admin"), database: "shop", product: .postgres(version: 170_000))
        let facts = try await PostgresDialect().changeFacts(catalog, readerHolders: [scope.reader], scope: scope)
        #expect(facts.places == [Self.shop, Self.sales])
        #expect(facts.passable.map(\.object) == [Self.shop])
        #expect(facts.ownedPlaces == [Self.sales])
        #expect(facts.relations == [AccessChangeFacts.Relation(
            schema: "sales", name: "orders", owner: Self.boss, ownerIsReader: false, isReadGrantable: true, isWriteGrantable: false
        )])
        #expect(facts.later == [LaterGrant(
            maker: Self.boss, schema: nil, holder: Self.publicRole, privileges: ["SELECT", "USAGE"], isForSequences: true, isChangeable: false
        )])
    }

    /// A right on the whole server counts where the grant option is held on
    /// the database alone, and a partial revoke is counted off.
    @Test func mysqlFactsFollowTheGrantOption() async throws {
        let reader = AccountName("lead", host: "%")
        func row(_ level: String, _ database: BerryValue, _ privilege: String, _ grantable: String) -> [BerryValue] {
            [.text(level), database, .null, .null, .text("'lead'@'%'"), .text(privilege), .text(grantable)]
        }
        let catalog = ScriptedCatalog([
            ("information_schema.SCHEMATA", ActivityRows(columns: ["name"], rows: [[.text("other")], [.text("shop")]])),
            ("USER_PRIVILEGES", ActivityRows(
                columns: ["level", "db", "name", "col", "grantee", "privilege", "grantable"],
                rows: [
                    row("server", .null, "SELECT", "NO"), row("server", .null, "DELETE", "NO"), row("database", .text("shop"), "INSERT", "YES"),
                ]
            )),
            ("Restrictions", ActivityRows(
                columns: ["name", "host", "restrictions"],
                rows: [[.text("lead"), .text("%"), .text(#"[{"Database": "shop", "Privileges": ["DELETE"]}]"#)]]
            )),
        ])
        let scope = AccessScope(reader: reader, product: .mysql(matchesWildcards: false))
        let facts = try await MySQLDialect().changeFacts(catalog, readerHolders: [reader], scope: scope)
        #expect(facts.places == [Self.on("other"), Self.shop])
        #expect(facts.passable == [AccessGrant(reader, ["INSERT", "SELECT"], on: Self.shop, isGrantable: true)])
    }

    @Test func sqlServerFactsKeepWhatIsNotKnown() async throws {
        let catalog = ScriptedCatalog([
            ("IS_ROLEMEMBER", ActivityRows(columns: ["owner", "users", "control"], rows: [[.null, .int(1), .int(0)]])),
            (".schemas", ActivityRows(columns: ["name", "control"], rows: [[.text("sales"), .int(1)]])),
        ])
        let scope = AccessScope(reader: AccountName("lead"), database: "shop", product: .sqlServer)
        let facts = try await SQLServerDialect().changeFacts(catalog, readerHolders: [scope.reader], scope: scope)
        #expect(facts.places == [Self.shop, Self.sales])
        #expect(facts.unknown == ["db_owner"])
        #expect(facts.passable.map(\.privileges) == [["ALTER ANY USER"], ["CONTROL"]])
    }

    // MARK: Sending it

    private static func session(
        _ driver: DriverID, _ replies: [RecordedConnection.Reply] = [], protection: ConnectionProtection = ConnectionProtection()
    ) -> (Session, RecordedConnection) {
        let isMySQL = driver == .mysql
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(isMySQL ? .mysql : .postgres)] + replies
        )
        let dialect: any SQLDialect = isMySQL ? MySQLDialect() : PostgresDialect()
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: protection.isProduction, protection: protection,
            config: ConnectionConfig(driver: driver, name: "Shop", username: "admin", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, userManagement: true), dialect: dialect,
            driverDisplayName: "Shop", tunnel: nil, recordHistory: true
        )
        return (session, connection)
    }

    private static func isChange(_ sql: String) -> Bool {
        ["GRANT", "REVOKE", "ALTER"].contains { sql.hasPrefix($0) }
    }

    private static var readOnly: AccessChange {
        postgres([AccessGrant(app.name, ["INSERT"], on: orders)]).change(.readOnly, in: sales)
    }

    @Test func everyStatementRunsInOneTransaction() async throws {
        let (session, connection) = Self.session(.postgres)
        #expect(try await Self.readOnly.apply(on: session, presenter: nil))
        #expect(connection.statements.filter(Self.isChange) == Self.readOnly.statements)
        #expect(connection.statements.contains("COMMIT"))
    }

    /// PostgreSQL takes the first statements back with the one that failed.
    @Test func aFailureLeavesNothingOnPostgres() async throws {
        let (session, connection) = Self.session(.postgres, [.fails("GRANT SELECT")])
        let change = Self.readOnly
        await #expect(throws: (any Error).self) { _ = try await change.apply(on: session, presenter: nil) }
        #expect(!connection.statements.contains("COMMIT"))
        #expect(connection.statements.contains("ROLLBACK"))
    }

    /// MySQL keeps what ran, and the error says which statements that were.
    @Test func aFailureOnMySQLListsWhatTookEffect() async throws {
        let change = Self.mysql([AccessGrant(Self.ann.name, ["INSERT"], on: Self.on("my_shop"))]).change(.readOnly, in: Self.on("my_shop"))
        #expect(change.statements.count == 2)
        let (session, connection) = Self.session(.mysql, [.fails("GRANT SELECT")])
        let error = try await #require(throws: PartialApplyError.self) {
            _ = try await change.apply(on: session, presenter: nil)
        }
        #expect(error.applied == [change.statements[0]])
        #expect(error.failedStatement == change.statements[1])
        #expect(connection.statements.filter(Self.isChange) == change.statements)
    }

    /// The question names each statement, and a no sends none.
    @Test func productionIsAskedAboutEachStatement() async throws {
        let (session, connection) = Self.session(.postgres, protection: ConnectionProtection(label: .production))
        let declining = RecordingPrompter(.decline)
        #expect(try await Self.readOnly.apply(on: session, presenter: declining) == false)
        #expect(!connection.statements.contains(where: Self.isChange))
        #expect(declining.prompts.flatMap(\.operations).map(\.display) == Self.readOnly.statements)
        #expect(try await Self.readOnly.apply(on: session, presenter: RecordingPrompter(.typeExpectedName)))
        #expect(connection.statements.filter(Self.isChange) == Self.readOnly.statements)
    }

    @Test func aReadOnlyConnectionIsNotAsked() async throws {
        let (session, connection) = Self.session(.postgres, protection: ConnectionProtection(isReadOnly: true))
        let prompter = RecordingPrompter(.typeExpectedName)
        #expect(try await Self.readOnly.apply(on: session, presenter: prompter) == false)
        #expect(prompter.prompts.isEmpty)
        #expect(!connection.statements.contains(where: Self.isChange))
    }
}
