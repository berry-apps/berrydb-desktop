import BerryDriverKit
import Foundation

extension MySQLIntrospector: CatalogFactsReading {
    public func catalogFacts(scope: SchemaScope) async throws -> CatalogFacts {
        let first = try await connection.queryAll("SELECT VERSION(), DATABASE()").first
        let current = defaultDatabase ?? first?.text(1)
        let schemas: [String]? = switch scope {
        case .allUserSchemas: current.map { [$0] }
        case .schemas(let names): names
        }
        let rights = try await rightsWithExceptions(version: first?.text(0) ?? "")
        var facts = CatalogFacts(
            database: current, collation: nil, seesEverything: rights.seeEverything(in: schemas), version: first?.text(0)
        )
        facts.sqlMode = try await connection.laterMode()
        return facts
    }

    /// `ownRights` with what can take a part of them away again.
    func rightsWithExceptions(version: String) async throws -> MySQLAccountRights {
        var rights = try await ownRights(version: version)
        // No row where the server has no such setting.
        let revokes = try await connection.queryAll("SHOW GLOBAL VARIABLES LIKE 'partial_revokes'").first?.text(1)
        rights.hasPartialRevokes = revokes?.uppercased() == "ON"
        if rights.canBeDenied { rights.isFreeOfDenies = try await isFreeOfDenies(rights) }
        return rights
    }

    /// What was granted to the account itself, on the server and on databases.
    func ownRights(version: String) async throws -> MySQLAccountRights {
        var rights = MySQLAccountRights(version: version)
        let own = "WHERE GRANTEE = \(MySQLDialect.currentGrantee)"
        for row in try await connection.queryAll("SELECT PRIVILEGE_TYPE FROM information_schema.USER_PRIVILEGES \(own)") {
            if let privilege = row.text(0) { rights.global.insert(privilege.uppercased()) }
        }
        for row in try await connection.queryAll(
            "SELECT TABLE_SCHEMA, PRIVILEGE_TYPE FROM information_schema.SCHEMA_PRIVILEGES \(own)"
        ) {
            guard let schema = row.text(0), let privilege = row.text(1) else { continue }
            rights.schemas[schema, default: []].insert(privilege.uppercased())
        }
        return rights
    }

    /// SHOW GRANTS names the denies of the account, its role and PUBLIC, but
    /// leaves them out without a word when the account may not read the
    /// database `mysql` (`get_show_user` and `mysql_show_grants` in
    /// `sql/sql_acl.cc` of MariaDB 13.1).
    private func isFreeOfDenies(_ rights: MySQLAccountRights) async throws -> Bool {
        guard rights.global.contains("SELECT") else { return false }
        do {
            _ = try await connection.queryAll("SELECT COUNT(*) FROM mysql.db WHERE 1 = 0")
        } catch let error as DriverError where error.isRefusal {
            return false
        }
        let grants = try await connection.queryAll("SHOW GRANTS").map { $0.text(0) ?? "" }
        return !grants.isEmpty && grants.allSatisfy { $0.uppercased().hasPrefix("GRANT ") || $0.uppercased().hasPrefix("SET DEFAULT ROLE ") }
    }
}

/// What the account was granted itself, when `ownRights(version:)` made it. A
/// right that comes from a role is not among them, and then it cannot be told
/// what the account sees. `readGrant(_:)` adds those of the active roles too.
///
/// MySQL lists a table to every account with a right to it, and from 8.0 on
/// its constraints as well: SELECT on the whole schema is enough
/// (`CAN_ACCESS_TABLE` in `sql/dd/impl/system_views` of 8.4). MariaDB, and
/// MySQL before 8.0, list the constraints of a table only to an account with
/// another right than SELECT, and say nothing of those left out
/// (`get_schema_constraints_record` in `sql/sql_show.cc` of MariaDB 10.11 and
/// 11.8).
struct MySQLAccountRights {
    private let version: MySQLVersion
    var global: Set<String> = []
    /// By the name in the grant, which is a pattern.
    var schemas: [String: Set<String>] = [:]
    /// A right to everything then can have exceptions
    /// (https://dev.mysql.com/doc/refman/8.4/en/partial-revokes.html).
    var hasPartialRevokes = false
    var isFreeOfDenies = true
    /// By database, what is taken back there from `global`. Only
    /// `readGrant(_:)` fills it.
    var revoked: [String: Set<String>] = [:]

    init(version: String) { self.version = MySQLVersion(version) }

    /// DENY came with MariaDB 13.1: it is in `sql/sql_acl.cc` of that branch
    /// and not of 13.0.
    var canBeDenied: Bool { version.isMariaDB && version.major >= 13 }

