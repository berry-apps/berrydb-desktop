import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Reasons of a risk")
struct AccessRiskReasonTests {
    private static let app = AccountName("app"), security = AccountName("securityadmin")

    private static func why(
        _ kind: AccessRisk.Kind = .canBecomeAdministrator, path: [AccountName] = [], by privilege: String? = nil, on object: AccessObject? = nil,
        in product: AccessScope.Product
    ) -> AccessRisk.Why? {
        AccessRisk(
            kind: kind, account: app, holder: .account, path: path, isActive: true, privilege: privilege, object: object, reach: .server,
            isSwitchedOff: false, isProviders: false
        ).why(in: AccessScope(reader: app, database: "shop", product: product))
    }

    private static func principal(_ name: String, _ word: String, in database: String? = nil) -> AccessObject {
        AccessObject(.principal, database: database, name: name, classWord: word)
    }

    @Test func aRoleSaysWhereItLeads() {
        let equal = Self.why(path: [AccountName("ops_team"), Self.security], in: .sqlServer)
        #expect(equal?.reason == .equalsSysadmin && equal?.subject == "securityadmin" && equal?.page?.host() == "learn.microsoft.com")
        for role in ["db_ssisadmin", "dc_admin", "db_datawriter"] {
            let why = Self.why(path: [AccountName(role, database: "msdb")], in: .sqlServer)
            #expect(why?.reason == .raisesItself && why?.subject == role)
        }
        let postgres = AccessScope.Product.postgres(version: 170_000)
        #expect(Self.why(.reachesFiles, path: [AccountName("pg_read_server_files")], in: postgres)?.reason == .usesServerFiles)
        #expect(Self.why(path: [AccountName("pg_read_all_data")], in: postgres)?.reason == .readsEveryTable)
        // The same names mean nothing elsewhere.
        #expect(Self.why(path: [AccountName("pg_read_all_data")], in: .sqlServer) == nil && Self.why(path: [Self.security], in: .mariadb) == nil)
    }

    @Test func aTrustedDatabaseIsTheReasonItself() {
        let why = Self.why(on: AccessObject(.database, database: "crm"), in: .sqlServer)
        #expect(why?.reason == .trustedDatabase && why?.subject == "TRUSTWORTHY" && why?.page != nil)
    }

    @Test func aNameThatSaysItNeedsNoReason() {
        #expect(Self.why(.administrator, in: .sqlServer) == nil)
        #expect(Self.why(.changesAccounts, path: [Self.security], by: "ALTER ANY LOGIN", in: .sqlServer) == nil)
    }

    @Test func aPrivilegeSaysHowItLeadsThere() {
        let postgres = AccessScope.Product.postgres(version: 150_000), mysql = AccessScope.Product.mysql(matchesWildcards: true)
        let command = AccessObject(.server, name: "ssl_passphrase_command", classWord: "PARAMETER")
        let shop = AccessObject(.database, database: "shop")
        let ways: [(AccessRisk.Why?, AccessRisk.Reason, String, String)] = [
            (Self.why(by: "CREATEROLE", on: .server, in: postgres), .grantsItselfRoles, "CREATEROLE", "www.postgresql.org/docs/15/sql-createrole.html"),
            (
                Self.why(by: "ALTER SYSTEM", on: command, in: postgres), .runsCommand, "ssl_passphrase_command",
                "www.postgresql.org/docs/current/runtime-config-connection.html"
            ),
            (Self.why(by: "PROXY", in: mysql), .actsAsProxy, "PROXY", "dev.mysql.com/doc/refman/8.4/en/proxy-users.html"),
            (Self.why(by: "CREATE USER", on: .server, in: .mariadb), .setsPassword, "CREATE USER", "mariadb.com/kb/en/alter-user/"),
            (
                Self.why(by: "TAKE OWNERSHIP", on: shop, in: .sqlServer), .ownsDatabase, "TAKE OWNERSHIP",
                "learn.microsoft.com/en-us/sql/t-sql/statements/alter-authorization-transact-sql"
            ),
            (
                Self.why(by: "CONTROL", on: Self.principal("ann", "USER", in: "shop"), in: .sqlServer), .impersonates, "CONTROL",
                "learn.microsoft.com/en-us/sql/t-sql/statements/execute-as-transact-sql"
            ),
            (
                Self.why(by: "CONTROL", on: Self.principal("operators", "SERVER ROLE"), in: .sqlServer), .joinsRole, "CONTROL",
                "learn.microsoft.com/en-us/sql/t-sql/statements/alter-server-role-transact-sql"
            ),
            (
                Self.why(by: "CONTROL", on: Self.principal("staff", "ROLE", in: "shop"), in: .sqlServer), .joinsRole, "CONTROL",
                "learn.microsoft.com/en-us/sql/t-sql/statements/alter-role-transact-sql"
            ),
        ]
        for (why, reason, subject, page) in ways {
            #expect(why?.reason == reason && why?.subject == subject, "\(reason)")
            #expect(why?.page?.absoluteString == "https://" + page)
        }
    }

    /// They are shown as they are, and looked up as the key of a translation,
    /// where a percent sign would stand for a value.
    @Test func eachReasonIsASentence() {
        for reason in AccessRisk.Reason.allCases {
            #expect(reason.rawValue.hasSuffix(".") && !reason.rawValue.contains("%"))
        }
    }
}
