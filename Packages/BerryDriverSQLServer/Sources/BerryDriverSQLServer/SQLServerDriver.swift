import BerryDriverKit
import Foundation

/// `DatabaseDriver` for SQL Server via FreeTDS DB-Library
/// V2⚠️) — the one deliberate exception to this app's pure-Swift/no-FFI
/// rule. Bridges to FreeTDS (LGPL, dynamically linked) because TDS has no
/// REST/JSON surface to reuse the way DynamoDB/Qdrant do, and no
/// production-viable pure-Swift TDS implementation exists yet — see
/// for the researched alternatives and why
/// each was rejected.
public struct SQLServerDriver: DatabaseDriver {
    public static let id: DriverID = .sqlserver
    public static let displayName = "SQL Server"

 // Capability matrix: "SQL Server (V2⚠️)" column
    // kept in lockstep with that table EXCEPT cancelQuery, which the table
    // assumed (✅ "attention signal") before this driver actually existed.
    public static let capabilities = Capabilities(
        transactions: true,
 // ❌, contradicting's original assumption
        // a real finding, not a guess. FreeTDS DB-Library's `execute()` runs
        // fully BLOCKING calls (no async I/O to suspend/interrupt), and the
        // one candidate mechanism (a secondary connection issuing
        // `KILL <spid>`, the same pattern `PostgresDriverConnection` uses)
        // was implemented, tested against a real Dockerized SQL Server, and
        // reproducibly DEADLOCKED the process every time — confirmed via a
        // minimal standalone repro outside the test suite, not just a flaky
        // test. See `SQLServerConnection.cancelCurrentQuery()`'s doc comment
        // for the full investigation. Revisit only with real evidence a safe
        // mechanism exists — this doc comment is exactly the kind of
        // Record of reasoning before re-attempting
        // something already tried and reverted.
        cancelQuery: false,
        multipleDatabases: true,    // USE <db> on the same connection
        schemas: true,
        // Off until plans are requested with a SET ... ON / statement /
        // SET ... OFF sequence. The text prefix below puts SET SHOWPLAN_XML
        // in the same batch as the statement, which the documentation does
        // not allow, and a connection left with it on returns a plan for
        // every later statement instead of running it
        // (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-showplan-xml-transact-sql).
        explain: false,
        processList: true,
        serverSideCursor: true,
        keyValueBrowser: false,
        userManagement: true
    )

    public static let dialect: any SQLDialect = SQLServerDialect()

    public init() {}

    public func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        try await SQLServerConnection(config: config)
    }
}

public struct SQLServerDialect: SQLDialect {
    public init() {}

    public func quoteIdentifier(_ identifier: String) -> String {
        SQLQuoting.quoted(identifier, open: "[", close: "]")
    }

    /// `OFFSET...FETCH` (SQL Server 2012+), not `TOP N` — `TOP` is a PREFIX
    /// (`SELECT TOP N * FROM t`), which cannot be expressed through this
    /// method's suffix-only contract (`QueryService.applyAutoLimitIfNeeded`
    /// does plain string concatenation onto the end of the SQL text — see
    /// that file). `OFFSET...FETCH` requires a preceding `ORDER BY`, unlike
    /// every other dialect's `LIMIT` — see `requiresOrderByForLimit()`.
    public func limitClause(_ limit: Int) -> String {
        "OFFSET 0 ROWS FETCH NEXT \(limit) ROWS ONLY"
    }

    public func requiresOrderByForLimit() -> Bool { true }

    public var transactions: TransactionDialect { .transactSQL }

