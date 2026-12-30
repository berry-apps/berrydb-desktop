import BerryDriverKit
import Foundation

extension AccessRisk {
    /// Why a privilege or a role gives a power that its name does not say.
    ///
    /// The raw value is the sentence in English. A screen in another language
    /// looks its translation up by it.
    public enum Reason: String, Sendable, CaseIterable {
        case trustedDatabase = "The server trusts the code in this database, and the database belongs to an administrator."
        case equalsSysadmin = "Microsoft says to treat this role as equivalent to sysadmin."
        case raisesItself = "Microsoft says that members of this role may be able to raise their own rights."
        case usesServerFiles = "Reaches the files or programs of the server, which can be used to become a superuser."
        case readsEveryTable = "Reads every table, also pg_authid with the password hashes of all accounts."
        case grantsItselfRoles = "Before version 16 it can give itself every role that is not a superuser, also those that reach the files of the server."
        case runsCommand = "The server runs this setting as a command, as the user that it runs as itself."
        case readsHashes = "It can read the password hashes of all accounts."
        case connectsAsServer = "It can connect again as the user that the server runs as, often without a password."
        case opensFiles = "It opens files as the user that the server runs as, which can be used to become a superuser."
        case writesAccounts = "Who writes to the tables with the accounts can give any right to any account."
        case setsPassword = "It can set a new password for an administrator."
        case grantsItselfAccounts = "It can give itself every role, and also an administrator as if that were a role."
        case actsAsProxy = "It can act as an administrator, where the way it signs in allows that."
        case namesDefiner = "It can make a view or a routine that runs with the rights of an administrator."
        case ownsDatabase = "Who owns a database is its administrator."
        case impersonates = "With EXECUTE AS it can act as an account that is an administrator, or that can become one."
        case joinsRole = "It can add itself to a role that is an administrator, or that can become one."

        /// For the predefined roles of PostgreSQL that lead further than the
        /// tables of the applications, and nil for every other role
        /// (https://www.postgresql.org/docs/current/predefined-roles.html).
        public init?(ofRole role: AccountName, in scope: AccessScope) {
            guard case .postgres = scope.product else { return nil }
            switch role.name {
            case "pg_execute_server_program", "pg_read_server_files", "pg_write_server_files": self = .usesServerFiles
            case "pg_read_all_data": self = .readsEveryTable
            default: return nil
            }
        }
    }

    /// A reason with the page of the documentation that it is from.
    public struct Why: Sendable, Equatable {
        public let reason: Reason
        /// What the page is about, by its name on the server.
        public let subject: String
        public let page: URL?

        init(_ reason: Reason, _ subject: String, _ page: String) {
            self.reason = reason
            self.subject = subject
            self.page = URL(string: page)
        }
    }

    /// Why the account has this power. Nil where its privilege or its role says
    /// so by the name.
    public func why(in scope: AccessScope) -> Why? {
        if let privilege { return kind == .canBecomeAdministrator ? why(with: privilege, on: scope.product) : nil }
        guard kind != .administrator else { return nil }
        if object?.level == .database {
            let page = "https://learn.microsoft.com/en-us/sql/relational-databases/security/trustworthy-database-property"
            return Why(.trustedDatabase, "TRUSTWORTHY", page)
        }
        let role = path.last ?? account
        switch scope.product {
        case .postgres:
            return Reason(ofRole: role, in: scope).map { Why($0, role.name, "https://www.postgresql.org/docs/current/predefined-roles.html") }
        case .sqlServer, .azureSQLDatabase:
            let roles = "https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/"
            switch role.name {
            case "securityadmin": return Why(.equalsSysadmin, role.name, roles + "server-level-roles")
            case "bulkadmin", "##MS_DatabaseManager##": return Why(.raisesItself, role.name, roles + "server-level-roles")
            // The last three are only found in `msdb`.
            case "db_securityadmin", "db_ddladmin", "db_ssisadmin", "dc_admin", "db_datawriter":
                return Why(.raisesItself, role.name, roles + "database-level-roles")
            default: return nil
            }
        case .mysql, .mariadb: return nil
        }
    }

    /// How a privilege leads to an administrator.
    private func why(with privilege: String, on product: AccessScope.Product) -> Why? {
        let name = object?.name ?? ""
        switch product {
        case .postgres:
            let docs = "https://www.postgresql.org/docs/"
            return switch (privilege, name) {
            case ("CREATEROLE", _): Why(.grantsItselfRoles, privilege, docs + "15/sql-createrole.html")
            case ("ALTER SYSTEM", "ssl_passphrase_command"): Why(.runsCommand, name, docs + "current/runtime-config-connection.html")
            case ("ALTER SYSTEM", _): Why(.runsCommand, name, docs + "current/runtime-config-wal.html")
            case ("SELECT", _): Why(.readsHashes, "pg_authid", docs + "current/catalog-pg-authid.html")
            case ("EXECUTE", "dblink_connect_u"): Why(.connectsAsServer, name, docs + "current/contrib-dblink-connect-u.html")
            case ("EXECUTE", _): Why(.opensFiles, name, docs + "current/lo-funcs.html")
            default: nil
            }
        case .mysql, .mariadb:
            let isMariaDB = product == .mariadb
            func why(_ reason: Reason, _ mysql: String, _ mariaDB: String) -> Why {
                Why(reason, privilege, isMariaDB ? "https://mariadb.com/kb/en/\(mariaDB)/" : "https://dev.mysql.com/doc/refman/8.4/en/\(mysql).html")
            }
            return switch privilege {
            case "INSERT", "UPDATE": why(.writesAccounts, "grant-tables", "the-mysql-database-tables")
            case "CREATE USER": why(.setsPassword, "account-categories", "alter-user")
            case "ROLE_ADMIN": why(.grantsItselfAccounts, "roles", "grant")
            case "PROXY": why(.actsAsProxy, "proxy-users", "grant")
            // SUPER, or one of those that name any definer.
            default: why(.namesDefiner, "stored-objects-security", "grant")
            }
        case .sqlServer, .azureSQLDatabase:
            func why(_ reason: Reason, _ page: String) -> Why {
                Why(reason, privilege, "https://learn.microsoft.com/en-us/sql/t-sql/statements/" + page)
            }
            let isRole = object?.classWord?.hasSuffix("ROLE") == true
            return switch (object?.level, privilege) {
            case (.database, "TAKE OWNERSHIP"): why(.ownsDatabase, "alter-authorization-transact-sql")
            case (.server, "IMPERSONATE ANY LOGIN"): why(.impersonates, "execute-as-transact-sql")
            case (.principal, _) where !isRole: why(.impersonates, "execute-as-transact-sql")
            case (.server, _): why(.joinsRole, "alter-server-role-transact-sql")
            case (.principal, _) where object?.database == nil: why(.joinsRole, "alter-server-role-transact-sql")
            default: why(.joinsRole, "alter-role-transact-sql")
            }
        }
    }
}
