import BerryDriverKit
import Foundation
import MySQLNIO

public struct MySQLDriver: DatabaseDriver {
    public static let id: DriverID = .mysql
    public static let displayName = "MySQL / MariaDB"

 // Capability matrix:
    public static let capabilities = Capabilities(
        transactions: true,
        cancelQuery: true,          // KILL QUERY <id> on a secondary connection
        multipleDatabases: true,    // database = schema in MySQL
        schemas: false,
        explain: true,
        processList: true,
        serverSideCursor: false,
        keyValueBrowser: false,
        userManagement: true
    )

    public static let dialect: any SQLDialect = MySQLDialect()

    public init() {}

    public func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        try await MySQLDriverConnection(config: config)
    }
}

public struct MySQLDialect: SQLDialect, BitLiteralWriting, MomentLiteralWriting {
    /// Whether the session's `sql_mode` holds `NO_BACKSLASH_ESCAPES`, or nil
    /// while it has not been read. Only `plainQuotedString` and the password
    /// statements built on it depend on it; see `adjustedForQuotingSettings`.
    public let noBackslashEscapes: Bool?

    public init(noBackslashEscapes: Bool? = nil) {
        self.noBackslashEscapes = noBackslashEscapes
    }

    public var transactions: TransactionDialect { .mysql }

    public var planSupport: PlanSupport { PlanSupport(estimated: true, actualForReads: true) }

    /// MariaDB shares this dialect and has no `EXPLAIN ANALYZE`; it answers
    /// with an error of its own, which is what the user is shown.
    public func planSteps(for request: PlanRequest) -> PlanSteps {
        switch (request.kind, request.detail) {
        case (.estimated, .text): PlanSteps(plan: "EXPLAIN \(request.statement)", format: .mysqlTable)
        case (.estimated, .structured):
            // From 9.5 on the JSON form has no plan of an UPDATE or DELETE of
            // one table (observed on 9.7.4 and 26.10.0). How the statement
            // begins does not tell which ones those are, but the answer does.
            PlanSteps(
                plan: "EXPLAIN FORMAT=JSON \(request.statement)",
                fallback: "EXPLAIN FORMAT=TRADITIONAL \(request.statement)", format: .mysqlJSON
            )
        case (.actual, _): PlanSteps(plan: "EXPLAIN ANALYZE \(request.statement)", format: .mysqlTree, kind: .actual)
        }
    }

    /// Doubles each backtick, including one followed by a combining mark,
    /// which `Character` comparison sees as a different character (see
    /// `SQLQuoting`). Every MySQL table, column and account name goes
    /// through here.
    public func quoteIdentifier(_ identifier: String) -> String {
        SQLQuoting.quoted(identifier, open: "`", close: "`")
    }

    public func limitClause(_ limit: Int) -> String {
        "LIMIT \(limit)"
    }

    /// The locking clauses, INTO and MariaDB's PROCEDURE come after the limit
    /// (https://dev.mysql.com/doc/refman/8.4/en/select.html,
    /// https://mariadb.com/kb/en/select/).
    public var limitBlockers: Set<String> {
        [
            "LIMIT", "INTO", "FETCH FIRST", "FETCH NEXT", "OFFSET ROW", "OFFSET ROWS",
            "FOR UPDATE", "FOR SHARE", "LOCK", "PROCEDURE",
        ]
    }

    public func boolLiteral(_ value: Bool) -> String {
        value ? "1" : "0"
    }

    /// Reads back as `s` under every `sql_mode`, including a value with a
    /// backslash written by a grid edit, a CSV import or an SQL export; see
    /// `MySQLStringLiteral` for the form and why.
    public func stringLiteral(_ s: String) -> String {
        MySQLStringLiteral.render(s)
    }

    public func likePattern(_ value: String, match: LikeMatch) -> String? {
        likePatternWithEscapeClause(value, match: match)
    }

