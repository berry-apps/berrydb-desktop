import BerryDriverKit
import Foundation

/// The privileges on the whole server as MariaDB keeps them in its grant
/// tables: one bit for each.
struct MariaDBPrivileges {
    /// By the number of the bit (`privilege_t` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/privilege.h, and the
    /// same on 10.6.28, 11.8.10 and 13.1.2).
    private static let names = [
        "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "RELOAD", "SHUTDOWN", "PROCESS", "FILE", grantOption, "REFERENCES", "INDEX",
        "ALTER", "SHOW DATABASES", "SUPER", "CREATE TEMPORARY TABLES", "LOCK TABLES", "EXECUTE", "REPLICATION SLAVE", "BINLOG MONITOR",
        "CREATE VIEW", "SHOW VIEW", "CREATE ROUTINE", "ALTER ROUTINE", "CREATE USER", "EVENT", "TRIGGER", "CREATE TABLESPACE", "DELETE HISTORY",
        "SET USER", "FEDERATED ADMIN", "CONNECTION ADMIN", "READ_ONLY ADMIN", "REPLICATION SLAVE ADMIN", "REPLICATION MASTER ADMIN",
        "BINLOG ADMIN", "BINLOG REPLAY", "SLAVE MONITOR", "SHOW CREATE ROUTINE",
    ]
    static let grantOption = "GRANT OPTION"

    /// The columns of `mysql.user` before 10.4, in the order of the bits.
    /// Without DELETE HISTORY, the last bit then: its column is new in 10.3,
    /// and a statement that names it fails on the servers before
    /// (`mysql_system_tables.sql` in
    /// https://github.com/MariaDB/server/tree/10.2/scripts).
    private static let columns = [
        "Select", "Insert", "Update", "Delete", "Create", "Drop", "Reload", "Shutdown", "Process", "File", "Grant", "References", "Index",
        "Alter", "Show_db", "Super", "Create_tmp_table", "Lock_tables", "Execute", "Repl_slave", "Repl_client", "Create_view", "Show_view",
        "Create_routine", "Alter_routine", "Create_user", "Event", "Trigger", "Create_tablespace",
    ]

    /// `columns` as one number.
    static let accessOfColumns = columns.enumerated().map { "((\($1)_priv = 'Y') << \($0))" }.joined(separator: " | ")

    private let release: (Int, Int)

    /// - Parameter version: as the server writes it. One that does not tell
    ///   its number has the privileges of the oldest.
    init(version: String?) { release = MySQLDialect.release(version) ?? (0, 0) }

    /// How many bits the release has.
    private var count: Int { release >= (11, 3) ? 40 : release >= (10, 5) ? 39 : 30 }

    /// - Parameters:
    ///   - access: every bit, also those without a meaning, for all
    ///     privileges: so the installation writes it for `root`.
    ///   - entryVersion: of the server that wrote it, such as 101106. Nil for
    ///     one that did not say.
    /// - Returns: `isWhole` is false where a bit has no name here.
    func names(of access: UInt64, entryVersion: Int?) -> (names: [String], isWhole: Bool) {
        let known: UInt64 = (1 << UInt64(count)) - 1
        let written = access == .max ? known : access
        let all = written | implied(by: written, entryVersion ?? 0)
        let names = (0..<count).filter { all & (1 << UInt64($0)) != 0 }.map { bit in
            // Renamed in 10.5 (https://mariadb.com/kb/en/grant/#binlog-monitor).
            bit == 20 && release < (10, 5) ? "REPLICATION CLIENT" : Self.names[bit]
        }
        return (names, written & ~known == 0)
    }

    /// From 11.0 on SUPER no longer stands for other privileges, and the
    /// server gives those to whoever got SUPER before (`adjust_access` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_acl.cc).
    private func implied(by access: UInt64, _ entryVersion: Int) -> UInt64 {
        guard release >= (11, 0), entryVersion < 110_000, access & (1 << 15) != 0 else { return 0 }
        // READ_ONLY ADMIN was split off in 10.11 already.
        let bits = [20, 30, 31, 32, 34, 35, 36, 37, 38] + (entryVersion < 101_100 ? [33] : [])
        return bits.reduce(0) { $0 | (1 << UInt64($1)) }
    }
}

extension MySQLDialect {
    /// The first two numbers of the version. Nil for a server that counts its
    /// releases in another way, such as TiDB.
    static func release(_ version: String?) -> (Int, Int)? {
        let numbers = MySQLVersion.release(version)?.split(separator: ".").compactMap { Int($0) } ?? []
        return numbers.count == 2 ? (numbers[0], numbers[1]) : nil
    }

