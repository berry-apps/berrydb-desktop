import Foundation

/// Where `SQLDialect.likePattern` looks for the value in a column's text.
public enum LikeMatch: Sendable {
    case contains
    case prefix

    /// `escaped`, a value whose own wildcards are escaped, with the `%` this
    /// match needs around it.
    public func pattern(around escaped: String) -> String {
        switch self {
        case .contains: "%" + escaped + "%"
        case .prefix: escaped + "%"
        }
    }
}

/// What a `LIKE` compares with, before it is written into a statement.
public struct LikePattern: Sendable, Equatable {
    public let text: String
    /// `!` stands before each wildcard that is meant as it is, which the
    /// statement has to say. Without it the text escapes them by itself.
    public let hasEscapeClause: Bool

    public init(text: String, hasEscapeClause: Bool) {
        self.text = text
        self.hasEscapeClause = hasEscapeClause
    }

    /// The right-hand side of the `LIKE`, where `written` is the text as a
    /// literal or as the place of a parameter.
    public func operand(_ written: String) -> String { hasEscapeClause ? written + " ESCAPE '!'" : written }
}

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
    /// Words, and pairs of words with one space between them, that keep
    /// `limitClause` from being added to a query that has them outside
    /// parentheses. The server refuses a limit after them, or, with INTO,
    /// takes it and stores only that many rows.
    var limitBlockers: Set<String> { get }
    /// Boolean literal — SQLite/MySQL/SQL Server use 1/0, Postgres TRUE/FALSE.
    func boolLiteral(_ value: Bool) -> String
    /// Blob literal — X'..' for SQLite/MySQL, E'\\x..' for Postgres.
    func blobLiteral(_ data: Data) -> String
    /// String literal that the server reads back as `s`, for `literal(_:)`
    /// and the user-management statements. A requirement, not only an
    /// extension method, so that callers holding `any SQLDialect` reach a
    /// dialect's own spelling: an extension method is dispatched statically
    /// and would always run the default. T-SQL needs `N'...'` for text
    /// outside ASCII, MySQL a form for the backslash (`MySQLStringLiteral`).
    func stringLiteral(_ s: String) -> String
    /// A string literal in the plain quoted form, for positions whose
    /// grammar takes nothing else, such as a password after MySQL's
    /// `IDENTIFIED BY`, where `stringLiteral`'s hexadecimal form for a
    /// backslash is a syntax error. No default, so each dialect states how
    /// its server reads a quoted string.
    func plainQuotedString(_ s: String) -> String
    /// Renders a value as a SQL literal. A requirement so that a dialect's
    /// own rendering is reached through `any SQLDialect`, the type grid
    /// edits, CSV import, the SQL export and the clipboard hold; the default
    /// builds it from the typed literals below.
    func literal(_ value: BerryValue) -> String
    /// `value` as a literal to compare with a column whose type the catalog
    /// names `catalogType`, or nil when it is not known. Grid edits find
    /// their row with it, so on every engine it must match only what equals
    /// `value` in the column. A requirement because on SQL Server the plain
    /// literal can match a second row; the default is `literal(_:)`. Not for
    /// a value that is written: there `literal(_:)` keeps every character.
    func literal(_ value: BerryValue, catalogType: String?) -> String
    /// A condition that holds while `column`, a name not yet quoted, still
    /// has `value`, which a driver read from it, and NULL is a value like any
    /// other. Nil when that cannot be told: the type is not known, the driver
    /// rounds or shortens what it reads, or the server has no equality for
    /// it. A grid edit adds it to its WHERE, so a condition that fails for a
    /// row nobody changed would refuse to save it; one that misses a change
    /// only leaves it unnoticed. The value is a literal, so the condition is
    /// `IS NULL` or an equality, without an operator that differs by engine.
    /// The default is nil: a dialect names the types it compares.
    func nullSafeEquals(_ column: String, _ value: BerryValue, catalogType: String?) -> String?
    /// An infinite floating-point number. The default is the text that a
    /// server with a type for it converts.
    func infinityLiteral(isNegative: Bool) -> String
    /// A calendar date, without a time or an offset.
    func dateLiteral(_ components: DateComponents) -> String
    /// A time as a literal. `hasTimezone` is the flag the driver decoded the
    /// value with: true for a moment, such as one of PostgreSQL's
    /// `timestamptz`, false for a wall-clock time decoded as UTC. A moment is
    /// written so that it stays the same in a session of any time zone.
    func timestampLiteral(_ date: Date, hasTimezone: Bool) -> String
    /// A query whose first value tells `adjustedForQuotingSettings(_:)` how
    /// the session reads a quoted string now, or nil when
    /// `plainQuotedString` writes the same text for every session.
    func quotingSettingsSQL() -> String?
    /// This dialect with `plainQuotedString` fitted to a session whose
    /// `quotingSettingsSQL` returned `value`, or nil `value` when it could not
    /// be read.
    func adjustedForQuotingSettings(_ value: BerryValue?) -> any SQLDialect
    /// The pattern of a `LIKE` that finds `value` as typed, none of its
    /// characters acting as a wildcard. Nil on an engine without `LIKE`. No
    /// default: which characters are wildcards and how they are escaped differ
    /// by engine, and a dialect that inherited another's answer would match
    /// other rows or fail on the server.
    func likePattern(_ value: String, match: LikeMatch) -> LikePattern?
    /// The kinds of plan `planSteps(for:)` can ask for. The default is none,
    /// so a new engine is asked for no plan until its dialect says how.
    var planSupport: PlanSupport { get }
    /// The batches that ask for the plan of `request.statement`. Throws
    /// `PlanRequestRefused.unsupported` for a kind `planSupport` leaves out.
    ///
    /// The statement is put in as it is. A caller first makes sure that it is
    /// one statement that has a plan: put behind an `EXPLAIN`, a second
    /// statement in the text would run.
    func planSteps(for request: PlanRequest) throws -> PlanSteps
    /// Lists the server's sessions, one row each; nil when unsupported.
    /// Columns: `pid`, `user`, `db`, `state` in the engine's word, `query`,
    /// `seconds` since the statement began. Where the engine has them also
    /// `application`, `client`, `session_start`, `statement_start`,
    /// `transaction_seconds`, `phase` (a word `SessionActivityState` reads,
    /// where `state` alone does not tell), `wait`, `lock_wait` as 0 or 1,
    /// `progress` in percent, and `end_needs`, the privilege the login
    /// lacks to act on that session.
    func processListSQL() -> String?
    /// What the sessions view asks and sends beyond that list. The default
    /// is nil: the view then lists sessions and can end them.
    var activity: ActivitySQL? { get }
    /// Where the server records what its statements cost. The default is nil:
    /// the engine keeps no such record.
    var statementStatistics: StatementStatisticsSQL? { get }
 /// Statement that terminates a server session by id — nil when
    /// unsupported. `id` must be a server-provided numeric process id.
    func killSessionSQL(id: String) -> String?

 // MARK: User management
    //
    // All nil-when-unsupported, same shape as processListSQL/killSessionSQL —
    // SQLite (no user concept) overrides none of these and gets nil for
    // every one via the default implementations below. The accounts are read
    // through `AccountReading`.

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
    /// What the user designer can grant with `grantSQL`, in the order the
    /// picker shows it; empty when the engine has no such grants. Each engine
    /// lists only what its own statement accepts: a choice the server refuses
    /// fails after the account was created, which MySQL then keeps.
    func grantOptions() -> [GrantOption]
    /// Grants a named privilege on `target`, a database name, to a user —
    /// nil when unsupported. On SQL Server `privilege` names a server role
    /// and `target` is ignored. `privilege` is written into the statement as
    /// a keyword on the other engines, so it must be the `id` of one of
    /// `grantOptions()`, never text typed by the user.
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

    /// Statement that drops the object `ref` names and no other, or nil when
    /// a kind and a name do not identify one object on this engine: the
    /// caller then leaves the object alone and says so. `ref.database` is
    /// the object's schema, as in `SchemaObject`. The statement quotes the
    /// name and writes the schema, since a server resolves a bare name by
    /// its own search order and can find another object, and it has no
    /// `IF EXISTS`, which would report an object that is no longer there as
    /// dropped. The default is nil, so a new engine drops nothing until its
    /// dialect states how it names an object.
    func dropObjectSQL(kind: SchemaObjectKind, ref: TableRef) -> String?

    /// The statements that open, end and nest a transaction on this engine,
    /// and what it does with schema changes inside one. No default: an
    /// engine that inherited another's statements would fail, or run without
    /// a transaction where one was promised.
    var transactions: TransactionDialect { get }
}

