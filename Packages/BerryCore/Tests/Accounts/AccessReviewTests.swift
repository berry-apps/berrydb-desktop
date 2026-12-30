import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Synchronization
import Testing

@testable import BerryCore

/// What comes of the findings and the gaps, whatever the rules of an engine
/// are.
@Suite("Review of all accounts")
struct AccessReviewTests {
    private typealias Kind = AccessRisk.Kind

    /// Finds what the test says, or looks for nothing.
    private struct Rules: RiskRules {
        var kinds = Set(AccessRisk.Kind.allCases)
        var found: [RiskFinding] = []
        func findings(_ facts: RiskFacts) -> [RiskFinding] { found }
    }

    private static let products: [AccessScope.Product] = [
        .postgres(version: 170_000), .mysql(matchesWildcards: true), .mariadb, .sqlServer, .azureSQLDatabase,
    ]
    private static let app = AccountName("app"), staff = AccountName("staff"), boss = AccountName("boss")
    private static let everyone = AccountName("public", isEveryone: true)

    private static func scope(_ product: AccessScope.Product, missing: String? = nil) -> AccessScope {
        AccessScope(reader: app, database: "shop", missingPrivilege: missing, everyone: [everyone], product: product)
    }

    private static func role(_ name: AccountName, isAdministrator: Bool = false) -> AccountInfo {
        AccountInfo(name, kind: .role, isAdministrator: isAdministrator, canSignIn: false)
    }

    private static func review(
        _ accounts: [AccountInfo], in memberships: [RoleMembership] = [], held: HeldAccess = HeldAccess(), found: [RiskFinding] = [],
        on product: AccessScope.Product = .sqlServer, missing: String? = nil
    ) -> AccessReview {
        let scope = Self.scope(product, missing: missing)
        let rules = switch product {
        case .postgres: AccessRules(owningCovers: [.table], administratorIsInherited: false)
        case .mysql, .mariadb: AccessRules(owningCovers: [], denials: .ownServerGrant)
        case .sqlServer, .azureSQLDatabase: AccessRules(owningCovers: [.database, .schema, .table])
        }
        return AccessReview(
            listing: AccountListing(scope: scope, accounts: accounts), memberships: memberships, held: held.limited(by: scope), rules: rules,
            riskRules: Rules(found: found), readAt: Date(timeIntervalSince1970: 0)
        )
    }

    /// Signs in with a password that ends, so that no rule finds anything.
    private static func answered(_ names: AccountName...) -> [SignInFacts] {
        names.map { SignInFacts($0, hasEmptyPassword: false, expiry: .after(days: 90)) }
    }

    // MARK: Outcomes

    @Test func everythingReadIsNothingFound() {
        let review = Self.review([AccountInfo(Self.app)], held: HeldAccess(signIn: Self.answered(Self.app)))
        #expect(review.risks.isEmpty)
        #expect(review.outcomes == Dictionary(uniqueKeysWithValues: Kind.allCases.map { ($0, AccessReview.Outcome.nothingFound) }))
    }

