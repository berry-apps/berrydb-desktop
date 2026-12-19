import Foundation

/// SQL dialect of each DBMS — identifier quoting, LIMIT syntax, and SQL
/// generation for ChangeSet/table designer.
public protocol SQLDialect: Sendable {
    func quoteIdentifier(_ identifier: String) -> String
 /// LIMIT clause appended to the end of a SELECT (auto-LIMIT).
    func limitClause(_ limit: Int) -> String
    /// True when this dialect's `limitClause` is only valid on a query that
    /// already has an `ORDER BY` — T-SQL's `OFFSET...FETCH` (SQL Server's
    /// `limitClause`) is a hard syntax error without one, unlike every other
    /// dialect's `LIMIT`. Default `false`; `QueryService.applyAutoLimitIfNeeded`
 /// uses this to inject a no-op `ORDER BY` first instead of
    /// blindly appending `limitClause` to arbitrary SQL text and producing a
    /// broken statement.
    func requiresOrderByForLimit() -> Bool
    /// Boolean literal — SQLite/MySQL use 1/0, Postgres TRUE/FALSE.
    func boolLiteral(_ value: Bool) -> String
    /// Blob literal — X'..' for SQLite/MySQL, '\x..' for Postgres.
    func blobLiteral(_ data: Data) -> String
    /// String literal that the server reads back as `s`, for `literal(_:)`
    /// and the user-management statements. A requirement, not only an
    /// extension method, so that callers holding `any SQLDialect` reach a
    /// dialect's own spelling: an extension method is dispatched statically
    /// and would always run the default. T-SQL needs `N'...'` for text
    /// outside ASCII, MySQL a form for the backslash (`MySQLStringLiteral`).
    func stringLiteral(_ s: String) -> String
    /// A `LIKE` pattern that matches `text` character for character, and
    /// the escape character its `ESCAPE` clause must name, or nil when the
    /// pattern needs no `ESCAPE` clause. A requirement so that callers
    /// holding `any SQLDialect` reach SQL Server's form, which writes no
    /// clause.
    func likePattern(matching text: String) -> (pattern: String, escape: Unicode.Scalar?)
 /// EXPLAIN prefix — "EXPLAIN QUERY PLAN" on SQLite,
    /// "EXPLAIN [ANALYZE]" elsewhere.
    func explainPrefix(analyze: Bool) -> String
 /// Process/activity list query — nil when unsupported. Columns are
    /// normalized to: pid, user, db, state, query, seconds.
    func processListSQL() -> String?
 /// Statement that terminates a server session by id — nil when
    /// unsupported. `id` must be a server-provided numeric process id.
    func killSessionSQL(id: String) -> String?

 // MARK: User management
    //
    // All nil-when-unsupported, same shape as processListSQL/killSessionSQL —
    // SQLite (no user concept) overrides none of these and gets nil for
    // every one via the default implementations below.

    /// Lists this DBMS's users/roles — nil when unsupported. Columns
    /// normalized to: user, host, superuser, can_login. `host` is NULL for a
    /// DBMS without host-scoped users (Postgres); MySQL populates it.
    func listUsersSQL() -> String?
    /// Creates a new login-capable user — nil when unsupported. `host` is
    /// ignored where the DBMS has no host-scoped users (Postgres); MySQL
    /// defaults to `%` when nil.
    func createUserSQL(username: String, password: String, host: String?) -> String?
    /// Changes an existing user's password — nil when unsupported.
    func alterUserPasswordSQL(username: String, password: String, host: String?) -> String?
    /// Why `createUserSQL` and `alterUserPasswordSQL` cannot set `password`,
    /// or nil when they can. Both return nil for a password refused here, so
    /// a caller that gets nil from them reads the reason from this method.
    func passwordRejection(_ password: String) -> String?
    /// Drops a user — nil when unsupported. Can fail server-side if the user
    /// still owns objects; that error is surfaced as-is (no automatic
    /// REASSIGN/DROP OWNED).
    func dropUserSQL(username: String, host: String?) -> String?
    /// Grants a named privilege on `target` (a database name, or a
    /// dialect-native "everything" spelling) to a user — nil when
    /// unsupported. `privilege` is a dialect-native keyword from a curated
    /// picker (e.g. "CONNECT", "ALL PRIVILEGES"), not free text typed by the
    /// end user.
    func grantSQL(privilege: String, on target: String, to username: String, host: String?) -> String?
    /// Revokes a named privilege — same shape as `grantSQL`, nil when
    /// unsupported.
    func revokeSQL(privilege: String, on target: String, from username: String, host: String?) -> String?
    /// Lists a user's effective grants — nil when unsupported. Columns
    /// normalized to: target, privilege.
    func listGrantsSQL(for username: String, host: String?) -> String?