extension SQLDialect {
    public func boolLiteral(_ value: Bool) -> String {
        value ? "TRUE" : "FALSE"
    }

    public var planSupport: PlanSupport { .none }

    public func planSteps(for request: PlanRequest) throws -> PlanSteps {
        throw PlanRequestRefused.unsupported(request.kind)
    }

    public func requiresOrderByForLimit() -> Bool { false }

    /// PostgreSQL takes `LIMIT` after `OFFSET` and `FOR UPDATE` (checked on
    /// servers by `PostgresRowLimitTests`).
    public var limitBlockers: Set<String> { ["LIMIT", "INTO", "FETCH FIRST", "FETCH NEXT"] }

    /// `likePattern` for an engine whose only wildcards are `%` and `_`:
    /// they and `!` each preceded by `!`, with `!` named in the `ESCAPE`
    /// clause. PostgreSQL
    /// (https://www.postgresql.org/docs/current/functions-matching.html#FUNCTIONS-LIKE),
    /// SQLite (https://www.sqlite.org/lang_expr.html#like) and MySQL
    /// (https://dev.mysql.com/doc/refman/8.4/en/string-comparison-functions.html#operator_like)
    /// define only those two. The clause is always written because without
    /// it MySQL's escape character is `\` under the default `sql_mode` and
    /// there is none under `NO_BACKSLASH_ESCAPES`, and SQLite has none at
    /// all, so no escaped pattern would mean the same on every engine. `!`
    /// holds no backslash and no quote, so its literal reads as itself in
    /// every dialect and `sql_mode`, and none of the engines treats it as a
    /// wildcard. Built on Unicode scalars, so a `%` followed by a combining
    /// mark, which `Character` comparison sees as a different character, is
    /// still escaped.
    public func likePatternWithEscapeClause(_ value: String, match: LikeMatch) -> LikePattern {
        let escape: Unicode.Scalar = "!"
        var escaped = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            if scalar == escape || scalar == "%" || scalar == "_" { escaped.append(escape) }
            escaped.append(scalar)
        }
        return LikePattern(text: match.pattern(around: String(escaped)), hasEscapeClause: true)
    }

    /// The right-hand side of a `LIKE` with `pattern` as a string literal.
    public func likeLiteral(_ pattern: LikePattern) -> String { pattern.operand(stringLiteral(pattern.text)) }

    public func processListSQL() -> String? { nil }

    public var activity: ActivitySQL? { nil }

    public var statementStatistics: StatementStatisticsSQL? { nil }

    public func killSessionSQL(id: String) -> String? { nil }

    public func createUserSQL(username: String, password: String, host: String?) -> String? { nil }
    public func alterUserPasswordSQL(username: String, password: String, host: String?) -> String? { nil }
    public func passwordRejection(_ password: String) -> String? { nil }
    public func dropUserSQL(username: String, host: String?) -> String? { nil }
    public func grantOptions() -> [GrantOption] { [] }
    public func grantSQL(privilege: String, on target: String, to username: String, host: String?) -> String? { nil }
    public func revokeSQL(privilege: String, on target: String, from username: String, host: String?) -> String? { nil }
    public func listGrantsSQL(for username: String, host: String?) -> String? { nil }

    public func truncateSQL(_ table: TableRef) -> String {
        "TRUNCATE TABLE \(qualifiedName(of: table));"
    }

    public func dropObjectSQL(kind: SchemaObjectKind, ref: TableRef) -> String? { nil }

    /// True when `id` is a bare server session id, safe to write unquoted
    /// into `KILL` or `pg_terminate_backend`. Only the digits 0-9 count, and
    /// no more of them than a 64-bit id holds: `Character.isNumber` is also
    /// true for the digits of other scripts and for characters such as a
    /// superscript two, which no server reads as a number.
    public static func isValidSessionID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
            && Int64(id) != nil
    }

    public func blobLiteral(_ data: Data) -> String {
        SQLQuoting.hex(data, prefix: "X'", suffix: "'")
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
                return d.isNaN ? stringLiteral("NaN") : infinityLiteral(isNegative: d < 0)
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
            return dateLiteral(components)
        case .timestamp(let date, let hasTimezone):
            return timestampLiteral(date, hasTimezone: hasTimezone)
        case .uuid(let uuid):
            return stringLiteral(uuid.uuidString.lowercased())
        case .unknown(let raw, _):
            return blobLiteral(raw)
        }
    }

    public func infinityLiteral(isNegative: Bool) -> String {
        stringLiteral(isNegative ? "-Infinity" : "Infinity")
    }

    public func literal(_ value: BerryValue, catalogType: String?) -> String {
        literal(value)
    }

    public func nullSafeEquals(_ column: String, _ value: BerryValue, catalogType: String?) -> String? { nil }

    /// `'yyyy-MM-dd'`, the ISO 8601 form, which PostgreSQL reads the same
    /// under every `DateStyle`
    /// (https://www.postgresql.org/docs/current/datatype-datetime.html#DATATYPE-DATETIME-INPUT),
    /// MySQL takes as a date literal
    /// (https://dev.mysql.com/doc/refman/8.4/en/date-and-time-literals.html),
    /// and SQLite's date functions take as a time value
    /// (https://www.sqlite.org/lang_datefunc.html). SQL Server reads this
    /// form by `SET DATEFORMAT` when the target is `datetime`, so its dialect
    /// writes another.
    public func dateLiteral(_ components: DateComponents) -> String {
        let y = components.year ?? 0, m = components.month ?? 0, d = components.day ?? 0
        return stringLiteral(String(format: "%04d-%02d-%02d", y, m, d))
    }

    /// `'yyyy-MM-dd HH:mm:ss.ffffff'` in UTC, without an offset. Six
    /// fraction digits hold the microseconds of a PostgreSQL `timestamp`
    /// (https://www.postgresql.org/docs/current/datatype-datetime.html) and
    /// of a MySQL `DATETIME(6)` or `TIMESTAMP(6)`
    /// (https://dev.mysql.com/doc/refman/8.4/en/fractional-seconds.html), so
    /// a key compared in a `WHERE` clause still matches and an edited row
    /// keeps the value it had. Both servers round a literal with more digits
    /// than the column holds, as they did the three digits written before;
    /// SQLite stores the text as given.
    public func timestampLiteral(_ date: Date, hasTimezone: Bool) -> String {
        stringLiteral(SQLTimestampText.utc(date, fractionDigits: 6))
    }

    public func quotingSettingsSQL() -> String? { nil }

    public func adjustedForQuotingSettings(_ value: BerryValue?) -> any SQLDialect { self }
}