    /// `%`, `_` and `[` each wrapped in brackets, with no escape character.
    /// The T-SQL `LIKE` reference
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/like-transact-sql)
    /// applies to SQL Server, Azure SQL and Azure Synapse Analytics; its
    /// Syntax section states that `ESCAPE` is not supported in Azure Synapse
    /// Analytics, which connects through this dialect, so an `ESCAPE` clause
    /// would fail there. Its section "Use wildcard characters as literals"
    /// gives `[%]`, `[_]` and `[[]` as the literal forms of the three
    /// wildcards. The other characters stay as typed: the same table lists
    /// `LIKE ']'` as matching `]`, so `]` outside a set is ordinary, and the
    /// reference gives `^` a meaning only as the first character inside
    /// brackets, the negated set `[^]` of its Arguments table. A set written
    /// here holds exactly one wildcard, so no `^`, `-` or `]` ever lands
    /// inside one. `!` is ordinary too, since no `ESCAPE` clause names it.
    ///
    /// A set holds the wildcard together with the combining marks after it,
    /// the whole `Character`. A mark written after the closing bracket
    /// attaches to the `]` instead: against SQL Server 2022 (16.0.4335.5,
    /// `SQL_Latin1_General_CP1_CI_AS`), `[%]` followed by U+0301 matched
    /// `%` and not `%` followed by U+0301, while `[%` U+0301 `]` matched
    /// only the latter, as `ESCAPE` does.
    public func likePattern(_ value: String, match: LikeMatch) -> String? {
        var pattern = ""
        for character in value {
            if let first = character.unicodeScalars.first, first == "%" || first == "_" || first == "[" {
                pattern.unicodeScalars.append("[")
                pattern.unicodeScalars.append(contentsOf: character.unicodeScalars)
                pattern.unicodeScalars.append("]")
            } else {
                pattern.unicodeScalars.append(contentsOf: character.unicodeScalars)
            }
        }
        return stringLiteral(match.pattern(around: pattern))
    }

    public func blobLiteral(_ data: Data) -> String {
        "0x" + data.map { String(format: "%02x", $0) }.joined()
    }

    /// A string constant, written as a Unicode constant `N'...'` when the
    /// text holds a character outside ASCII and as a plain `'...'` otherwise.
    ///
    /// T-SQL types a literal without the `N` as non-Unicode text in the code
    /// page of the database's collation, so a character outside that code
    /// page is replaced before the value reaches an `NVARCHAR` column or is
    /// compared with a catalog name
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/nchar-and-nvarchar-transact-sql).
    /// Observed against SQL Server 2022 with the collation
    /// `SQL_Latin1_General_CP1_CI_AS`: Vietnamese letters written without the
    /// prefix were stored as "?", and a schema name holding them equalled no
    /// schema name.
    ///
    /// The prefix is not written on every string because an `nvarchar`
    /// constant changes how a `varchar` column compares with it: `nvarchar`
    /// has the higher data type precedence, so the column is converted
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/data-type-precedence-transact-sql),
    /// and under a SQL collation such as `SQL_Latin1_General_CP1_CI_AS` that
    /// conversion turns an index seek on the column into a scan
    /// (https://sqlquantumleap.com/2017/07/10/impact-on-indexes-when-mixing-varchar-and-nvarchar-types/).
    /// Primary-key matches of grid edits and foreign-key navigation compare
    /// such columns, mostly with ASCII values. A plain literal loses nothing
    /// for ASCII text: every Windows and OEM code page encodes 0x00 through
    /// 0x7F as ASCII (https://learn.microsoft.com/en-us/windows/win32/intl/code-pages),
    /// and so does UTF-8, the encoding of the UTF-8 collations
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/collations/collation-and-unicode-support).
    public func stringLiteral(_ s: String) -> String {
        let quoted = SQLQuoting.quoted(s, open: "'", close: "'")
        return s.utf8.allSatisfy { $0 < 0x80 } ? quoted : "N" + quoted
    }

    /// `literal(_:)`, and outside ASCII a comparison by code point unless the
    /// catalog says the column is Unicode.
    ///
    /// `N'...'` converts a `char` or `varchar` column to `nvarchar`, and the
    /// comparison then follows the Unicode rules of the column's collation.
    /// Under a SQL collation those are not the rules the column's own unique
    /// index follows. Observed on SQL Server 2022 with
    /// `SQL_Latin1_General_CP1_CI_AS`: a primary key held both `Strasse` and
    /// `Straße`, and `= N'Straße'` matched the two rows, so one edited row
    /// changed or deleted another. Leaving the prefix out is no way around it:
    /// the literal then passes through the code page of the database's
    /// collation, and on a `varchar` column with a UTF-8 collation a
    /// Vietnamese name matched the row that held `?` in place of its letters.
    ///
    /// An explicit binary collation decides the comparison whatever the
    /// column's own is
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/collation-precedence-transact-sql),
    /// and a `_BIN2` one compares code points
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/collations/collation-and-unicode-support),
    /// so only the value the driver read matches. The server scans the key
    /// instead of seeking it, as it does under a SQL collation for `N'...'`
    /// alone. A type that is not known to be Unicode, an alias type
    /// included, takes this form too: it is never wrong there, only slower.
    public func literal(_ value: BerryValue, catalogType: String?) -> String {
        let rendered = literal(value)
        guard rendered.utf8.starts(with: "N'".utf8) else { return rendered }
        switch catalogType?.lowercased() {
        case "nchar", "nvarchar", "sysname": return rendered
        default: return rendered + " COLLATE Latin1_General_100_BIN2"
        }
    }

    /// Only for types the server compares by the very value the driver read.
    /// Left out: `text`, `ntext` and `xml`, which `=` does not take, `float`
    /// and `real`, `money`, whose text DB-Library rounds, and the types the
    /// driver hands on undecoded, such as `datetime2` and
    /// `uniqueidentifier`. Text is compared by code point whatever the
    /// column's collation is, as in `literal(_:catalogType:)`, so that a
    /// change of letter case counts as one. Trailing spaces never do
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/string-comparison-assignment).
    /// The literal is Unicode for ASCII text too: compared with a plain one,
    /// a `varchar` column is converted to code page 1252, that of the binary
    /// collation, and on SQL Server 2022 U+01A1, an "o" with a horn, in a
    /// column of another code page then equalled a plain "o".
    public func nullSafeEquals(_ column: String, _ value: BerryValue, catalogType: String?) -> String? {
        let name = quoteIdentifier(column)
        if value.isNull { return "\(name) IS NULL" }
        guard let type = catalogType?.lowercased() else { return nil }
        let isComparable = switch value {
        case .int: ["tinyint", "smallint", "int", "bigint"].contains(type)
        case .bool: type == "bit"
        case .decimal: ["decimal", "numeric"].contains(type)
        case .timestamp(let date, _): ["datetime", "smalldatetime"].contains(type) && ReadValueExactness.isExact(date)
        case .text(let text): Self.isWhole(text, type: type) && ReadValueExactness.isExact(text)
        default: false
        }
        guard isComparable else { return nil }
        guard case .text(let text) = value else { return "\(name) = \(literal(value))" }
        return "\(name) = N\(SQLQuoting.quoted(text, open: "'", close: "'")) COLLATE Latin1_General_100_BIN2"
    }

    /// Whether `text` is all the server holds in a column of one of the
    /// compared text types. The server cuts a `(max)` value at `@@TEXTSIZE`
    /// bytes, 4096 on a DB-Library session (measured on SQL Server 2022), and
    /// the catalog's type name does not tell `(max)` from a length. A
    /// `varchar` character takes no more bytes in its code page than in
    /// UTF-8, and an `nvarchar` one takes two for each UTF-16 unit.
    private static func isWhole(_ text: String, type: String) -> Bool {
        switch type {
        case "char", "varchar": text.utf8.count < 4096
        case "nchar", "nvarchar", "sysname": text.utf16.count < 2048
        default: false
        }
    }

    /// T-SQL has no `TRUE` and `FALSE` constants: `bit` takes 1 and 0
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/bit-transact-sql).
    /// SQL Server 2022 answered an unquoted `TRUE` with "Invalid column name".
    public func boolLiteral(_ value: Bool) -> String {
        value ? "1" : "0"
    }

    /// `stringLiteral` already writes a quoted string, `N'…'` outside ASCII,
    /// which `CREATE LOGIN ... WITH PASSWORD` takes.
    public func plainQuotedString(_ s: String) -> String {
        stringLiteral(s)
    }

    /// `'yyyyMMdd'`, which every date type reads the same whatever
    /// `SET DATEFORMAT` and `SET LANGUAGE` say. `'yyyy-MM-dd'` is not: SQL
    /// Server 2022 read `'2024-03-04'` into a `datetime` as 3 April under
    /// `SET DATEFORMAT dmy`.
    public func dateLiteral(_ components: DateComponents) -> String {
        let y = components.year ?? 0, m = components.month ?? 0, d = components.day ?? 0
        return stringLiteral(String(format: "%04d%02d%02d", y, m, d))
    }

    /// `'yyyy-MM-ddTHH:mm:ss.fff'` in UTC, without an offset: `datetime` and
    /// `smalldatetime`, the types the driver decodes to a timestamp, store
    /// none. The `T` makes it the ISO 8601 form, which does not depend on
    /// `SET DATEFORMAT` or `SET LANGUAGE`; with a space in its place, SQL
    /// Server 2022 swapped day and month under `SET LANGUAGE British`.
    ///
    /// Three fraction digits: `datetime` holds no more, and a literal with
    /// more fails to convert to it
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/datetime-transact-sql).
    /// Rounded to the millisecond, the precision `datetime` itself rounds
    /// from to its ticks of .000, .003 and .007 seconds, so a value read back
    /// and written again lands on the same tick.
    public func timestampLiteral(_ date: Date, hasTimezone: Bool) -> String {
        stringLiteral(SQLTimestampText.utc(date, fractionDigits: 3, separator: "T"))
    }

    /// `SET SHOWPLAN_XML ON` is a session-state toggle applied BEFORE the
    /// statement, not a text prefix on the statement itself the way
    /// `EXPLAIN`/`EXPLAIN ANALYZE` are for Postgres/MySQL/SQLite — SQL
    /// Server's actual plan-XML output requires running that SET, then the
    /// original statement, THEN `SET SHOWPLAN_XML OFF` (the statement does
    /// NOT execute while SHOWPLAN_XML is on — it returns the plan instead of
    /// results). This doesn't fit `explainPrefix(analyze:) -> String`'s
    /// single-string-prefix shape at all; returning a prefix here would
    /// silently produce a broken/no-op EXPLAIN rather than a real plan.
    /// So `capabilities.explain` is false for this driver, and every caller
    /// checks it before building a statement from this prefix.
    public func explainPrefix(analyze: Bool) -> String {
        "SET SHOWPLAN_XML ON;\n-- BerryDB: SQL Server's plan output needs a multi-statement SET/run/SET sequence, not a text prefix — see SQLServerDialect.explainPrefix's doc comment. This EXPLAIN is a known v1 gap."
    }

    /// `@@SPID` leaves out only the connection that reads the list; the
    /// app's other sessions are listed and marked by the reader.
    /// `sys.dm_exec_sql_text` needs `CROSS APPLY` since it is a table-valued
    /// function keyed by `sql_handle`, not a plain join column.
    /// `login_time` is printed in style 126, ISO 8601 with milliseconds, so
    /// the session's start compares exactly between two reads
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/cast-and-convert-transact-sql#date-and-time-styles).
    /// `statement_start` counts seconds since 1970 in UTC from days and the
    /// milliseconds of the day, because `DATEDIFF` returns an `int`, which
    /// seconds since 1970 overflow in 2038, and `DATEDIFF_BIG` needs SQL
    /// Server 2016
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/datediff-big-transact-sql).
    /// The alias `user` is delimited: `USER` is a reserved keyword, which
    /// Transact-SQL takes as an identifier only between delimiters
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/reserved-keywords-transact-sql).
    public func processListSQL() -> String? {
        """
        SELECT r.session_id AS pid, s.login_name AS [user], DB_NAME(r.database_id) AS db,
               r.status AS state, t.text AS query,
               DATEDIFF(SECOND, r.start_time, GETDATE()) AS seconds,
               s.program_name AS application, s.host_name AS client,
               CONVERT(varchar(33), s.login_time, 126) AS session_start,
               CAST(DATEDIFF(DAY, '19700101', r.start_time) AS float) * 86400
                   + CAST(DATEDIFF(MILLISECOND, CAST(r.start_time AS date), r.start_time) AS float) / 1000
                   + DATEDIFF(SECOND, GETDATE(), GETUTCDATE()) AS statement_start
        FROM sys.dm_exec_requests r
        JOIN sys.dm_exec_sessions s ON s.session_id = r.session_id
        CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) t
        WHERE r.session_id <> @@SPID AND t.text IS NOT NULL
        ORDER BY r.start_time DESC
        """
    }

    public func killSessionSQL(id: String) -> String? {
        guard Self.isValidSessionID(id) else { return nil }
        return "KILL \(id)"
    }

    /// Nil without a schema, which the server would then take from the
    /// user's default schema. A trigger on a table is named by its schema
    /// alone
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/drop-trigger-transact-sql).
    /// Nil for an index, which `DROP INDEX` finds only with its table
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/drop-index-transact-sql).
    /// `DROP VIEW` and the routine statements take no database name, so the
    /// statement acts on the session's current database.
    public func dropObjectSQL(kind: SchemaObjectKind, ref: TableRef) -> String? {
        guard ref.database != nil else { return nil }
        switch kind {
        case .table, .view, .function, .procedure, .trigger: return dropStatement(kind: kind, ref: ref)
        case .index: return nil
        }
    }

 // MARK: User management — SQL Server logins are server-level
    // (like Postgres roles, not host-scoped like MySQL) — `host` is ignored.

    public func listUsersSQL() -> String? {
        """
        SELECT name AS user, NULL AS host, IS_SRVROLEMEMBER('sysadmin', name) AS superuser,
               CASE WHEN is_disabled = 0 THEN 1 ELSE 0 END AS can_login
        FROM sys.sql_logins
        WHERE name NOT LIKE '##%'
        ORDER BY name
        """
    }

    public func createUserSQL(username: String, password: String, host: String?) -> String? {
        "CREATE LOGIN \(quoteIdentifier(username)) WITH PASSWORD = \(plainQuotedString(password))"
    }

    public func alterUserPasswordSQL(username: String, password: String, host: String?) -> String? {
        "ALTER LOGIN \(quoteIdentifier(username)) WITH PASSWORD = \(plainQuotedString(password))"
    }

    public func dropUserSQL(username: String, host: String?) -> String? {
        "DROP LOGIN \(quoteIdentifier(username))"
    }

    /// The fixed server roles of every release this driver connects to
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/server-level-roles).
    /// `public` is left out because its membership cannot be changed, and
    /// the `##MS_...##` roles because releases before SQL Server 2022 do not
    /// have them. Marked as high privilege: `sysadmin`, which can do
    /// anything; `securityadmin`, which that page says to treat as equal to
    /// it; `serveradmin`, which changes the server's configuration and shuts
    /// it down; `setupadmin`, which adds linked servers.
    public func grantOptions() -> [GrantOption] {
        ["dbcreator", "processadmin", "diskadmin", "bulkadmin"].map { GrantOption($0, scope: .serverRole) }
            + ["setupadmin", "serveradmin", "securityadmin", "sysadmin"].map {
                GrantOption($0, scope: .serverRole, isHighPrivilege: true)
            }
    }

    /// `privilege` is the name of a server role; `target` is ignored. A
    /// database role needs a database user made for the login first
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-user-transact-sql),
    /// which `createUserSQL` does not create.
    public func grantSQL(privilege: String, on target: String, to username: String, host: String?) -> String? {
        "ALTER SERVER ROLE \(quoteIdentifier(privilege)) ADD MEMBER \(quoteIdentifier(username))"
    }

    public func revokeSQL(privilege: String, on target: String, from username: String, host: String?) -> String? {
        "ALTER SERVER ROLE \(quoteIdentifier(privilege)) DROP MEMBER \(quoteIdentifier(username))"
    }

    public func listGrantsSQL(for username: String, host: String?) -> String? {
        """
        SELECT sr.name AS target, 'server role' AS privilege
        FROM sys.server_role_members srm
        JOIN sys.server_principals sr ON sr.principal_id = srm.role_principal_id
        JOIN sys.server_principals m ON m.principal_id = srm.member_principal_id
        WHERE m.name = \(stringLiteral(username))
        ORDER BY sr.name
        """
    }
}
