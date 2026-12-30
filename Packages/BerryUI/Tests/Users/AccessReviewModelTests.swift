import BerryAI
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import SwiftUI
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryUI

/// What the review of all accounts says, and when it is read.
@MainActor
@Suite("Review of all accounts: the Users tab", .serialized)
struct AccessReviewModelTests {
    /// Finds what the test says.
    private struct Rules: RiskRules {
        var kinds = Set(AccessRisk.Kind.allCases)
        var found: [RiskFinding] = []
        var providers: Set<String> = []
        func findings(_ facts: RiskFacts) -> [RiskFinding] { found }
        func isProviders(_ account: AccountName) -> Bool { providers.contains(account.name) }
    }

    private struct Refused: LocalizedError {
        var errorDescription: String? { "The server is not there." }
    }

    private nonisolated static let products: [AccessScope.Product] = [
        .postgres(version: 170_000), .mysql(matchesWildcards: true), .mariadb, .sqlServer, .azureSQLDatabase,
    ]
    private nonisolated static let app = AccountName("app"), loader = AccountName("etl_loader"), team = AccountName("ops_team")
    private nonisolated static let security = AccountName("securityadmin")
    private nonisolated static let everyone = AccountName("public", isEveryone: true)
    private nonisolated static let day = Date(timeIntervalSince1970: 1_770_000_000)

    private nonisolated static func scope(
        _ product: AccessScope.Product = .sqlServer, database: String? = "shop", missing: String? = nil
    ) -> AccessScope {
        AccessScope(reader: app, database: database, missingPrivilege: missing, everyone: [everyone], product: product)
    }

    private nonisolated static func review(
        _ accounts: [AccountInfo] = [AccountInfo(app)], in memberships: [RoleMembership] = [], held: HeldAccess = HeldAccess(),
        rules: Rules = Rules(), scope: AccessScope = scope(), readAt: Date = day
    ) -> AccessReview {
        AccessReview(
            listing: AccountListing(scope: scope, accounts: accounts), memberships: memberships, held: held.limited(by: scope),
            rules: AccessRules(owningCovers: []), riskRules: rules, readAt: readAt
        )
    }

    /// Everything a server of SQL Server has, as an administrator sees it.
    private nonisolated static func shop(database: String = "shop", loaders: Int = 0) -> AccessReview {
        let many = (0..<loaders).map { AccountName("worker_\($0)") }
        let role = { (name: AccountName) in AccountInfo(name, kind: .role, canSignIn: false) }
        let accounts = [
            AccountInfo(app), AccountInfo(loader), AccountInfo(AccountName("sa"), isAdministrator: true), AccountInfo(AccountName("cloudadmin")),
            role(team), role(security),
        ] + many.map { AccountInfo($0) }
        let answered = [app, loader, AccountName("sa"), AccountName("cloudadmin")].map {
            SignInFacts($0, hasEmptyPassword: false, expiry: .after(days: 90))
        }
        let names = ["crm", "hr", "sales"].filter { $0 != database }
        return review(
            accounts, in: [RoleMembership(loader, in: team), RoleMembership(team, in: security)],
            held: HeldAccess(
                signIn: answered + many.map { SignInFacts($0, hasEmptyPassword: false, expiry: .never) },
                gaps: names.map { AccessGap(.database($0), .notChosen) }
                    + [AccessGap(.signInRules, .notRead), AccessGap(.otherKinds, .notRead)]
            ),
            rules: Rules(
                found: [
                    RiskFinding(.canBecomeAdministrator, membersOf: security, word: "SERVER ROLE"),
                    RiskFinding(kind: .changesAccounts, holder: AccountName("cloudadmin"), privilege: "ALTER ANY LOGIN", object: .server),
                    RiskFinding(
                        kind: .openToEveryone, holder: everyone, privilege: "SELECT",
                        object: AccessObject(.table, database: database, schema: "dbo", name: "customers"),
                        reach: AccessObject(.database, database: database)
                    ),
                ],
                providers: ["cloudadmin"]
            ),
            scope: scope(database: database)
        )
    }

    // MARK: A model on a script

    /// What a source was asked for.
    private final class Asked: Sendable {
        let databases = Mutex<[String?]>([])
        var count: Int { databases.withLock { $0.count } }
    }

    private nonisolated static func source(
        isProduction: Bool = false, isOfWholeServer: Bool = false, _ asked: Asked = Asked(), _ read: @escaping @Sendable (String?) async throws -> AccessReview
    ) -> AccessReviewSource {
        AccessReviewSource(name: "shop-prod", isProduction: { isProduction }, isOfWholeServer: isOfWholeServer, review: { database in
            asked.databases.withLock { $0.append(database) }
            return try await read(database)
        })
    }

    /// The accounts of the list "By user".
    private nonisolated static let listed = [AccountInfo(app), AccountInfo(loader), AccountInfo(AccountName("sa"), isAdministrator: true)]

    private nonisolated static func users(
        _ review: AccessReviewSource?, place: DatabaseUsersSource.Place, accounts: [AccountInfo] = listed
    ) -> DatabaseUsersSource {
        let listing = AccountListing(scope: scope(), accounts: accounts)
        return DatabaseUsersSource(
            place: place, accounts: { listing }, access: { _, _ in throw DriverError.notConnected }, tableAccess: { _, _ in [] }, review: review
        )
    }

    private nonisolated static func place() -> DatabaseUsersSource.Place { DatabaseUsersSource.Place(sessionID: UUID(), database: "shop") }

    // MARK: What the screen says

    /// The server answers a login with few rights with fewer rows and no
    /// error, so the screen has to say what is behind it.
    @Test(arguments: products)
    func aLoginWithFewRightsIsToldWhatItLacks(product: AccessScope.Product) throws {
        let review = Self.review(
            held: HeldAccess(signIn: [SignInFacts(Self.app, hasEmptyPassword: false, expiry: .after(days: 90))]),
            scope: Self.scope(product, missing: "VIEW ANY DEFINITION")
        )
        let summary = AccessReviewSummary(review)
        #expect(summary.found.isEmpty)
        let all = AccessReviewText.csv(summary, of: "shop-prod")
        #expect(!all.localizedCaseInsensitiveContains("no risk"))
        // It is named once, before the rest.
        let line = try #require(summary.unchecked.first)
        #expect(line.title == "Missing right: VIEW ANY DEFINITION" && line.text.contains("Can become an administrator"))
        #expect(all.components(separatedBy: "VIEW ANY DEFINITION").count == 2)
        if case .postgres = product {
            // Every role is there. What it leads to is not.
            #expect(AccessReviewText.hidden(review) == nil)
            #expect(line.text.hasPrefix("Not read because of this: Which roles an account can give itself. Not looked for because of this: "))
            #expect(Set(summary.nothingFound.map(\.kind)) == [.emptyPassword, .neverExpires])
            #expect(summary.absent == [.orphaned] && all.contains("Does not apply to this server."))
        } else {
            #expect(summary.nothingFound.isEmpty)
            let hidden = try #require(AccessReviewText.hidden(review))
            #expect(hidden.hasPrefix("This account does not see every account or role. Accounts in this review: 1."))
            #expect(AccessReviewText.nothing(review) == "Too little could be read to say anything about this server.")
            #expect(line.text.hasPrefix("Not read because of this: Some accounts. "))
            // The names of the rules alone would read like what was found.
            #expect(line.text.contains(" Rules: ") && line.text.hasSuffix(". Nothing found among those that were read: 1."))
            #expect(!all.contains("Nothing found among all accounts."))
        }
    }

    @Test func eachOutcomeSaysWhatWasLookedAt() {
        let reasons: [Evidence.Reason] = [
            .onlyWhenAsked, .readsWholeTable, .tookTooLong, .stopped, .runsView, .viewHoldsNoRows, .noStatistics, .notGiven, .failed("closed"),
            .missingRight("VIEW SERVER STATE"), .serverDoesNotCount("track = off"), .engineHasNone, .stoppedByServer, .connectionLost,
            .cannotCompare, .serverError(code: "42501"), .serverError(code: nil), .overLimit(5), .rowsNotChecked, .rowsCheckedInPart,
            .tableChanged, .unknown,
        ]
        let causes = reasons.map { AccessGap.Cause.reason($0) } + [.beyond(rows: 50_000), .notChosen, .notRead, .keptIn(database: "master")]
        for cause in causes {
            let text = AccessReviewText.text(.notChecked(cause))
            #expect(text.hasPrefix("Not checked") && text.hasSuffix(".") && !text.hasSuffix(".."), "\(cause): \(text)")
            #expect(!text.contains("ounted") && !text.contains("no number"), "\(cause): \(text)")
        }
        #expect(AccessReviewText.text(.notChecked(.reason(.missingRight("VIEW SERVER STATE")))).contains("VIEW SERVER STATE"))
        #expect(AccessReviewText.text(.notChecked(.keptIn(database: "master"))).contains("“master”"))
        #expect(AccessReviewText.text(.nothingFound) == "Nothing found among all accounts.")
        #expect(AccessReviewText.text(.nothingFoundIn(database: "shop")).contains("“shop”"))
        let some = AccessReviewText.text(.nothingFoundAmong(2, missing: nil, database: "shop"))
        #expect(AccessReviewText.text(.nothingFoundAmong(2, missing: "X", database: "shop")) == some)
        #expect(some == "Not checked for all accounts. Nothing found among those that were read: 2. Only the database “shop” was read.")
    }