/// An instant as UTC text for a SQL literal.
public enum SQLTimestampText {
    /// `yyyy-MM-dd HH:mm:ss` in UTC, followed by a dot and `fractionDigits`
    /// digits of the second when `fractionDigits` is above zero. `separator`
    /// stands between the date and the time.
    ///
    /// The fraction is the exact difference between the instant and the
    /// whole second at or below it, so an instant before 1970 keeps a
    /// fraction counted forward from its second. It is rounded to
    /// `fractionDigits` digits, and a fraction that rounds up to a whole
    /// second carries into the second instead of printing an extra digit.
    /// Scaling the whole instant instead would round twice: near 2023 a
    /// `Double` count of seconds is spaced about 2.4e-7 apart, and the
    /// product with 10^6 is spaced 0.25 apart, which moves a fraction just
    /// under half a microsecond up. `DateFormatter` truncates the fraction
    /// to milliseconds and is not used for it.
    public static func utc(_ date: Date, fractionDigits: Int, separator: String = " ") -> String {
        func wholeSeconds(_ date: Date) -> String {
            formatter.string(from: date).replacingOccurrences(of: " ", with: separator)
        }
        let instant = date.timeIntervalSince1970
        guard instant.isFinite else { return wholeSeconds(date) }
        var scale = 1.0
        for _ in 0..<fractionDigits { scale *= 10 }
        var second = instant.rounded(.down)
        var fraction = ((instant - second) * scale).rounded()
        if fraction >= scale {
            second += 1
            fraction -= scale
        }
        let text = wholeSeconds(Date(timeIntervalSince1970: second))
        guard fractionDigits > 0 else { return text }
        let digits = String(Int64(fraction))
        return text + "." + String(repeating: "0", count: fractionDigits - digits.count) + digits
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}

extension SQLDialect {
    /// `DROP <kind> <schema>.<name>;`, for the kinds whose drop a dialect
    /// spells this way. Not a default of `dropObjectSQL(kind:ref:)`: whether
    /// this text names one object is each engine's own rule.
    public func dropStatement(kind: SchemaObjectKind, ref: TableRef) -> String {
        "DROP \(kind.rawValue.uppercased()) \(qualifiedName(of: ref));"
    }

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
        if let limit {
            // A filter may bring its own ORDER BY, and a second one is a
            // syntax error.
            if orderBy == nil, requiresOrderByForLimit(), whereClause?.lowercased().contains("order by") != true {
                sql += " ORDER BY (SELECT NULL)"
            }
            sql += " \(limitClause(limit))"
        }
        return sql
    }