    /// Roles, and PUBLIC, which is kept like one
    /// (https://mariadb.com/kb/en/mysqlglobal_priv-table/).
    static let rolesOnServer = """
        SELECT User AS name, Host AS host, JSON_VALUE(Priv, '$.access') AS access, JSON_VALUE(Priv, '$.version_id') AS entry_version,
               VERSION() AS version
        FROM mysql.global_priv
        WHERE JSON_VALUE(Priv, '$.is_role') = 1
        ORDER BY User
        """

    static let rolesOnOldServer = """
        SELECT User AS name, Host AS host, \(MariaDBPrivileges.accessOfColumns) AS access, NULL AS entry_version, VERSION() AS version
        FROM mysql.user
        WHERE is_role = 'Y'
        ORDER BY User
        """

    /// What the roles of MariaDB and PUBLIC hold on the whole server.
    /// `USER_PRIVILEGES` lists accounts alone, while the views for databases,
    /// tables and columns list roles as well (observed on 10.6.28, 11.8.10
    /// and 13.1.2).
    ///
    /// None where the server cannot answer: what the views list is worth
    /// showing without it. The review reads `roleRows` and says what it lacks.
    func roleGrants(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [AccessGrant] {
        guard scope.product == .mariadb else { return [] }
        let hasGlobalPriv = try await hasGrantTable("global_priv", since: (10, 4), server)
        do {
            return try await roleRows(server, scope: scope, hasGlobalPriv: hasGlobalPriv).compactMap { Self.roleGrant($0, scope).grant }
        } catch is AccessReadRefused where scope.missingPrivilege != nil {
            // `missingPrivilege` is said where this is shown.
            return []
        } catch DriverError.queryFailed(_, _, let fields) where fields?.isStop != true {
            return []
        }
    }

    /// Rows for `roleGrant`.
    func roleRows(
        _ server: any ActivityQuerying, scope: AccessScope, hasGlobalPriv: Bool, limit: String = ""
    ) async throws -> [AccountRow] {
        try await grantTable((hasGlobalPriv ? Self.rolesOnServer : Self.rolesOnOldServer) + limit, server, reader: scope.reader.text)
    }

    /// DENY came with 13.1 and is kept as JSON
    /// (https://mariadb.com/docs/server/reference/sql-statements/account-management-sql-statements/deny).
    /// The views of `information_schema` list a grant whether or not it is
    /// denied.
    static let denialRows = """
        SELECT User AS name, Host AS host, JSON_EXTRACT(Priv, '$.denies') AS denials, VERSION() AS version
        FROM mysql.global_priv
        WHERE JSON_LENGTH(Priv, '$.denies') > 0
        ORDER BY User, Host
        """

    private struct Denial: Decodable {
        let type: String
        let db: String?
        let bits: UInt64
    }

    /// What is denied on the whole server and on databases. A denial further
    /// down is left out: without it the holder seems to reach more than it
    /// does, and never less.
    /// - Returns: `isWhole` is false where one was not understood.
    static func denials(_ row: AccountRow, _ scope: AccessScope) -> (grants: [AccessGrant], isWhole: Bool) {
        guard let found = try? JSONDecoder().decode([Denial].self, from: Data((row.text("denials") ?? "").utf8)) else { return ([], false) }
        let holder = named(row.text("name") ?? "", host: row.text("host") ?? "", scope)
        var grants: [AccessGrant] = [], isWhole = true
        for denial in found where ["global", "db"].contains(denial.type) {
            let object = denial.type == "db" ? AccessObject(.database, database: denial.db) : .server
            let (names, isKnown) = MariaDBPrivileges(version: row.text("version")).names(of: denial.bits, entryVersion: Int.max)
            if !names.isEmpty { grants.append(AccessGrant(holder, names, on: object, kind: .denied)) }
            isWhole = isWhole && isKnown
        }
        return (grants, isWhole)
    }

    /// - Returns: no grant for a role without a privilege. `isWhole` is false
    ///   where the role has one that is not known here.
    static func roleGrant(_ row: AccountRow, _ scope: AccessScope) -> (grant: AccessGrant?, isWhole: Bool) {
        guard let text = row.text("access") else { return (nil, true) }
        guard let access = UInt64(text) else { return (nil, false) }
        let found = MariaDBPrivileges(version: row.text("version"))
            .names(of: access, entryVersion: row.text("entry_version").flatMap { Int($0) })
        let holder = named(row.text("name") ?? "", host: row.text("host") ?? "", scope)
        return (found.names.isEmpty ? nil : grant(holder, found.names, on: .server), found.isWhole)
    }

    /// The right to pass privileges on is one of the grant itself. Without
    /// any other privilege it is a privilege of its own: the holder can pass
    /// on what it has from somewhere else.
    static func grant(_ holder: AccountName, _ names: [String], on object: AccessObject) -> AccessGrant {
        let others = names.filter { $0 != MariaDBPrivileges.grantOption }
        return AccessGrant(holder, others.isEmpty ? names : others, on: object, isGrantable: others.count < names.count)
    }
}
