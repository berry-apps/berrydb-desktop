import BerryDriverKit
import Foundation
import PostgresNIO

public struct PostgresDriver: DatabaseDriver {
    public static let id: DriverID = .postgres
    public static let displayName = "PostgreSQL"

 // Capability matrix:
    public static let capabilities = Capabilities(
        transactions: true,
        cancelQuery: true,          // pg_cancel_backend on a secondary connection
        multipleDatabases: true,
        schemas: true,
        explain: true,
        processList: true,
        serverSideCursor: true,
        keyValueBrowser: false,
        userManagement: true
    )

    public static let dialect: any SQLDialect = PostgresDialect()

    public init() {}

    public func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        try await PostgresDriverConnection(config: config)
    }
}

public struct PostgresDialect: SQLDialect, BitLiteralWriting {
    public init() {}

    public var transactions: TransactionDialect { .postgres }

    public func quoteIdentifier(_ identifier: String) -> String {
        SQLQuoting.quoted(identifier, open: "\"", close: "\"")
    }

    public func limitClause(_ limit: Int) -> String {
        "LIMIT \(limit)"
    }

    public var planSupport: PlanSupport { PlanSupport(estimated: true, actualForReads: true) }

    /// With BUFFERS, the measured plan has the buffer hits and reads as more
    /// detail lines under each node, which `ExplainTreeParser` reads like the
    /// others.
    ///
    /// The structured form names the schema of a table only with VERBOSE.
    public func planSteps(for request: PlanRequest) -> PlanSteps {
        let (prefix, format): (String, PlanFormat) = switch (request.detail, request.kind) {
        case (.text, .estimated): ("EXPLAIN", .postgresText)
        case (.text, .actual): ("EXPLAIN (ANALYZE, BUFFERS)", .postgresText)
        case (.structured, .estimated): ("EXPLAIN (VERBOSE, FORMAT JSON)", .postgresJSON)
        case (.structured, .actual): ("EXPLAIN (ANALYZE, VERBOSE, BUFFERS, SETTINGS, FORMAT JSON)", .postgresJSON)
        }
        return PlanSteps(plan: "\(prefix) \(request.statement)", format: format, kind: request.kind)
    }

    public func blobLiteral(_ data: Data) -> String {
        SQLQuoting.hex(data, prefix: "'\\x", suffix: "'")
    }

    /// `'…'` with `'` doubled. With `standard_conforming_strings` on, the
    /// default since PostgreSQL 9.1, a backslash in `'…'` is an ordinary
    /// character
    /// (https://www.postgresql.org/docs/current/runtime-config-compatible.html#GUC-STANDARD-CONFORMING-STRINGS).
    public func stringLiteral(_ s: String) -> String {
        SQLQuoting.quoted(s, open: "'", close: "'")
    }

    /// A `bit` column takes digits in a string and refuses a number
    /// (PostgreSQL 16.16).
    public func bitLiteral(_ value: BerryValue) -> String {
        if case .int(let digits) = value { stringLiteral(String(digits)) } else { literal(value) }
    }

    /// The same form as `stringLiteral`, which is already a plain quoted
    /// string; a role's password takes it.
    public func plainQuotedString(_ s: String) -> String {
        stringLiteral(s)
    }

    public func likePattern(_ value: String, match: LikeMatch) -> String? {
        likePatternWithEscapeClause(value, match: match)
    }

    /// A `timestamptz` value is an instant, and a literal without an offset
    /// is read in the session's `TimeZone`
    /// (https://www.postgresql.org/docs/current/datatype-datetime.html#DATATYPE-TIMEZONES),
    /// so it is written with `+00:00` and lands on the same instant in a
    /// session in any zone. A `timestamp` without time zone is decoded as its
    /// wall-clock time in UTC and written back as that wall-clock time, with
    /// no offset, which the type would ignore anyway.
    public func timestampLiteral(_ date: Date, hasTimezone: Bool) -> String {
        stringLiteral(SQLTimestampText.utc(date, fractionDigits: 6) + (hasTimezone ? "+00:00" : ""))
    }

    /// Only for types the server compares by the very value the driver read.
    /// Left out: `json` and `xml`, which have no equality operator
    /// (https://www.postgresql.org/docs/current/functions-json.html), `real`
    /// and `double precision`, whose "comparing two floating-point values for
    /// equality might not always work as expected"
    /// (https://www.postgresql.org/docs/current/datatype-numeric.html#DATATYPE-FLOAT),
    /// `bytea`, and every type the driver hands on undecoded, such as arrays,
    /// enums and domains. `text` follows the column's collation, which
    /// compares by byte unless it was created nondeterministic
    /// (https://www.postgresql.org/docs/current/collation.html#COLLATION-NONDETERMINISTIC).
    public func nullSafeEquals(_ column: String, _ value: BerryValue, catalogType: String?) -> String? {
        let name = quoteIdentifier(column)
        if value.isNull { return "\(name) IS NULL" }
        let isComparable = switch (value, catalogType.map(ReadValueExactness.typeName)) {
        case (.int, "smallint"), (.int, "integer"), (.int, "bigint"), (.decimal, "numeric"), (.bool, "boolean"),
             (.uuid, "uuid"), (.date, "date"), (.text, "date"):
            true
        case (.text(let text), "text"), (.text(let text), "character varying"), (.text(let text), "character"),
             (.json(let text), "jsonb"):
            ReadValueExactness.isExact(text)
        case (.timestamp(let date, false), "timestamp without time zone"),
             (.timestamp(let date, true), "timestamp with time zone"):
            ReadValueExactness.isExact(date)
        default:
            false
        }
        return isComparable ? "\(name) = \(literal(value))" : nil
    }