    /// Statement that removes every row from `table` but keeps the table
    /// itself (schema, indexes, and on Postgres/MySQL its identity/auto-
    /// increment sequence reset too) — SQLite has no `TRUNCATE` statement,
    /// so its dialect overrides this to `DELETE FROM` instead.
    func truncateSQL(_ table: TableRef) -> String

    /// Statement that opens a transaction on the session. Every app path
    /// that wraps its statements in a transaction sends this, so an engine
    /// whose spelling differs overrides it once instead of at each path.
    /// The commit and rollback statements stay `COMMIT` and `ROLLBACK`,
    /// which every engine with `capabilities.transactions` accepts.
    func beginTransactionSQL() -> String
}

extension SQLDialect {
    public func boolLiteral(_ value: Bool) -> String {
        value ? "TRUE" : "FALSE"
    }

    public func explainPrefix(analyze: Bool) -> String {
        analyze ? "EXPLAIN ANALYZE" : "EXPLAIN"
    }

    public func requiresOrderByForLimit() -> Bool { false }

    /// `%`, `_` and `!` each preceded by `!`, with `!` named in the
    /// `ESCAPE` clause. PostgreSQL
    /// (https://www.postgresql.org/docs/current/functions-matching.html#FUNCTIONS-LIKE),
    /// SQLite (https://www.sqlite.org/lang_expr.html#like) and MySQL
    /// (https://dev.mysql.com/doc/refman/8.4/en/string-comparison-functions.html#operator_like)
    /// define only the wildcards `%` and `_`. The clause is always written
    /// because without it MySQL's escape character is `\` under the default
    /// `sql_mode` and there is none under `NO_BACKSLASH_ESCAPES`, and SQLite
    /// has none at all, so no escaped pattern would mean the same on every
    /// engine. `!` holds no backslash and no quote, so its literal reads as
    /// itself in every dialect and `sql_mode`, and none of the engines
    /// treats it as a wildcard. Built on Unicode scalars, so a `%` followed
    /// by a combining mark, which `Character` comparison sees as a
    /// different character, is still escaped.
    public func likePattern(matching text: String) -> (pattern: String, escape: Unicode.Scalar?) {
        let escape: Unicode.Scalar = "!"
        var pattern = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == escape || scalar == "%" || scalar == "_" { pattern.append(escape) }
            pattern.append(scalar)
        }
        return (String(pattern), escape)
    }

    public func processListSQL() -> String? { nil }

    public func killSessionSQL(id: String) -> String? { nil }

    public func listUsersSQL() -> String? { nil }
    public func createUserSQL(username: String, password: String, host: String?) -> String? { nil }
    public func alterUserPasswordSQL(username: String, password: String, host: String?) -> String? { nil }
    public func passwordRejection(_ password: String) -> String? { nil }
    public func dropUserSQL(username: String, host: String?) -> String? { nil }
    public func grantSQL(privilege: String, on target: String, to username: String, host: String?) -> String? { nil }
    public func revokeSQL(privilege: String, on target: String, from username: String, host: String?) -> String? { nil }
    public func listGrantsSQL(for username: String, host: String?) -> String? { nil }

    public func truncateSQL(_ table: TableRef) -> String {
        "TRUNCATE TABLE \(qualifiedName(of: table));"
    }

    /// A plain `BEGIN` opens a transaction on SQLite
    /// (https://www.sqlite.org/lang_transaction.html), PostgreSQL
    /// (https://www.postgresql.org/docs/current/sql-begin.html) and MySQL,
    /// where it is an alias of `START TRANSACTION` outside stored programs
    /// (https://dev.mysql.com/doc/refman/8.4/en/commit.html). The leading
    /// `BEGIN` is also the word the DynamoDB and libSQL connections and the
    /// session state tracker read to recognise a transaction start.
    public func beginTransactionSQL() -> String { "BEGIN" }

    /// True when `id` is a bare server process id safe to embed in a KILL /
 /// pg_terminate_backend call. The value comes from the pid column
    /// of the process list, but guard defensively anyway.
    public static func isValidSessionID(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy(\.isNumber)
    }

    public func blobLiteral(_ data: Data) -> String {
        "X'" + data.map { String(format: "%02x", $0) }.joined() + "'"
    }

    /// Renders a BerryValue as a safe SQL literal. ChangeSet-generated SQL
    /// embeds literals because the driver contract executes plain SQL. Every
    /// string goes through the dialect's `stringLiteral` and every
    /// non-obvious type through a typed renderer, so nothing is interpolated
    /// raw.
    public func literal(_ value: BerryValue) -> String {
        switch value {
        case .null:
            return "NULL"
        case .bool(let b):
            return boolLiteral(b)
        case .int(let i):
            return String(i)
        case .double(let d):
            guard d.isFinite else {
                // `String(d)` spells these `inf`, `-inf` and `nan`, which SQL
                // reads as identifiers, so `nan` could silently name a column.
                // Quoted in the spelling PostgreSQL documents for float and
                // numeric input
                // (https://www.postgresql.org/docs/current/datatype-numeric.html).
                if d.isNaN { return stringLiteral("NaN") }
                return stringLiteral(d < 0 ? "-Infinity" : "Infinity")
            }
            return String(d)
        case .decimal(let s):
            // `.decimal` carries text, not a parsed number, and grid edits
            // produce it from typed text, so raw output is limited to a
            // well-formed number; anything else is quoted for the server to
            // convert or reject.
            return SQLNumericLiteral.isValid(s) ? s : stringLiteral(s)
        case .text(let s), .json(let s):
            return stringLiteral(s)
        case .bytes(let data):
            return blobLiteral(data)
        case .date(let components):
            let y = components.year ?? 0, m = components.month ?? 0, d = components.day ?? 0
            return stringLiteral(String(format: "%04d-%02d-%02d", y, m, d))
        case .timestamp(let date, _):
            return stringLiteral(Self.timestampFormatter.string(from: date))
        case .uuid(let uuid):
            return stringLiteral(uuid.uuidString.lowercased())
        case .unknown(let raw, _):
            return blobLiteral(raw)
        }
    }

    /// `'…'` with each `'` doubled, the standard SQL string literal. SQL is
    /// built as text because `DatabaseDriver.execute` has no separate
    /// parameter-binding path. A dialect whose server reads another
    /// character inside quotes as special overrides this, as `MySQLDialect`
    /// does for the backslash. A quote followed by a combining mark is
    /// doubled too; see `SQLQuoting` for why that needs care.
    public func stringLiteral(_ s: String) -> String {
        SQLQuoting.quoted(s, open: "'", close: "'")
    }
}