    public func qualifiedName(of table: TableRef) -> String {
        if let db = table.database {
            return "\(quoteIdentifier(db)).\(quoteIdentifier(table.name))"
        }
        return quoteIdentifier(table.name)
    }
}

/// A dialect whose INSERT is not `INSERT INTO t (…) VALUES (…)`. Generated
/// inserts are written in its own form, so that the statement shown for review
/// is the one the server gets.
public protocol InsertStatementWriting: SQLDialect {
    /// Inserts one row holding `values`, of which there is at least one.
    func insertStatement(into table: TableRef, values: [(column: String, value: BerryValue)]) -> String
}

/// A dialect whose session knows the key the server made for the row that was
/// inserted last.
public protocol GeneratedKeyReading: SQLDialect {
    /// A query for the value that `column` of `table` got, NULL where the
    /// server did not count it up.
    func generatedKeySQL(of column: String, in table: TableRef) -> String
}

/// A dialect whose UPDATE does not set several columns as `SET a = 1, b = 2`.
public protocol UpdateStatementWriting: SQLDialect {
    /// The part of an UPDATE between the table and WHERE, for at least one
    /// column.
    func setClause(_ values: [(column: String, value: BerryValue)]) -> String
}

/// A dialect whose server does not read the plain literal of a value as that
/// value when it is written to a `bit` column. The catalog names the type
/// alike on every engine, and each reads another literal for it.
public protocol BitLiteralWriting: SQLDialect {
    /// `value` as it is written to a `bit` or `bit varying` column.
    func bitLiteral(_ value: BerryValue) -> String
}