    /// - Parameter names: nil for every schema of the server.
    func seeEverything(in names: [String]?) -> Bool {
        guard !version.isOther, isFreeOfDenies else { return false }
        if !hasPartialRevokes, areEnough(global) { return true }
        guard let names, !names.isEmpty else { return false }
        return names.allSatisfy { isCovered($0, by: areEnough) }
    }

    /// Whether MariaDB lists the checks of every table of the database `name`
    /// in CHECK_CONSTRAINTS, and every index in STATISTICS, which asks for the
    /// same rights before it looks at single columns
    /// (`get_schema_stat_record`). Any one right to tables does it, SELECT among
    /// them, when it is on the server or the database. An account that has
    /// rights on the table alone needs every one there is, and nothing says
    /// that checks were left out (`get_check_constraints_record` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_show.cc and
    /// `check_grant` in `sql/sql_acl.cc` there).
    func listsChecksAndIndexes(in name: String) -> Bool {
        func isEnough(_ privileges: Set<String>) -> Bool {
            privileges.contains("SELECT") || !privileges.isDisjoint(with: Self.others)
        }
        return isEnough(global) || isCovered(name, by: isEnough)
    }

    /// Whether the account has one of `onServer` everywhere, or in each of
    /// `names` that or one of `onDatabase`.
    ///
    /// - Parameter names: nil for every schema of the server.
    func hasAny(of onServer: Set<String>, orOf onDatabase: Set<String>, in names: [String]?) -> Bool {
        guard let names else { return !global.subtracting(revoked.values.joined()).isDisjoint(with: onServer) }
        return names.allSatisfy { name in
            !global.subtracting(revoked[name] ?? []).isDisjoint(with: onServer)
                || isCovered(name, by: { !$0.isDisjoint(with: onDatabase) })
        }
    }

    /// Adds a line of SHOW GRANTS. One for a table, a routine or a role
    /// changes nothing here. A REVOKE stands there for a privilege on the
    /// server that does not hold in one database (observed on MySQL 8.4.13).
    /// One that is not understood takes everything back.
    mutating func readGrant(_ line: String) {
        let tokens = CatalogToken.all(in: line)
        guard let first = tokens.first, first.isWord("GRANT") || first.isWord("REVOKE") else { return }
        let isRevoke = first.isWord("REVOKE")
        if isRevoke { hasPartialRevokes = true }
        guard let on = tokens.firstIndex(where: { $0.isWord("ON") }), tokens.count > on + 3,
              tokens[on + 2].text == ".", tokens[on + 3].text == "*" else {
            if isRevoke { global = [] }
            return
        }
        var privileges = Set(tokens[1..<on].split { $0.text == "," }.map { words in
            words.map { $0.text.uppercased() }.joined(separator: " ")
        })
        if privileges.contains("ALL PRIVILEGES") { privileges.formUnion(Self.all) }
        let isServer = tokens[on + 1].text == "*", name = tokens[on + 1].name
        switch (isRevoke, isServer) {
        case (false, true): global.formUnion(privileges)
        case (false, false): schemas[name, default: []].formUnion(privileges)
        case (true, true): global = []
        case (true, false): revoked[name, default: []].formUnion(privileges)
        }
    }

    /// Of ALL PRIVILEGES, those that are asked for here.
    private static let all = others.union([
        "SELECT", "EXECUTE", "CREATE ROUTINE", "ALTER ROUTINE", "SHOW_ROUTINE", "SHOW CREATE ROUTINE",
    ])

    /// Of several patterns that fit, the server takes one. Which one is not
    /// worked out here: each that can fit has to be enough.
    private func isCovered(_ name: String, by isEnough: (Set<String>) -> Bool) -> Bool {
        // The characters of a pattern stand for themselves with partial
        // revokes.
        if hasPartialRevokes { return schemas[name].map(isEnough) ?? false }
        let fitting = schemas.filter { Self.unescaped($0.key) == name || Self.isPattern($0.key) }
        guard fitting.keys.contains(where: { Self.unescaped($0) == name }) else { return false }
        return fitting.values.allSatisfy { isEnough($0.union(global)) }
    }

    private static let others: Set<String> = [
        "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "INDEX", "CREATE VIEW", "SHOW VIEW", "TRIGGER", "REFERENCES",
    ]

    private func areEnough(_ privileges: Set<String>) -> Bool {
        guard privileges.contains("SELECT") else { return false }
        return (!version.isMariaDB && version.major >= 8) || !privileges.isDisjoint(with: Self.others)
    }

    private static func unescaped(_ pattern: String) -> String { pattern.replacingOccurrences(of: "\\", with: "") }

    private static func isPattern(_ name: String) -> Bool {
        name.range(of: #"(^|[^\\])[%_]"#, options: .regularExpression) != nil
    }
}