/// Space-separated UTC timestamp accepted by SQLite, Postgres, and MySQL.
private let _timestampFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return formatter
}()

extension SQLDialect {
    static var timestampFormatter: DateFormatter { _timestampFormatter }
}

extension SQLDialect {
    /// SELECT an entire table — the single SQL generation path for the grid.
    public func selectAll(from table: TableRef, limit: Int?) -> String {
        select(from: table, whereClause: nil, orderBy: nil, limit: limit)
    }

 /// Grid SELECT with optional user filter and column sort.
    /// `whereClause` is a raw user-authored fragment — same trust level as the
    /// SQL editor; `orderBy` column names are quoted by the dialect.
    public func select(
        from table: TableRef,
        whereClause: String?,
        orderBy: (column: String, ascending: Bool)?,
        limit: Int?
    ) -> String {
        var sql = "SELECT * FROM \(qualifiedName(of: table))"
        if let whereClause, !whereClause.trimmingCharacters(in: .whitespaces).isEmpty {
            sql += " WHERE \(whereClause)"
        }
        if let orderBy {
            sql += " ORDER BY \(quoteIdentifier(orderBy.column)) \(orderBy.ascending ? "ASC" : "DESC")"
        }
        if let limit { sql += " \(limitClause(limit))" }
        return sql
    }

    public func qualifiedName(of table: TableRef) -> String {
        if let db = table.database {
            return "\(quoteIdentifier(db)).\(quoteIdentifier(table.name))"
        }
        return quoteIdentifier(table.name)
    }
}

/// Shared dialect for SQLite and libSQL.
public struct SQLiteDialect: SQLDialect {
    public init() {}

    public func quoteIdentifier(_ identifier: String) -> String {
        SQLQuoting.quoted(identifier, open: "\"", close: "\"")
    }

    public func limitClause(_ limit: Int) -> String {
        "LIMIT \(limit)"
    }

    public func boolLiteral(_ value: Bool) -> String {
        value ? "1" : "0"
    }

    /// SQLite's readable plan variant; plain EXPLAIN dumps VM opcodes.
    public func explainPrefix(analyze: Bool) -> String {
        "EXPLAIN QUERY PLAN"
    }

    /// SQLite has no `TRUNCATE TABLE` statement — `DELETE FROM` with no
    /// WHERE clause is its equivalent (SQLite's own query planner already
    /// takes the fast "truncate optimization" path for this exact shape).
    public func truncateSQL(_ table: TableRef) -> String {
        "DELETE FROM \(quoteIdentifier(table.name));"
    }
}
