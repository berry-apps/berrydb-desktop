import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import Foundation
import Testing

@testable import BerryCore

/// Which finding has a statement that ends it, and why another has none. The
/// statements are those of the dialects.
@Suite("Taking a risky privilege away")
struct AccessRemedyTests {
    private typealias Kind = AccessRisk.Kind

    private static let mysql = AccessScope.Product.mysql(matchesWildcards: true), revoking = AccessScope.Product.mysql(matchesWildcards: false)
    private static let postgres = AccessScope.Product.postgres(version: 170_000)
    private static let app = AccountName("app"), boss = AccountName("boss"), team = AccountName("team")
    private static let user = AccountName("app", database: "shop"), staff = AccountName("staff", database: "shop")
    private static let owners = AccountName("db_owner", database: "shop"), sysadmin = AccountName("sysadmin")
    private static let shop = AccessObject(.database, database: "shop")

    /// The name as the engine has it.
    private static func at(_ name: AccountName, _ product: AccessScope.Product) -> AccountName {
        isMySQL(product) ? AccountName(name.name, host: "%") : name
    }

    private static func isMySQL(_ product: AccessScope.Product) -> Bool { product == .mariadb || product == mysql || product == revoking }

    private static func role(_ name: AccountName, isFixed: Bool = false) -> AccountInfo {
        AccountInfo(name, kind: .role, canSignIn: false, isSystem: isFixed, isPermanent: isFixed)
    }

    private static func everyone(_ product: AccessScope.Product) -> [AccountName] {
        switch product {
        case .postgres: [AccountName("PUBLIC", isEveryone: true)]
        case .mysql, .azureSQLDatabase: []
        case .mariadb: [AccountName("PUBLIC", host: "", isEveryone: true)]
        case .sqlServer: [AccountName("public", isEveryone: true)]
        }
    }

    private static func dialect(_ product: AccessScope.Product) -> any AccessRevoking {
        switch product {
        case .postgres: PostgresDialect()
        case .mysql, .mariadb: MySQLDialect()
        case .sqlServer, .azureSQLDatabase: SQLServerDialect()
        }
    }

    /// `boss` reads and is an administrator, `app` and `team` are an account
    /// and a role.
    private static func review(
        _ grants: [AccessGrant] = [], in memberships: [RoleMembership] = [], on product: AccessScope.Product, held: HeldAccess = HeldAccess(),
        more: [AccountInfo] = [], reader: AccountName? = nil, isBossAdministrator: Bool = true
    ) -> AccessReview {
        var held = held
        held.grants += grants.map { HeldGrant($0) }
        let scope = AccessScope(
            reader: reader ?? at(boss, product), database: isMySQL(product) ? nil : "shop", everyone: everyone(product), product: product
        )
        let accounts = [
            AccountInfo(at(app, product)), AccountInfo(at(boss, product), isAdministrator: isBossAdministrator), role(at(team, product)),
        ]
        return AccessReview(
            listing: AccountListing(scope: scope, accounts: accounts + more), memberships: memberships, held: held,
            rules: dialect(product).accessRules, readAt: Date(timeIntervalSince1970: 0)
        )
    }

    /// Of the first finding of `kind` about `account`.
    private static func remedy(_ kind: Kind, of account: AccountName? = nil, in review: AccessReview) throws -> AccessRemedy? {
        let product = review.listing.scope.product, name = account ?? at(app, product)
        let risk = try #require(review.risks.first { $0.kind == kind && $0.account == name }, "\(product)")
        return review.remedy(for: risk, dialect: dialect(product))
    }

    // MARK: Its own and by a role