    /// `pg_backend_pid()` leaves out only the connection that reads the
    /// list; the app's other sessions are listed and marked by the reader.
    /// `backend_start` is printed as text, so the session's start compares
    /// exactly between two reads. `host()` gives the client's address
    /// without the netmask a cast of `inet` to text appends
    /// (https://www.postgresql.org/docs/current/functions-net.html). The
    /// columns are those of
    /// https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ACTIVITY-VIEW.
    public func processListSQL() -> String? {
        """
        SELECT pid, usename AS user, datname AS db, state, query,
               EXTRACT(EPOCH FROM (now() - query_start))::int AS seconds,
               application_name AS application, host(client_addr) AS client,
               EXTRACT(EPOCH FROM backend_start)::text AS session_start,
               EXTRACT(EPOCH FROM query_start)::float8 AS statement_start,
               EXTRACT(EPOCH FROM (now() - xact_start))::int AS transaction_seconds
        FROM pg_stat_activity
        WHERE pid <> pg_backend_pid() AND query IS NOT NULL
        ORDER BY query_start DESC NULLS LAST
        """
    }

    public func killSessionSQL(id: String) -> String? {
        guard Self.isValidSessionID(id) else { return nil }
        return "SELECT pg_terminate_backend(\(id))"
    }

    /// Nil without a schema, which PostgreSQL would then take from the
    /// session's `search_path`
    /// (https://www.postgresql.org/docs/current/ddl-schemas.html#DDL-SCHEMAS-PATH).
    /// Nil for a trigger, whose name is unique only within its table
    /// (https://www.postgresql.org/docs/current/sql-droptrigger.html). Nil
    /// for a routine, which its argument types identify
    /// (https://www.postgresql.org/docs/current/sql-dropfunction.html): `ref`
    /// holds the routine's name and arguments as one unquoted text, and a
    /// type in it carries its schema only when the search path of the
    /// session that listed it did not reach the type.
    public func dropObjectSQL(kind: SchemaObjectKind, ref: TableRef) -> String? {
        guard ref.database != nil else { return nil }
        switch kind {
        case .table, .view, .index: return dropStatement(kind: kind, ref: ref)
        case .trigger, .function, .procedure: return nil
        }
    }

 // MARK: User management — roles are global (not per-database);
    // a login-capable role is what this app calls a "user". `host` is
    // ignored: Postgres roles have no host-scoping concept.

    public func listUsersSQL() -> String? {
        """
        SELECT rolname AS user, NULL AS host, rolsuper AS superuser, rolcanlogin AS can_login
        FROM pg_roles
        WHERE rolname NOT LIKE 'pg\\_%'
        ORDER BY rolname
        """
    }

    public func createUserSQL(username: String, password: String, host: String?) -> String? {
        "CREATE ROLE \(quoteIdentifier(username)) WITH LOGIN PASSWORD \(plainQuotedString(password))"
    }

    public func alterUserPasswordSQL(username: String, password: String, host: String?) -> String? {
        "ALTER ROLE \(quoteIdentifier(username)) WITH PASSWORD \(plainQuotedString(password))"
    }

    public func dropUserSQL(username: String, host: String?) -> String? {
        "DROP ROLE \(quoteIdentifier(username))"
    }

    /// The privileges `GRANT ... ON DATABASE` accepts
    /// (https://www.postgresql.org/docs/current/sql-grant.html). SELECT,
    /// INSERT, UPDATE and DELETE belong to tables and are refused there.
    public func grantOptions() -> [GrantOption] {
        ["CONNECT", "CREATE", "TEMPORARY", "ALL PRIVILEGES"].map { GrantOption($0, scope: .database) }
    }

    public func grantSQL(privilege: String, on target: String, to username: String, host: String?) -> String? {
        "GRANT \(privilege) ON DATABASE \(quoteIdentifier(target)) TO \(quoteIdentifier(username))"
    }

    public func revokeSQL(privilege: String, on target: String, from username: String, host: String?) -> String? {
        "REVOKE \(privilege) ON DATABASE \(quoteIdentifier(target)) FROM \(quoteIdentifier(username))"
    }

    public func listGrantsSQL(for username: String, host: String?) -> String? {
        """
        SELECT datname AS target, privilege_type AS privilege
        FROM pg_database, aclexplode(coalesce(datacl, acldefault('d', datdba))) AS acl
        JOIN pg_roles ON pg_roles.oid = acl.grantee
        WHERE pg_roles.rolname = \(stringLiteral(username))
        ORDER BY datname, privilege_type
        """
    }
}