    /// Each gap is said once, with its reason and with the rules that it
    /// kept from looking.
    @Test func whatWasNotReadIsNamed() throws {
        let lacks = AccessGap.Cause.reason(.missingRight("VIEW SERVER STATE"))
        let summary = AccessReviewSummary(Self.review(
            held: HeldAccess(
                signIn: [SignInFacts(Self.app, hasEmptyPassword: false, expiry: .after(days: 90))],
                gaps: [AccessGap(.programs, lacks), AccessGap(.trustedDatabases, lacks), AccessGap(.laterGrants, .reason(.engineHasNone))]
            )
        ))
        #expect(summary.unchecked.count == 1)
        let line = try #require(summary.unchecked.first)
        #expect(line.title == "Missing right: VIEW SERVER STATE")
        #expect(line.text == "Not read because of this: Privileges to start programs, Databases whose code the server trusts. "
            + "Not looked for because of this: Can become an administrator, Can start programs on the server.")
    }

    /// Two rights are two lines, each with what it hides, and nothing else
    /// names them.
    @Test func eachMissingRightIsSaidOnce() {
        let rights = ["VIEW ANY DEFINITION", "VIEW SERVER STATE"]
        let causes = rights.map { AccessGap.Cause.reason(.missingRight($0)) }
        let summary = AccessReviewSummary(Self.review(
            held: HeldAccess(gaps: [
                AccessGap(.accounts, causes[0]), AccessGap(.programs, causes[1]), AccessGap(.trustedDatabases, causes[0]),
                AccessGap(.database("crm"), .notChosen), AccessGap(.otherDatabases, causes[0]), AccessGap(.files, .reason(.tookTooLong)),
            ]),
            rules: Rules(found: [RiskFinding(kind: .changesAccounts, holder: Self.app, privilege: "ALTER ANY LOGIN")])
        ))
        #expect(summary.unchecked.prefix(2).map(\.title) == rights.map { "Missing right: " + $0 })
        let hidden = "Not read because of this: Some accounts, Databases whose code the server trusts, Other databases. "
        #expect(summary.unchecked[0].text.hasPrefix(hidden))
        #expect(summary.unchecked[0].text.contains("There can be more of these: Can change other accounts."))
        #expect(summary.unchecked[1].text.hasPrefix("Not read because of this: Privileges to start programs. "))
        let all = AccessReviewText.csv(summary, of: "shop-prod")
        for right in rights { #expect(all.components(separatedBy: right).count == 2, "\(right)") }
        #expect(summary.unchecked.contains { $0.title == "Functions that open files of the server" })
    }

    /// Whoever grants the right has to know what comes with it.
    @Test func theRightOfMySQLShowsHashes() throws {
        for (product, says) in [(AccessScope.Product.mariadb, true), (.mysql(matchesWildcards: true), true), (.postgres(version: 170_000), false)] {
            let review = Self.review(scope: Self.scope(product, missing: "SELECT ON mysql.*"))
            let line = try #require(AccessReviewSummary(review).unchecked.first)
            #expect(line.text.hasSuffix("This right also shows the hashes of all passwords.") == says, "\(product)")
        }
    }

    /// A rule that found something can still have missed more.
    @Test func aGapStaysBesideAFinding() {
        let summary = AccessReviewSummary(Self.review(
            held: HeldAccess(gaps: [AccessGap(.files, .reason(.tookTooLong))]),
            rules: Rules(found: [
                RiskFinding(kind: .reachesFiles, holder: Self.app, privilege: "FILE"),
                RiskFinding(kind: .canBecomeAdministrator, holder: Self.app, privilege: "CREATE USER"),
            ])
        ))
        #expect(summary.found.map(\.kind) == [.canBecomeAdministrator, .reachesFiles])
        let line = summary.unchecked.first { $0.title == "Functions that open files of the server" }
        #expect(line?.text.hasSuffix("There can be more of these: Can become an administrator, Can reach files of the server.") == true)
        #expect(line?.text.contains("Not looked for") == false)
    }

    /// Two gaps can have one cause and keep different rules from looking. A
    /// rule that lacks something else is not named with them.
    @Test func aRuleIsNamedOnlyWithWhatItLacks() throws {
        let lacks = AccessGap.Cause.reason(.missingRight("VIEW ANY DEFINITION"))
        let summary = AccessReviewSummary(Self.review(held: HeldAccess(gaps: [
            AccessGap(.accounts, lacks), AccessGap(.programs, lacks), AccessGap(.signIn, .notRead),
        ])))
        let right = try #require(summary.unchecked.first { $0.title == "Missing right: VIEW ANY DEFINITION" })
        #expect(right.text.contains("Not looked for because of this: Can start programs on the server, Users whose login is gone."))
        #expect(!right.text.contains("Empty passwords"))
        let signIn = try #require(summary.unchecked.first { $0.title == "How accounts sign in" })
        #expect(signIn.text.hasSuffix("Not looked for because of this: Empty passwords, Passwords that never expire."))
        #expect(!summary.unchecked.contains { $0.title.contains("Empty passwords") })
    }

    /// So does the one about the roles of PostgreSQL, which no rule names once
    /// each has found something.
    @Test func whatRolesLeadToStaysBesideAFinding() {
        let grants = [HeldGrant(AccessGrant(Self.app, ["REPLICATION"], on: .server))]
        let summary = AccessReviewSummary(Self.review(
            held: HeldAccess(grants: grants, gaps: [AccessGap(.accounts, .reason(.tookTooLong))]),
            rules: Rules(kinds: [.reachesFiles], found: [RiskFinding(kind: .reachesFiles, holder: Self.app, privilege: "REPLICATION")]),
            scope: Self.scope(.postgres(version: 170_000))
        ))
        #expect(summary.found.map(\.kind) == [.reachesFiles])
        #expect(summary.unchecked.contains { $0.title == "Which roles an account can give itself" && $0.text.contains("took too long") })
    }

    /// The names that are there must not pass for all of them.
    @Test func databasesThatTheServerHidesAreSaidBesideTheNames() throws {
        let hidden = AccessGap(.otherDatabases, .reason(.missingRight("VIEW ANY DATABASE")))
        let some = AccessReviewSummary(Self.review(held: HeldAccess(gaps: [AccessGap(.database("crm"), .notChosen), hidden])))
        let line = try #require(some.unchecked.first { $0.title == "Other databases" })
        #expect(line.text == "Not checked: crm. There can be more." && line.offersDatabases)
        #expect(AccessReviewText.otherDatabases(["crm"], hidden: hidden.cause, canChoose: true).hasSuffix("This account lacks VIEW ANY DATABASE."))
        let none = AccessReviewSummary(Self.review(held: HeldAccess(gaps: [hidden])))
        #expect(!none.unchecked.contains { $0.title == "Other databases" })
        for summary in [some, none] {
            let right = try #require(summary.unchecked.first)
            #expect(right.title == "Missing right: VIEW ANY DATABASE" && right.text == "Not read because of this: Other databases.")
        }
    }

    /// Code that runs with the rights of its owner opens more than any grant
    /// says.
    @Test(arguments: products)
    func codeWithTheRightsOfAnotherIsNamed(product: AccessScope.Product) {
        let text = AccessReviewText.neverRead(product)
        #expect(["rights of their owner", "rights of their definer", "EXECUTE AS"].contains { text.contains($0) }, "\(text)")
    }

    @Test func otherDatabasesAndWhatIsNeverReadHaveLines() throws {
        let summary = AccessReviewSummary(Self.shop())
        #expect(summary.otherDatabases == ["crm", "hr", "sales"])
        #expect(summary.unchecked.filter(\.offersDatabases).map(\.text) == ["Not checked: crm, hr, sales."])
        #expect(summary.unchecked.contains { $0.text.contains("Windows and Entra ID") })
        #expect(summary.unchecked.contains { $0.text.contains("certificates and keys with what they hold") })
        #expect(summary.nothingFound.contains { $0.kind == .reachesFiles && $0.text == "Nothing found among all accounts." })
        #expect(summary.nothingFound.contains { $0.kind == .passesRowSecurity && $0.text.contains("“shop”") })

        let names = (1...7).map { AccessGap(.database("d\($0)"), .notChosen) }
        let other = AccessReviewSummary(Self.review(held: HeldAccess(gaps: names), scope: Self.scope(.postgres(version: 170_000))))
        #expect(other.otherDatabases.isEmpty)
        let line = try #require(other.unchecked.first { $0.title == "Other databases" })
        #expect(line.text == "Not checked: d1, d2, d3, d4, d5, and 2 others. Open one of them in BerryDB to review it." && !line.offersDatabases)
    }

    /// Every server has an administrator, so that one is not in the sum.
    @Test func theSumSaysHowMuchWasReadAndFound() {
        let summary = AccessReviewSummary(Self.shop(loaders: 1_000))
        #expect(summary.toLookAt == 1_002 && summary.found.contains { $0.kind == .administrator })
        let numbers = [1_004, 1_002, summary.unchecked.count].map { $0.formatted() }
        #expect(AccessReviewText.sum(summary)
            == "Accounts: \(numbers[0]) · To look at: \(numbers[1]) · Not checked: \(numbers[2]) · Read with the account app")
        let review = Self.review(held: HeldAccess(gaps: [AccessGap(.otherKinds, .notRead)]))
        #expect(AccessReviewText.nothing(review) == "Nothing found in what was read. What was not checked is listed below.")
    }

    /// A password that nobody can ask about, as on PostgreSQL.
    @Test func aRuleThatCouldNotLookIsNamedInItsLine() {
        let summary = AccessReviewSummary(Self.review(held: HeldAccess(signIn: [SignInFacts(Self.app, expiry: .after(days: 90))])))
        #expect(summary.unchecked.map(\.title) == ["Rules that could not be checked"])
        #expect(summary.unchecked.map(\.text) == ["Rules: Empty passwords. Not checked: what this needs was not read."])
    }

    /// Before the others come the rights that are missing.
    @Test func eachTitleIsSaidOnce() throws {
        let summary = AccessReviewSummary(Self.fewRights())
        let titles = summary.unchecked.map(\.title)
        #expect(Set(titles).count == titles.count)
        let line = try #require(summary.unchecked.first { $0.title == "Rules that could not be checked" })
        #expect(line.text == "Rules: Empty passwords, Passwords that never expire. Not checked: what this needs was not read.")
        #expect(titles.prefix(2) == ["Missing right: VIEW ANY DEFINITION", "Missing right: VIEW SERVER STATE"])
    }

    /// The most urgent first, and last what can be said of every account. The
    /// record has the same order.
    @Test func theGroupsAreInTheOrderOfUrgency() throws {
        let postgres = AccessScope.Product.postgres(version: 170_000)
        let summary = AccessReviewSummary(Self.review(
            [AccountInfo(Self.app), AccountInfo(Self.loader), AccountInfo(AccountName("sa"), isAdministrator: true)],
            held: HeldAccess(signIn: [SignInFacts(Self.app, hasEmptyPassword: true, expiry: .never)]),
            rules: Rules(found: [
                RiskFinding(kind: .reachesFiles, holder: Self.loader, privilege: "REPLICATION"),
                RiskFinding(kind: .canBecomeAdministrator, holder: Self.loader, privilege: "CREATEROLE"),
            ]), scope: Self.scope(postgres)
        ))
        #expect(summary.found.map(\.kind) == [.emptyPassword, .canBecomeAdministrator, .administrator, .reachesFiles, .neverExpires])
        #expect(summary.found.map { AccessReviewText.count($0, on: postgres) } == [
            "1 to look at", "1 to look at", "1", "1 to look at", "1 to look at · No end date is set",
        ])
        let rows = AccessReviewText.csv(summary, of: "shop-prod").split(whereSeparator: \.isNewline).map(String.init)
        let first = try #require(rows.firstIndex { $0.hasPrefix("Empty passwords,app,Has an empty password.") })
        let last = try #require(rows.firstIndex { $0.hasPrefix("Passwords that never expire,app,No end date is set for its password.") })
        #expect(first < last)
    }

    @Test func theProvidersAccountsAreNotCounted() throws {
        let summary = AccessReviewSummary(Self.shop())
        #expect(summary.found.map(\.kind) == [.canBecomeAdministrator, .administrator, .openToEveryone, .changesAccounts])
        let provided = try #require(summary.found.last), risk = try #require(provided.risks.first)
        #expect(provided.toLookAt == 0 && AccessReviewText.count(provided, on: .sqlServer) == "1 managed by the provider")
        #expect(AccessReviewText.note(risk) == "Managed by the provider")
        #expect(!summary.nothingFound.contains { $0.kind == .changesAccounts })
    }

    // MARK: One finding

    private nonisolated static func risk(
        _ kind: AccessRisk.Kind, _ account: AccountName = app, holder: AccessRisk.Holder = .account, path: [AccountName] = [],
        isActive: Bool = true, by privilege: String? = nil, on object: AccessObject? = nil, reach: AccessObject = .server,
        isSwitchedOff: Bool = false
    ) -> AccessRisk {
        AccessRisk(
            kind: kind, account: account, holder: holder, path: path, isActive: isActive, privilege: privilege, object: object, reach: reach,
            isSwitchedOff: isSwitchedOff, isProviders: false
        )
    }

    @Test func aFindingSaysWhatTheAccountCanDoAndHow() {
        let shop = AccessObject(.database, database: "shop"), postgres = AccessScope.Product.postgres(version: 170_000)
        let cases: [(AccessRisk, AccessScope.Product, String)] = [
            (Self.risk(.administrator), .sqlServer, "Has every right on the server."),
            (Self.risk(.administrator, by: "CONTROL", on: shop, reach: shop), .sqlServer, "Has every right in the database “shop”, with CONTROL."),
            (Self.risk(.changesAccounts, by: "CREATEROLE"), postgres, "Can create accounts, and change those that it administers, with CREATEROLE."),
            (Self.risk(.changesAccounts, by: "CREATEROLE"), .postgres(version: 150_000), "Can change other accounts, with CREATEROLE."),
            (Self.risk(.neverExpires), postgres, "No end date is set for its password."),
            (Self.risk(.neverExpires), .sqlServer, "Has a password that never expires."),
            (
                Self.risk(.reachesFiles, by: "FILE", on: .server), .mariadb,
                "Can reach files on the computer of the server, with FILE. The setting secure_file_priv can limit this. BerryDB did not read it."
            ),
            (
                Self.risk(.canBecomeAdministrator, Self.loader, path: [Self.team, Self.security]), .sqlServer,
                "Can become an administrator of the server, through ops_team → securityadmin."
            ),
            (
                Self.risk(.canBecomeAdministrator, by: "IMPERSONATE", on: AccessObject(.principal, name: "sa", classWord: "LOGIN")), .sqlServer,
                "Can become an administrator of the server, with IMPERSONATE on the account “sa”."
            ),
            (
                Self.risk(.canBecomeAdministrator, on: AccessObject(.database, database: "crm")), .sqlServer,
                "Can become an administrator of the server, by code in the database “crm”."
            ),
            (
                Self.risk(.runsPrograms, by: "ALTER SYSTEM", on: AccessObject(.server, name: "archive_command", classWord: "PARAMETER")), postgres,
                "Can start programs on the computer of the server, with ALTER SYSTEM on archive_command."
            ),
            (
                Self.risk(.runsPrograms, by: "EXECUTE", on: AccessObject(.routine, database: "master", schema: "sys", name: "xp_cmdshell"), isSwitchedOff: true),
                .sqlServer,
                "Can start programs on the computer of the server, with EXECUTE on the routine “sys.xp_cmdshell”. The settings of the server keep it from working now. Whoever may change them can switch it on."
            ),
            (
                Self.risk(.runsPrograms, by: "EXECUTE ANY EXTERNAL SCRIPT", on: shop), .sqlServer,
                "Can start programs on the computer of the server, with EXECUTE ANY EXTERNAL SCRIPT on the database “shop”. Only where external scripts are enabled. BerryDB did not read that setting."
            ),
            (
                Self.risk(.passesRowSecurity, path: [Self.team], isActive: false, by: "BYPASSRLS"), postgres,
                "Rules for single rows do not hold it, through ops_team, with BYPASSRLS. Not at once: the account first has to take a role, with SET ROLE or GRANT."
            ),
            (
                Self.risk(.openToEveryone, Self.everyone, holder: .everyone, by: "INSERT, UPDATE", on: AccessObject(.schema, database: "shop", schema: "sales")),
                postgres, "Gets INSERT, UPDATE on tables that are made later in the schema “sales”."
            ),
            (
                Self.risk(.openToEveryone, Self.everyone, holder: .everyone, by: "CREATE", on: AccessObject(.schema, database: "shop", schema: "public")),
                postgres, "Has CREATE on the schema “public”."
            ),
            (Self.risk(.openToEveryone, Self.everyone, holder: .everyone, by: "CREATE", on: shop), postgres, "Has CREATE on the database “shop”."),
            (
                Self.risk(.openToEveryone, Self.everyone, holder: .everyone, by: "SELECT", on: shop), postgres,
                "Gets SELECT on tables that are made later in the database “shop”."
            ),
            // It has one of two privileges by a role that the finding does not name.
            (
                Self.risk(.canBecomeAdministrator, isActive: false, by: "CREATE USER", on: .server), .mysql(matchesWildcards: true),
                "Can become an administrator of the server, with CREATE USER. Not at once: the account first has to take a role, with SET ROLE."
            ),
            (
                Self.risk(.openToEveryone, AccountName("", host: "localhost")), .mariadb,
                "Lets anybody sign in from “localhost” with a name that has no account."
            ),
            (
                Self.risk(.openToEveryone, AccountName("", host: "%")), .mariadb,
                "Lets anybody sign in with a name that has no account."
            ),
            (
                Self.risk(.canBecomeAdministrator, by: "PROXY", on: AccessObject(.principal, name: "")), .mariadb,
                "Can become an administrator of the server, with PROXY on every account."
            ),
        ]
        for (risk, product, sentence) in cases { #expect(AccessReviewText.sentence(risk, scope: Self.scope(product)) == sentence) }
        #expect(AccessReviewText.account(Self.risk(.openToEveryone, Self.everyone, holder: .everyone)) == "Every account (public)")
    }

    // MARK: Taking it away

    /// Copied as it is, with what to know before somebody runs it.
    @Test func theStatementSaysWhoElseLosesIt() {
        let statements = ["USE [master]", "REVOKE ALTER ANY LOGIN FROM [ops_team]"]
        let start = "-- BerryDB did not run this. It is for an administrator of the server.\n-- From the review of \(ReadTime.withDay(Self.day)).\n"
        let end = "USE [master];\nREVOKE ALTER ANY LOGIN FROM [ops_team];\n"
        #expect(AccessReviewText.sql(.statements(statements, losing: .nobodyElse), readAt: Self.day) == start + end)
        #expect(AccessReviewText.note(.statements(statements, losing: .nobodyElse)) == nil)
        let ofRole = AccessRemedy.statements(statements, losing: .members(of: Self.team))
        #expect(AccessReviewText.sql(ofRole, readAt: Self.day) == start + "-- Every account in “ops_team” loses this too.\n" + end)
        #expect(AccessReviewText.note(ofRole) == "Every account in “ops_team” loses this too.")
        let ofAll = AccessRemedy.statements(statements, losing: .everyone)
        #expect(AccessReviewText.sql(ofAll, readAt: Self.day) == start + "-- Every account loses this.\n" + end)
        let later = AccessReviewText.note(.statements(statements, losing: .everyoneOnNewTables))
        #expect(later == "Every account loses this on new tables. Tables that are there already keep it.")
    }

    /// Run in another database it could succeed on a schema of the same name.
    /// A line break in a name does not end the comment.
    @Test func theStatementSaysWhereItRunsAndWhatElseEnds() throws {
        let remedy = AccessRemedy.statements(
            ["ALTER ROLE [db_owner] DROP MEMBER [app]"], losing: .nobodyElse, database: "shop\nDROP TABLE bills; --",
            leaving: AccountName("db_owner", database: "shop")
        )
        let text = try #require(AccessReviewText.sql(remedy, readAt: Self.day))
        #expect(text.components(separatedBy: "\n").suffix(4) == [
            "-- Everything else that the role “db_owner” gives ends too.", "-- Run it in the database “shop DROP TABLE bills; --”.",
            "ALTER ROLE [db_owner] DROP MEMBER [app];", "",
        ])
        #expect(AccessReviewText.note(remedy)?.hasSuffix("gives ends too. Run it in the database “shop\nDROP TABLE bills; --”.") == true)
    }

    @Test func eachReasonForNoStatementIsASentenceOfItsOwn() {
        let reasons = AccessRemedy.Refusal.allCases.map(AccessReviewText.why)
        #expect(Set(reasons).count == reasons.count)
        #expect(reasons.allSatisfy { $0.hasPrefix("No statement: ") && $0.hasSuffix(".") })
        #expect(AccessReviewText.sql(.refused(.ownAccount), readAt: Self.day) == nil)
    }

    /// The dialect of the connection writes it. Without one the menu says
    /// nothing.
    @Test func theModelAsksTheDialectOfTheConnection() async throws {
        @MainActor func remedy(_ dialect: (any AccessRevoking)?) async throws -> AccessRemedy? {
            var source = Self.source { _ in Self.shop() }
            source.dialect = dialect
            let model = AccessReviewModel()
            model.use(source, isSamePlace: true)
            model.read()
            await model.check.task?.value
            let risk = try #require(model.summary?.review.risks.first { $0.kind == .canBecomeAdministrator })
            let remedy = model.remedy(for: risk)
            // An account that was changed can have another way to it now.
            model.accountsWereChanged()
            let later: AccessRemedy? = remedy == nil ? nil : .refused(.outdated)
            #expect(model.remedy(for: risk) == later)
            return remedy
        }
        let without = try await remedy(nil), with = try await remedy(SQLServerDialect())
        #expect(without == nil)
        #expect(with == .statements(
            ["USE [master]", "ALTER SERVER ROLE [securityadmin] DROP MEMBER [ops_team]"], losing: .members(of: Self.team), leaving: Self.security
        ))
    }

    // MARK: Findings of the rules themselves

    /// What the rules of the product find, so that no text here is only true of
    /// a finding that they never make.
    private nonisolated static func found(
        _ product: AccessScope.Product, _ grants: [AccessGrant] = [], counted: [HeldGrant] = [], _ accounts: [AccountInfo] = [],
        in memberships: [RoleMembership] = [], database: String? = "shop"
    ) -> [AccessRisk] {
        AccessReview(
            listing: AccountListing(scope: scope(product, database: database), accounts: [AccountInfo(app), AccountInfo(boss, isAdministrator: true)] + accounts),
            memberships: memberships, held: HeldAccess(grants: grants.map { HeldGrant($0) } + counted), rules: AccessRules(owningCovers: []),
            readAt: day
        ).risks.filter { $0.account != boss }
    }

    private nonisolated static let boss = AccountName("boss")

    private nonisolated static func principal(_ name: String, _ word: String, in database: String? = nil) -> AccessObject {
        AccessObject(.principal, database: database, name: name, classWord: word)
    }

    /// The server counts such tables. "Tables in the schema" alone would say it
    /// of each of them.
    @Test(arguments: products)
    func whatIsOpenSaysOnHowMany(product: AccessScope.Product) throws {
        let hasSchemas = switch product {
        case .postgres, .sqlServer, .azureSQLDatabase: true
        case .mysql, .mariadb: false
        }
        let place = hasSchemas ? "the schema “sales”" : "the database “shop”", schema = hasSchemas ? "sales" : nil
        func sentence(_ level: AccessObject.Level, _ count: Int, _ example: String) throws -> String {
            let grant = AccessGrant(Self.everyone, ["INSERT"], on: AccessObject(level, database: "shop", schema: schema))
            let risks = Self.found(product, counted: [HeldGrant(grant, count: count, example: example)])
            return AccessReviewText.sentence(try #require(risks.first { $0.kind == .openToEveryone }), scope: Self.scope(product))
        }
        #expect(try sentence(.table, 3, "bills") == "Has INSERT on tables in \(place): 3, for example “bills”.")
        #expect(try sentence(.column, 1, "bills") == "Has INSERT on columns of tables in \(place): 1, for example in “bills”.")
        #expect(try sentence(.table, 1, "bills") == "Has INSERT on the table “\(hasSchemas ? "sales" : "shop").bills”.")
    }

    /// `guest` lets nobody sign in who has no account, unlike an account of
    /// MySQL without a name.
    @Test func aRoleOfGuestSaysWhatItIs() throws {
        let guest = AccountName("guest", database: "shop"), staff = AccountName("staff", database: "shop")
        let shop = AccessObject(.database, database: "shop"), scope = Self.scope()
        let grants = [AccessGrant(guest, ["CONNECT"], on: shop), AccessGrant(staff, ["CONTROL"], on: shop)]
        let risks = Self.found(.sqlServer, grants, [AccountInfo(staff, kind: .role, canSignIn: false)], in: [RoleMembership(guest, in: staff)])
        let open = try #require(risks.first { $0.kind == .openToEveryone && $0.privilege == nil })
        #expect(AccessReviewText.account(open) == "Every login without a user of its own (guest)")
        #expect(AccessReviewText.sentence(open, scope: scope) == "Is in the role “staff”, and has what that role has.")
    }

    /// Nobody finds the privilege of an owner among the grants. A policy of SQL
    /// Server holds for an administrator too, until it is switched off.
    @Test func anOwnerAndAPolicyAreSaidAsTheyAre() {
        let shop = AccessObject(.database, database: "shop"), ann = AccountName("ann", database: "shop"), scope = Self.scope()
        let owner = Self.found(.sqlServer, [AccessGrant(ann, [], on: shop, kind: .owned)])
        #expect(owner.map { AccessReviewText.sentence($0, scope: scope) } == ["Has every right in the database “shop”, as its owner."])
        let policy = Self.found(.sqlServer, [AccessGrant(ann, ["ALTER ANY SECURITY POLICY"], on: shop)])
        #expect(policy.map { AccessReviewText.sentence($0, scope: scope) } == ["Can switch off the rules for single rows, with ALTER ANY SECURITY POLICY."])
        let bypass = Self.found(.postgres(version: 170_000), [AccessGrant(Self.app, ["BYPASSRLS"], on: .server)])
        #expect(bypass.map { AccessReviewText.sentence($0, scope: Self.scope(.postgres(version: 170_000))) } == ["Rules for single rows do not hold it, with BYPASSRLS."])
    }

    /// The name of a privilege tells nobody how far it leads.
    @Test func everyWayToAnAdministratorHasItsReason() {
        func check(_ product: AccessScope.Product, _ risks: [AccessRisk], _ privileges: Set<String>) {
            let ways = risks.filter { $0.kind == .canBecomeAdministrator }
            #expect(Set(ways.compactMap(\.privilege)) == privileges, "\(product)")
            for way in ways {
                let why = way.why(in: Self.scope(product))
                #expect(why?.page != nil && why?.subject.isEmpty == false, "\(product): \(way.privilege ?? "")")
            }
        }
        func server(_ privileges: String...) -> AccessGrant { AccessGrant(Self.app, privileges, on: .server) }

        func function(_ name: String, in schema: String) -> AccessGrant {
            AccessGrant(Self.app, ["EXECUTE"], on: AccessObject(.routine, database: "shop", schema: schema, name: name))
        }
        let old = AccessScope.Product.postgres(version: 150_000)
        check(old, Self.found(old, [
            server("CREATEROLE"), function("lo_import", in: "pg_catalog"), function("dblink_connect_u", in: "public"),
            AccessGrant(Self.app, ["ALTER SYSTEM"], on: AccessObject(.server, name: "archive_command", classWord: "PARAMETER")),
            AccessGrant(Self.app, ["SELECT"], on: AccessObject(.table, database: "shop", schema: "pg_catalog", name: "pg_authid")),
        ]), ["CREATEROLE", "EXECUTE", "ALTER SYSTEM", "SELECT"])

        let ofMySQL = [
            server("CREATE USER", "SUPER", "INSERT"), AccessGrant(Self.app, ["UPDATE"], on: AccessObject(.table, database: "mysql", name: "user")),
            AccessGrant(Self.app, ["PROXY"], on: Self.principal(Self.boss.text, "USER")),
        ]
        let mysql = AccessScope.Product.mysql(matchesWildcards: true), shared: Set = ["CREATE USER", "SUPER", "INSERT", "UPDATE", "PROXY"]
        check(mysql, Self.found(mysql, ofMySQL + [server("ROLE_ADMIN", "SET_ANY_DEFINER")]), shared.union(["ROLE_ADMIN", "SET_ANY_DEFINER"]))
        check(.mariadb, Self.found(.mariadb, ofMySQL + [server("SET USER")]), shared.union(["SET USER"]))

        let shop = AccessObject(.database, database: "shop"), user = AccountName("app", database: "shop")
        let operators = AccountName("operators"), staff = AccountName("staff", database: "shop")
        let roles = [AccountInfo(operators, kind: .role, canSignIn: false), AccountInfo(staff, kind: .role, canSignIn: false)]
        check(.sqlServer, Self.found(.sqlServer, [
            AccessGrant(operators, ["CONTROL SERVER"], on: .server), AccessGrant(staff, ["CONTROL"], on: shop),
            server("IMPERSONATE ANY LOGIN", "ALTER ANY SERVER ROLE"), AccessGrant(Self.app, ["IMPERSONATE"], on: Self.principal("boss", "LOGIN")),
            AccessGrant(Self.app, ["ALTER"], on: Self.principal("operators", "SERVER ROLE")),
            AccessGrant(user, ["TAKE OWNERSHIP", "ALTER ANY ROLE"], on: shop), AccessGrant(user, ["CONTROL"], on: Self.principal("staff", "ROLE", in: "shop")),
        ], roles), ["IMPERSONATE ANY LOGIN", "ALTER ANY SERVER ROLE", "IMPERSONATE", "ALTER", "TAKE OWNERSHIP", "ALTER ANY ROLE", "CONTROL"])
    }

    /// Many members of a role are up to three entries with its name: the role
    /// itself, those who have it at once, and the others.
    @Test func theEntriesOfOneRoleAreToldApart() {
        let scope = Self.scope(.postgres(version: 170_000))
        let own = Self.risk(.runsPrograms, Self.team, by: "ALTER SYSTEM")
        let active = Self.risk(.runsPrograms, Self.team, holder: .role(members: 40), by: "ALTER SYSTEM")
        let others = Self.risk(.runsPrograms, Self.team, holder: .role(members: 25), isActive: false, by: "ALTER SYSTEM")
        #expect(Set([own, active, others].map(\.id)).count == 3)
        #expect(AccessReviewText.note(own) == nil)
        #expect(AccessReviewText.note(active) == "Role, accounts in it that can do this at once: 40")
        #expect(AccessReviewText.note(others) == "Role, accounts in it that cannot do this at once: 25")
        #expect(!AccessReviewText.sentence(active, scope: scope).contains("Not at once"))
        #expect(AccessReviewText.sentence(others, scope: scope).hasSuffix("Not at once: these accounts first have to take a role, with SET ROLE or GRANT."))
        // Only PostgreSQL has roles that an account may still grant to itself.
        #expect(AccessReviewText.sentence(others, scope: Self.scope(.mariadb)).hasSuffix("these accounts first have to take a role, with SET ROLE."))
    }

    /// They are looked up by a value, which nothing else compares with the
    /// tables.
    @Test func eachReasonIsTranslated() throws {
        for language in ["en", "vi"] {
            let table = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)))
            for reason in AccessRisk.Reason.allCases {
                let text = table.localizedString(forKey: reason.rawValue, value: "", table: nil)
                #expect(language == "en" ? text == reason.rawValue : !text.isEmpty && text != reason.rawValue, "\(language): \(reason)")
            }
        }
        let risk = Self.risk(.canBecomeAdministrator, path: [Self.security])
        let why = try #require(risk.why(in: Self.scope()))
        #expect(AccessReviewText.why(why.reason).contains("sysadmin"))
    }

    @Test func aDenialIsSaidBesideTheFinding() throws {
        let table = AccessObject(.table, database: "shop", schema: "dbo", name: "customers")
        func summary(denied holder: AccountName, on object: AccessObject) -> AccessReviewSummary {
            AccessReviewSummary(Self.review(
                held: HeldAccess(grants: [HeldGrant(AccessGrant(holder, ["SELECT"], on: object, kind: .denied))]),
                rules: Rules(found: [RiskFinding(kind: .openToEveryone, holder: Self.everyone, privilege: "INSERT, SELECT", object: table)])
            ))
        }
        let denied = summary(denied: Self.everyone, on: table)
        let risk = try #require(denied.found.first?.risks.first)
        #expect(denied.isDenied(risk))
        #expect(AccessReviewText.csv(denied, of: "shop-prod").contains("A DENY exists for this privilege."))
        #expect(!summary(denied: Self.everyone, on: AccessObject(.server)).isDenied(risk))
        #expect(!summary(denied: Self.loader, on: table).isDenied(risk))
    }

    @Test func aFindingSaysThatTheLoginWasNotSeen() throws {
        let user = AccountName("web", database: "shop")
        func summary(isHidden: Bool) -> AccessReviewSummary {
            AccessReviewSummary(Self.review(
                [AccountInfo(user, kind: .databaseUser(orphaned: false), canSignIn: isHidden, hasHiddenLogin: isHidden)],
                rules: Rules(found: [RiskFinding(kind: .canBecomeAdministrator, holder: user, privilege: "TAKE OWNERSHIP")])
            ))
        }
        let hidden = summary(isHidden: true), risk = try #require(hidden.found.first?.risks.first)
        #expect(hidden.hasHiddenLogin(risk) && !summary(isHidden: false).hasHiddenLogin(risk))
        #expect(AccessReviewText.note(risk, hasHiddenLogin: true) == "User, login not seen · In the database “shop”")
        #expect(AccessReviewText.csv(hidden, of: "shop-prod").contains("login not seen"))
        #expect(!AccessReviewText.csv(summary(isHidden: false), of: "shop-prod").contains("login not seen"))
    }

    /// A DENY inside a database is held by the user of the login there.
    @Test func aDenialForTheUserOfALoginIsOneForTheLogin() throws {
        let table = AccessObject(.table, database: "shop", schema: "dbo", name: "customers")
        let user = AccountName("app_user", database: "shop"), other = AccountName("etl_user", database: "shop")
        let guest = AccountName("guest", database: "shop"), owners = AccountName("db_owner", database: "shop")
        func isDenied(_ holder: AccountName, foundBy finder: AccountName) throws -> Bool {
            let summary = AccessReviewSummary(Self.review(
                in: [
                    RoleMembership(Self.app, in: user), RoleMembership(user, in: owners), RoleMembership(Self.loader, in: other),
                    RoleMembership(Self.loader, in: guest),
                ],
                held: HeldAccess(grants: [HeldGrant(AccessGrant(holder, ["SELECT"], on: table, kind: .denied))]),
                rules: Rules(found: [RiskFinding(kind: .canBecomeAdministrator, holder: finder, privilege: "SELECT", object: table)])
            ))
            let risk = try #require(summary.found.first?.risks.first)
            #expect(risk.account == Self.app && !risk.path.contains(user))
            return summary.isDenied(risk)
        }
        for finder in [user, owners] {
            #expect(try isDenied(user, foundBy: finder))
            #expect(try !isDenied(other, foundBy: finder))
            #expect(try !isDenied(guest, foundBy: finder))
        }
    }

    // MARK: When it is read

    @Test func aFailedReadingKeepsTheResultWithItsTime() async {
        let model = AccessReviewModel(), asked = Asked()
        model.use(Self.source(asked) { _ in
            if asked.count > 1 { throw Refused() }
            return Self.shop()
        }, isSamePlace: false)
        model.readIfNeeded()
        await model.check.task?.value
        #expect(model.summary?.review.readAt == Self.day && model.check.failure == nil)

        model.read()
        await model.check.task?.value
        #expect(model.summary?.review.readAt == Self.day)
        #expect(model.check.failure == "The server is not there." && !model.check.isReading)
    }

    /// Without a result the reason stands on the screen, and the same is not
    /// sent again by itself.
    @Test func aFirstReadingThatFailsWaitsForAPerson() async {
        let model = AccessReviewModel(), asked = Asked()
        model.use(Self.source(asked) { _ in throw AccessReadRefused(reader: "app", privilege: "SELECT ON mysql.*") }, isSamePlace: false)
        model.readIfNeeded()
        await model.check.task?.value
        #expect(model.summary == nil)
        #expect(model.check.failure?.contains("SELECT ON mysql.*") == true)
        model.readIfNeeded()
        #expect(asked.count == 1 && !model.check.isReading)
    }

    /// An answer that comes after a stop is nobody's any more, and a stop is
    /// no error.
    @Test func aStoppedReadingKeepsTheResultWithItsTime() async {
        let (answers, answer) = AsyncStream.makeStream(of: Void.self), (entries, entry) = AsyncStream.makeStream(of: Void.self)
        // Not ended by the stop, as a server that goes on with its statement.
        let late = Task.detached { for await _ in answers { break } }
        let model = AccessReviewModel(), asked = Asked()
        model.use(Self.source(asked) { _ in
            guard asked.count > 1 else { return Self.shop() }
            entry.yield()
            await late.value
            return Self.review(readAt: Self.day + 60)
        }, isSamePlace: false)
        model.read()
        await model.check.task?.value
        model.read()
        let second = model.check.task
        for await _ in entries { break }
        #expect(model.check.isReading && asked.count == 2)
        model.stop()
        #expect(!model.check.isReading)
        answer.yield()
        await second?.value
        #expect(model.summary?.review.readAt == Self.day && model.check.failure == nil)
    }

    @Test func aStoppedFirstReadingDoesNotStartAgainByItself() async {
        let model = AccessReviewModel(), asked = Asked()
        model.use(Self.source(asked) { _ in Self.shop() }, isSamePlace: false)
        model.readIfNeeded()
        let first = model.check.task
        // Before the task had its turn.
        model.stop()
        await first?.value
        #expect(!model.check.isReading && asked.count == 0)
        model.readIfNeeded()
        #expect(!model.check.isReading && model.summary == nil)
        model.read()
        #expect(model.check.isReading)
        // The tab was closed, and is opened again.
        model.stop(isByPerson: false)
        #expect(!model.check.isReading)
        model.readIfNeeded()
        #expect(model.check.isReading)
        model.forget()
    }

    @Test func productionIsReadOnlyAfterAPress() async {
        let users = DatabaseUsersModel(), asked = Asked(), place = Self.place()
        let source = Self.users(Self.source(isProduction: true, asked) { _ in Self.shop() }, place: place)
        users.load(from: source)
        await users.waitForReads()
        users.show(.review)
        users.review.reload()
        users.load(from: source)
        await users.waitForReads()
        #expect(asked.count == 0 && users.review.summary == nil)

        users.review.read()
        await users.waitForReads()
        #expect(asked.count == 1 && users.review.summary != nil)
        // "Reload" of the tab is one.
        users.review.reload()
        await users.waitForReads()
        #expect(asked.count == 2)
        // Coming back to the tab is no press.
        users.load(from: source)
        await users.waitForReads()
        users.show(.accounts)
        users.show(.review)
        await users.waitForReads()
        #expect(asked.count == 2)
    }

    /// The same with the source of the workspace: not even a connection is
    /// opened before the press.
    @Test func openingTheReviewOnProductionConnectsNowhere() async throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let config = UserAccessCatalog.config()
        let session = Session(
            id: UUID(), profileID: nil, isProduction: true, config: config, connection: RecordedConnection(matching: .contains, replies: []),
            capabilities: Capabilities(userManagement: true), dialect: PostgresDialect(), driverDisplayName: "PostgreSQL", tunnel: nil,
            recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        vm.session = session
        vm.accountConnections = UserAccessCatalog.connections(
            to: RecordedConnection(matching: .contains, replies: UserAccessCatalog.postgres), named: config.name
        )
        let opened = Asked()
        vm.openReviewConnections = {
            opened.databases.withLock { $0.append(nil) }
            return MetadataConnections(purpose: .monitor, driverType: { _ in ScriptedCatalogDriver.self })
        }
        let users = vm.usersModel
        vm.loadUsers(into: users)
        await users.waitForReads()
        #expect(users.listing != nil && users.review.source != nil)
        users.show(.review)
        vm.loadUsers(into: users)
        users.review.reload()
        await users.waitForReads()
        #expect(opened.count == 0)

        users.review.read()
        await users.waitForReads()
        #expect(opened.count == 1 && !users.review.check.isReading)
    }

    @Test func anotherDatabaseClearsWhatWasRead() async {
        let users = DatabaseUsersModel(), place = Self.place()
        let source = Self.users(Self.source { _ in Self.shop() }, place: place)
        users.load(from: source)
        await users.waitForReads()
        users.show(.review)
        await users.waitForReads()
        #expect(users.review.summary != nil)
        users.load(from: source)
        #expect(users.review.summary != nil)

        var other = source
        other.place.database = "crm"
        users.load(from: other)
        #expect(users.review.summary == nil && users.review.databases.isEmpty)
        await users.waitForReads()
        #expect(users.review.summary != nil && users.subject == .review)

        // An engine that has no review has no such side.
        other.review = nil
        users.load(from: other)
        #expect(users.subject == .accounts && users.review.summary == nil)
        await users.waitForReads()
    }

    /// `USE` on MySQL changes no account, and the reading of the whole server
    /// goes on meanwhile.
    @Test func anotherDatabaseOfMySQLKeepsTheReview() async {
        let users = DatabaseUsersModel(), asked = Asked(), place = Self.place()
        var source = Self.users(Self.source(isOfWholeServer: true, asked) { _ in Self.shop() }, place: place)
        users.load(from: source)
        await users.waitForReads()
        users.show(.review)
        #expect(users.review.check.isReading)
        source.place.database = "crm"
        users.load(from: source)
        #expect(users.review.check.isReading)
        await users.waitForReads()
        source.place.database = "hr"
        users.load(from: source)
        await users.waitForReads()
        #expect(users.review.summary != nil && asked.count == 1)
        // Another connection is another server.
        source.place = Self.place()
        users.load(from: source)
        #expect(users.review.summary == nil)
        await users.waitForReads()
    }

    /// Also when the change came while it was being read.
    @Test func aChangeOfAnAccountMakesTheReviewOutdated() async {
        let (entries, entry) = AsyncStream.makeStream(of: Void.self), (answers, answer) = AsyncStream.makeStream(of: Void.self)
        let model = AccessReviewModel()
        model.accountsWereChanged()
        model.use(Self.source { _ in
            entry.yield()
            for await _ in answers { break }
            return Self.shop()
        }, isSamePlace: false)
        model.read()
        for await _ in entries { break }
        #expect(!model.isOutdated)
        model.accountsWereChanged()
        answer.yield()
        await model.check.task?.value
        #expect(model.summary != nil && model.isOutdated)

        model.use(Self.source { _ in Self.shop() }, isSamePlace: true)
        model.read()
        await model.check.task?.value
        #expect(!model.isOutdated)
        model.accountsWereChanged()
        #expect(model.isOutdated)
        model.use(Self.source { _ in throw Refused() }, isSamePlace: true)
        model.read()
        await model.check.task?.value
        #expect(model.isOutdated)
    }

    @Test(arguments: [false, true])
    func aChosenDatabaseIsReadInPlaceOfTheOther(isProduction: Bool) async {
        let model = AccessReviewModel(), asked = Asked()
        model.use(Self.source(isProduction: isProduction, asked) { Self.shop(database: $0 ?? "shop") }, isSamePlace: false)
        model.read()
        await model.check.task?.value
        #expect(model.databases == ["crm", "hr", "sales", "shop"])

        model.choose("crm")
        #expect(model.summary == nil && model.database == "crm" && model.databases.count == 4)
        #expect(model.check.isReading == !isProduction)
        if isProduction { model.read() }
        await model.check.task?.value
        #expect(asked.databases.withLock { $0 } == [nil, "crm"])
        #expect(model.summary?.review.listing.scope.database == "crm")
    }

    // MARK: The list

    @Test func aFindingOpensItsAccount() async throws {
        let users = DatabaseUsersModel()
        users.load(from: Self.users(Self.source { _ in Self.shop() }, place: Self.place()))
        await users.waitForReads()
        users.show(.review)
        await users.waitForReads()
        #expect(users.canOpen(Self.loader))
        #expect(!users.canOpen(Self.everyone) && !users.canOpen(AccountName("ann", database: "crm")))
        users.open(Self.loader)
        #expect(users.subject == .accounts && users.selection == Self.loader)
        await users.waitForReads()
    }

    /// The way back leads to the row that was left.
    @Test func theFindingStaysSelectedWhileItsAccountIsOpen() async throws {
        let users = DatabaseUsersModel()
        users.load(from: Self.users(Self.source { _ in Self.shop() }, place: Self.place()))
        await users.waitForReads()
        users.show(.review)
        await users.waitForReads()
        let risk = try #require(users.review.summary?.found.first { $0.kind == .canBecomeAdministrator }?.risks.first)
        users.open(risk)
        #expect(users.subject == .accounts && users.selection == Self.loader)
        await users.waitForReads()
        users.show(.review)
        #expect(users.review.selection == .risk(risk.id) && users.review.rows.contains(.risk(risk.id)))
        await users.waitForReads()
    }

    @Test func onlyWhatCanBeChangedHasActions() async {
        let fixed = AccountInfo(Self.security, kind: .role, canSignIn: false, isPermanent: true)
        let users = DatabaseUsersModel()
        users.load(from: Self.users(
            nil, place: Self.place(), accounts: [AccountInfo(Self.loader), AccountInfo(Self.team, kind: .role, canSignIn: false), fixed]
        ))
        await users.waitForReads()
        #expect(users.actionable(Self.risk(.emptyPassword, Self.loader))?.name == Self.loader)
        #expect(users.actionable(Self.risk(.runsPrograms, Self.team, holder: .role(members: 40)))?.name == Self.team)
        // The server keeps its own roles.
        #expect(users.actionable(Self.risk(.runsPrograms, Self.security, holder: .role(members: 40))) == nil)
        #expect(users.actionable(Self.risk(.openToEveryone, Self.loader, holder: .everyone)) == nil)
        #expect(users.actionable(Self.risk(.emptyPassword, AccountName("ann", database: "crm"))) == nil)
        await users.waitForReads()
    }

    @Test func groupsFoldAndLongOnesAreCut() async throws {
        let model = AccessReviewModel()
        model.use(Self.source { _ in Self.shop(loaders: 1_000) }, isSamePlace: false)
        model.read()
        await model.check.task?.value
        let found = try #require(model.summary?.found.first { $0.kind == .neverExpires })
        #expect(found.risks.count == 1_000 && model.shown(found).count == AccessReviewModel.firstRows)
        #expect(model.rows.first == .kind(.canBecomeAdministrator) && model.rows.last == .nothingFound)
        #expect(!model.isOpen(.nothingFound))

        model.selection = .all(.neverExpires)
        model.showAll(.neverExpires)
        #expect(model.shown(found).count == 1_000)
        #expect(model.selection == .risk(found.risks[AccessReviewModel.firstRows].id))
        #expect(model.heading(of: .risk(found.risks[0].id)) == .kind(.neverExpires))
        // The selected row goes with its group.
        model.setOpen(.kind(.neverExpires), false)
        #expect(model.selection == .kind(.neverExpires))
    }

    @Test func aLongListIsFilteredByName() async throws {
        let model = AccessReviewModel()
        model.use(Self.source { _ in Self.shop(loaders: 1_000) }, isSamePlace: false)
        model.read()
        await model.check.task?.value
        let summary = try #require(model.summary), all = model.rows
        #expect(model.canFilter && !model.isFiltering && model.found.count == summary.found.count)

        // Beyond the rows that are cut, and in a group that is closed.
        model.setOpen(.kind(.neverExpires), false)
        model.selection = .kind(.canBecomeAdministrator)
        model.typed = "WORKER 77"
        let shown = model.found.flatMap(\.risks), names = shown.filter { $0.holder != .everyone }.map(\.account.name)
        #expect(names.count == 11 && names.allSatisfy { $0.hasPrefix("worker_77") })
        // What every account can do, this one can do too.
        #expect(shown.count == 12 && shown.last?.kind == .neverExpires && shown.contains { $0.kind == .openToEveryone })
        #expect(model.isOpen(.kind(.neverExpires)) && model.selection == nil)
        #expect(AccessReviewText.filtered(model.found, of: summary)
            == "Findings shown: 12 of \(summary.review.risks.count.formatted()). Those about every account stay in the list.")
        // A heading says how much of its group is left, if not all.
        for found in model.found {
            let whole = try #require(summary.found.first { $0.kind == found.kind }), isWhole = whole.risks.count == found.risks.count
            let note = AccessReviewText.count(found, of: whole, on: .sqlServer)
            #expect(note == (isWhole ? AccessReviewText.count(found, on: .sqlServer) : "\(found.risks.count.formatted()) of \(whole.risks.count.formatted())"))
            #expect(isWhole == (found.kind == .openToEveryone))
        }
        // What was not checked holds for every account.
        #expect(model.rows.suffix(summary.unchecked.count + 1) == all.suffix(summary.unchecked.count + 1))
        // The record is of the whole.
        #expect(AccessReviewText.csv(summary, of: "shop-prod").contains("worker_500"))

        model.typed = "nobody"
        #expect(model.found.map(\.kind) == [.openToEveryone])
        #expect(AccessReviewText.filtered(model.found, of: summary)
            == "Only findings about every account are left. They hold for this name too.")
        #expect(AccessReviewText.filtered([], of: summary) == "No finding is about this name.")
        // What was asked for in the short list does not stay for the long one.
        model.typed = "worker"
        model.showAll(.neverExpires)
        model.typed = "  "
        #expect(!model.isFiltering && model.found.count == summary.found.count && !model.isOpen(.kind(.neverExpires)))
        let long = try #require(model.found.first { $0.kind == .neverExpires })
        #expect(model.shown(long).count == AccessReviewModel.firstRows)
        model.typed = "worker"
        model.forget()
        #expect(model.typed.isEmpty && model.found.isEmpty && !model.canFilter)
    }

    /// The line above the list says that it stays, so it is not among the rows
    /// that are cut.
    @Test func whatIsAboutEveryAccountIsNotCut() async throws {
        let workers = (0..<AccessReviewModel.firstRows + 5).map { AccountName("worker_\($0)") }
        let review = Self.review(workers.map { AccountInfo($0) }, rules: Rules(found: (workers + [Self.everyone]).map {
            RiskFinding(kind: .changesAccounts, holder: $0, privilege: "ALTER ANY LOGIN", object: .server)
        }))
        let model = AccessReviewModel()
        model.use(Self.source { _ in review }, isSamePlace: false)
        model.read()
        await model.check.task?.value
        model.typed = "worker"
        let found = try #require(model.found.first { $0.kind == .changesAccounts })
        #expect(found.risks.count == workers.count + 1 && model.shown(found).count == AccessReviewModel.firstRows)
        #expect(model.shown(found).first?.account == Self.everyone)
    }

    /// Who looks for an account also sees what comes to it by a role.
    @Test func theFilterFindsTheWayAndTheMembers() async throws {
        let byRole = AccessReviewModel(), large = AccessReviewModel()
        byRole.use(Self.source { _ in Self.shop() }, isSamePlace: false)
        large.use(Self.source { _ in Self.largeRole() }, isSamePlace: false)
        for model in [byRole, large] {
            model.read()
            await model.check.task?.value
        }
        #expect(!byRole.canFilter)
        byRole.typed = "securityadmin"
        #expect(byRole.found.flatMap(\.risks).map(\.account) == [Self.loader, Self.everyone])
        large.typed = "report_31"
        #expect(large.found.flatMap(\.risks).map(\.account) == [Self.team])
        let summary = try #require(large.summary)
        #expect(AccessReviewText.filtered(large.found, of: summary).hasSuffix("A role with many accounts is listed when one of them matches."))
    }

    // MARK: What leaves the screen

    @Test func theRecordBeginsWithWhatWasNotChecked() throws {
        let review = Self.review(
            [AccountInfo(AccountName("=cmd()"), isAdministrator: true)], scope: Self.scope(missing: "VIEW ANY DEFINITION")
        )
        let lines = AccessReviewText.csv(AccessReviewSummary(review), of: "shop-prod").split(whereSeparator: \.isNewline)
        try #require(lines.count > 4)
        #expect(lines[0].hasPrefix("Rule,User,Result,Note,Database,Read at"))
        #expect(lines[1].hasPrefix("Connection,app,shop-prod,Read with this account"))
        #expect(lines[2].hasPrefix("Not checked,") && lines[2].contains("does not see every account"))
        #expect(lines[3].contains("not for every one"))
        #expect(lines[4].hasPrefix("Missing right: VIEW ANY DEFINITION,"))
        #expect(lines.contains { $0.contains("'=cmd()") && $0.contains("Has every right on the server.") })
    }

    @Test func theRecordGivesTheReasonOfAFinding() {
        let all = AccessReviewText.csv(AccessReviewSummary(Self.shop()), of: "shop-prod")
        #expect(all.contains("Microsoft says to treat this role as equivalent to sysadmin."))
    }

    /// Names that only the review has, in every place that can hold one.
    @Test func theAssistantGetsNothingOfTheReview() async {
        let hidden = AccountName("zq_loader"), role = AccountName("zq_role")
        let review = Self.review(
            [AccountInfo(hidden), AccountInfo(role, kind: .role, canSignIn: false)], in: [RoleMembership(hidden, in: role)],
            held: HeldAccess(gaps: [AccessGap(.database("zq_db"), .notChosen)]),
            rules: Rules(found: [RiskFinding(
                kind: .canBecomeAdministrator, holder: role, privilege: "IMPERSONATE", object: AccessObject(.principal, name: "zq_boss")
            )])
        )
        let users = DatabaseUsersModel()
        users.load(from: Self.users(Self.source { _ in review }, place: Self.place()))
        await users.waitForReads()
        users.show(.review)
        await users.waitForReads()
        #expect(users.review.summary?.found.isEmpty == false)
        let reader = TabReader(names: [], language: .sql(.sqlserver), access: TabAccess(givesRows: true, keepsOwnText: true))
        let said = TabFacts(users: users, reader).part(limit: 200_000).text
        #expect(said.contains("etl_loader") && !said.contains("zq_"), "\(said)")
    }

    // MARK: Pictures

    /// A role with 40 members, too many to list, and passwords without an end,
    /// as on most servers of PostgreSQL.
    private nonisolated static func largeRole() -> AccessReview {
        let members = (1...40).map { AccountName("report_\($0)") }
        let accounts = [AccountInfo(app), AccountInfo(AccountName("sa"), isAdministrator: true), AccountInfo(team, kind: .role, canSignIn: false)]
        return review(
            accounts + members.map { AccountInfo($0) }, in: members.map { RoleMembership($0, in: team) },
            held: HeldAccess(
                signIn: [SignInFacts(app, expiry: .never)],
                gaps: [AccessGap(.database("crm"), .notChosen), AccessGap(.signInRules, .notRead), AccessGap(.otherKinds, .notRead)]
            ),
            rules: Rules(found: [RiskFinding(kind: .reachesFiles, holder: team, privilege: "REPLICATION")]),
            scope: scope(.postgres(version: 170_000))
        )
    }

    /// Its note is about the accounts in it, and its button drops it.
    @Test func aLargeRoleIsOneFinding() throws {
        let summary = AccessReviewSummary(Self.largeRole())
        let found = try #require(summary.found.first { $0.kind == .reachesFiles })
        #expect(found.risks.map(\.account) == [Self.team] && found.risks.map(\.holder) == [.role(members: 40)])
    }

    private nonisolated static func fewRights() -> AccessReview {
        review(
            held: HeldAccess(gaps: [AccessGap(.programs, .reason(.missingRight("VIEW SERVER STATE"))), AccessGap(.otherKinds, .notRead)]),
            scope: scope(missing: "VIEW ANY DEFINITION")
        )
    }

    private func view(_ model: DatabaseUsersModel, driver: DriverID = .sqlserver) -> some View {
        UserManagementView(
            session: nil, model: model, driver: driver, grantOptions: [], tables: [], onReload: {}, onDrop: { _ in nil },
            passwordChange: { _, _ in nil }, accessChange: { _, _ in nil }, designPreview: { _ in [] }, designRejection: { _ in nil },
            onCreate: { _ in nil }, onClose: {}
        )
    }

    private func shown(_ source: AccessReviewSource, more: [AccountInfo] = []) async -> DatabaseUsersModel {
        let users = DatabaseUsersModel()
        users.load(from: Self.users(source, place: Self.place(), accounts: Self.listed + more))
        await users.waitForReads()
        users.show(.review)
        await users.waitForReads()
        return users
    }

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let wide = CGSize(width: 980, height: 760)
        let full = await shown(Self.source { _ in Self.shop() })
        try await ViewSnapshot.write("users-review-wide", size: wide, view(full))
        try await ViewSnapshot.write("users-review-narrow", size: CGSize(width: 480, height: 760), view(full))
        let role = await shown(Self.source { _ in Self.largeRole() }, more: [AccountInfo(Self.team, kind: .role, canSignIn: false)])
        try await ViewSnapshot.write("users-review-narrow-postgres", size: CGSize(width: 480, height: 760), view(role, driver: .postgres))
        try await ViewSnapshot.write("users-review-role", size: wide, looks: [.light], view(role, driver: .postgres))
        full.review.setOpen(.nothingFound, true)
        full.review.setOpen(.kind(.administrator), false)
        try await ViewSnapshot.write("users-review-open", size: CGSize(width: 980, height: 1_000), looks: [.light], view(full))

        let few = await shown(Self.source { _ in Self.fewRights() })
        try await ViewSnapshot.write("users-review-few-rights", size: wide, looks: [.light], view(few))
        let many = await shown(Self.source { _ in Self.shop(loaders: 1_000) })
        many.review.showAll(.neverExpires)
        try await ViewSnapshot.write("users-review-many", size: wide, looks: [.light], view(many))
        many.review.typed = "worker_77"
        try await ViewSnapshot.write("users-review-filtered", size: wide, looks: [.light], view(many))
        let production = await shown(Self.source(isProduction: true) { _ in Self.shop() })
        try await ViewSnapshot.write("users-review-production", size: CGSize(width: 980, height: 520), view(production))
        let failed = await shown(Self.source { _ in throw Refused() })
        let web = AccountInfo(AccountName("web", database: "shop"), kind: .databaseUser(orphaned: false), hasHiddenLogin: true)
        let shop = AccessObject(.database, database: "shop")
        let urgent = await shown(Self.source { _ in
            Self.review(
                Self.listed + [web],
                held: HeldAccess(
                    signIn: Self.listed.map { SignInFacts($0.name, hasEmptyPassword: true, expiry: .never) },
                    gaps: [AccessGap(.otherKinds, .notRead)]
                ),
                rules: Rules(found: [
                    RiskFinding(kind: .canBecomeAdministrator, holder: web.name, privilege: "TAKE OWNERSHIP", object: shop, reach: shop),
                ])
            )
        }, more: [web])
        urgent.review.accountsWereChanged()
        try await ViewSnapshot.write("users-review-urgent", size: wide, looks: [.light], view(urgent))
        try await ViewSnapshot.write("users-review-failed", size: CGSize(width: 600, height: 520), looks: [.light], view(failed))
    }
}