    /// `'…'` for a position whose grammar takes only a quoted string, such
    /// as the password of `IDENTIFIED BY`
    /// (https://dev.mysql.com/doc/refman/8.4/en/create-user.html), where
    /// `stringLiteral`'s hexadecimal form is a syntax error.
    ///
    /// Text without a backslash reads the same in every mode, with `'`
    /// doubled. A backslash reads differently by `sql_mode`
    /// (https://dev.mysql.com/doc/refman/8.4/en/string-literals.html): under
    /// the default mode it starts an escape sequence, so it is doubled,
    /// and under `NO_BACKSLASH_ESCAPES` it is an ordinary character
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_no_backslash_escapes),
    /// so it is kept. Escaping for the wrong mode sets a password other than
    /// the one typed, or under the default mode lets `\'` end the string
    /// early and the rest of the value run as SQL. While the mode is unknown
    /// such text gets the hexadecimal form, which a quoted-string position
    /// refuses as a syntax error rather than reading as another value; the
    /// password statements build nothing then and `passwordRejection` says
    /// why. Built on UTF-8 bytes, so a backslash or quote followed by a
    /// combining mark is still found.
    public func plainQuotedString(_ s: String) -> String {
        if let quoted = MySQLStringLiteral.quoted(s) { return quoted }
        switch noBackslashEscapes {
        case true?:
            return SQLQuoting.quoted(s, open: "'", close: "'")
        case false?:
            let backslash = UInt8(ascii: "\\"), quote = UInt8(ascii: "'")
            var bytes: [UInt8] = [quote]
            bytes.reserveCapacity(s.utf8.count * 2 + 2)
            for byte in s.utf8 {
                bytes.append(byte)
                if byte == backslash || byte == quote { bytes.append(byte) }
            }
            bytes.append(quote)
            return String(decoding: bytes, as: UTF8.self)
        case nil:
            return MySQLStringLiteral.render(s)
        }
    }

    /// The session's own mode, read on the connection that runs the
    /// statements, since `SET sql_mode` changes it per session
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sql-mode-setting).
    public func quotingSettingsSQL() -> String? {
        "SELECT @@SESSION.sql_mode"
    }

    /// `value` is the comma-separated list of mode names `@@SESSION.sql_mode`
    /// returns. Anything else leaves the mode unknown.
    public func adjustedForQuotingSettings(_ value: BerryValue?) -> any SQLDialect {
        let modes: String?
        switch value {
        case .text(let text)?: modes = text
        case .bytes(let data)?: modes = String(data: data, encoding: .utf8)
        default: modes = nil
        }
        guard let modes else { return MySQLDialect(noBackslashEscapes: nil) }
        let names = modes.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
        return MySQLDialect(noBackslashEscapes: names.contains("NO_BACKSLASH_ESCAPES"))
    }

    /// A `TIMESTAMP` is read in the time zone of the session, so a moment is
    /// written in that one. The driver decodes a `TIMESTAMP` whose zone it
    /// does not know as a time without one, and then the text it came as is
    /// the right one in the same session.
    public func timestampLiteral(_ date: Date, hasTimezone: Bool) -> String {
        let text = SQLTimestampText.utc(date, fractionDigits: 6)
        return hasTimezone ? MySQLMoment.literal(utc: text) : stringLiteral(text)
    }

    public func momentLiteral(_ text: String) -> String? {
        MySQLMoment.utc(text).map { MySQLMoment.literal(utc: $0) }
    }

    public func comparedMomentLiteral(_ text: String) -> String? { MySQLMoment.comparedLiteral(text) }

    public func countOfSameTime(as literal: String) -> String { MySQLMoment.countOfSameTime(as: literal) }

    public var sessionTimeZone: String { "@@SESSION.time_zone" }

    public var systemTimeZone: String { "@@system_time_zone" }

    public func hasOneOffset(zone: String, system: String?) -> Bool { MySQLSessionZone(session: zone, system: system) != nil }

    /// A key that was typed is a text, with the zone it was typed with.
    public func literal(_ value: BerryValue, catalogType: String?) -> String {
        let isTimestamp = catalogType.map(isMomentType) ?? false
        if isTimestamp, case .text(let text) = value, let moment = momentLiteral(text) { return moment }
        return literal(value)
    }

    /// A `bit` column stores the bytes of a string, so that `'5'` becomes 53,
    /// its character code (MySQL 8.4.13). Digits are written as the number
    /// they are, which is how the column is shown, and `0x…` as its bytes.
    /// Any other text is made a number by the server, which in strict mode
    /// refuses text that is none
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sql-mode-strict).
    public func bitLiteral(_ value: BerryValue) -> String {
        guard case .text(let text) = value else { return literal(value) }
        if !text.isEmpty, text.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) { return text }
        if case .bytes(let data) = BinaryText.read(text) { return blobLiteral(data) }
        return stringLiteral(text) + " + 0"
    }

    /// Only for types the server compares by the very value the driver read;
    /// `json`, `float`, `double`, `bit`, `time` and the binary types are left
    /// out. Text is compared by code point whatever the column's collation
    /// is, so that a change of letter case or accent counts as one: the
    /// collation of the literal is explicit and wins over the column's
    /// (https://dev.mysql.com/doc/refman/8.4/en/charset-collation-coercibility.html).
    /// The introducer makes that collation valid in a session whose
    /// character set is not `utf8mb4`. `utf8mb4_bin` ignores trailing spaces,
    /// so a change of those alone goes unnoticed. A date with a zero in it is
    /// left out, since strict mode refuses it as a literal
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_no_zero_date).
    public func nullSafeEquals(_ column: String, _ value: BerryValue, catalogType: String?) -> String? {
        let name = quoteIdentifier(column)
        if value.isNull { return "\(name) IS NULL" }
        guard let type = catalogType.map({ String($0.lowercased().prefix { $0.isLetter }) }) else { return nil }
        let isComparable = switch value {
        case .int: ["tinyint", "smallint", "mediumint", "int", "bigint"].contains(type)
        case .decimal: type == "decimal"
        case .date(let day): type == "date" && Self.hasNoZeroPart(day)
        case .timestamp(let date, _): ["datetime", "timestamp"].contains(type) && ReadValueExactness.isExact(date)
        case .text(let text): Self.comparedTextTypes.contains(type) && ReadValueExactness.isExact(text)
        default: false
        }
        guard isComparable else { return nil }
        let rendered = literal(value)
        guard case .text = value else { return "\(name) = \(rendered)" }
        let introduced = rendered.hasPrefix("_utf8mb4") ? rendered : "_utf8mb4 " + rendered
        return "\(name) = \(introduced) COLLATE utf8mb4_bin"
    }

    private static func hasNoZeroPart(_ day: DateComponents) -> Bool {
        let parts: [Int] = [day.year ?? 0, day.month ?? 0, day.day ?? 0]
        return !parts.contains(0)
    }

    private static let comparedTextTypes: Set<String> = [
        "char", "varchar", "tinytext", "text", "mediumtext", "longtext", "enum", "set",
    ]

    public func killSessionSQL(id: String) -> String? {
        guard Self.isValidSessionID(id) else { return nil }
        return "KILL \(id)"
    }

    /// Nil without a schema, which the server would then take from the
    /// session's current database. Trigger names are unique in a schema, so
    /// `DROP TRIGGER` takes no table
    /// (https://dev.mysql.com/doc/refman/8.4/en/drop-trigger.html). Nil for
    /// an index, which `DROP INDEX` finds only with its table
    /// (https://dev.mysql.com/doc/refman/8.4/en/drop-index.html).
    public func dropObjectSQL(kind: SchemaObjectKind, ref: TableRef) -> String? {
        guard ref.database != nil else { return nil }
        switch kind {
        case .table, .view, .function, .procedure, .trigger: return dropStatement(kind: kind, ref: ref)
        case .index: return nil
        }
    }

    // MARK: User management
    //
    // An account is `user`@`host`, see `quotedUserAt`. `host` defaults to
    // `%`, any host, when nil or empty.

    public func listUsersSQL() -> String? {
        """
        SELECT User AS user, Host AS host, (Super_priv = 'Y') AS superuser,
               (account_locked = 'N') AS can_login
        FROM mysql.user
        WHERE User NOT IN ('mysql.sys', 'mysql.session', 'mysql.infoschema')
        ORDER BY User, Host
        """
    }

    public func createUserSQL(username: String, password: String, host: String?) -> String? {
        guard passwordRejection(password) == nil else { return nil }
        return "CREATE USER \(quotedUserAt(username, host)) IDENTIFIED BY \(plainQuotedString(password))"
    }

    public func alterUserPasswordSQL(username: String, password: String, host: String?) -> String? {
        guard passwordRejection(password) == nil else { return nil }
        return "ALTER USER \(quotedUserAt(username, host)) IDENTIFIED BY \(plainQuotedString(password))"
    }

    /// A password with a backslash needs the session's `sql_mode`, see
    /// `plainQuotedString`; until it is read such a password is refused
    /// before any SQL is built, instead of being set to another value. The
    /// user designer shows this reason while the read is still running and
    /// after it failed, so the text covers both.
    public func passwordRejection(_ password: String) -> String? {
        guard noBackslashEscapes == nil, MySQLStringLiteral.quoted(password) == nil else { return nil }
        return "A MySQL or MariaDB password with a backslash (\\) can only be set "
            + "once the session's sql_mode is known, because the server reads "
            + "a backslash differently depending on it. The sql_mode has not been "
            + "read yet, or reading it failed."
    }

    public func dropUserSQL(username: String, host: String?) -> String? {
        "DROP USER \(quotedUserAt(username, host))"
    }

    /// Privileges both servers of this dialect accept in `GRANT ... ON db.*`:
    /// MySQL (https://dev.mysql.com/doc/refman/8.4/en/grant.html#grant-privileges)
    /// and MariaDB (https://mariadb.com/kb/en/grant/). Neither has CONNECT.
    public func grantOptions() -> [GrantOption] {
        ["SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "INDEX", "ALL PRIVILEGES"]
            .map { GrantOption($0, scope: .database) }
    }

    public func grantSQL(privilege: String, on target: String, to username: String, host: String?) -> String? {
        "GRANT \(privilege) ON \(quoteIdentifier(target)).* TO \(quotedUserAt(username, host))"
    }

    public func revokeSQL(privilege: String, on target: String, from username: String, host: String?) -> String? {
        "REVOKE \(privilege) ON \(quoteIdentifier(target)).* FROM \(quotedUserAt(username, host))"
    }

    public func listGrantsSQL(for username: String, host: String?) -> String? {
        // information_schema, not SHOW GRANTS, to match the shared
        // "target, privilege" column contract every dialect normalizes to
        // (SHOW GRANTS returns one free-text "GRANT ... ON ... TO ..." column
        // instead). GRANTEE is stored pre-formatted as "'user'@'host'"
        // (quotes included in the value) — build that exact string, then
        // let stringLiteral escape IT for use as the comparison literal.
        let grantee = "'\(username)'@'\(host?.isEmpty == false ? host! : "%")'"
        return """
        SELECT TABLE_SCHEMA AS target, PRIVILEGE_TYPE AS privilege
        FROM information_schema.SCHEMA_PRIVILEGES
        WHERE GRANTEE = \(stringLiteral(grantee))
        ORDER BY TABLE_SCHEMA, PRIVILEGE_TYPE
        """
    }

    /// `` `user`@`host` ``. Both MySQL and MariaDB accept each part of an
    /// account name quoted as an identifier
    /// (https://dev.mysql.com/doc/refman/8.4/en/account-names.html,
    /// https://mariadb.com/kb/en/create-user/), and inside backticks a
    /// backslash is an ordinary character under every `sql_mode`
    /// (https://dev.mysql.com/doc/refman/8.4/en/identifiers.html). The
    /// grammar takes a quoted name there, not an expression, so the
    /// hexadecimal form `stringLiteral` uses for a backslash would not parse.
    func quotedUserAt(_ username: String, _ host: String?) -> String {
        "\(quoteIdentifier(username))@\(quoteIdentifier(host?.isEmpty == false ? host! : "%"))"
    }
}

extension MySQLDialect: GeneratedKeyReading {
    /// A trigger's own inserts do not count, and an insert that made no number
    /// leaves the one before
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-functions.html#function_last-insert-id).
    public func generatedKeySQL(of column: String, in table: TableRef) -> String { "SELECT LAST_INSERT_ID()" }
}