    /// A privilege that is a risk on each engine, with the statement for the
    /// holder `%`.
    private static let own: [(AccessScope.Product, String, Kind, AccessObject, String)] = [
        (postgres, "CREATEROLE", .changesAccounts, .server, #"ALTER ROLE "%" WITH NOCREATEROLE"#),
        (mysql, "FILE", .reachesFiles, .server, "REVOKE FILE ON *.* FROM `%`@`%`"),
        (.mariadb, "FILE", .reachesFiles, .server, "REVOKE FILE ON *.* FROM `%`@`%`"),
        (.sqlServer, "ALTER ANY LOGIN", .changesAccounts, .server, "REVOKE ALTER ANY LOGIN FROM [%]"),
    ]

    private static func filled(_ statement: String, _ holder: String) -> String {
        statement.replacingOccurrences(of: "`%`@", with: "`\(holder)`@").replacingOccurrences(of: "\"%\"", with: "\"\(holder)\"")
            .replacingOccurrences(of: "[%]", with: "[\(holder)]")
    }

    @Test func whatAnAccountHoldsItselfIsTakenFromIt() throws {
        for (product, privilege, kind, object, statement) in Self.own {
            let review = Self.review([AccessGrant(Self.at(Self.app, product), [privilege], on: object)], on: product)
            let found = try Self.remedy(kind, in: review)
            let start = product == .sqlServer ? ["USE [master]"] : []
            #expect(found == .statements(start + [Self.filled(statement, "app")], losing: .nobodyElse), "\(product)")
        }
    }

    /// The role loses it, and with it all that are in it.
    @Test func whatARoleHoldsIsTakenFromTheRole() throws {
        for (product, privilege, kind, object, statement) in Self.own {
            let role = Self.at(Self.team, product)
            let review = Self.review(
                [AccessGrant(role, [privilege], on: object)], in: [RoleMembership(Self.at(Self.app, product), in: role)], on: product
            )
            let found = try Self.remedy(kind, in: review)
            let start = product == .sqlServer ? ["USE [master]"] : []
            #expect(found == .statements(start + [Self.filled(statement, "team")], losing: .members(of: role)), "\(product)")
        }
    }

    @Test func oneStatementDoesNotEndTwoWays() throws {
        for (product, privilege, kind, object, _) in Self.own {
            let role = Self.at(Self.team, product), account = Self.at(Self.app, product)
            let review = Self.review(
                [AccessGrant(role, [privilege], on: object), AccessGrant(account, [privilege], on: object)],
                in: [RoleMembership(account, in: role)], on: product
            )
            #expect(try Self.remedy(kind, in: review) == .refused(.severalWays), "\(product)")
        }
    }

    /// Someone else can be behind an account that signs in and has members.
    @Test(arguments: [postgres, mysql])
    func anotherAccountThatSignsInKeepsWhatItHas(product: AccessScope.Product) throws {
        let ann = Self.at(AccountName("ann"), product)
        let isPostgres = product == Self.postgres
        let review = Self.review(
            [AccessGrant(ann, [isPostgres ? "REPLICATION" : "FILE"], on: .server)], in: [RoleMembership(Self.at(Self.app, product), in: ann)],
            on: product, more: [AccountInfo(ann)]
        )
        #expect(try Self.remedy(.reachesFiles, in: review) == .refused(.otherAccount))
    }

    /// The names are quoted as in every other statement.
    @Test func aNameCannotLeaveItsQuotes() throws {
        let odd = AccountName(#"o"d]d`"#)
        let postgres = Self.review([AccessGrant(odd, ["REPLICATION"], on: .server)], on: Self.postgres, more: [AccountInfo(odd)])
        #expect(try Self.remedy(.reachesFiles, of: odd, in: postgres) == .statements([#"ALTER ROLE "o""d]d`" WITH NOREPLICATION"#], losing: .nobodyElse))
        let server = Self.review([AccessGrant(odd, ["ADMINISTER BULK OPERATIONS"], on: .server)], on: .sqlServer, more: [AccountInfo(odd)])
        #expect(try Self.remedy(.reachesFiles, of: odd, in: server)
            == .statements(["USE [master]", #"REVOKE ADMINISTER BULK OPERATIONS FROM [o"d]]d`]"#], losing: .nobodyElse))
    }

    // MARK: Fixed and predefined roles

    @Test func aMemberLeavesAPredefinedRole() throws {
        let files = AccountName("pg_read_server_files")
        func found(
            _ membership: RoleMembership, by giver: RoleMembership.Giver? = .one(Self.boss), held: HeldAccess = HeldAccess(), version: Int = 170_000
        ) throws -> AccessRemedy? {
            var given = membership
            given.giver = giver
            return try Self.remedy(.reachesFiles, in: Self.review(
                in: [given], on: .postgres(version: version), held: held, more: [Self.role(files, isFixed: true)]
            ))
        }
        let plain = RoleMembership(Self.app, in: files, allowsSetRole: true)
        #expect(try found(plain) == .statements(
            [#"REVOKE "pg_read_server_files" FROM "app" GRANTED BY "boss""#], losing: .nobodyElse, leaving: files
        ))
        // From version 16 on one statement leaves what another role gave.
        #expect(try found(plain, by: .several) == .refused(.severalStatements))
        #expect(try found(plain, by: nil) == .refused(.unclear))
        let handedOn = RoleMembership(Self.app, in: files, isGrantable: true, allowsSetRole: true)
        #expect(try found(handedOn) == .refused(.passedOn))
        let again = RoleMembership(Self.app, in: files, isActive: false, isGrantable: true, allowsSetRole: false)
        #expect(try found(plain, held: HeldAccess(grantableRoles: [again])) == .refused(.unclear))
        // Before, nothing rests on the membership, and there is one of it.
        #expect(try found(RoleMembership(Self.app, in: files, isGrantable: true), by: nil, version: 150_000)
            == .statements([#"REVOKE "pg_read_server_files" FROM "app""#], losing: .nobodyElse, leaving: files))
    }

    /// The role of a person is in the predefined one.
    @Test func aRoleLeavesAPredefinedRole() throws {
        let files = AccountName("pg_read_server_files")
        var memberships = [RoleMembership(Self.app, in: Self.team), RoleMembership(Self.team, in: files)]
        memberships[1].giver = .one(Self.boss)
        let review = Self.review(in: memberships, on: Self.postgres, more: [Self.role(files, isFixed: true)])
        #expect(try Self.remedy(.reachesFiles, in: review)
            == .statements([#"REVOKE "pg_read_server_files" FROM "team" GRANTED BY "boss""#], losing: .members(of: Self.team), leaving: files))
        let twice = Self.review(in: memberships + [RoleMembership(Self.app, in: files)], on: Self.postgres, more: [Self.role(files, isFixed: true)])
        #expect(try Self.remedy(.reachesFiles, in: twice) == .refused(.severalWays))
    }

    /// What a person granted to such a role is a small part of what its
    /// members have by it. `pg_database_owner` cannot be left at all.
    @Test func aGrantToAPredefinedRoleTakesNobodyOutOfIt() throws {
        let object = AccessObject(.routine, database: "shop", schema: "pg_catalog", name: "pg_read_file", column: "(text)")
        for (name, refusal) in [("pg_monitor", AccessRemedy.Refusal.wholeRole), ("pg_database_owner", .ownsObject)] {
            let role = AccountName(name)
            let review = Self.review(
                [AccessGrant(role, ["EXECUTE"], on: object)], in: [RoleMembership(Self.app, in: role)], on: Self.postgres,
                more: [Self.role(role, isFixed: true)]
            )
            #expect(try Self.remedy(.reachesFiles, in: review) == .refused(refusal), "\(name)")
        }
    }

    /// The role itself is one finding, and one of its privileges another,
    /// which is no reason to lose the rest.
    @Test func aLoginLeavesAFixedRole() throws {
        let security = AccountName("securityadmin"), more = [Self.role(security, isFixed: true)]
        let review = Self.review(
            [AccessGrant(security, ["ALTER ANY LOGIN"], on: .server)], in: [RoleMembership(Self.app, in: security)], on: .sqlServer, more: more
        )
        #expect(try Self.remedy(.canBecomeAdministrator, in: review) == .statements(
            ["USE [master]", "ALTER SERVER ROLE [securityadmin] DROP MEMBER [app]"], losing: .nobodyElse, leaving: security
        ))
        #expect(try Self.remedy(.changesAccounts, in: review) == .refused(.wholeRole))
    }

    /// The user of a login is the login itself. Azure SQL Database has no USE.
    @Test func aUserLeavesTheRoleOfItsDatabase() throws {
        let grants = [AccessGrant(Self.owners, ["CONTROL"], on: Self.shop)], more = [Self.role(Self.owners, isFixed: true)]
        let sql = "ALTER ROLE [db_owner] DROP MEMBER [app]"
        let server = Self.review(
            grants, in: [RoleMembership(Self.app, in: Self.user), RoleMembership(Self.user, in: Self.owners)], on: .sqlServer, more: more
        )
        #expect(try Self.remedy(.administrator, in: server) == .statements(["USE [shop]", sql], losing: .nobodyElse, leaving: Self.owners))

        let dbo = AccountName("dbo", database: "shop")
        let azure = Self.review(
            grants, in: [RoleMembership(Self.user, in: Self.owners)], on: .azureSQLDatabase,
            held: HeldAccess(gaps: [AccessGap(.accounts, .keptIn(database: "master"))]), more: more + [AccountInfo(Self.user)], reader: dbo
        )
        #expect(try Self.remedy(.administrator, of: Self.user, in: azure)
            == .statements([sql], losing: .nobodyElse, database: "shop", leaving: Self.owners))
    }

    /// The owner of the database is its `dbo`.
    @Test func whatComesWithOwningStays() throws {
        let dbo = AccountName("dbo", database: "shop")
        let database = Self.review(
            [AccessGrant(dbo, [], on: Self.shop, kind: .owned), AccessGrant(Self.owners, ["CONTROL"], on: Self.shop)],
            in: [RoleMembership(Self.app, in: dbo), RoleMembership(dbo, in: Self.owners)], on: .sqlServer, more: [Self.role(Self.owners, isFixed: true)]
        )
        #expect(try Self.remedy(.administrator, in: database) == .refused(.ownsObject))
    }

    // MARK: Grantors, grant option and denials

    @Test func aStatementThatOthersCouldFeelIsNotGiven() throws {
        let schema = AccessObject(.principal, name: "boss", classWord: "LOGIN")
        func found(_ grant: AccessGrant, held: HeldAccess = HeldAccess()) throws -> AccessRemedy? {
            try Self.remedy(.canBecomeAdministrator, in: Self.review([grant], on: .sqlServer, held: held))
        }
        let grant = AccessGrant(Self.app, ["IMPERSONATE"], on: schema)
        #expect(try found(grant) == .statements(["USE [master]", "REVOKE IMPERSONATE ON LOGIN::[boss] FROM [app]"], losing: .nobodyElse))
        var handedOn = grant
        handedOn.isGrantable = true
        #expect(try found(handedOn) == .refused(.passedOn))
        // Two privileges that lead to the same.
        #expect(try found(AccessGrant(Self.app, ["CONTROL", "IMPERSONATE"], on: schema)) == .refused(.severalWays))

        var other = HeldAccess()
        other.givenByOthers = [AccessGrant(Self.app, ["IMPERSONATE"], on: schema, grantor: AccountName("ann"))]
        #expect(try found(grant, held: other) == .refused(.givenByOther))
        let denial = AccessGrant(Self.app, ["IMPERSONATE"], on: schema, kind: .denied)
        #expect(try found(grant, held: HeldAccess(grants: [HeldGrant(denial)])) == .refused(.hasDenial))
    }

    /// The grant option is a right of its own on MySQL, and nothing rests on
    /// the grant.
    @Test func onMySQLTheGrantOptionStopsNothing() throws {
        let app = Self.at(Self.app, Self.mysql)
        let review = Self.review([AccessGrant(app, ["FILE"], on: .server, isGrantable: true)], on: Self.mysql)
        #expect(try Self.remedy(.reachesFiles, in: review) == .statements(["REVOKE FILE ON *.* FROM `app`@`%`"], losing: .nobodyElse))
    }

    // MARK: Functions, settings and tables of the system

    @Test func aFunctionThatOpensFilesIsNamedWithItsArguments() throws {
        let object = AccessObject(.routine, database: "shop", schema: "pg_catalog", name: "pg_read_file", column: "(text)")
        let own = Self.review([AccessGrant(Self.app, ["EXECUTE"], on: object)], on: Self.postgres)
        #expect(try Self.remedy(.reachesFiles, in: own)
            == .statements([#"REVOKE EXECUTE ON ROUTINE "pg_catalog"."pg_read_file"(text) FROM "app""#], losing: .nobodyElse, database: "shop"))
        let given = Self.review([AccessGrant(Self.app, ["EXECUTE"], on: object, grantor: AccountName("ann"))], on: Self.postgres)
        #expect(try Self.remedy(.reachesFiles, in: given) == .refused(.givenByOther))
    }

    @Test func aSettingIsNamedAsOne() throws {
        let object = AccessObject(.server, name: "archive_command", classWord: "PARAMETER")
        let review = Self.review([AccessGrant(Self.app, ["ALTER SYSTEM", "SET"], on: object)], on: Self.postgres)
        #expect(try Self.remedy(.runsPrograms, in: review)
            == .statements([#"REVOKE ALTER SYSTEM ON PARAMETER "archive_command" FROM "app""#], losing: .nobodyElse))
    }

    /// The review does not read who gave these.
    @Test func aTableOfTheSystemIsUnclear() throws {
        let object = AccessObject(.table, database: "shop", schema: "pg_catalog", name: "pg_authid")
        let review = Self.review([AccessGrant(Self.app, ["SELECT"], on: object)], on: Self.postgres)
        #expect(try Self.remedy(.canBecomeAdministrator, in: review) == .refused(.unclear))
    }

    // MARK: Everybody

    @Test func whatIsOpenToAllIsTakenFromAll() throws {
        let everyone = Self.everyone(Self.postgres)[0], place = AccessObject(.schema, database: "shop", schema: "public")
        let review = Self.review([AccessGrant(everyone, ["CREATE", "USAGE"], on: place)], on: Self.postgres)
        #expect(try Self.remedy(.openToEveryone, of: everyone, in: review)
            == .statements([#"REVOKE CREATE ON SCHEMA "public" FROM PUBLIC"#], losing: .everyone, database: "shop"))
        // This one names the database itself.
        let onDatabase = Self.review([AccessGrant(everyone, ["CREATE"], on: Self.shop)], on: Self.postgres)
        #expect(try Self.remedy(.openToEveryone, of: everyone, in: onDatabase)
            == .statements([#"REVOKE CREATE ON DATABASE "shop" FROM PUBLIC"#], losing: .everyone))

        let counted = HeldGrant(
            AccessGrant(everyone, ["INSERT"], on: AccessObject(.table, database: "shop", schema: "sales")), count: 3, example: "bills"
        )
        let many = Self.review(on: Self.postgres, held: HeldAccess(grants: [counted]))
        #expect(try Self.remedy(.openToEveryone, of: everyone, in: many) == .refused(.counted))
    }

    /// The server lists PUBLIC among its accounts once it holds something.
    @Test func whatPublicOfMariaDBHoldsIsTakenFromIt() throws {
        let everyone = Self.everyone(.mariadb)[0], inner = AccountName("inner", host: "")
        for kind in [AccountInfo.Kind.password, .role] {
            let more = [AccountInfo(everyone, kind: kind, canSignIn: false, isPermanent: true), Self.role(inner)]
            func found(in memberships: [RoleMembership] = []) throws -> AccessRemedy? {
                try Self.remedy(.reachesFiles, of: everyone, in: Self.review(
                    [AccessGrant(everyone, ["FILE"], on: .server)], in: memberships, on: .mariadb, more: more
                ))
            }
            #expect(try found() == .statements(["REVOKE FILE ON *.* FROM PUBLIC"], losing: .everyone))
            // It can come from the role that everybody has.
            #expect(try found(in: [RoleMembership(everyone, in: inner)]) == .refused(.unclear))
        }
    }

    /// Without CONNECT a login without a user of its own gets in no more.
    @Test func guestsAreNotLockedOut() throws {
        let guest = AccountName("guest", database: "shop")
        let review = Self.review([AccessGrant(guest, ["CONNECT"], on: Self.shop)], on: .sqlServer)
        var shown = guest
        shown.isEveryone = true
        #expect(try Self.remedy(.openToEveryone, of: shown, in: review) == .refused(.opensDatabase))
    }

    /// Those that are there keep what they have. Without a schema it is about
    /// the open database, which the statement does not name.
    @Test func laterTablesAreClosedForOneMaker() throws {
        let everyone = Self.everyone(Self.postgres)[0]
        func found(_ makers: AccountName..., schema: String? = "sales") throws -> AccessRemedy? {
            let later = makers.map { LaterGrant(maker: $0, schema: schema, holder: everyone, privileges: ["INSERT", "SELECT"]) }
            return try Self.remedy(.openToEveryone, of: everyone, in: Self.review(on: Self.postgres, held: HeldAccess(later: later)))
        }
        #expect(try found(Self.team) == .statements(
            [#"ALTER DEFAULT PRIVILEGES FOR ROLE "team" IN SCHEMA "sales" REVOKE INSERT ON TABLES FROM PUBLIC"#],
            losing: .everyoneOnNewTables, database: "shop"
        ))
        #expect(try found(Self.team, schema: nil) == .statements(
            [#"ALTER DEFAULT PRIVILEGES FOR ROLE "team" REVOKE INSERT ON TABLES FROM PUBLIC"#], losing: .everyoneOnNewTables, database: "shop"
        ))
        #expect(try found(Self.team, Self.boss) == .refused(.severalStatements))
    }

    // MARK: Who could be locked out

    /// What an administrator can do without the privilege, it can still do.
    @Test func theAccountSignedInWithIsNotTouched() throws {
        for (product, privilege, kind, object, _) in Self.own {
            let app = Self.at(Self.app, product), role = Self.at(Self.team, product)
            let itself = Self.review([AccessGrant(app, [privilege], on: object)], on: product, reader: app)
            #expect(try Self.remedy(kind, in: itself) == .refused(.ownAccount), "\(product)")
            let ann = Self.at(AccountName("ann"), product)
            let byRole = Self.review(
                [AccessGrant(role, [privilege], on: object)], in: [RoleMembership(app, in: role), RoleMembership(ann, in: role)], on: product,
                more: [AccountInfo(ann)], reader: ann
            )
            #expect(try Self.remedy(kind, in: byRole) == .refused(.ownAccount), "\(product)")
        }
    }

    /// Who comes in through a group of Windows is not among the logins, and
    /// can be in the group or the role that would lose it.
    @Test func aReaderThatIsNotListedCouldLoseIt() throws {
        let ann = AccountName(#"CORP\ann"#), group = AccountName(#"CORP\ops"#)
        func found(of account: AccountName, in memberships: [RoleMembership] = [], by holder: AccountName) throws -> AccessRemedy? {
            try Self.remedy(.changesAccounts, of: account, in: Self.review(
                [AccessGrant(holder, ["ALTER ANY LOGIN"], on: .server)], in: memberships, on: .sqlServer,
                more: [AccountInfo(group, kind: .windowsGroup)], reader: ann
            ))
        }
        #expect(try found(of: group, by: group) == .refused(.unlistedReader))
        #expect(try found(of: Self.app, in: [RoleMembership(Self.app, in: Self.team)], by: Self.team) == .refused(.unlistedReader))
        #expect(try found(of: Self.app, by: Self.app) == .statements(["USE [master]", "REVOKE ALTER ANY LOGIN FROM [app]"], losing: .nobodyElse))
    }

    /// The server does not list who is in a group, so a user that signs in the
    /// same way can keep by one what the statement takes.
    @Test(arguments: [(AccountInfo.Kind.windowsUser, AccountInfo.Kind.windowsGroup), (.entraUser, .entraGroup)])
    func aUserCanKeepItByAGroup(user: AccountInfo.Kind, group kind: AccountInfo.Kind) throws {
        let ann = AccountName(#"CORP\ann"#), group = AccountName(#"CORP\ops"#)
        let right = "ALTER ANY LOGIN", own = AccessGrant(ann, ["ALTER ANY LOGIN"], on: .server)
        func found(
            _ grants: [AccessGrant], in memberships: [RoleMembership] = [], signIn: AccountInfo.Kind? = nil, kind risk: Kind = .changesAccounts
        ) throws -> AccessRemedy? {
            try Self.remedy(risk, of: ann, in: Self.review(
                grants, in: memberships, on: .sqlServer,
                more: [AccountInfo(ann, kind: signIn ?? user), AccountInfo(group, kind: kind), Self.role(Self.sysadmin, isFixed: true)]
            ))
        }
        let statement = AccessRemedy.statements(["USE [master]", #"REVOKE ALTER ANY LOGIN FROM [CORP\ann]"#], losing: .nobodyElse)
        #expect(try found([own]) == statement)
        #expect(try found([own, AccessGrant(group, [right], on: .server)]) == .refused(.heldByGroup))
        // An account with a password is in no group.
        #expect(try found([own, AccessGrant(group, [right], on: .server)], signIn: .password) == statement)
        // By a role of the group, and by the right to do everything.
        let ofTeam = AccessGrant(Self.team, [right], on: .server), groupInTeam = RoleMembership(group, in: Self.team)
        #expect(try found([own, ofTeam], in: [groupInTeam]) == .refused(.heldByGroup))
        #expect(try found([own, AccessGrant(group, ["CONTROL SERVER"], on: .server)]) == .refused(.heldByGroup))
        // The group loses it with the same role.
        #expect(try found([ofTeam], in: [groupInTeam, RoleMembership(ann, in: Self.team)])
            == .statements(["USE [master]", "REVOKE ALTER ANY LOGIN FROM [team]"], losing: .members(of: Self.team)))

        let everything = AccessGrant(Self.sysadmin, ["CONTROL SERVER"], on: .server), annInRole = RoleMembership(ann, in: Self.sysadmin)
        #expect(try found([everything], in: [annInRole], kind: .administrator) == .statements(
            ["USE [master]", #"ALTER SERVER ROLE [sysadmin] DROP MEMBER [CORP\ann]"#], losing: .nobodyElse, leaving: Self.sysadmin
        ))
        #expect(try found([everything], in: [annInRole, RoleMembership(group, in: Self.sysadmin)], kind: .administrator)
            == .refused(.heldByGroup))
    }

    /// The one signed in with has a login of its own, and can be in the group
    /// all the same.
    @Test func aReaderCanBeInTheGroupThatLosesIt() throws {
        let ann = AccountName(#"CORP\ann"#), group = AccountName(#"CORP\ops"#)
        func found(of account: AccountName, by holder: AccountName, in members: [AccountName] = [], isAdministrator: Bool = false) throws -> AccessRemedy? {
            try Self.remedy(.changesAccounts, of: account, in: Self.review(
                [AccessGrant(holder, ["ALTER ANY LOGIN"], on: .server)], in: members.map { RoleMembership($0, in: holder) }, on: .sqlServer,
                more: [AccountInfo(ann, kind: .windowsUser, isAdministrator: isAdministrator), AccountInfo(group, kind: .windowsGroup)], reader: ann
            ))
        }
        #expect(try found(of: group, by: group) == .refused(.readerInGroup))
        #expect(try found(of: Self.app, by: Self.team, in: [Self.app, group]) == .refused(.readerInGroup))
        let ofTeam = AccessRemedy.statements(["USE [master]", "REVOKE ALTER ANY LOGIN FROM [team]"], losing: .members(of: Self.team))
        #expect(try found(of: Self.app, by: Self.team, in: [Self.app]) == ofTeam)
        // An administrator has the right without the group.
        #expect(try found(of: Self.app, by: Self.team, in: [Self.app, group], isAdministrator: true) == ofTeam)
    }

    /// sqlcmd would send another name. The other engines have no such tool,
    /// and a line of a name that reads GO stays in its brackets.
    @Test func aNameThatSqlcmdWouldReplaceIsNotWritten() throws {
        func found(_ name: String, on product: AccessScope.Product, _ privilege: String) throws -> AccessRemedy? {
            let account = Self.at(AccountName(name), product)
            return try Self.remedy(.changesAccounts, of: account, in: Self.review(
                [AccessGrant(account, [privilege], on: .server)], on: product, more: [AccountInfo(account)]
            ))
        }
        #expect(try found("a$(SQLCMDDBNAME)", on: .sqlServer, "ALTER ANY LOGIN") == .refused(.variableInName))
        #expect(try found("a\nGO\nb", on: .sqlServer, "ALTER ANY LOGIN")
            == .statements(["USE [master]", "REVOKE ALTER ANY LOGIN FROM [a\nGO\nb]"], losing: .nobodyElse))
        #expect(try found("a$(b)", on: Self.postgres, "CREATEROLE")
            == .statements([#"ALTER ROLE "a$(b)" WITH NOCREATEROLE"#], losing: .nobodyElse))
    }

    /// The one signed in with proves that an administrator is left.
    @Test func theLastAdministratorStays() throws {
        let ann = AccountName("ann"), info = AccountInfo(ann, isAdministrator: true)
        let other = Self.review(on: Self.postgres, more: [info])
        #expect(try Self.remedy(.administrator, of: ann, in: other) == .statements([#"ALTER ROLE "ann" WITH NOSUPERUSER"#], losing: .nobodyElse))
        #expect(try Self.remedy(.administrator, of: Self.boss, in: other) == .refused(.ownAccount))
        let byLogin = Self.review(on: Self.postgres, more: [info], reader: Self.app, isBossAdministrator: false)
        #expect(try Self.remedy(.administrator, of: ann, in: byLogin) == .refused(.lastAdministrator))
        let first = Self.review(on: Self.postgres, more: [AccountInfo(ann, isAdministrator: true, isPermanent: true)])
        #expect(try Self.remedy(.administrator, of: ann, in: first) == .refused(.keptByServer))

        let server = Self.review(
            [AccessGrant(Self.sysadmin, ["CONTROL SERVER"], on: .server)], in: [ann, Self.boss].map { RoleMembership($0, in: Self.sysadmin) },
            on: .sqlServer, more: [info, Self.role(Self.sysadmin, isFixed: true)]
        )
        #expect(try Self.remedy(.administrator, of: ann, in: server)
            == .statements(["USE [master]", "ALTER SERVER ROLE [sysadmin] DROP MEMBER [ann]"], losing: .nobodyElse, leaving: Self.sysadmin))
        let mysql = Self.at(ann, Self.mysql)
        let several = Self.review(on: Self.mysql, more: [AccountInfo(mysql, isAdministrator: true)])
        #expect(try Self.remedy(.administrator, of: mysql, in: several) == .refused(.severalStatements))
    }

    // MARK: MySQL and MariaDB

    /// Applications write with the same privilege. Under partial revokes it
    /// can end in `mysql` alone.
    @Test func whatApplicationsWriteWithStays() throws {
        func found(_ product: AccessScope.Product, on object: AccessObject, also more: [AccessGrant] = []) throws -> AccessRemedy? {
            let grant = AccessGrant(Self.at(Self.app, product), ["INSERT"], on: object)
            return try Self.remedy(.canBecomeAdministrator, in: Self.review([grant] + more, on: product))
        }
        #expect(try found(Self.mysql, on: .server) == .refused(.writesData))
        #expect(try found(.mariadb, on: .server) == .refused(.writesData))
        #expect(try found(Self.mysql, on: AccessObject(.database, database: "my%")) == .refused(.writesData))
        let accounts = AccessObject(.database, database: "mysql")
        let statement = AccessRemedy.statements(["REVOKE INSERT ON `mysql`.* FROM `app`@`%`"], losing: .nobodyElse)
        #expect(try found(Self.mysql, on: accounts) == statement)
        #expect(try found(Self.revoking, on: .server) == statement)
        // The statement would take the grant on the database, and no more.
        let there = AccessGrant(Self.at(Self.app, Self.revoking), ["INSERT"], on: accounts)
        #expect(try found(Self.revoking, on: .server, also: [there]) == .refused(.severalWays))
    }

    /// Below the whole server a grant is found by name and host, so that one
    /// for `%` also serves the same name at another host.
    @Test(arguments: [mysql, .mariadb])
    func oneGrantCanServeTheNameAtSeveralHosts(product: AccessScope.Product) throws {
        let app = Self.at(Self.app, product), here = AccountName("app", host: "10.0.0.1"), nameless = AccountName("", host: "%")
        let accounts = AccessObject(.database, database: "mysql"), wider = AccessObject(.database, database: "my%")
        func found(_ grants: [AccessGrant], more: [AccountName]) throws -> AccessRemedy? {
            try Self.remedy(.canBecomeAdministrator, in: Self.review(grants, on: product, more: more.map { AccountInfo($0) }))
        }
        let own = AccessGrant(app, ["INSERT"], on: accounts)
        #expect(try found([own], more: [nameless]) == .statements(["REVOKE INSERT ON `mysql`.* FROM `app`@`%`"], losing: .nobodyElse))
        // The other account would lose it.
        #expect(try found([own], more: [here]) == .refused(.sameName))
        // The account would keep it by the grant of another one.
        for other in [here, nameless] {
            for object in [accounts, wider] {
                let grants = [own, AccessGrant(other, ["INSERT"], on: object)]
                #expect(try found(grants, more: [other]) == .refused(.severalWays), "\(other) \(object)")
            }
        }
        // On the whole server each account has its own.
        let files = Self.review([AccessGrant(app, ["FILE"], on: .server)], on: product, more: [AccountInfo(here)])
        #expect(try Self.remedy(.reachesFiles, in: files) == .statements(["REVOKE FILE ON *.* FROM `app`@`%`"], losing: .nobodyElse))
    }

    /// A partial revoke is about its account alone, and leaves a grant that
    /// the same name has at another host.
    @Test func aPartialRevokeDoesNotEndAGrantToTheSameName() throws {
        let app = Self.at(Self.app, Self.revoking), here = AccountName("app", host: "10.0.0.1")
        let everywhere = AccessGrant(app, ["INSERT"], on: .server)
        let there = AccessGrant(here, ["INSERT"], on: AccessObject(.database, database: "mysql"))
        func found(_ grants: [AccessGrant]) throws -> AccessRemedy? {
            try Self.remedy(.canBecomeAdministrator, in: Self.review(grants, on: Self.revoking, more: [AccountInfo(here)]))
        }
        #expect(try found([everywhere]) == .statements(["REVOKE INSERT ON `mysql`.* FROM `app`@`%`"], losing: .nobodyElse))
        #expect(try found([everywhere, there]) == .refused(.severalWays))
    }

    @Test func actingAsAnotherAccountIsTakenAway() throws {
        let object = AccessObject(.principal, name: "boss@%", classWord: "USER")
        let review = Self.review([AccessGrant(Self.at(Self.app, Self.mysql), ["PROXY"], on: object)], on: Self.mysql)
        #expect(try Self.remedy(.canBecomeAdministrator, in: review)
            == .statements(["REVOKE PROXY ON `boss`@`%` FROM `app`@`%`"], losing: .nobodyElse))
        // An account whose name has the `@` in it reads the same.
        let twin = Self.review(
            [AccessGrant(Self.at(Self.app, Self.mysql), ["PROXY"], on: object)], on: Self.mysql, more: [AccountInfo(AccountName("boss@%", host: ""))]
        )
        #expect(try Self.remedy(.canBecomeAdministrator, in: twin) == .refused(.unclear))
    }

    /// The right to grant stays behind, and the account without a name lets
    /// everybody use it. One whose host is empty cannot be named.
    @Test func whatTheNamelessAccountCanGrantOnStays() throws {
        func found(_ host: String, isGrantable: Bool = false) throws -> AccessRemedy? {
            let holder = AccountName("", host: host)
            var shown = holder
            shown.isEveryone = true
            return try Self.remedy(.openToEveryone, of: shown, in: Self.review(
                [AccessGrant(holder, ["SELECT"], on: Self.shop, isGrantable: isGrantable)], on: Self.mysql
            ))
        }
        #expect(try found("%") == .statements(["REVOKE SELECT ON `shop`.* FROM ``@`%`"], losing: .everyone))
        #expect(try found("%", isGrantable: true) == .refused(.grantOptionStays))
        #expect(try found("") == .refused(.emptyHost))
    }

    /// Everybody has what the account without a name holds, and what PUBLIC
    /// holds. Each one keeps up what the other one loses.
    @Test func whatEverybodyHasTwiceStays() throws {
        let everyone = Self.everyone(.mariadb)[0], nameless = AccountName("", host: "%")
        var shown = nameless
        shown.isEveryone = true
        func found(_ risk: AccountName, _ holders: [AccountName], at place: AccessObject = Self.shop) throws -> AccessRemedy? {
            let grants = holders.map { AccessGrant($0, ["SELECT"], on: $0.name == risk.name ? Self.shop : place) }
            return try Self.remedy(.openToEveryone, of: risk, in: Self.review(grants, on: .mariadb))
        }
        #expect(try found(everyone, [everyone]) == .statements(["REVOKE SELECT ON `shop`.* FROM PUBLIC"], losing: .everyone))
        #expect(try found(shown, [nameless]) == .statements(["REVOKE SELECT ON `shop`.* FROM ``@`%`"], losing: .everyone))
        for place in [Self.shop, AccessObject(.database, database: "sh%")] {
            #expect(try found(everyone, [everyone, nameless], at: place) == .refused(.severalWays), "\(place)")
            #expect(try found(shown, [everyone, nameless], at: place) == .refused(.severalWays), "\(place)")
        }
    }

    /// The catalog of MariaDB lists what a role has from another one as its
    /// own.
    @Test func aRoleInARoleOfMariaDBIsUnclear() throws {
        let role = Self.at(Self.team, .mariadb), inner = AccountName("inner", host: "")
        let review = Self.review(
            [AccessGrant(role, ["FILE"], on: .server)], in: [RoleMembership(Self.at(Self.app, .mariadb), in: role), RoleMembership(role, in: inner)],
            on: .mariadb, more: [Self.role(inner)]
        )
        #expect(try Self.remedy(.reachesFiles, in: review) == .refused(.unclear))
        // The same grant in the list of both is not two ways.
        let twice = Self.review(
            [AccessGrant(role, ["FILE"], on: .server), AccessGrant(inner, ["FILE"], on: .server)],
            in: [RoleMembership(Self.at(Self.app, .mariadb), in: role), RoleMembership(role, in: inner)], on: .mariadb, more: [Self.role(inner)]
        )
        #expect(try Self.remedy(.reachesFiles, in: twice) == .refused(.unclear))
    }

    /// What starts programs is read for the login, and in `master` for its
    /// user as well.
    @Test func aGrantInMasterIsNotTwoWays() throws {
        let master = AccessObject(.database, database: "master"), user = AccountName("app", database: "master")
        let review = Self.review(
            [AccessGrant(Self.app, ["EXECUTE"], on: master), AccessGrant(user, ["EXECUTE"], on: master)],
            in: [RoleMembership(Self.app, in: user)], on: .sqlServer
        )
        #expect(try Self.remedy(.runsPrograms, in: review) == .refused(.unclear))
    }

    // MARK: What was not read

    @Test func aShortListIsNoProof() throws {
        for (product, privilege, kind, object, _) in Self.own {
            for subject in [AccessGap.Subject.accounts, .grants] {
                let review = Self.review(
                    [AccessGrant(Self.at(Self.app, product), [privilege], on: object)], on: product,
                    held: HeldAccess(gaps: [AccessGap(subject, .reason(.tookTooLong))])
                )
                #expect(try Self.remedy(kind, in: review) == .refused(.unclear), "\(product) \(subject)")
            }
        }
    }

    /// Its logins are in `master` for every reader. One without VIEW
    /// DEFINITION is not shown all that is in the database either.
    @Test func aReaderOfAzureWhoSeesAPartGetsNoStatement() throws {
        let grant = AccessGrant(Self.user, ["TAKE OWNERSHIP"], on: Self.shop)
        func found(_ causes: AccessGap.Cause...) throws -> AccessRemedy? {
            try Self.remedy(.canBecomeAdministrator, of: Self.user, in: Self.review(
                [grant], on: .azureSQLDatabase, held: HeldAccess(gaps: causes.map { AccessGap(.accounts, $0) }), more: [AccountInfo(Self.user)],
                reader: AccountName("dbo", database: "shop")
            ))
        }
        let elsewhere = AccessGap.Cause.keptIn(database: "master")
        #expect(try found(elsewhere) == .statements(["REVOKE TAKE OWNERSHIP FROM [app]"], losing: .nobodyElse, database: "shop"))
        #expect(try found(.reason(.missingRight("VIEW DEFINITION")), elsewhere) == .refused(.unclear))
    }

    @Test func howAnAccountSignsInIsNoPrivilege() throws {
        let review = Self.review(on: Self.postgres, held: HeldAccess(signIn: [SignInFacts(Self.app, expiry: .never)]))
        #expect(try Self.remedy(.neverExpires, in: review) == nil)
    }
}
