import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Comparing the accounts of two servers")
struct AccessComparisonTests {
    private typealias Reading = AccessComparison.Reading
    private typealias Entry = AccessComparison.Entry

    private static let everyone = AccountName("PUBLIC", isEveryone: true)
    private static let failed = AccessGap.Cause.reason(.tookTooLong)
    private let app = AccountName("app")
    private let readers = AccountName("readers")

    private func postgres(
        _ accounts: [AccountInfo], _ grants: [HeldGrant] = [], in memberships: [RoleMembership] = [], signIn: [SignInFacts] = [],
        admin grantableRoles: [RoleMembership] = [], later: [LaterGrant] = [], gaps: [AccessGap] = [], database: String = "shop"
    ) -> Reading {
        Reading(
            listing: AccountListing(
                scope: AccessScope(
                    reader: AccountName("postgres"), database: database, everyone: [Self.everyone], product: .postgres(version: 170_000)
                ),
                accounts: accounts
            ),
            memberships: memberships,
            held: HeldAccess(grants: grants, signIn: signIn, grantableRoles: grantableRoles, later: later, gaps: gaps), openDatabase: database
        )
    }

    private func mysql(
        _ accounts: [AccountInfo], _ grants: [HeldGrant] = [], in memberships: [RoleMembership] = [], everyone: [AccountName] = [],
        database: String? = nil,
        product: AccessScope.Product = .mysql(matchesWildcards: true)
    ) -> Reading {
        Reading(
            listing: AccountListing(
                scope: AccessScope(reader: AccountName("root", host: "%"), everyone: everyone, product: product), accounts: accounts
            ),
            memberships: memberships, held: HeldAccess(grants: grants), openDatabase: database
        )
    }

    private func sqlServer(
        _ accounts: [AccountInfo], _ grants: [HeldGrant] = [], in memberships: [RoleMembership] = [], trusted: [TrustedDatabase] = [],
        gaps: [AccessGap] = [], database: String = "shop", product: AccessScope.Product = .sqlServer
    ) -> Reading {
        Reading(
            listing: AccountListing(
                scope: AccessScope(reader: AccountName("sa"), database: database, product: product), accounts: accounts
            ),
            memberships: memberships, held: HeldAccess(grants: grants, trustedDatabases: trusted, gaps: gaps), openDatabase: database
        )
    }

    private func role(_ name: AccountName) -> AccountInfo { AccountInfo(name, kind: .role, canSignIn: false) }

    private func table(_ name: String, in database: String = "shop") -> AccessObject {
        AccessObject(.table, database: database, schema: "sales", name: name)
    }

    private func tables(
        _ count: Int, _ privileges: [String] = ["SELECT"], in database: String = "shop", first: String = "orders", to holder: AccountName? = nil
    ) -> HeldGrant {
        HeldGrant(
            AccessGrant(holder ?? app, privileges, on: AccessObject(.table, database: database, schema: "sales")), count: count, example: first
        )
    }

    private func onServer(_ privileges: [String]) -> HeldGrant { HeldGrant(AccessGrant(app, privileges, on: .server)) }

    private func entry(_ name: AccountName, _ source: Reading, _ target: Reading) throws -> Entry {
        try #require(try AccessComparison(source, target).entries.first { $0.name == name })
    }

    // MARK: What was not read

    @Test func aGapTouchesOnlyItsPart() throws {
        let staff = AccountName("staff")
        let source = postgres(
            [AccountInfo(app), role(readers), role(staff)], [onServer(["CREATEDB"]), tables(3)], in: [RoleMembership(app, in: readers)],
            signIn: [SignInFacts(app, expiry: .never)]
        )
        let target = postgres(
            [AccountInfo(app), role(readers)], signIn: [SignInFacts(app, expiry: .expired)], gaps: [AccessGap(.tables, Self.failed)]
        )
        let found = try entry(app, source, target)
        #expect(found.grants.map(\.change) == [.onlyInSource, .notCompared(Self.failed)])
        #expect(found.grants.map(\.source?.grant.privileges) == [["CREATEDB"], ["SELECT"]])
        #expect(found.roles.map(\.change) == [.onlyInSource])
        #expect(found.facts.map(\.change) == [.different])
        #expect(found.outcome == .different)
        #expect(try entry(staff, source, target).outcome == .onlyInSource)
    }

    @Test(arguments: [
        (.signIn, 0), (.grants, 1), (.parameters, 2), (.tables, 3), (.files, 4), (.laterGrants, 5),
    ] as [(AccessGap.Subject, Int)])
    func eachPartHasItsGap(_ subject: AccessGap.Subject, _ part: Int) throws {
        let setting = AccessObject(.server, name: "work_mem", classWord: "PARAMETER")
        let file = AccessObject(.routine, database: "shop", schema: "pg_catalog", name: "pg_read_file", column: "(text)")
        let source = postgres(
            [AccountInfo(app)],
            [
                onServer(["CREATEDB"]), HeldGrant(AccessGrant(app, ["ALTER SYSTEM"], on: setting)), tables(3),
                HeldGrant(AccessGrant(app, ["EXECUTE"], on: file)),
            ],
            signIn: [SignInFacts(app, expiry: .never)],
            later: [LaterGrant(maker: AccountName("owner"), schema: "sales", holder: app, privileges: ["SELECT"])]
        )
        let found = try entry(app, source, postgres([AccountInfo(app)], gaps: [AccessGap(subject, Self.failed)]))
        let changes = found.facts.map(\.change) + found.grants.map(\.change) + found.later.map(\.change)
        try #require(changes.count == 6)
        for (index, change) in changes.enumerated() {
            // An answer that nobody gave is never a difference.
            let known: AccessComparison.Change = index == 0 ? .notCompared(.reason(.notGiven)) : .onlyInSource
            #expect(change == (index == part ? .notCompared(Self.failed) : known))
        }
    }