    /// The server answers a login with few rights with fewer rows and no
    /// error. No rule may say of that answer that there is nothing.
    @Test(arguments: products)
    func aLoginThatSeesLittleIsNeverToldThatThereIsNothing(product: AccessScope.Product) {
        let held = HeldAccess(signIn: Self.answered(Self.app))
        let review = Self.review([AccountInfo(Self.app)], held: held, on: product, missing: "VIEW ANY DEFINITION")
        #expect(review.outcomes.count == Kind.allCases.count)
        for (kind, outcome) in review.outcomes where outcome != .engineHasNone {
            // Without the logins every user looks as if it had lost its own.
            // PostgreSQL hides no role, but what a role leads to.
            let isPostgres = product == .postgres(version: 170_000)
            let isUnknown = kind == .orphaned || isPostgres && kind.isAboutPrivileges
            #expect(outcome == (isUnknown
                ? .notChecked(.reason(.missingRight("VIEW ANY DEFINITION")))
                : isPostgres ? .nothingFound : .nothingFoundAmong(1, missing: "VIEW ANY DEFINITION", database: nil)), "\(kind)")
        }
    }

    /// The logins are all there. The users of the database are not.
    @Test func usersThatAreHiddenLeaveTheOthersChecked() {
        let review = Self.review([AccountInfo(Self.app)], missing: "VIEW DEFINITION")
        #expect(review.outcomes[.orphaned] == .nothingFoundAmong(1, missing: "VIEW DEFINITION", database: nil))
    }

    /// The same with the reading of each engine that has one.
    @Test(arguments: products)
    func noAnswerFromTheServerIsNotNothing(product: AccessScope.Product) async throws {
        let dialect: any AccessReviewing = switch product {
        case .postgres: PostgresDialect()
        case .mysql, .mariadb: MySQLDialect()
        case .sqlServer, .azureSQLDatabase: SQLServerDialect()
        }
        let scope = Self.scope(product, missing: "VIEW ANY DEFINITION")
        let held = try await dialect.heldAccess(ScriptedCatalog(), scope: scope)
        let review = AccessReview(
            listing: AccountListing(scope: scope, accounts: [AccountInfo(Self.app)]), memberships: [], held: held, rules: dialect.accessRules,
            riskRules: Rules(), readAt: Date()
        )
        #expect(review.outcomes.filter { $0.value == .nothingFound }.isEmpty)
    }

    @Test(arguments: products)
    func aGapTouchesTheRulesThatWeighWhatIsMissing(product: AccessScope.Product) {
        let isMySQL = product == .mariadb || product == .mysql(matchesWildcards: true)
        let isSQLServer = product == .sqlServer || product == .azureSQLDatabase
        let privileges: Set<Kind> = [
            .administrator, .canBecomeAdministrator, .changesAccounts, .reachesFiles, .runsPrograms, .openToEveryone, .passesRowSecurity,
        ]
        let absent: Set<Kind> = isMySQL ? [.orphaned, .passesRowSecurity] : isSQLServer ? [] : [.orphaned]
        let notRead = AccessReview.Outcome.notChecked(.reason(.tookTooLong)), inShop = AccessReview.Outcome.nothingFoundIn(database: "shop")
        let inDatabases: Set<Kind> = isMySQL ? [] : isSQLServer
            ? [.administrator, .canBecomeAdministrator, .runsPrograms, .openToEveryone, .passesRowSecurity, .orphaned]
            : [.canBecomeAdministrator, .reachesFiles, .openToEveryone]
        let among = AccessReview.Outcome.nothingFoundAmong(1, missing: nil, database: nil)
        let lost: Set<Kind> = product == .azureSQLDatabase ? [.orphaned] : isMySQL || isSQLServer ? [] : privileges
        let touched: [(AccessGap.Subject, Set<Kind>, AccessReview.Outcome)] = [
            (.accounts, lost, notRead), (.signIn, [.emptyPassword, .neverExpires], notRead), (.grants, privileges, notRead),
            (.tables, isMySQL ? [.openToEveryone, .canBecomeAdministrator, .runsPrograms]
                : isSQLServer ? [.openToEveryone] : [.openToEveryone, .canBecomeAdministrator], notRead),
            (.programs, [.runsPrograms], notRead), (.files, [.reachesFiles, .canBecomeAdministrator], notRead),
            (.parameters, [.runsPrograms, .canBecomeAdministrator], notRead),
            (.trustedDatabases, [.canBecomeAdministrator], notRead), (.laterGrants, [.openToEveryone], notRead),
            (.signInRules, [], notRead), (.otherKinds, [], notRead),
            (.database("crm"), inDatabases, inShop), (.otherDatabases, inDatabases, inShop),
        ]
        for (subject, kinds, outcome) in touched {
            let held = HeldAccess(signIn: Self.answered(Self.app), gaps: [AccessGap(subject, .reason(.tookTooLong))])
            let review = Self.review([AccountInfo(Self.app)], held: held, on: product), outcomes = review.outcomes
            let limited = subject == .accounts && (isMySQL || isSQLServer) ? Set(Kind.allCases) : kinds
            #expect(review.kinds(limitedBy: held.gaps[0]) == limited.subtracting(absent).sorted(), "\(subject)")
            for kind in Kind.allCases {
                let expected: AccessReview.Outcome = absent.contains(kind) ? .engineHasNone
                    : kinds.contains(kind) ? outcome : subject == .accounts && (isMySQL || isSQLServer) ? among : .nothingFound
                #expect(outcomes[kind] == expected, "\(subject) \(kind)")
            }
        }
    }

    /// One subject can come with several causes, and one kind can have
    /// several gaps. The one that leaves most open counts.
    @Test func theWidestGapCounts() {
        let gaps = [
            AccessGap(.accounts, .keptIn(database: "master")), AccessGap(.accounts, .reason(.missingRight("VIEW DEFINITION"))),
            AccessGap(.database("crm"), .notChosen), AccessGap(.programs, .beyond(rows: 50_000)),
        ]
        let review = Self.review([AccountInfo(Self.app), Self.role(Self.staff)], held: HeldAccess(gaps: gaps))
        #expect(review.outcomes[.administrator] == .nothingFoundAmong(1, missing: "VIEW DEFINITION", database: "shop"))
        #expect(review.outcomes[.changesAccounts] == .nothingFoundAmong(1, missing: "VIEW DEFINITION", database: nil))
        #expect(review.outcomes[.runsPrograms] == .notChecked(.beyond(rows: 50_000)))
    }

    @Test func whatTheEngineDoesNotHaveHidesNothing() {
        let gaps = [AccessGap.Subject.programs, .trustedDatabases].map { AccessGap($0, .reason(.engineHasNone)) }
        let azure = Self.review([AccountInfo(Self.app)], held: HeldAccess(gaps: gaps), on: .azureSQLDatabase)
        #expect(azure.outcomes[.runsPrograms] == .engineHasNone)
        #expect(azure.outcomes[.canBecomeAdministrator] == .nothingFound)
        // On Linux there is no `xp_cmdshell`, but there are other ways.
        #expect(Self.review([AccountInfo(Self.app)], held: HeldAccess(gaps: gaps)).outcomes[.runsPrograms] == .nothingFound)
    }

    @Test func aFindingCountsDespiteAGap() {
        let held = HeldAccess(gaps: [AccessGap(.grants, .notRead)])
        let review = Self.review([AccountInfo(Self.app)], held: held, found: [RiskFinding(kind: .reachesFiles, holder: Self.app)])
        #expect(review.outcomes[.reachesFiles] == .found(1))
        #expect(review.outcomes[.changesAccounts] == .notChecked(.notRead))
    }

    @Test func aGapLimitsAlsoWhatWasFound() {
        let files = AccessGap(.files, .reason(.tookTooLong)), found = [RiskFinding(kind: .reachesFiles, holder: Self.app)]
        let review = Self.review([AccountInfo(Self.app)], held: HeldAccess(gaps: [files]), found: found, on: .postgres(version: 170_000))
        #expect(review.outcomes[.reachesFiles] == .found(1))
        #expect(review.kinds(limitedBy: files) == [.canBecomeAdministrator, .reachesFiles])
        // Where the engine has no such thing, nothing is missing.
        #expect(review.kinds(limitedBy: AccessGap(.files, .reason(.engineHasNone))).isEmpty)
    }

    @Test(arguments: products)
    func whatNoRuleLooksForIsNotChecked(product: AccessScope.Product) {
        let review = AccessReview(
            listing: AccountListing(scope: Self.scope(product), accounts: [AccountInfo(Self.app)]), memberships: [], held: HeldAccess(),
            rules: AccessRules(owningCovers: []), riskRules: nil, readAt: Date()
        )
        for kind in Kind.allCases where kind != .orphaned && review.outcomes[kind] != .engineHasNone {
            #expect(review.outcomes[kind] == .notChecked(.notRead), "\(kind)")
        }
        // The gap is not what keeps them from it.
        #expect(review.kinds(limitedBy: AccessGap(.grants, .reason(.tookTooLong))).isEmpty)
    }

    // MARK: Signing in

    @Test func passwordsThatWereNotAskedAboutAreNotFine() {
        let accounts = [
            AccountInfo(Self.app), AccountInfo(Self.boss), AccountInfo(AccountName("off"), canSignIn: false),
            AccountInfo(AccountName("SHOP\\ann"), kind: .windowsUser),
        ]
        func outcome(_ facts: [SignInFacts]) -> AccessReview.Outcome? {
            Self.review(accounts, held: HeldAccess(signIn: facts)).outcomes[.emptyPassword]
        }
        #expect(outcome([]) == .notChecked(.notRead))
        #expect(outcome([SignInFacts(Self.app, expiry: .never), SignInFacts(Self.boss)]) == .notChecked(.notRead))
        #expect(outcome(Self.answered(Self.app)) == .nothingFoundAmong(1, missing: nil, database: nil))
        #expect(outcome(Self.answered(Self.app, Self.boss)) == .nothingFound)
    }

    /// Also of an administrator, whom no other rule lists again.
    @Test func anAccountThatIsOpenIsFound() {
        let off = AccountName("off"), old = AccountName("old")
        let facts = [
            SignInFacts(Self.boss, hasEmptyPassword: true, expiry: .never), SignInFacts(Self.app, expiry: .byServerDefault(days: 0)),
            SignInFacts(old, hasEmptyPassword: false, expiry: .byServerDefault(days: nil)), SignInFacts(off, hasEmptyPassword: true, expiry: .never),
        ]
        let review = Self.review(
            [AccountInfo(Self.boss, isAdministrator: true), AccountInfo(Self.app), AccountInfo(old), AccountInfo(off, canSignIn: false)],
            held: HeldAccess(signIn: facts)
        )
        #expect(review.risks.map(\.kind) == [.administrator, .emptyPassword, .neverExpires, .neverExpires])
        #expect(review.risks.map(\.account) == [Self.boss, Self.boss, Self.app, Self.boss])
    }

    @Test func aUserWithoutItsLoginIsFound() {
        let lost = AccountName("lost", database: "shop")
        let accounts = [
            AccountInfo(lost, kind: .databaseUser(orphaned: true)),
            AccountInfo(AccountName("made", database: "shop"), kind: .databaseUser(orphaned: false)),
        ]
        let review = Self.review(accounts)
        #expect(review.risks.map(\.account) == [lost] && review.outcomes[.orphaned] == .found(1))
        // Without the logins nobody can tell.
        let gaps = [AccessGap(.accounts, .keptIn(database: "master"))]
        #expect(Self.review([], held: HeldAccess(gaps: gaps), on: .azureSQLDatabase).outcomes[.orphaned] == .notChecked(.keptIn(database: "master")))
    }

    /// It is an administrator of the database all the same, by the rules and the
    /// reading of the engine.
    @Test(arguments: [
        (.sqlServer, "VIEW ANY DEFINITION", .reason(.missingRight("VIEW ANY DEFINITION"))),
        (.azureSQLDatabase, nil, .keptIn(database: "master")),
    ] as [(AccessScope.Product, String?, AccessGap.Cause)])
    func aUserWhoseLoginWasNotSeenKeepsItsRisks(product: AccessScope.Product, missing: String?, cause: AccessGap.Cause) async throws {
        let users = ActivityRows(columns: ["name", "type", "fixed", "authentication"], rows: [
            [.text("web"), .text("S"), .int(0), .int(1)], [.text("db_owner"), .text("R"), .int(1), .int(0)],
        ])
        let owners = ActivityRows(columns: ["member", "role"], rows: [[.text("web"), .text("db_owner")]])
        let catalog = ScriptedCatalog([("AS authentication", users), ("database_role_members x", owners)])
        let dialect = SQLServerDialect(), scope = Self.scope(product, missing: missing)
        let review = AccessReview(
            listing: AccountListing(scope: scope, accounts: try await dialect.accounts(catalog, scope: scope)),
            memberships: try await dialect.reviewedMemberships(catalog, scope: scope), held: try await dialect.heldAccess(catalog, scope: scope),
            rules: dialect.accessRules, readAt: Date()
        )
        let web = AccountName("web", database: "shop"), risks = review.risks.filter { $0.holder == .account }
        #expect(review.listing.accounts.first { $0.name == web }?.hasHiddenLogin == true)
        #expect(risks.map(\.account) == [web] && risks.map(\.kind) == [.administrator])
        #expect(risks.map(\.reach) == [AccessObject(.database, database: "shop")])
        // Nobody can tell whether the login is gone.
        #expect(review.outcomes[.orphaned] == .notChecked(cause))
    }

    // MARK: Who has it

    @Test func theWayLeadsOverEachRole() {
        let ops = AccountName("ops"), core = AccountName("core")
        let memberships = [
            RoleMembership(Self.app, in: Self.staff), RoleMembership(Self.staff, in: ops), RoleMembership(ops, in: core),
            RoleMembership(Self.boss, in: ops, isActive: false),
        ]
        let review = Self.review(
            [AccountInfo(Self.app), AccountInfo(Self.boss), Self.role(Self.staff), Self.role(ops), Self.role(core)], in: memberships,
            found: [RiskFinding(kind: .reachesFiles, holder: core, privilege: "FILE", object: .server)]
        )
        #expect(review.risks.map(\.account) == [Self.app, Self.boss])
        #expect(review.risks.map(\.path) == [[Self.staff, ops, core], [ops, core]])
        #expect(review.risks.map(\.isActive) == [true, false])
        #expect(review.risks.map(\.privilege) == ["FILE", "FILE"])
    }

    /// The user of a login is the login itself.
    @Test func theUserOfALoginIsNoStepOfTheWay() {
        let user = AccountName("app", database: "shop"), owners = AccountName("db_owner", database: "shop")
        let review = Self.review(
            [AccountInfo(Self.app), Self.role(owners)], in: [RoleMembership(Self.app, in: user), RoleMembership(user, in: owners)],
            found: [
                RiskFinding(kind: .canBecomeAdministrator, holder: owners), RiskFinding(kind: .changesAccounts, holder: user),
            ]
        )
        #expect(review.risks.map(\.account) == [Self.app, Self.app])
        #expect(review.risks.map(\.path) == [[owners], []])
    }

    /// An attribute of a PostgreSQL role is not inherited. A member has it
    /// after `SET ROLE`, which a membership can forbid.
    @Test func anAttributeTakesASetRole() {
        let memberships = [
            RoleMembership(Self.app, in: Self.staff), RoleMembership(Self.boss, in: Self.staff, allowsSetRole: false),
        ]
        let review = Self.review(
            [AccountInfo(Self.app), AccountInfo(Self.boss), Self.role(Self.staff, isAdministrator: true)], in: memberships,
            found: [RiskFinding(kind: .passesRowSecurity, holder: Self.staff, isInherited: false)], on: .postgres(version: 170_000)
        )
        #expect(review.risks.map(\.kind) == [.administrator])
        #expect(review.risks.first?.account == Self.app && review.risks.first?.isActive == false)
        #expect(review.risks.first?.path == [Self.staff])
    }

    @Test func anAdministratorIsListedOnce() {
        let sysadmin = AccountName("sysadmin")
        let accounts = [
            AccountInfo(Self.boss, isAdministrator: true), AccountInfo(Self.app), Self.role(sysadmin, isAdministrator: true),
        ]
        let findings = Kind.allCases.filter { $0.isAboutPrivileges && $0 != .openToEveryone }.map {
            RiskFinding(kind: $0, holder: Self.boss, privilege: "CONTROL SERVER", object: .server)
        }
        let review = Self.review(accounts, in: [RoleMembership(Self.boss, in: sysadmin)], found: findings)
        #expect(review.risks.map(\.kind) == [.administrator])
        #expect(review.risks.first?.path == [sysadmin])
    }

    /// That anybody gets in is no lesser right of an administrator.
    @Test func anAdministratorThatIsOpenToEveryoneIsListedForBoth() {
        let review = Self.review(
            [AccountInfo(Self.boss, isAdministrator: true)], found: [RiskFinding(kind: .openToEveryone, holder: Self.boss)]
        )
        #expect(review.risks.map(\.kind) == [.administrator, .openToEveryone])
    }

    /// Administrators that are in each other are still found.
    @Test func aCircleOfAdministratorsIsNotLost() {
        let review = Self.review(
            [AccountInfo(Self.app, isAdministrator: true), AccountInfo(Self.boss, isAdministrator: true)],
            in: [RoleMembership(Self.app, in: Self.boss), RoleMembership(Self.boss, in: Self.app)]
        )
        #expect(review.risks.map(\.account) == [Self.app, Self.boss])
    }

    /// The owner of one database is still listed for what reaches the server.
    @Test func anAdministratorOfOneDatabaseCanReachFurther() {
        let shop = AccessObject(.database, database: "shop"), crm = AccessObject(.database, database: "crm")
        let review = Self.review([AccountInfo(Self.app)], found: [
            RiskFinding(kind: .canBecomeAdministrator, holder: Self.app, privilege: "in shop", reach: shop),
            RiskFinding(kind: .canBecomeAdministrator, holder: Self.app, privilege: "in crm", reach: crm),
            RiskFinding(kind: .canBecomeAdministrator, holder: Self.app, privilege: "on the server"),
            RiskFinding(kind: .administrator, holder: Self.app, reach: shop),
        ])
        #expect(review.risks.map(\.reach) == [shop, crm, .server])
    }

    /// A partial revoke on MySQL limits an account with every privilege.
    @Test func aLimitedAdministratorIsNone() {
        let denied = AccessGrant(Self.boss, ["SELECT"], on: AccessObject(.database, database: "mysql"), kind: .denied)
        let accounts = [AccountInfo(Self.boss, isAdministrator: true)]
        func found(_ product: AccessScope.Product) -> AccessReview.Outcome? {
            Self.review(accounts, held: HeldAccess(grants: [HeldGrant(denied)]), on: product).outcomes[.administrator]
        }
        #expect(found(.mysql(matchesWildcards: false)) == .nothingFound)
        #expect(found(.sqlServer) == .found(1))
    }

    @Test func aRoleWithManyMembersIsOneEntry() {
        func review(_ count: Int) -> AccessReview {
            let names = (1...count).map { AccountName("user\($0)") }
            return Self.review(
                [Self.role(Self.staff), AccountInfo(Self.boss, isAdministrator: true)] + names.map { AccountInfo($0) },
                in: (names + [Self.boss]).map { RoleMembership($0, in: Self.staff) },
                found: [RiskFinding(kind: .changesAccounts, holder: Self.staff)]
            )
        }
        let few = review(20).risks.filter { $0.kind == .changesAccounts }, many = review(21).risks.filter { $0.kind == .changesAccounts }
        #expect(few.count == 20 && few.filter { $0.account == Self.boss }.isEmpty)
        #expect(many.map(\.account) == [Self.staff] && many.map(\.holder) == [.role(members: 21)])
        #expect(many.map(\.members.count) == [21])
    }

    /// Somebody signs in as this one, and has at once what its members have
    /// only after a `SET ROLE`.
    @Test func aRoleWithManyMembersIsListedForItself() {
        let names = (1...21).map { AccountName("user\($0)") }
        let accounts = names.map { AccountInfo($0) }, memberships = names.map { RoleMembership($0, in: Self.boss) }
        for kind in [Kind.administrator, .passesRowSecurity] {
            let review = Self.review(
                [AccountInfo(Self.boss, isAdministrator: kind == .administrator)] + accounts, in: memberships,
                found: [RiskFinding(kind: kind, holder: Self.boss, isInherited: false)], on: .postgres(version: 170_000)
            )
            #expect(review.risks.map(\.kind) == [kind, kind] && review.risks.map(\.account) == [Self.boss, Self.boss])
            #expect(review.risks.map(\.holder) == [.account, .role(members: 21)])
            #expect(review.risks.map(\.isActive) == [true, false])
        }
    }

    /// One default role among many that are not says nothing of the others.
    @Test(arguments: [true, false])
    func manyMembersAreCountedByWhetherTheRoleIsActive(isActive: Bool) {
        let names = (1...30).map { AccountName("user\($0)") }
        let review = Self.review(
            [Self.role(Self.staff)] + names.map { AccountInfo($0) },
            in: names.enumerated().map { RoleMembership($1, in: Self.staff, isActive: $0 < 4) },
            found: [RiskFinding(kind: .reachesFiles, holder: Self.staff, privilege: "FILE", object: .server, isActive: isActive)]
        )
        #expect(review.risks.map(\.holder) == (isActive ? [.role(members: 4), .role(members: 26)] : [.role(members: 30)]))
        #expect(review.risks.map(\.isActive) == (isActive ? [true, false] : [false]))
        #expect(Set(review.risks.map(\.id)).count == review.risks.count)
    }

    /// Nobody uses an empty role. A holder that no list has is shown by its
    /// name: an application role, or a role of a database that was not read.
    @Test func aHolderThatIsNotListedIsShown() {
        let operators = AccountName("operators", database: "master"), kiosk = AccountName("kiosk", database: "shop")
        let review = Self.review([Self.role(Self.staff)], found: [Self.staff, operators, kiosk, Self.everyone].map {
            RiskFinding(kind: .runsPrograms, holder: $0)
        })
        #expect(review.risks.map(\.account) == [kiosk, operators, Self.everyone])
        #expect(review.risks.map(\.holder) == [.unlisted, .unlisted, .everyone])
    }

    @Test func whatEverybodyHasIsNotSpread() {
        let review = Self.review(
            [AccountInfo(Self.app)], in: [RoleMembership(Self.app, in: Self.everyone)], found: [RiskFinding(kind: .openToEveryone, holder: Self.everyone)]
        )
        #expect(review.risks.map(\.account) == [Self.everyone])
    }

    /// Of two ways to the same privilege the one without a `SET ROLE` is
    /// shown, and then the shorter one.
    @Test func eachPrivilegeIsShownOnce() {
        let ops = AccountName("ops")
        let review = Self.review(
            [AccountInfo(Self.app), Self.role(Self.staff), Self.role(ops)],
            in: [RoleMembership(Self.app, in: Self.staff, isActive: false), RoleMembership(Self.app, in: ops)],
            found: [Self.staff, ops].map { RiskFinding(kind: .reachesFiles, holder: $0, privilege: "FILE", object: .server) }
        )
        #expect(review.risks.map(\.path) == [[ops]])
        #expect(review.outcomes[.reachesFiles] == .found(1))
    }

    // MARK: Size

    /// 10,000 accounts times 50,000 grants would take minutes.
    @Test func aLargeServerIsWeighedInOneGo() {
        let roles = (0..<200).map { AccountName("role\($0)") }, users = (0..<10_000).map { AccountName("user\($0)") }
        let memberships = users.enumerated().map { RoleMembership($1, in: roles[$0 % 200]) }
        let grants = (0..<50_000).map { number -> HeldGrant in
            let holder = number % 2 == 0 ? roles[number / 2 % 200] : users[number / 2 % 10_000]
            return HeldGrant(AccessGrant(holder, ["SELECT"], on: AccessObject(.table, database: "shop", schema: "s", name: "t\(number)")))
        }
        let found = grants.map {
            RiskFinding(kind: .canBecomeAdministrator, holder: $0.grant.holder, privilege: "SELECT", object: $0.grant.object)
        }
        var count = 0
        let time = ContinuousClock().measure {
            count = Self.review(
                roles.map { Self.role($0) } + users.map { AccountInfo($0) }, in: memberships, held: HeldAccess(grants: grants), found: found
            ).risks.count
        }
        #expect(count == 50_000)
        #expect(time < .seconds(60))
    }

    // MARK: Time

    /// What is not read in time is a gap of its part.
    @Test func aReadingThatIsOverLeavesGaps() async throws {
        let engines: [(any AccessReviewing, AccessScope.Product)] = [
            (PostgresDialect(), .postgres(version: 170_000)), (SQLServerDialect(), .sqlServer), (MySQLDialect(), .mariadb),
        ]
        for (dialect, product) in engines {
            let catalog = ScriptedCatalog(), timed = TimedQuerying(catalog, within: .zero)
            let held = try await dialect.heldAccess(timed, scope: Self.scope(product))
            #expect(held.gaps.contains(AccessGap(.grants, .reason(.tookTooLong))))
            #expect(held.gaps.contains(AccessGap(.signIn, .reason(.tookTooLong))))
            let sent = await catalog.statements, ranOut = await timed.ranOut
            #expect(sent.isEmpty && ranOut)
        }
    }

    /// One late statement ends by its own limit, and the reading goes on.
    @Test func aStatementKeepsItsOwnLimit() async throws {
        let timed = TimedQuerying(ScriptedCatalog(late: ["slow"]), within: .seconds(600))
        let late = try await timed.rows("slow", within: .seconds(5)), next = try await timed.rows("quick", within: .seconds(5))
        let ranOut = await timed.ranOut
        #expect(late == nil && next != nil && !ranOut)
    }

    private static let replies: [RecordedConnection.Reply] = [
        .rows("AS reader", columns: ["reader", "database", "version"], rows: [[.text("app"), .text("shop"), .text("170000")]]),
        .rows("rolsuper", columns: ["name", "superuser", "can_login", "is_system"], rows: [
            [.text("app"), .bool(false), .bool(true), .bool(false)], [.text("boss"), .bool(true), .bool(true), .bool(false)],
        ]),
    ]

    private static func directory(_ connection: RecordedConnection) -> (AccountDirectory, Session) {
        let name = UUID().uuidString
        ReviewDriver.byName.withLock { $0[name] = connection }
        let session = Session(
            id: UUID(), profileID: nil, isProduction: true, config: ConnectionConfig(driver: .postgres, name: name, database: "shop"),
            connection: connection, capabilities: Capabilities(userManagement: true), dialect: PostgresDialect(), driverDisplayName: "PostgreSQL",
            tunnel: nil, recordHistory: false
        )
        return (AccountDirectory(connections: MetadataConnections(purpose: .monitor, driverType: { _ in ReviewDriver.self })), session)
    }

    @Test func aServerIsReviewed() async throws {
        let (directory, session) = Self.directory(RecordedConnection(matching: .contains, replies: Self.replies))
        let review = try await directory.review(on: session)
        #expect(review.listing.accounts.map(\.name) == [Self.app, Self.boss])
        #expect(review.risks.filter { $0.kind == .administrator }.map(\.account) == [Self.boss])
        #expect(review.held.gaps == [AccessGap(.signInRules, .notRead), AccessGap(.otherKinds, .notRead)])
    }

    /// One slow statement does not cost what was read before it.
    @Test func whatWasReadInTimeIsKept() async throws {
        let connection = RecordedConnection(matching: .contains, replies: Self.replies, hold: { sql in
            if sql.contains("aclexplode") { try? await Task.sleep(for: .seconds(600)) }
        })
        let (made, session) = Self.directory(connection)
        var directory = made
        directory.reviewBound = .seconds(5)
        let review = try await directory.review(on: session)
        #expect(review.risks.filter { $0.kind == .administrator }.map(\.account) == [Self.boss])
        #expect(review.held.gaps.contains(AccessGap(.grants, .reason(.tookTooLong))))
        #expect(review.held.gaps.contains(AccessGap(.signIn, .reason(.tookTooLong))))
        #expect(review.outcomes[.neverExpires] == .notChecked(.reason(.tookTooLong)))
    }

    /// Without them nobody knows whom the privilege of a role reaches.
    @Test func membershipsThatAreRefusedLeaveNoPrivilegeChecked() async throws {
        let refused = RecordedConnection.Reply.fails("pg_auth_members", with: DriverError.queryFailed(message: "secret", code: 42))
        let (directory, session) = Self.directory(RecordedConnection(matching: .contains, replies: [refused] + Self.replies))
        let review = try await directory.review(on: session)
        #expect(review.held.gaps.contains(AccessGap(.grants, .reason(.serverError(code: "42")))))
        #expect(review.outcomes.filter { $0.key.isAboutPrivileges && $0.value == .nothingFound }.isEmpty)
    }
}

/// A driver is a type, so the connections it answers with are in a variable of
/// the process, each under a name of its own.
private struct ReviewDriver: DatabaseDriver {
    static let byName = Mutex<[String: RecordedConnection]>([:])
    static let id = DriverID.postgres
    static let displayName = "Scripted"
    static let capabilities = Capabilities()
    static let dialect: any SQLDialect = PostgresDialect()

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let connection = Self.byName.withLock({ $0[config.name] }) else { throw DriverError.notConnected }
        return connection
    }
}
