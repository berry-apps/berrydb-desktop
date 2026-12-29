import BerryDriverKit
import Foundation

/// The part a statement has in a plan written for tables that others go on
/// using.
public enum OnlineStep: Sendable, Hashable {
    /// Ends the wait for a lock after `OnlineSchemaChange.lockWait` seconds.
    /// Applied for the run alone, and put back after it.
    case lockLimit
    /// Takes that limit away for the statements that follow.
    case noLockLimit
    /// PostgreSQL: builds or removes an index while others write. A failure
    /// can leave the index behind, marked as invalid.
    case concurrentIndex(TableRef)
    /// PostgreSQL: adds a constraint for the rows to come.
    case unvalidated
    /// PostgreSQL: checks the rows that are there against it.
    case validation(name: String)
    /// The server does it while others write, or answers with an error.
    case onlineOrRefused

    /// Whether the statement has to be saved before the next one runs.
    /// PostgreSQL refuses the first in a transaction, and the lock of the
    /// second would last through the check that follows it.
    public var standsAlone: Bool {
        switch self {
        case .concurrentIndex, .unvalidated, .validation: true
        case .lockLimit, .noLockLimit, .onlineOrRefused: false
        }
    }

    /// Whether the statement changes nothing but how long the next ones wait.
    public var isSetting: Bool { self == .lockLimit || self == .noLockLimit }
}

/// Writes a plan for tables that others go on using.
///
/// PostgreSQL has forms of its own that let others write
/// (https://www.postgresql.org/docs/current/sql-createindex.html#SQL-CREATEINDEX-CONCURRENTLY,
/// https://www.postgresql.org/docs/current/sql-dropindex.html,
/// https://www.postgresql.org/docs/current/sql-altertable.html, NOT VALID).
/// MySQL and MariaDB take LOCK=NONE and SQL Server ONLINE = ON, and all three
/// answer with an error where they cannot do it that way
/// (https://dev.mysql.com/doc/refman/8.4/en/alter-table.html,
/// https://mariadb.com/docs/server/reference/sql-statements/data-definition/alter/alter-table,
/// https://learn.microsoft.com/en-us/sql/t-sql/statements/create-index-transact-sql).
public enum OnlineSchemaChange: Sendable, Equatable {
    case postgres, mysql, sqlServer

    /// In seconds, for each lock a statement asks for.
    public static let lockWait = 5
    /// For how many seconds the rows are searched for one that breaks a new
    /// check or foreign key.
    public static let lookTime = 5

    /// Nil where one writer holds the whole database anyway.
    public init?(_ driver: DriverID) {
        switch driver {
        case .postgres: self = .postgres
        case .mysql: self = .mysql
        case .sqlserver: self = .sqlServer
        case .sqlite, .libsql, .dynamodb, .redis, .mongodb, .qdrant, .elasticsearch: return nil
        }
    }

    /// Whether `statements` have a gentler form that can be offered. Not when
    /// no table among them was there before, and not when one statement
    /// removes what a later one puts back in another form: each is permanent
    /// by itself, so the table would be without it while the new one is built,
    /// and stay so when the server refuses it. SQL Server runs all of them in
    /// one transaction.
    ///
    /// PostgreSQL adds a check or a foreign key before it looks at the rows,
    /// so one that a row breaks would stay behind. It is offered only when the
    /// rows can be asked first.
    public func suits(_ statements: [PlannedStatement], dialect: any SQLDialect) -> Bool {
        guard !SchemaServer.tables(before: statements).isEmpty else { return false }
        switch self {
        case .sqlServer: return true
        case .mysql: return !Self.replaces(statements)
        case .postgres:
            return !Self.replaces(statements)
                && Self.rules(of: statements, dialect: dialect).allSatisfy { $0.queries != nil }
        }
    }

    /// What the new checks and foreign keys ask of the rows on PostgreSQL.
    static func rules(of statements: [PlannedStatement], dialect: any SQLDialect) -> [RowRequirement] {
        SchemaServer(driver: .postgres, version: nil).requirements(of: statements, dialect: dialect).flatMap { $0 }.filter {
            switch $0.rule {
            case .check, .reference: true
            case .noRows, .noNull, .unique, .sameKey: false
            }
        }
    }

    private static func replaces(_ statements: [PlannedStatement]) -> Bool {
        let names = NamesBefore(statements.flatMap(\.changes))
        var removed: Set<[String]> = []
        for statement in statements {
            let isRebuilt = statement.risks.contains(.indexRebuild)
            var parts: Set<[String]> = []
            for change in statement.changes {
                if !removed.isDisjoint(with: added(by: change, names)) { return true }
                parts.formUnion(Self.removed(by: change, names, isRebuilt: isRebuilt))
            }
            removed.formUnion(parts)
        }
        return false
    }