/// A dialect whose server does not read the zone of a time that is written to
/// a `timestamp` column, which stores moments.
public protocol MomentLiteralWriting: SQLDialect {
    /// `text`, a time with `Z` or an offset, as the same moment; nil for any
    /// other text.
    func momentLiteral(_ text: String) -> String?
    /// As `momentLiteral`, to compare a column with. It takes a moment that no
    /// column stores, too.
    func comparedMomentLiteral(_ text: String) -> String?
    /// An expression for how many other moments the clock of the session shows
    /// as it shows `literal`: 0, and 1 for an hour that comes twice.
    func countOfSameTime(as literal: String) -> String
    /// An expression for the time zone of the session, as in
    /// `QueryStats.timestampZones`.
    var sessionTimeZone: String { get }
    /// An expression for the time zone of the server, which a session can
    /// name as its own without saying which one that is.
    var systemTimeZone: String { get }
    /// Whether the clock of a session with these two answers shows no time
    /// twice, as in UTC and at an offset.
    func hasOneOffset(zone: String, system: String?) -> Bool
}

extension MomentLiteralWriting {
    /// Whether a column of `catalogType` stores moments that are written in
    /// the time zone of the session.
    public func isMomentType(_ catalogType: String) -> Bool { ReadValueExactness.typeName(catalogType) == "timestamp" }
}

extension SQLDialect {
    /// Writes a value as the literal to store it with in a column whose type
    /// the catalog names `catalogType`, nil when it is not known. A function
    /// for the whole column, since an import writes many values to each.
    public func literalWriter(to catalogType: String?) -> (BerryValue) -> String {
        if ColumnText.isBit(catalogType), let dialect = self as? any BitLiteralWriting { return dialect.bitLiteral }
        if let catalogType, let dialect = self as? any MomentLiteralWriting, dialect.isMomentType(catalogType) {
            return { value in
                guard case .text(let text) = value, let moment = dialect.momentLiteral(text) else { return dialect.literal(value) }
                return moment
            }
        }
        return { self.literal($0) }
    }
}

/// Shared dialect for SQLite and libSQL.
public struct SQLiteDialect: SQLDialect {
    public init() {}

    public var transactions: TransactionDialect { .sqlite }

    public func quoteIdentifier(_ identifier: String) -> String {
        SQLQuoting.quoted(identifier, open: "\"", close: "\"")
    }

    public func limitClause(_ limit: Int) -> String {
        "LIMIT \(limit)"
    }

    public func boolLiteral(_ value: Bool) -> String {
        value ? "1" : "0"
    }