    @Test func swappedSidesGiveTheMirroredResult() throws {
        let source = postgres(
            [AccountInfo(app, isAdministrator: true), role(readers), AccountInfo(AccountName("old"))],
            [onServer(["CREATEDB"]), tables(3), HeldGrant(AccessGrant(app, ["UPDATE"], on: table("orders")))],
            in: [RoleMembership(app, in: readers)], signIn: [SignInFacts(app, expiry: .never)]
        )
        let target = postgres(
            [AccountInfo(app), role(readers), AccountInfo(AccountName("new"))],
            [tables(5, in: "shop_staging"), HeldGrant(AccessGrant(Self.everyone, ["CONNECT"], on: AccessObject(.database, database: "sales")))],
            gaps: [AccessGap(.grants, .beyond(rows: 50_000))], database: "shop_staging"
        )
        let there = try AccessComparison(source, target).entries, back = try AccessComparison(target, source).entries
        #expect(there.map(\.id) == back.map(\.id))
        #expect(there.map(\.outcome) == back.map { mirrored($0.outcome) })
        #expect(there.map(\.facts) == back.map { $0.facts.map(mirrored) })
        #expect(there.map(\.roles) == back.map { $0.roles.map(mirrored) })
        #expect(there.map(\.grants) == back.map { $0.grants.map(mirrored) })
        #expect(there.map(\.source) == back.map(\.target))
        // So that the lists above are not empty ones.
        let ofApp = try #require(there.first { $0.id == app })
        #expect(ofApp.grants.map(\.change) == [
            .notCompared(.beyond(rows: 50_000)), .counts(source: 3, target: 5), .onlyInSource,
        ])
    }

    @Test func swappedSidesOfSQLServerGiveTheMirroredResult() throws {
        func reading(_ open: String, in roles: [String], extra: String, count: Int, gap: AccessGap) -> Reading {
            let user = AccountName("web", database: open)
            let staff = ["readers", "staff"].map { AccountName($0, database: open) }
            return sqlServer(
                [AccountInfo(app), AccountInfo(AccountName(extra))] + staff.map { role($0) },
                staff.map { tables(3, in: open, to: $0) } + [tables(count, ["INSERT"], in: open, to: user)],
                in: [RoleMembership(app, in: user)] + roles.map { RoleMembership(user, in: AccountName($0, database: open)) },
                trusted: [TrustedDatabase(open, isOwnerAdministrator: true), TrustedDatabase(extra, isOwnerAdministrator: false)],
                gaps: [gap], database: open
            )
        }
        let source = reading("shop", in: ["readers"], extra: "old", count: 2, gap: AccessGap(.tables, .beyond(rows: 50_000)))
        let target = reading("shop_staging", in: ["staff"], extra: "new", count: 4, gap: AccessGap(.programs, .reason(.missingRight("VIEW"))))
        let there = try AccessComparison(source, target), back = try AccessComparison(target, source)
        #expect(there.trustedDatabases.map(\.change) == [.onlyInTarget, .onlyInSource])
        #expect(back.trustedDatabases == there.trustedDatabases.map(mirrored))
        try #require(there.entries.map(\.id) == back.entries.map(\.id))
        for (one, other) in zip(there.entries, back.entries) {
            #expect(other.outcome == mirrored(one.outcome))
            #expect(other.roles == one.roles.map(mirrored) && other.grants == one.grants.map(mirrored))
            #expect(other.sourceLogin == one.targetLogin && other.targetLogin == one.sourceLogin)
            #expect(Set(other.gaps.map { "\($0.side) \($0.gap)" }) == Set(one.gaps.map { "\($0.side == .source ? "target" : "source") \($0.gap)" }))
        }
        // So that the lists above are not empty ones.
        let user = try #require(there.entries.first { $0.name == AccountName("web", database: "shop") })
        #expect(user.roles.count == 2 && user.gaps.count == 2 && user.sourceLogin == app)
        #expect(user.grants.map(\.change) == [.notCompared(.beyond(rows: 50_000))])
        // Nothing but the gaps is left to say of a role.
        #expect(there.entries.first { $0.name.name == "staff" }?.outcome == .notCompared(.reason(.missingRight("VIEW"))))
    }

    private func mirrored(_ outcome: AccessComparison.Outcome) -> AccessComparison.Outcome {
        switch outcome {
        case .onlyInSource: .onlyInTarget
        case .onlyInTarget: .onlyInSource
        case .different, .equal, .notCompared: outcome
        }
    }

    private func mirrored<Value>(_ difference: AccessComparison.Difference<Value>) -> AccessComparison.Difference<Value> {
        let change: AccessComparison.Change = switch difference.change {
        case .onlyInSource: .onlyInTarget
        case .onlyInTarget: .onlyInSource
        case .counts(let source, let target): .counts(source: target, target: source)
        case .different, .notCompared: difference.change
        }
        return AccessComparison.Difference(source: difference.target, target: difference.source, change: change)
    }

    @Test func anAccountMissingFromAListReadInPartIsNotCompared() throws {
        let whole = postgres([AccountInfo(app), role(readers)])
        let part = postgres([AccountInfo(app)], gaps: [AccessGap(.accounts, Self.failed)])
        #expect(try entry(readers, whole, part).outcome == .notCompared(Self.failed))
        #expect(try entry(readers, part, whole).outcome == .notCompared(Self.failed))
        // The other side was read in full, so what it lacks is not there.
        let more = postgres([AccountInfo(app), role(readers)], gaps: [AccessGap(.accounts, Self.failed)])
        #expect(try entry(readers, more, postgres([AccountInfo(app)])).outcome == .onlyInSource)
    }

    @Test func anAccountWithoutADifferenceIsNotEqualWhenAPartIsUnread() throws {
        let gap = AccessGap(.tables, Self.failed)
        let comparison = try AccessComparison(postgres([AccountInfo(app)]), postgres([AccountInfo(app)], gaps: [gap]))
        let found = try #require(comparison.entries.first)
        #expect(found.outcome == .notCompared(Self.failed))
        #expect(found.gaps == [AccessComparison.Gap(side: .target, gap: gap)])
        #expect(found.grants.isEmpty)
        #expect(!comparison.isClean)
    }

    /// With a gap on both sides, the order of the sides says nothing.
    @Test func swappedSidesNameTheSameCause() throws {
        let part = postgres([AccountInfo(app)], gaps: [AccessGap(.tables, .beyond(rows: 50_000))])
        let refused = postgres([AccountInfo(app)], gaps: [AccessGap(.grants, .reason(.missingRight("SELECT")))])
        for (one, other) in [(part, refused), (refused, part)] {
            #expect(try entry(app, one, other).outcome == .notCompared(.reason(.missingRight("SELECT"))))
        }
        // The same for what was found and could not be compared.
        let held = [onServer(["CREATEDB"])], late = [LaterGrant(maker: AccountName("owner"), schema: nil, holder: app, privileges: ["SELECT"])]
        let one = postgres([AccountInfo(app)], held, gaps: [AccessGap(.laterGrants, .beyond(rows: 50_000))])
        let two = postgres([AccountInfo(app)], later: late, gaps: [AccessGap(.grants, Self.failed)])
        #expect(try entry(app, one, two).outcome == .notCompared(Self.failed))
        #expect(try entry(app, two, one).outcome == .notCompared(Self.failed))
    }

    /// PostgreSQL has them in every review.
    @Test func whatNoReadingCoversLeavesAccountsEqual() throws {
        let gaps = [
            AccessGap(.signInRules, .notRead), AccessGap(.otherKinds, .notRead), AccessGap(.database("crm"), .notChosen),
            AccessGap(.otherDatabases, Self.failed),
        ]
        let comparison = try AccessComparison(postgres([AccountInfo(app)], gaps: gaps), postgres([AccountInfo(app)]))
        #expect(comparison.entries.map(\.outcome) == [.equal])
        #expect(comparison.isClean)
    }

    @Test func membershipsThatWereNotReadAreNotMissing() throws {
        let gap = AccessGap(.grants, Self.failed)
        let source = postgres([AccountInfo(app), role(readers)], in: [RoleMembership(app, in: readers)])
        let unread = postgres([AccountInfo(app), role(readers)], gaps: [gap])
        #expect(try entry(app, source, unread).roles.map(\.change) == [.notCompared(Self.failed)])
        // One membership says that the list was read.
        let read = postgres([AccountInfo(app), role(readers)], in: [RoleMembership(readers, in: AccountName("staff"))], gaps: [gap])
        #expect(try entry(app, source, read).roles.map(\.change) == [.onlyInSource])
    }

    // MARK: Grants

    @Test func countsNameBothNumbers() throws {
        let found = try entry(app, postgres([AccountInfo(app)], [tables(3)]), postgres([AccountInfo(app)], [tables(5)]))
        #expect(found.grants.map(\.change) == [.counts(source: 3, target: 5)])
        #expect(found.grants.first?.source?.grant.object.name == nil)
        #expect(found.outcome == .different)
    }

    @Test func anotherTableIsADifferenceOfEqualCounts() throws {
        func change(_ count: Int, _ gap: AccessGap.Cause? = nil, _ other: AccessGap.Cause? = nil) throws -> AccessComparison.Change? {
            func reading(_ first: String, _ cause: AccessGap.Cause?) -> Reading {
                postgres([AccountInfo(app)], [tables(count, first: first)], gaps: cause.map { [AccessGap(.tables, $0)] } ?? [])
            }
            let (one, two) = (reading("orders", gap), reading("salaries", other))
            let there = try entry(app, one, two), back = try entry(app, two, one)
            #expect(back.grants == there.grants.map(mirrored) && back.outcome == there.outcome)
            return there.grants.first?.change
        }
        #expect(try change(1) == .different)
        #expect(try change(2) == .notCompared(.reason(.cannotCompare)))
        // The side read in full lacks the table of the other.
        #expect(try change(1, Self.failed) == .different)
        #expect(try change(1, Self.failed, .beyond(rows: 50_000)) == .notCompared(Self.failed))
        #expect(try change(2, nil, Self.failed) == .notCompared(Self.failed))
    }

    @Test func aTableInAnotherLetterCaseIsTheSameOnSQLServer() throws {
        func equal(_ reading: (HeldGrant) -> Reading) throws -> Bool {
            try AccessComparison(reading(tables(1)), reading(tables(1, first: "Orders"))).isClean
        }
        #expect(try equal { sqlServer([AccountInfo(app)], [$0]) })
        #expect(try !equal { postgres([AccountInfo(app)], [$0]) })
    }

    /// PostgreSQL has one count for each list of privileges.
    @Test func aPrivilegeInTwoCountsIsAddedUp() throws {
        let source = postgres([AccountInfo(app)], [tables(2, ["SELECT"]), tables(3, ["SELECT", "INSERT"])])
        let target = postgres([AccountInfo(app)], [tables(5, ["SELECT"]), tables(3, ["INSERT"])])
        #expect(try entry(app, source, target).outcome == .equal)
    }

    /// A side read in part has at least so many: more there is certain, fewer
    /// is not.
    @Test func aLowerCountOfASideReadInPartIsNotCompared() throws {
        let gap = AccessGap(.tables, .beyond(rows: 50_000))
        let whole = postgres([AccountInfo(app)], [tables(5)])
        let fewer = postgres([AccountInfo(app)], [tables(3)], gaps: [gap]), more = postgres([AccountInfo(app)], [tables(7)], gaps: [gap])
        #expect(try entry(app, whole, fewer).grants.map(\.change) == [.notCompared(.beyond(rows: 50_000))])
        #expect(try entry(app, whole, more).grants.map(\.change) == [.counts(source: 5, target: 7)])
    }

    @Test func grantsWithANameAreComparedByName() throws {
        func reading(_ name: String, _ privileges: [String]) -> Reading {
            postgres([AccountInfo(app)], [HeldGrant(AccessGrant(app, privileges, on: table(name)))])
        }
        let found = try entry(app, reading("orders", ["SELECT", "INSERT", "UPDATE"]), reading("orders", ["SELECT", "DELETE"])).grants
        #expect(found.map(\.change) == [.onlyInTarget, .onlyInSource])
        #expect(found.map { ($0.source ?? $0.target)?.grant.privileges } == [["DELETE"], ["INSERT", "UPDATE"]])
        let other = try entry(app, reading("orders", ["SELECT"]), reading("items", ["SELECT"])).grants
        #expect(other.map { ($0.source ?? $0.target)?.grant.object.name } == ["items", "orders"])
    }

    @Test func aRenamedPrivilegeOfMariaDBIsTheSame() throws {
        func reading(_ words: [String], product: AccessScope.Product = .mariadb) -> Reading {
            mysql([AccountInfo(app)], [onServer(words)], product: product)
        }
        let old = reading(["REPLICATION CLIENT", "RELOAD"]), new = reading(["RELOAD", "BINLOG MONITOR"])
        #expect(try AccessComparison(old, new).isClean && AccessComparison(new, old).isClean)
        // Each side keeps the word that it has.
        let none = mysql([AccountInfo(app)], product: .mariadb)
        #expect(try entry(app, old, none).grants.map(\.source?.grant.privileges) == [["REPLICATION CLIENT", "RELOAD"]])
        #expect(try entry(app, none, new).grants.map(\.target?.grant.privileges) == [["BINLOG MONITOR", "RELOAD"]])
        let other = AccessScope.Product.mysql(matchesWildcards: true)
        #expect(try !AccessComparison(reading(["REPLICATION CLIENT"], product: other), reading(["BINLOG MONITOR"], product: other)).isClean)
    }

    @Test func whoGaveAPrivilegeIsNoDifference() throws {
        func reading(_ grants: [AccessGrant]) -> Reading { postgres([AccountInfo(app)], grants.map { HeldGrant($0) }) }
        let one = AccessGrant(app, ["SELECT"], on: table("orders"), isGrantable: true, grantor: AccountName("owner"))
        let same = AccessGrant(app, ["SELECT"], on: table("orders"), isGrantable: true, grantor: AccountName("admin"))
        let weaker = AccessGrant(app, ["SELECT"], on: table("orders"), grantor: AccountName("admin"))
        #expect(try entry(app, reading([one, weaker]), reading([same])).outcome == .equal)
        #expect(try entry(app, reading([weaker, one]), reading([same])).outcome == .equal)
        #expect(try entry(app, reading([one]), reading([weaker])).outcome == .different)
    }

    // MARK: Databases

    @Test func theNamesOfTheOpenDatabasesAreNoDifference() throws {
        let source = postgres([AccountInfo(app)], [tables(3)])
        let target = postgres([AccountInfo(app)], [tables(3, in: "shop_staging")], database: "shop_staging")
        #expect(try AccessComparison(source, target).isClean)
    }

    @Test func everyOtherDatabaseCountsByItsName() throws {
        func reading(_ other: String, open: String) -> Reading {
            postgres(
                [AccountInfo(app)], [HeldGrant(AccessGrant(app, ["CONNECT"], on: AccessObject(.database, database: other)))], database: open
            )
        }
        let source = reading("crm", open: "shop")
        #expect(try entry(app, source, reading("crm", open: "shop_staging")).outcome == .equal)
        #expect(try entry(app, source, reading("hr", open: "shop_staging")).grants.map(\.change) == [.onlyInSource, .onlyInTarget])
        // `shop` is open in the source and another database in the target.
        let shop = try entry(app, reading("shop", open: "shop"), reading("shop", open: "shop_staging"))
        #expect(shop.grants.count == 2)
    }

    @Test func aDatabaseThatOneSideLacksIsTold() throws {
        let crm = AccessObject(.database, database: "crm"), closed = AccessObject(.database, database: "closed")
        let source = postgres(
            [AccountInfo(app)], [HeldGrant(AccessGrant(Self.everyone, ["CONNECT"], on: crm))], gaps: [AccessGap(.database("crm"), .notChosen)]
        )
        func target(_ gaps: [AccessGap] = []) -> Reading {
            postgres(
                [AccountInfo(app)], [HeldGrant(AccessGrant(app, [], on: closed, kind: .owned))],
                gaps: [AccessGap(.database("hr"), .notChosen)] + gaps, database: "shop_staging"
            )
        }
        let there = try AccessComparison(source, target()), back = try AccessComparison(target(), source)
        for (name, isThere) in [("crm", false), ("hr", true), ("closed", true), ("shop", true), ("shop_staging", true)] {
            #expect(there.hasDatabase(name, on: .target) == isThere)
            #expect(back.hasDatabase(name, on: .source) == isThere)
        }
        #expect(there.hasDatabase("shop_staging", on: .source) == true)
        #expect(there.hasDatabase("closed", on: .source) == false)
        #expect(try AccessComparison(source, target([AccessGap(.otherDatabases, Self.failed)])).hasDatabase("crm", on: .target) == nil)
        let here = mysql([AccountInfo(app)], database: "shop")
        #expect(try AccessComparison(here, here).hasDatabase("crm", on: .target) == nil)
        let server = try AccessComparison(sqlServer([AccountInfo(app)], gaps: [AccessGap(.database("CRM"), .notChosen)]), sqlServer([AccountInfo(app)]))
        #expect(server.hasDatabase("crm", on: .source) == true && server.hasDatabase("crm", on: .target) == false)
        #expect(server.hasDatabase("tempdb", on: .target) == true)
    }

    /// `sys` is an ordinary schema on PostgreSQL.
    @Test func aSchemaCalledSysFollowsItsDatabase() throws {
        func reading(_ database: String) -> Reading {
            let place = AccessObject(.schema, database: database, schema: "sys")
            return postgres([AccountInfo(app)], [HeldGrant(AccessGrant(app, ["USAGE"], on: place))], database: database)
        }
        #expect(try entry(app, reading("shop"), reading("shop_staging")).outcome == .equal)
    }

    @Test func usersOfTheOpenDatabasesOfSQLServerAreMatched() throws {
        func reading(_ database: String) -> Reading {
            let user = AccountName("app", database: database), owner = AccountName("db_owner", database: database)
            let shell = AccessObject(.routine, database: "master", schema: "sys", name: "xp_cmdshell")
            return sqlServer(
                [AccountInfo(user, kind: .databaseUser(orphaned: false)), role(owner)],
                [HeldGrant(AccessGrant(user, ["EXECUTE"], on: shell))], in: [RoleMembership(user, in: owner)], database: database
            )
        }
        for other in ["shop_staging", "master"] {
            #expect(try AccessComparison(reading("shop"), reading(other)).entries.map(\.outcome) == [.equal, .equal])
        }
    }

    /// The review gives such a right to the login, whatever database is open.
    @Test func aRightOnAllOfMasterIsOneOfTheServer() throws {
        let master = HeldGrant(AccessGrant(app, ["CONTROL"], on: AccessObject(.database, database: "master")))
        let shell = HeldGrant(AccessGrant(app, ["EXECUTE"], on: AccessObject(.routine, database: "master", schema: "sys", name: "xp_cmdshell")))
        func change(_ held: HeldGrant, _ gap: AccessGap?) throws -> [AccessComparison.Change] {
            let one = sqlServer([AccountInfo(app)], [held]), other = sqlServer([AccountInfo(app)], gaps: gap.map { [$0] } ?? [])
            let there = try entry(app, one, other).grants, back = try entry(app, other, one).grants
            #expect(back == there.map(mirrored))
            return there.map(\.change)
        }
        for held in [master, shell] {
            let open = try AccessComparison(sqlServer([AccountInfo(app)], [held]), sqlServer([AccountInfo(app)], [held], database: "master"))
            #expect(open.entries.map(\.outcome) == [.equal])
            #expect(try change(held, nil) == [.onlyInSource])
            #expect(try change(held, AccessGap(.programs, Self.failed)) == [.notCompared(Self.failed)])
            #expect(try change(held, AccessGap(.grants, Self.failed)) == [.onlyInSource])
        }
        // A server without the program lacks the right to run it, and is not
        // asked who has rights on all of `master`.
        let none = AccessGap(.programs, .reason(.engineHasNone))
        #expect(try change(shell, none) == [.onlyInSource])
        #expect(try change(master, none) == [.notCompared(.reason(.engineHasNone))])
        let without = sqlServer([AccountInfo(app)], gaps: [none])
        #expect(try AccessComparison(without, without).isClean)
    }

    @Test func theOpenDatabaseOfMySQLCanBeWrittenAsAPattern() throws {
        let account = AccountName("app", host: "%")
        func reading(_ written: String, open: String?) -> Reading {
            let place = AccessObject(.database, database: written)
            return mysql([AccountInfo(account)], [HeldGrant(AccessGrant(account, ["SELECT"], on: place))], database: open)
        }
        #expect(try entry(account, reading("shop", open: "shop"), reading("shop\\_staging", open: "shop_staging")).outcome == .equal)
        // Without an open database each name counts.
        #expect(try entry(account, reading("shop", open: nil), reading("shop\\_staging", open: nil)).outcome == .different)
    }

    // MARK: Accounts

    @Test func accountsOfMySQLAreMatchedWithTheirHost() throws {
        let anywhere = AccountName("app", host: "%"), local = AccountName("app", host: "localhost")
        let comparison = try AccessComparison(mysql([AccountInfo(anywhere)]), mysql([AccountInfo(local)]))
        #expect(comparison.entries.map(\.outcome) == [.onlyInSource, .onlyInTarget])
    }

    @Test func aRoleGivenToEverybodyIsStillTheSameAccount() throws {
        let everybody = AccountName("reporting", host: "%", isEveryone: true)
        var plain = everybody
        plain.isEveryone = false
        let found = try AccessComparison(mysql([role(everybody)], everyone: [everybody]), mysql([role(plain)])).entries
        #expect(found.count == 1)
        #expect(found.first?.facts == [
            AccessComparison.Difference(source: .isForEveryone(true), target: .isForEveryone(false), change: .different),
        ])
    }

    @Test func whatEverybodyHoldsIsCompared() throws {
        let place = AccessObject(.schema, database: "shop", schema: "public")
        let open = postgres([], [HeldGrant(AccessGrant(Self.everyone, ["CREATE"], on: place))])
        let found = try entry(Self.everyone, open, postgres([]))
        #expect(found.outcome == .different)
        #expect(found.grants.map(\.change) == [.onlyInSource])
        #expect(found.source == nil && found.target == nil)
    }

    @Test func accountsOfTheServerAreKeptApart() throws {
        let system = AccountInfo(AccountName("pg_monitor"), kind: .role, canSignIn: false, isSystem: true)
        let found = try AccessComparison(postgres([system, AccountInfo(app)]), postgres([AccountInfo(app)])).entries
        #expect(found.map(\.isSystem) == [false, true])
    }

    /// A reader can see the logins and not all of the database, or the reverse.
    @Test func aHiddenDatabaseHidesNoLogin() throws {
        let login = AccountInfo(app), user = AccountInfo(AccountName("web", database: "shop"), kind: .databaseUser(orphaned: false))
        let whole = sqlServer([login, user])
        let ofDatabase = AccessGap.Cause.reason(.missingRight("VIEW DEFINITION"))
        let noUsers = try AccessComparison(whole, sqlServer([], gaps: [AccessGap(.accounts, ofDatabase)])).entries
        #expect(noUsers.map(\.outcome) == [.onlyInSource, .notCompared(ofDatabase)])
        let inMaster = AccessGap.Cause.keptIn(database: "master")
        let azure = sqlServer([], gaps: [AccessGap(.accounts, inMaster)], product: .azureSQLDatabase)
        #expect(try AccessComparison(whole, azure).entries.map(\.outcome) == [.notCompared(inMaster), .onlyInSource])
    }

    /// The usual collation of SQL Server takes them for one login.
    @Test func letterCaseTellsNoAccountsOfSQLServerApart() throws {
        func reading(_ name: String, _ role: String, _ trusted: String, more: [AccountInfo] = [], open: String = "shop") -> Reading {
            let login = AccountName(name), user = AccountName(name, database: open), staff = AccountName(role, database: open)
            let onLogin = AccessObject(.principal, name: name, classWord: "LOGIN")
            return sqlServer(
                [AccountInfo(login), self.role(staff)] + more, [HeldGrant(AccessGrant(login, ["ALTER"], on: onLogin))],
                in: [RoleMembership(login, in: user), RoleMembership(user, in: staff)],
                trusted: [TrustedDatabase(trusted, isOwnerAdministrator: true)], database: open
            )
        }
        let one = reading("App", "Staff", "CRM"), other = reading("app", "staff", "crm", open: "Shop_Staging")
        let there = try AccessComparison(one, other), back = try AccessComparison(other, one)
        #expect(there.isClean && back.isClean && there.trustedDatabases.isEmpty)
        #expect(there.entries.map(\.id) == back.entries.map(\.id))
        #expect(there.entries.map(\.name.name) == ["App", "App", "Staff"] && back.entries.map(\.name.name) == ["app", "app", "staff"])
        // A server with both has a collation that tells them apart.
        let both = reading("app", "staff", "crm", more: [AccountInfo(AccountName("APP"))])
        for (source, target) in [(one, both), (both, one)] {
            let found = try AccessComparison(source, target).entries.filter { $0.name.database == nil }
            #expect(Set(found.map(\.name.name)) == ["App", "app", "APP"] && !found.map(\.outcome).contains(.equal))
            #expect(Set(found.map(\.id)).count == 3)
        }
        // PostgreSQL has two roles then.
        #expect(try AccessComparison(postgres([AccountInfo(AccountName("App"))]), postgres([AccountInfo(app)])).entries.count == 2)
    }

    @Test func twoTrustedDatabasesOfOneSpellingStayApart() throws {
        func reading(_ names: [String]) -> Reading {
            sqlServer([AccountInfo(app)], trusted: names.map { TrustedDatabase($0, isOwnerAdministrator: true) })
        }
        let there = try AccessComparison(reading(["crm", "CRM"]), reading(["crm"])).trustedDatabases
        #expect(there.map(\.source?.name) == ["CRM"] && there.map(\.change) == [.onlyInSource])
        #expect(try AccessComparison(reading(["crm"]), reading(["crm", "CRM"])).trustedDatabases == there.map(mirrored))
    }

    @Test func holdersOfOneTextInTwoDatabasesHaveAnOrder() throws {
        let holders = ["crm", "hr", "sales"].map { AccountName("job", database: $0) }
        func reading(_ holders: [AccountName]) -> Reading {
            sqlServer([], holders.map { HeldGrant(AccessGrant($0, ["EXECUTE"], on: .server)) })
        }
        for order in [holders, holders.reversed()] {
            #expect(try AccessComparison(reading(order), reading(order)).entries.map(\.name) == holders)
        }
    }

    /// Azure SQL Database lists each user, SQL Server only those without a
    /// login.
    @Test func aUserWithALoginIsNoOtherOneOnAzure() throws {
        let user = AccountName("web", database: "shop")
        let inPublic = RoleMembership(user, in: AccountName("public", database: "shop", isEveryone: true))
        let server = sqlServer([AccountInfo(app)], in: [RoleMembership(app, in: user), inPublic])
        let cause = AccessGap.Cause.keptIn(database: "master"), withoutLogin = AccountInfo.Kind.databaseUser(orphaned: false)
        func azure(_ kind: AccountInfo.Kind, isHidden: Bool = false) -> Reading {
            sqlServer(
                [AccountInfo(user, kind: kind, canSignIn: kind == .password || isHidden, hasHiddenLogin: isHidden)], in: [inPublic],
                gaps: [AccessGap(.accounts, cause)], product: .azureSQLDatabase
            )
        }
        let hidden = azure(withoutLogin, isHidden: true), there = try entry(user, server, hidden)
        #expect(there.outcome == .notCompared(cause))
        #expect(there.facts == [AccessComparison.Difference(source: nil, target: .kind(withoutLogin), change: .notCompared(cause))])
        #expect(try entry(user, hidden, server).facts == there.facts.map(mirrored))
        #expect(try entry(user, hidden, hidden).outcome == .equal)
        // The server says of this one that it has no login.
        #expect(try entry(user, server, azure(withoutLogin)).outcome == .different)
        // One that signs in to the database itself is another kind of account.
        let contained = try entry(user, server, azure(.password)), back = try entry(user, azure(.password), server)
        #expect(contained.facts == [AccessComparison.Difference(source: nil, target: .kind(.password), change: .different)])
        #expect(back.facts == contained.facts.map(mirrored))
        // With all logins in sight, a user without one is another kind too.
        let without = sqlServer([AccountInfo(app), AccountInfo(user, kind: .databaseUser(orphaned: false), canSignIn: false)], in: [inPublic])
        #expect(try entry(user, server, without).outcome == .different)
        #expect(try entry(user, without, server).outcome == .different)
    }

    /// What a login that was not seen would say is not known. What the server
    /// says of the user itself is.
    @Test func aHiddenLoginIsNotCompared() throws {
        let user = AccountName("web", database: "shop"), cause = AccessGap.Cause.reason(.missingRight("VIEW ANY DEFINITION"))
        func reading(_ kind: AccountInfo.Kind, isHidden: Bool = false, gaps: [AccessGap] = []) -> Reading {
            sqlServer([AccountInfo(user, kind: kind, canSignIn: isHidden, hasHiddenLogin: isHidden)], gaps: gaps)
        }
        typealias Difference = AccessComparison.Difference
        let kind = AccountInfo.Kind.databaseUser(orphaned: false), lost = AccountInfo.Kind.databaseUser(orphaned: true)
        let hidden = reading(kind, isHidden: true, gaps: [AccessGap(.accounts, cause)])
        let signsIn = Difference<AccessComparison.Fact>(source: .canSignIn(false), target: .canSignIn(true), change: .notCompared(cause))

        let gone = try entry(user, reading(lost), hidden)
        #expect(gone.outcome == .notCompared(cause))
        #expect(gone.facts == [Difference(source: .kind(lost), target: .kind(kind), change: .notCompared(cause)), signsIn])
        #expect(try entry(user, hidden, reading(lost)).facts == gone.facts.map(mirrored))

        let made = try entry(user, reading(kind), hidden)
        #expect(made.outcome == .different)
        #expect(made.facts == [Difference(source: .kind(kind), target: .kind(kind), change: .different), signsIn])
        #expect(try entry(user, hidden, reading(kind)).facts == made.facts.map(mirrored))
        #expect(try entry(user, hidden, hidden).facts.isEmpty)
    }

    /// The other side has it as the user of a login that it saw.
    @Test(arguments: [(.windowsUser, true), (.entraUser, false), (.entraGroup, false)] as [(AccountInfo.Kind, Bool)])
    func aUserOfADirectoryCanHaveALoginThatWasNotSeen(kind: AccountInfo.Kind, isHidden: Bool) throws {
        let user = AccountName("web", database: "shop"), cause = AccessGap.Cause.reason(.missingRight("VIEW ANY DEFINITION"))
        let inPublic = RoleMembership(user, in: AccountName("public", database: "shop", isEveryone: true))
        let seen = sqlServer([AccountInfo(app)], in: [RoleMembership(app, in: user), inPublic])
        func reading(gaps: [AccessGap] = []) -> Reading {
            sqlServer([AccountInfo(user, kind: kind, hasHiddenLogin: isHidden && !gaps.isEmpty)], in: [inPublic], gaps: gaps)
        }
        #expect(try entry(user, seen, reading(gaps: [AccessGap(.accounts, cause)])).outcome == .notCompared(cause))
        #expect(try entry(user, seen, reading()).outcome == .different)
    }

    @Test func aLoginAndItsUserAreMissingTogether() throws {
        func reading(_ database: String, hasUser: Bool) -> Reading {
            let user = AccountName("web", database: database), dbo = AccountName("dbo", database: database), sa = AccountName("sa")
            let own = [RoleMembership(app, in: user), RoleMembership(user, in: AccountName("db_owner", database: database))]
            return sqlServer(
                hasUser ? [AccountInfo(sa), AccountInfo(app)] : [AccountInfo(sa)], in: [RoleMembership(sa, in: dbo)] + (hasUser ? own : []),
                database: database
            )
        }
        let with = reading("shop", hasUser: true), without = reading("crm", hasUser: false)
        let there = try AccessComparison(with, without).entries, back = try AccessComparison(without, with).entries
        #expect(there.map(\.outcome) == [.onlyInSource, .equal, .onlyInSource])
        #expect(back.map(\.outcome) == [.onlyInTarget, .equal, .onlyInTarget])
        #expect(there.map(\.sourceLogin) == [nil, nil, app])
        #expect(there.allSatisfy { $0.targetLogin == nil })
        #expect(back.map(\.targetLogin) == there.map(\.sourceLogin))
    }

    @Test func aUserThatAnotherLoginOpensIsDifferent() throws {
        let user = AccountName("web", database: "shop"), gap = AccessGap(.tables, .beyond(rows: 50_000))
        func reading(_ login: String, gaps: [AccessGap] = []) -> Reading {
            sqlServer([AccountInfo(AccountName(login))], [tables(3, to: user)], in: [RoleMembership(AccountName(login), in: user)], gaps: gaps)
        }
        let one = reading("DEV\\svc"), other = reading("PROD\\svc")
        let found = try entry(user, one, other)
        #expect(found.outcome == .different && found.grants.isEmpty && found.sourceLogin != found.targetLogin)
        // It is certain, also where a part was not read.
        #expect(try entry(user, one, reading("PROD\\svc", gaps: [gap])).outcome == .different)
        // The server does not tell the letter case of a login apart.
        #expect(try entry(user, one, reading("dev\\SVC")).outcome == .equal)
    }

    // MARK: Facts, roles and what comes later

    @Test func whatOneSideNeverAskedIsNotCompared() throws {
        func reading(_ facts: SignInFacts) -> Reading { postgres([AccountInfo(app)], signIn: [facts]) }
        let asked = reading(SignInFacts(app, hasEmptyPassword: false, expiry: .never))
        let found = try entry(app, asked, reading(SignInFacts(app, expiry: .never)))
        #expect(found.facts == [
            AccessComparison.Difference(source: .hasEmptyPassword(false), target: nil, change: .notCompared(.reason(.notGiven))),
        ])
        #expect(found.outcome == .notCompared(.reason(.notGiven)))
        #expect(try entry(app, asked, reading(SignInFacts(app, hasEmptyPassword: true, expiry: .never))).outcome == .different)
    }

    @Test func whatNeitherSideKnowsIsCounted() throws {
        let names = ["a", "b", "c"].map { AccountName($0) }
        func unanswered(_ one: [SignInFacts], _ other: [SignInFacts], _ product: AccessScope.Product = .sqlServer) throws -> [AccessComparison.Question: Int] {
            func reading(_ facts: [SignInFacts]) -> Reading {
                // A role, and a login of Windows, have no password to ask about.
                let others = [role(readers), AccountInfo(AccountName("ACME\\ann"), kind: .windowsUser)]
                return Reading(
                    listing: AccountListing(
                        scope: AccessScope(reader: app, database: "shop", product: product), accounts: names.map { AccountInfo($0) } + others
                    ),
                    memberships: [], held: HeldAccess(signIn: facts), openDatabase: "shop"
                )
            }
            let there = try AccessComparison(reading(one), reading(other)), back = try AccessComparison(reading(other), reading(one))
            #expect(there.unanswered == back.unanswered)
            return there.unanswered
        }
        let byDefault = names.map { SignInFacts($0, expiry: .byServerDefault(days: nil), followsPolicy: true) }
        #expect(try unanswered(byDefault, byDefault) == [.isEmpty: 3, .defaultLifetime: 3])
        // One answer is enough: the other side is not compared then.
        let one = [SignInFacts(names[0], hasEmptyPassword: false, expiry: .never, followsPolicy: true)]
        #expect(try unanswered(one, []) == [.isEmpty: 2, .expiry: 2, .followsPolicy: 2])
        #expect(try unanswered([], [], .postgres(version: 170_000)) == [.isEmpty: 3, .expiry: 3])
    }

    @Test func aDefaultOfUnknownLengthIsNotCompared() throws {
        func reading(_ days: Int?) -> Reading { postgres([AccountInfo(app)], signIn: [SignInFacts(app, expiry: .byServerDefault(days: days))]) }
        #expect(try entry(app, reading(90), reading(nil)).outcome == .notCompared(.reason(.notGiven)))
        #expect(try entry(app, reading(90), reading(180)).outcome == .different)
        #expect(try entry(app, reading(nil), reading(nil)).outcome == .equal)
    }

    /// Before PostgreSQL 16 a membership does not say whether it allows
    /// `SET ROLE`.
    @Test func aMembershipThatSaysLessIsNoDifference() throws {
        func reading(_ allows: Bool?, isActive: Bool = true) -> Reading {
            postgres([AccountInfo(app), role(readers)], in: [RoleMembership(app, in: readers, isActive: isActive, allowsSetRole: allows)])
        }
        #expect(try entry(app, reading(nil), reading(true)).outcome == .equal)
        #expect(try entry(app, reading(false), reading(true)).roles.map(\.change) == [.different])
        #expect(try entry(app, reading(true, isActive: false), reading(true)).roles.map(\.change) == [.different])
    }

    @Test func theRightToGrantARoleIsCompared() throws {
        let accounts = [AccountInfo(app), role(readers)]
        let member = RoleMembership(app, in: readers)
        let admin = RoleMembership(app, in: readers, isActive: false, isGrantable: true)
        let plain = postgres(accounts, in: [member])
        #expect(try entry(app, postgres(accounts, in: [member], admin: [admin]), plain).roles.map(\.change) == [.different])
        #expect(try entry(app, postgres(accounts, admin: [admin]), postgres(accounts)).roles.map(\.change) == [.onlyInSource])
        let unread = postgres(accounts, in: [member], gaps: [AccessGap(.accounts, Self.failed)])
        #expect(try entry(app, postgres(accounts, in: [member], admin: [admin]), unread).roles.map(\.change) == [.notCompared(Self.failed)])
    }

    @Test func whatComesWithLaterTablesIsCompared() throws {
        func reading(_ privileges: [String], isChangeable: Bool) -> Reading {
            postgres([AccountInfo(app)], later: [
                LaterGrant(maker: AccountName("owner"), schema: "sales", holder: app, privileges: privileges, isChangeable: isChangeable),
            ])
        }
        #expect(try entry(app, reading(["SELECT"], isChangeable: true), reading(["SELECT"], isChangeable: false)).outcome == .equal)
        let more = reading(["SELECT", "INSERT"], isChangeable: true), fewer = reading(["SELECT"], isChangeable: true)
        let found = try entry(app, more, fewer).later
        #expect(try entry(app, fewer, more).later == found.map(mirrored))
        #expect(found.map(\.change) == [.onlyInSource])
        #expect(found.first?.source?.privileges == ["INSERT"])
    }

    // MARK: Another way to the same

    @Test func theSamePrivilegesThroughAnotherRoleAreToldApart() throws {
        let staff = AccountName("staff")
        let accounts = [AccountInfo(app), role(readers), role(staff)]
        func grants(_ ofStaff: String) -> [HeldGrant] {
            [HeldGrant(AccessGrant(readers, ["SELECT"], on: table("orders"))), HeldGrant(AccessGrant(staff, [ofStaff], on: table("orders")))]
        }
        func compared(_ ofStaff: String) throws -> Entry {
            let one = postgres(accounts, grants(ofStaff), in: [RoleMembership(app, in: readers)])
            let other = postgres(accounts, grants(ofStaff), in: [RoleMembership(app, in: staff)])
            let there = try entry(app, one, other), back = try entry(app, other, one)
            #expect(there.reachesTheSame == back.reachesTheSame)
            return there
        }
        func counted(_ ofStaff: String) throws -> Entry {
            let grants = [tables(1, to: readers), tables(1, first: ofStaff, to: staff)]
            return try entry(
                app, postgres(accounts, grants, in: [RoleMembership(app, in: readers)]),
                postgres(accounts, grants, in: [RoleMembership(app, in: staff)])
            )
        }
        #expect(try counted("orders").reachesTheSame)
        #expect(try !counted("salaries").reachesTheSame)
        let same = try compared("SELECT"), other = try compared("UPDATE")
        #expect(same.outcome == .different && same.roles.map(\.change) == [.onlyInSource, .onlyInTarget])
        #expect(same.reachesTheSame)
        #expect(other.outcome == .different && !other.reachesTheSame)
    }

    @Test func aRoleOfTheServerEqualsOnlyItself() throws {
        let monitor = AccountName("pg_monitor")
        let accounts = [
            AccountInfo(app), role(readers), AccountInfo(monitor, kind: .role, canSignIn: false, isSystem: true),
        ]
        let found = try entry(
            app, postgres(accounts, in: [RoleMembership(app, in: readers)]), postgres(accounts, in: [RoleMembership(app, in: monitor)])
        )
        #expect(!found.reachesTheSame)
    }

    // MARK: The server

    /// `AccessScope` has no open database on MySQL.
    @Test func aReviewIsComparedWithItsOpenDatabase() throws {
        func reading(_ open: String) -> Reading {
            let grant = AccessGrant(app, ["SELECT"], on: AccessObject(.database, database: open))
            let review = AccessReview(
                listing: AccountListing(
                    scope: AccessScope(reader: AccountName("root"), product: .mysql(matchesWildcards: true)), accounts: [AccountInfo(app)]
                ),
                memberships: [], held: HeldAccess(grants: [HeldGrant(grant)]), rules: AccessRules(owningCovers: []), readAt: .distantPast
            )
            return Reading(review, openDatabase: open)
        }
        #expect(try AccessComparison(reading("shop"), reading("crm")).entries.map(\.outcome) == [.equal])
    }

    @Test func trustedDatabasesAreCompared() throws {
        let crm = TrustedDatabase("crm", isOwnerAdministrator: true)
        let comparison = try AccessComparison(
            sqlServer([AccountInfo(app)], trusted: [TrustedDatabase("shop", isOwnerAdministrator: true), crm]),
            sqlServer([AccountInfo(app)], trusted: [TrustedDatabase("shop_staging", isOwnerAdministrator: true)], database: "shop_staging")
        )
        #expect(comparison.trustedDatabases == [AccessComparison.Difference(source: crm, target: nil, change: .onlyInSource)])
        #expect(comparison.entries.map(\.outcome) == [.equal])
        #expect(!comparison.isClean)
        let unread = sqlServer([], gaps: [AccessGap(.trustedDatabases, Self.failed)])
        #expect(try AccessComparison(sqlServer([], trusted: [crm]), unread).trustedDatabases.map(\.change) == [.notCompared(Self.failed)])
    }

    @Test func theOwnerOfATrustedDatabaseIsCompared() throws {
        let missing = AccessGap(.trustedDatabases, .reason(.missingRight("VIEW ANY DEFINITION")))
        func reading(_ isAdministrator: Bool?, gaps: [AccessGap] = []) -> Reading {
            sqlServer([AccountInfo(app)], trusted: [TrustedDatabase("crm", isOwnerAdministrator: isAdministrator)], gaps: gaps)
        }
        func changes(_ one: Reading, _ other: Reading) throws -> [AccessComparison.Change] {
            let there = try AccessComparison(one, other), back = try AccessComparison(other, one)
            #expect(back.trustedDatabases == there.trustedDatabases.map(mirrored))
            #expect(there.isClean == back.isClean && there.isClean == there.trustedDatabases.isEmpty)
            return there.trustedDatabases.map(\.change)
        }
        #expect(try changes(reading(true), reading(false)) == [.different])
        #expect(try changes(reading(true), reading(true)).isEmpty)
        #expect(try changes(reading(nil, gaps: [missing]), reading(true)) == [.notCompared(missing.cause)])
        #expect(try changes(reading(nil), reading(false)) == [.notCompared(.reason(.notGiven))])
        #expect(try changes(reading(false), sqlServer([AccountInfo(app)])) == [.onlyInSource])
        // `msdb` is trusted on each SQL Server, and Azure has no such property.
        let none = AccessGap(.trustedDatabases, .reason(.engineHasNone))
        #expect(try changes(reading(true), sqlServer([AccountInfo(app)], gaps: [none], product: .azureSQLDatabase)).isEmpty)
    }

    @Test func theSettingForProgramsIsCompared() throws {
        func changes(_ one: Bool?, _ other: Bool?, _ gap: AccessGap.Cause? = nil) throws -> [AccessComparison.Change] {
            func reading(_ canStart: Bool?, _ cause: AccessGap.Cause?) -> Reading {
                let whole = sqlServer([AccountInfo(app)], gaps: cause.map { [AccessGap(.programs, $0)] } ?? [])
                var held = whole.held
                held.canStartPrograms = canStart
                return Reading(listing: whole.listing, memberships: [], held: held, openDatabase: "shop")
            }
            let there = try AccessComparison(reading(one, nil), reading(other, gap)), back = try AccessComparison(reading(other, gap), reading(one, nil))
            #expect(back.serverFacts == there.serverFacts.map(mirrored))
            #expect(there.serverFacts.isEmpty || !there.isClean && !back.isClean)
            return there.serverFacts.map(\.change)
        }
        #expect(try changes(true, false) == [.different])
        #expect(try changes(false, false).isEmpty)
        #expect(try changes(false, nil, Self.failed) == [.notCompared(Self.failed)])
        #expect(try changes(true, nil) == [.notCompared(.reason(.notGiven))])
        #expect(try changes(true, nil, .reason(.engineHasNone)) == [.onlyInSource])
        #expect(try changes(false, nil, .reason(.engineHasNone)).isEmpty)
    }

    /// Each of them changes what the same grants give.
    @Test func settingsOfMySQLThatReachAllAccountsAreCompared() throws {
        let everybody = AccountName("reporting", host: "%", isEveryone: true)
        func reading(isActive: Bool, matches: Bool) -> Reading {
            Reading(
                listing: AccountListing(
                    scope: AccessScope(
                        reader: AccountName("root"), everyone: [everybody], everyoneIsActive: isActive, product: .mysql(matchesWildcards: matches)
                    ),
                    accounts: [role(everybody)]
                ),
                memberships: [], held: HeldAccess(), openDatabase: "shop"
            )
        }
        let plain = reading(isActive: true, matches: true)
        #expect(try AccessComparison(plain, plain).isClean)
        let waiting = try AccessComparison(plain, reading(isActive: false, matches: true))
        #expect(waiting.serverFacts == [
            AccessComparison.Difference(source: .everyoneIsActive(true), target: .everyoneIsActive(false), change: .different),
        ])
        #expect(!waiting.isClean && waiting.entries.map(\.outcome) == [.equal])
        let literal = try AccessComparison(reading(isActive: true, matches: false), plain)
        #expect(literal.serverFacts == [
            AccessComparison.Difference(source: .matchesWildcards(false), target: .matchesWildcards(true), change: .different),
        ])
        #expect(!literal.isClean)
    }

    @Test func anotherReleaseIsNamed() throws {
        func postgres(_ version: Int) -> Reading {
            let scope = AccessScope(reader: app, database: "shop", product: .postgres(version: version))
            return Reading(listing: AccountListing(scope: scope, accounts: [AccountInfo(app)]), memberships: [], held: HeldAccess(), openDatabase: "shop")
        }
        func mariaDB(_ version: String?) -> Reading {
            let scope = AccessScope(reader: app, product: .mariadb)
            return Reading(
                listing: AccountListing(scope: scope, accounts: [AccountInfo(app)]), memberships: [], held: HeldAccess(version: version),
                openDatabase: "shop"
            )
        }
        let other = try AccessComparison(postgres(150_004), postgres(170_000)), back = try AccessComparison(postgres(170_000), postgres(150_004))
        #expect(other.releases == AccessComparison.Difference(source: "15", target: "17", change: .different))
        #expect(back.releases == other.releases.map(mirrored))
        #expect(other.isClean)
        #expect(try AccessComparison(postgres(160_001), postgres(160_004)).releases == nil)
        #expect(try AccessComparison(postgres(90_624), postgres(100_001)).releases?.source == "9.6")
        #expect(try AccessComparison(mariaDB("10.6.18-MariaDB"), mariaDB("11.8.3-MariaDB-log")).releases?.target == "11.8")
        #expect(try AccessComparison(mariaDB("11.8.3-MariaDB"), mariaDB(nil)).releases?.change == .notCompared(.reason(.notGiven)))
        #expect(try AccessComparison(mariaDB("5.5.5-10.11.6-MariaDB"), mariaDB("11.8.3-MariaDB")).releases?.source == "10.11")
        #expect(try AccessComparison(postgres(0), postgres(170_000)).releases?.change == .notCompared(.reason(.notGiven)))
    }

    /// No difference is not the same as one release: both can be unknown.
    @Test func oneReleaseTakesTwoThatAreKnown() throws {
        func reading(_ product: AccessScope.Product, _ version: String? = nil) -> Reading {
            Reading(
                listing: AccountListing(scope: AccessScope(reader: app, product: product), accounts: [AccountInfo(app)]), memberships: [],
                held: HeldAccess(version: version, gaps: [AccessGap(.signIn, .reason(.tookTooLong))]), openDatabase: "shop"
            )
        }
        let old = reading(.sqlServer, "15.0.4430.1"), new = reading(.sqlServer, "16.0.4135.4"), unknown = reading(.sqlServer)
        let mysql = AccessScope.Product.mysql(matchesWildcards: true)
        let pairs: [(Reading, Reading, Bool?)] = [
            (new, reading(.sqlServer, "16.0.1000.6"), true), (old, new, false), (new, unknown, nil), (unknown, unknown, nil),
            (new, reading(.azureSQLDatabase), nil), (reading(.azureSQLDatabase), reading(.azureSQLDatabase), nil),
            (reading(.mariadb, "5.5.5-10.11.6-MariaDB"), reading(.mariadb, "10.11.9-MariaDB-log"), true),
            (reading(mysql, "8.0.11-TiDB-v7.5.1"), reading(mysql, "8.0.11-TiDB-v7.5.1"), nil),
            (reading(mysql, "8.0.46"), reading(mysql, "8.4.11"), false),
            (reading(.postgres(version: 160_001)), reading(.postgres(version: 160_004)), true),
            (reading(.postgres(version: 0)), reading(.postgres(version: 0)), nil),
        ]
        for (one, other, isSame) in pairs {
            let there = try AccessComparison(one, other), back = try AccessComparison(other, one)
            #expect(there.haveSameRelease == isSame && back.haveSameRelease == isSame, "\(one.held.version ?? "-") \(other.held.version ?? "-")")
        }
        #expect(try AccessComparison(old, new).releases == AccessComparison.Difference(source: "15", target: "16", change: .different))
        // What keeps the version of MySQL away has nothing to do with it here.
        #expect(try AccessComparison(new, unknown).releases?.change == .notCompared(.reason(.notGiven)))
        #expect(try AccessComparison(unknown, unknown).releases == nil)
    }

    @Test func serversOfTwoKindsAreRefused() {
        #expect(throws: AccessComparison.Failure.differentProducts(.mysql(matchesWildcards: true), .mariadb)) {
            try AccessComparison(mysql([]), mysql([], product: .mariadb))
        }
    }

    /// Looking through all grants for each account would take 500 million
    /// steps, and through all memberships 100 million. The accounts have one
    /// user name, which is the worst case for a lookup by name.
    @Test(.timeLimit(.minutes(1)))
    func aServerWithManyAccountsIsComparedInOnePass() throws {
        let names = (0..<10_000).map { AccountName("app", host: "10.0.\($0 / 250).\($0 % 250)") }
        let grants = (0..<50_000).map { index in
            HeldGrant(AccessGrant(names[index % names.count], ["SELECT"], on: AccessObject(.database, database: "tenant\(index)")))
        }
        let reporting = AccountName("reporting", host: "%")
        let accounts = names.map { AccountInfo($0) } + [role(reporting)], memberships = names.map { RoleMembership($0, in: reporting) }
        let comparison = try AccessComparison(mysql(accounts, grants, in: memberships), mysql(accounts, grants.dropLast(), in: memberships))
        #expect(comparison.entries.count == 10_001)
        #expect(comparison.entries.filter { $0.outcome == .different }.map(\.id) == [names[9_999]])
    }
}