    /// What an index, a key or a check that is removed is known by. One with
    /// another name on the same column takes its place too. A check does not
    /// say what it is about, so any new one counts.
    private static func removed(by change: SchemaChange, _ names: NamesBefore, isRebuilt: Bool) -> Set<[String]> {
        let table = (names.table(of: change) ?? change.table).spelledOut
        switch change {
        case .dropIndex(_, let index):
            return parts("index", index.name, index.columns, table).union(isRebuilt ? [["any index", table]] : [])
        case .dropKey(_, let key):
            var found = parts("index", key.name, key.columns, table)
            if key.isPrimary { found.insert(["primary key", table]) }
            return isRebuilt ? found.union([["any index", table]]) : found
        case .dropForeignKey(_, let key): return parts("foreign key", key.constraintName, key.pairs.map(\.column), table)
        case .dropCheck: return [["check", table]]
        default: return []
        }
    }

    /// The same for one that is added, by the names from before the change.
    private static func added(by change: SchemaChange, _ names: NamesBefore) -> Set<[String]> {
        guard let table = names.table(of: change)?.spelledOut else { return [] }
        let before = names.renames(of: change.table)
        func now(_ columns: [String]) -> [String] { columns.map { before[$0] ?? $0 } }
        switch change {
        case .createIndex(_, let index): return parts("index", index.name, now(index.columns), table).union([["any index", table]])
        case .addKey(_, let key):
            let found = parts("index", key.name, now(key.columns), table).union([["any index", table]])
            return key.isPrimary ? found.union([["primary key", table]]) : found
        case .addForeignKey(_, let key): return parts("foreign key", key.constraintName, now(key.pairs.map(\.column)), table)
        case .addCheck: return [["check", table]]
        default: return []
        }
    }

    private static func parts(_ kind: String, _ name: String?, _ columns: [String], _ table: String) -> Set<[String]> {
        var parts = Set(columns.map { [kind, table, "column", $0] })
        if let name { parts.insert([kind, table, "name", name]) }
        return parts
    }

    /// `statements` in their gentler form, behind the limit on waiting.
    /// - Parameter names: of the constraints the tables have.
    func rewritten(_ statements: [PlannedStatement], names: Set<String> = [], dialect: any SQLDialect) -> [PlannedStatement] {
        guard suits(statements, dialect: dialect) else { return statements }
        let created = Set(statements.flatMap(\.changes).compactMap { change -> TableRef? in
            if case .createTable(let table, _) = change { table } else { nil }
        })
        var taken = names
        let rewritten = statements.flatMap { statement -> [PlannedStatement] in
            // A new table has no rows and nobody who waits for it.
            guard let change = statement.changes.first, !created.contains(change.table) else { return [statement] }
            return switch self {
            case .postgres: Self.inPostgres(statement, change, taken: &taken, dialect: dialect)
            case .mysql: [Self.inMySQL(statement)]
            case .sqlServer: [Self.inSQLServer(statement, change)]
            }
        }
        return limitingWaits(of: rewritten)
    }

    /// `statements` with the limit on waiting before the first one that needs
    /// it. CONCURRENTLY waits for every transaction that is older than the
    /// index, and lets others read and write all the while, so a limit would
    /// protect nobody and could end a build of an hour. What it asks for
    /// conflicts with neither
    /// (https://www.postgresql.org/docs/current/sql-createindex.html#SQL-CREATEINDEX-CONCURRENTLY,
    /// https://www.postgresql.org/docs/current/sql-dropindex.html,
    /// https://www.postgresql.org/docs/current/explicit-locking.html).
    private func limitingWaits(of statements: [PlannedStatement]) -> [PlannedStatement] {
        let isLocal = self == .postgres && !statements.contains { $0.online?.standsAlone == true }
        var current: OnlineStep?
        var result: [PlannedStatement] = []
        for statement in statements {
            var wanted = OnlineStep.lockLimit
            if case .concurrentIndex? = statement.online { wanted = .noLockLimit }
            if wanted != current {
                let seconds = wanted == .lockLimit ? Self.lockWait : 0
                result.append(PlannedStatement(sql: limitingWait(to: seconds, isLocal: isLocal), online: wanted))
                current = wanted
            }
            result.append(statement)
        }
        return result
    }

