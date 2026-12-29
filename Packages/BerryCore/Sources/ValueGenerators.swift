import Foundation

/// The defaults of a column that only make a value: the next number of a
/// sequence, a UUID, the current time or user. They hold nothing that somebody
/// wrote but the name of a sequence, so one may be shown where the name of the
/// column speaks of a secret, as in `token uuid DEFAULT gen_random_uuid()`.
///
/// What is not recognised as a whole is no such default. A missing name costs
/// a reader the default; a wrong one could give a password away.
package enum ValueGenerators {
    struct Engine: Sendable {
        /// Called with nothing in the parentheses, or with one digit: the
        /// precision of a time.
        var calls = ""
        /// Without parentheses.
        var words = ""
        /// A regular expression for the next number of a sequence.
        var sequence: String?
    }

    /// https://www.postgresql.org/docs/current/functions-datetime.html,
    /// https://www.postgresql.org/docs/current/functions-uuid.html,
    /// https://www.postgresql.org/docs/current/uuid-ossp.html. `USER` is left
    /// out: SQLite takes a word without quotes for a text, and that is a
    /// likely one.
    static let postgres = Engine(
        calls: """
            now clock_timestamp statement_timestamp transaction_timestamp
            gen_random_uuid uuidv4 uuidv7 uuid_generate_v1 uuid_generate_v1mc uuid_generate_v4
            """,
        words: """
            CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP LOCALTIME LOCALTIMESTAMP CURRENT_USER CURRENT_ROLE SESSION_USER
            """,
        // The server adds the cast, and has found the sequence then.
        sequence: #"nextval\('\#(name(#"[a-z_][a-z0-9_$]*|"[^"']+""#))'::regclass\)"#
    )

    /// https://dev.mysql.com/doc/refman/8.4/en/date-and-time-functions.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/miscellaneous-functions.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/information-functions.html
    static let mysql = Engine(
        calls: """
            now sysdate current_timestamp localtime localtimestamp curdate current_date curtime current_time
            utc_date utc_time utc_timestamp unix_timestamp uuid uuid_short user current_user session_user system_user
            """,
        words: "CURRENT_TIMESTAMP"
    )

    /// https://mariadb.com/docs/server/reference/sql-functions/secondary-functions/miscellaneous-functions/uuid_v7
    static let mariadb = Engine(
        calls: mysql.calls + " uuid_v4 uuid_v7 sys_guid", words: mysql.words,
        sequence: #"nextval\(\#(name("`[^`']+`"))\)"#
    )

    /// https://learn.microsoft.com/en-us/sql/t-sql/functions/date-and-time-data-types-and-functions-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/t-sql/functions/newsequentialid-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/t-sql/functions/next-value-for-transact-sql
    static let sqlServer = Engine(
        calls: """
            getdate getutcdate sysdatetime sysutcdatetime sysdatetimeoffset
            newid newsequentialid user_name suser_name suser_sname original_login
            """,
        sequence: #"next value for \#(name(#"\[[^\]']+\]"#))"#
    )

    /// https://www.sqlite.org/lang_createtable.html#the_default_clause,
    /// https://www.sqlite.org/lang_datefunc.html
    static let sqlite = Engine(
        calls: "date time datetime julianday unixepoch", words: "CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP"
    )

    /// What stands beside the current time in a time counted from it, as in
    /// `dateadd(day,(90),getdate())` and `now() + interval 90 day`.
    private static let timeParts = "dateadd date_add date_sub interval year quarter month week day hour minute second"

    /// Whether `value`, a default as a server gives it, is one generator of
    /// any engine and nothing else but parentheses and a cast to a type of the
    /// server around it. The reader of a default need not know the engine.
    package static func make(_ value: String) -> Bool { value.range(of: pattern, options: .regularExpression) != nil }

    /// Whether `value`, the default of a date or time, is counted from the
    /// current one with nothing but numbers.
    package static func makeTime(_ value: String) -> Bool {
        value.range(of: timePattern, options: .regularExpression) != nil
    }

    /// A name with up to two in front of it, each written as `part` says.
    private static func name(_ part: String) -> String { #"(?:\#(part))(?:\.(?:\#(part))){0,2}"# }

    private static let engines = [postgres, mysql, mariadb, sqlServer, sqlite]
    private static let calls = anyOf(engines.map(\.calls))
    private static let words = anyOf(engines.map(\.words))

    private static func anyOf(_ lists: [String]) -> String {
        Set(lists.flatMap { $0.split(whereSeparator: \.isWhitespace) }).sorted().joined(separator: "|")
    }

    private static let pattern: String = {
        let sequences = engines.compactMap(\.sequence).joined(separator: "|")
        let types = "uuid|text|character varying|character|integer|bigint|date|time(?:stamp)? with(?:out)? time zone"
        return #"(?i)\A[(\s]*(?:(?:\#(calls))\([0-9]?\)|(?:\#(words))(?:\([0-9]\))?|\#(sequences))[)\s]*"#
            + #"(?:::(?:\#(types))(?:\([0-9]{1,3}\))?[)\s]*)?\z"#
    }()

    private static let timePattern: String = {
        let known = "\(calls)|\(words)|\(anyOf([timeParts]))"
        return #"(?i)\A(?=.*\b(?:(?:\#(calls))\(|(?:\#(words))\b))(?:[\s(),+-]|[0-9]|(?:\#(known))\b)+\z"#
    }()
}