    /// `'…'` with `'` doubled: inside a string literal SQLite reads only a
    /// doubled quote as special, and a backslash as itself
    /// (https://www.sqlite.org/lang_expr.html#literal_values_constants_).
    ///
    /// A statement ends at its first NUL, while a value can hold one
    /// (https://www.sqlite.org/nulinstr.html). There another character stands
    /// in for it, one that the text does not have, and SQLite puts the NUL
    /// back. A cast from a blob would read the bytes in the encoding of the
    /// database, which can be UTF-16
    /// (https://www.sqlite.org/lang_expr.html#castexpr).
    public func stringLiteral(_ s: String) -> String {
        guard s.utf8.contains(0) else { return plainQuotedString(s) }
        let used = Set(s.unicodeScalars.map(\.value))
        let free = (UInt32(0xE000)...UInt32(0x10FFFF)).first { !used.contains($0) }
        guard let free, let mark = Unicode.Scalar(free) else { return plainQuotedString(s) }
        var marked = String.UnicodeScalarView()
        for scalar in s.unicodeScalars { marked.append(scalar.value == 0 ? mark : scalar) }
        return "replace(\(plainQuotedString(String(marked))), char(\(free)), char(0))"
    }

    public func plainQuotedString(_ s: String) -> String {
        SQLQuoting.quoted(s, open: "'", close: "'")
    }

    /// SQLite has no name for infinity and keeps `'Infinity'` as text. A
    /// number above the largest one becomes infinite
    /// (https://www.sqlite.org/floatingpoint.html).
    public func infinityLiteral(isNegative: Bool) -> String { isNegative ? "-9e999" : "9e999" }

    public func likePattern(_ value: String, match: LikeMatch) -> LikePattern? {
        likePatternWithEscapeClause(value, match: match)
    }

    /// By the value alone, since each value carries its own type whatever the
    /// column declares (https://www.sqlite.org/datatype3.html). Text is
    /// compared by the column's collation: a change of letter case only goes
    /// unnoticed where that is `NOCASE`. A floating-point number is left out,
    /// because its shortest text need not be the stored number for SQLite,
    /// which guarantees 15 significant digits
    /// (https://www.sqlite.org/floatingpoint.html).
    public func nullSafeEquals(_ column: String, _ value: BerryValue, catalogType: String?) -> String? {
        let name = quoteIdentifier(column)
        switch value {
        case .null: return "\(name) IS NULL"
        case .int: return "\(name) = \(literal(value))"
        case .text(let text) where ReadValueExactness.isExact(text): return "\(name) = \(literal(value))"
        default: return nil
        }
    }

    /// SQLite measures no plan: neither form of its EXPLAIN runs the
    /// statement (https://www.sqlite.org/lang_explain.html).
    public var planSupport: PlanSupport { PlanSupport(estimated: true, actualForReads: false) }

    /// `EXPLAIN QUERY PLAN`, since a plain EXPLAIN lists the opcodes of the
    /// virtual machine.
    public func planSteps(for request: PlanRequest) throws -> PlanSteps {
        guard request.kind == .estimated else { throw PlanRequestRefused.unsupported(request.kind) }
        return PlanSteps(plan: "EXPLAIN QUERY PLAN \(request.statement)", format: .sqliteQueryPlan)
    }

    /// SQLite has no `TRUNCATE TABLE` statement — `DELETE FROM` with no
    /// WHERE clause is its equivalent (SQLite's own query planner already
    /// takes the fast "truncate optimization" path for this exact shape).
    public func truncateSQL(_ table: TableRef) -> String {
        "DELETE FROM \(quoteIdentifier(table.name));"
    }

    /// Written with the schema `main` when `ref` names none: SQLite looks
    /// for a bare name in the `temp` schema first, and an attached database
    /// can hold one too (https://www.sqlite.org/lang_naming.html), while the
    /// sidebar lists `main`. Table, view, index and trigger names each
    /// identify one object in a schema, and SQLite stores no routines.
    public func dropObjectSQL(kind: SchemaObjectKind, ref: TableRef) -> String? {
        switch kind {
        case .table, .view, .index, .trigger:
            dropStatement(kind: kind, ref: TableRef(database: ref.database ?? "main", name: ref.name))
        case .function, .procedure: nil
        }
    }
}

extension SQLiteDialect: GeneratedKeyReading {
    /// A trigger's own inserts do not count
    /// (https://www.sqlite.org/c3ref/last_insert_rowid.html).
    public func generatedKeySQL(of column: String, in table: TableRef) -> String {
        "SELECT \(quoteIdentifier(column)) FROM \(qualifiedName(of: table)) WHERE rowid = last_insert_rowid()"
    }
}