    /// - Parameter taken: the names of constraints there are. A constraint is
    ///   checked in a second statement, which has to call it by its name, so
    ///   one that was left to the server gets a name here, in the form the
    ///   server gives them.
    private static func inPostgres(
        _ statement: PlannedStatement, _ change: SchemaChange, taken: inout Set<String>, dialect: any SQLDialect
    ) -> [PlannedStatement] {
        let table = change.table
        let alter = "ALTER TABLE \(dialect.qualifiedName(of: table))"
        func inTwoSteps(_ name: String, _ change: SchemaChange, adding definition: String) -> [PlannedStatement] {
            let add = PlannedStatement(
                sql: "\(alter) \(definition) NOT VALID", risks: statement.risks, changes: [change], online: .unvalidated
            )
            let validate = PlannedStatement(
                sql: "\(alter) VALIDATE CONSTRAINT \(dialect.quoteIdentifier(name))", changes: [change], online: .validation(name: name)
            )
            return [add, validate]
        }
        switch change {
        case .createIndex(_, let spec), .dropIndex(_, let spec):
            let index = TableRef(database: table.database, name: spec.name)
            for start in ["CREATE UNIQUE INDEX ", "CREATE INDEX ", "DROP INDEX "] where statement.sql.hasPrefix(start) {
                let sql = start + "CONCURRENTLY " + statement.sql.dropFirst(start.count)
                return [statement.online(.concurrentIndex(index), sql: sql)]
            }
            return [statement]
        case .addForeignKey(_, var key) where key.attributes?.contains("NOT ") != true:
            let name = key.constraintName ?? freeName([table.name] + key.pairs.map(\.column) + ["fkey"], taken: &taken)
            key.constraintName = name
            return inTwoSteps(name, .addForeignKey(table, key), adding: addForeignKey(key, to: table, dialect: dialect))
        case .addCheck(_, var check) where check.attributes == nil:
            let name = check.name ?? freeName([table.name, "check"], taken: &taken)
            check.name = name
            return inTwoSteps(name, .addCheck(table, check), adding: "ADD " + checkDefinition(check, dialect: dialect))
        default: return [statement]
        }
    }

    private static func freeName(_ parts: [String], taken: inout Set<String>) -> String {
        let name = parts.joined(separator: "_")
        var free = name
        var number = 0
        while !taken.insert(free).inserted {
            number += 1
            free = name + String(number)
        }
        return free
    }

    /// Renaming a table alone takes no such clause: MySQL refuses it there
    /// (`mysql_alter_table` in
    /// https://github.com/mysql/mysql-server/blob/8.4/sql/sql_table.cc).
    private static func inMySQL(_ statement: PlannedStatement) -> PlannedStatement {
        let isRename = statement.changes.allSatisfy { if case .renameTable = $0 { true } else { false } }
        guard statement.sql.hasPrefix("ALTER TABLE "), !isRename else { return statement }
        return statement.online(.onlineOrRefused, sql: statement.sql(adding: "LOCK=NONE"))
    }

    /// The forms that take ONLINE: an index, a key, and another type or NULL
    /// rule of a column
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql).
    private static func inSQLServer(_ statement: PlannedStatement, _ change: SchemaChange) -> PlannedStatement {
        let takesOnline = switch change {
        // One with a WITH clause of its own takes no second one.
        case .createIndex(_, let index): index.wording?.definition.contains(" WITH (") != true
        case .addKey(_, let key): key.wording == nil
        case .alterColumn: statement.sql.contains(" ALTER COLUMN ")
        default: false
        }
        return takesOnline ? statement.online(.onlineOrRefused, sql: statement.sql + " WITH (ONLINE = ON)") : statement
    }

    // MARK: The limit on waiting

    /// https://www.postgresql.org/docs/current/runtime-config-client.html#GUC-LOCK-TIMEOUT,
    /// https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_lock_wait_timeout
    /// (of the same name on MariaDB), and
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/set-lock-timeout-transact-sql,
    /// in milliseconds. Each holds for the session until it is set again. With
    /// `isLocal` it ends with the transaction, and so is not left on a server
    /// connection that a pooler gives to somebody else
    /// (https://www.postgresql.org/docs/current/sql-set.html).
    func limitingWait(to seconds: Int, isLocal: Bool) -> String {
        switch self {
        case .postgres: "SET \(isLocal ? "LOCAL " : "")lock_timeout = '\(seconds)s'"
        case .mysql: "SET SESSION lock_wait_timeout = \(seconds)"
        case .sqlServer: "SET LOCK_TIMEOUT \(seconds * 1000)"
        }
    }

    /// Whether `error` can mean that the server has no such form for
    /// `statement`, on this table or in this edition.
    ///
    /// PostgreSQL builds and drops no index of a partitioned table
    /// CONCURRENTLY, and says so with 0A000
    /// (https://www.postgresql.org/docs/current/errcodes-appendix.html).
    /// MySQL and MariaDB have two errors for LOCK=NONE, 1845 and 1846
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html,
    /// https://mariadb.com/docs/server/reference/error-codes/mariadb-error-codes-1800-to-1899).
    /// SQL Server has one for each case, so there only those about the rows
    /// are left out: NULL in a required column and values that are there twice
    /// (515 and 1505 in https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors).
    public func canBeRefusal(_ error: any Error, of statement: PlannedStatement) -> Bool {
        switch statement.online {
        case .concurrentIndex, .onlineOrRefused: break
        case .lockLimit, .noLockLimit, .unvalidated, .validation, nil: return false
        }
        let failure = ((error as? UnfinishedChangeError)?.cause ?? error).ofStatement
        guard case DriverError.queryFailed(_, let code, let fields) = failure, fields?.isStop != true else { return false }
        switch self {
        case .postgres: return fields?.code == "0A000"
        case .mysql: return code == 1845 || code == 1846
        case .sqlServer:
            guard let code else { return false }
            return code != 515 && code != 1505
        }
    }

    /// Whether the server gave up the wait for a lock: `lock_not_available` on
    /// PostgreSQL, 1205 on MySQL and MariaDB and 1222 on SQL Server
    /// (https://www.postgresql.org/docs/current/errcodes-appendix.html,
    /// https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html,
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/set-lock-timeout-transact-sql).
    /// `isStop` keeps out what the numbers mean on the other servers.
    static func isEndOfWait(_ error: DriverError) -> Bool {
        guard case .queryFailed(_, let code, let fields?) = error, fields.isStop else { return false }
        return fields.code == "55P03" || code == 1205 || code == 1222
    }

    /// Reads the limit the session has.
    var waitQuery: String {
        switch self {
        case .postgres: "SELECT current_setting('lock_timeout')"
        case .mysql: "SELECT @@SESSION.lock_wait_timeout"
        case .sqlServer: "SELECT @@LOCK_TIMEOUT"
        }
    }

    /// Puts back what `waitQuery` answered. `isLocal` is for a transaction
    /// that goes on after the change.
    func restoringWait(_ value: String, isLocal: Bool, dialect: any SQLDialect) -> String {
        switch self {
        case .postgres: "SET \(isLocal ? "LOCAL " : "")lock_timeout = \(dialect.stringLiteral(value))"
        case .mysql: "SET SESSION lock_wait_timeout = \(value)"
        case .sqlServer: "SET LOCK_TIMEOUT \(value)"
        }
    }
}

extension PlannedStatement {
    fileprivate func online(_ step: OnlineStep, sql: String) -> PlannedStatement {
        PlannedStatement(sql: sql, risks: risks, changes: changes, online: step)
    }
}

/// A step of the gentler form failed or was stopped, and the error alone does
/// not say what is in the database now. Nothing removes by itself what the
/// user has to decide on.
public struct UnfinishedChangeError: LocalizedError, Sendable {
    public enum Remains: Sendable, Equatable {
        /// The connection was lost, so nobody could look whether the index is
        /// there and incomplete.
        case possibleIndex(String)
        /// No query uses it, and every write still has to update it.
        case invalidIndex(String)
        /// The connection was lost, so nobody could look whether the
        /// constraint is there and unchecked.
        case possibleConstraint(String)
        /// It holds for new rows, and the old ones were not all checked.
        case uncheckedConstraint(String)
        /// The stop came when the step had done its work. `done` counts it
        /// among the `total` of the run.
        case completedStep(done: Int, total: Int)
    }

    public let remains: Remains
    /// The statement that removes it. Nil where nothing is in the way.
    public let removal: String?
    public let cause: any Error

    public init(remains: Remains, removal: String?, cause: any Error) {
        self.remains = remains
        self.removal = removal
        self.cause = cause
    }

    public var errorDescription: String? {
        let removes = removal.map { "\($0) removes it. " } ?? ""
        return switch remains {
        case .possibleIndex(let name):
            "The index \"\(name)\" may be left behind incomplete. \(removes)\(cause.localizedDescription)"
        case .invalidIndex(let name): "The index \"\(name)\" is incomplete. \(removes)\(cause.localizedDescription)"
        case .possibleConstraint(let name):
            "The constraint \"\(name)\" may be left behind unchecked. \(removes)\(cause.localizedDescription)"
        case .uncheckedConstraint(let name):
            "The constraint \"\(name)\" was not checked against all rows. \(removes)\(cause.localizedDescription)"
        case .completedStep(let done, let total):
            "\(done) of \(total) statements were applied and stay in the database. The last of them had ended before the stop."
        }
    }
}
