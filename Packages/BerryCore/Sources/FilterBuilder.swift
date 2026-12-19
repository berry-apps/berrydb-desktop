import BerryDriverKit
import Foundation

/// Visual filter builder: turns a list of column/operator/value
/// conditions into a WHERE fragment for the grid. Values are emitted as quoted
/// string literals — engines coerce them for numeric comparisons — built by
/// the dialect's `stringLiteral`, the escaping every other generated
/// statement uses. `contains` and `startsWith` match the typed value as
/// text: its wildcards are escaped, see `likePattern`. Anything more
/// expressive (OR, functions, subqueries, a pattern with wildcards) still
/// uses the raw WHERE field, which stays the source of truth.
public enum FilterBuilder {
    public enum Operator: String, CaseIterable, Sendable {
        case equals
        case notEquals
        case greater
        case greaterOrEqual
        case less
        case lessOrEqual
        case contains
        case startsWith
        case isNull
        case isNotNull

        /// Operators that compare against a user-entered value.
        public var needsValue: Bool {
            switch self {
            case .isNull, .isNotNull: false
            default: true
            }
        }
    }

    public struct Condition: Identifiable, Sendable, Equatable {
        public let id: UUID
        public var column: String
        public var op: Operator
        public var value: String

        public init(id: UUID = UUID(), column: String, op: Operator = .equals, value: String = "") {
            self.id = id
            self.column = column
            self.op = op
            self.value = value
        }
    }

    /// Render one condition, or nil when it can't form a valid predicate
    /// (no column, or a value operator with an empty value).
    public static func render(_ condition: Condition, dialect: any SQLDialect) -> String? {
        let column = condition.column.trimmingCharacters(in: .whitespaces)
        guard !column.isEmpty else { return nil }
        let ident = dialect.quoteIdentifier(column)

        switch condition.op {
        case .isNull: return "\(ident) IS NULL"
        case .isNotNull: return "\(ident) IS NOT NULL"
        default:
            guard !condition.value.isEmpty else { return nil }
            let value = condition.value
            switch condition.op {
            case .equals: return "\(ident) = \(dialect.stringLiteral(value))"
            case .notEquals: return "\(ident) <> \(dialect.stringLiteral(value))"
            case .greater: return "\(ident) > \(dialect.stringLiteral(value))"
            case .greaterOrEqual: return "\(ident) >= \(dialect.stringLiteral(value))"
            case .less: return "\(ident) < \(dialect.stringLiteral(value))"
            case .lessOrEqual: return "\(ident) <= \(dialect.stringLiteral(value))"
            case .contains:
                let pattern = "%" + likePattern(value, dialect: dialect) + "%"
                return "\(ident) LIKE \(dialect.stringLiteral(pattern)) ESCAPE '\(likeEscape)'"
            case .startsWith:
                let pattern = likePattern(value, dialect: dialect) + "%"
                return "\(ident) LIKE \(dialect.stringLiteral(pattern)) ESCAPE '\(likeEscape)'"
            case .isNull, .isNotNull: return nil   // handled above
            }
        }
    }

    /// Escape character of every `LIKE` the builder writes, always named in
    /// an `ESCAPE` clause. Without the clause MySQL's escape character is
    /// `\` under the default `sql_mode` and there is none under
    /// `NO_BACKSLASH_ESCAPES`
    /// (https://dev.mysql.com/doc/refman/8.4/en/string-comparison-functions.html#operator_like),
    /// and SQLite has none at all, so no escaped pattern would mean the same
    /// on every engine. `!` holds no backslash and no quote, so `'!'` is
    /// read as itself in every dialect and `sql_mode`, and none of the
    /// engines treats it as a wildcard. PostgreSQL
    /// (https://www.postgresql.org/docs/current/functions-matching.html#FUNCTIONS-LIKE),
    /// SQLite (https://www.sqlite.org/lang_expr.html#like), MySQL and SQL
    /// Server accept the clause. Azure Synapse Analytics does not
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/like-transact-sql),
    /// so `contains` and `startsWith` fail there with the server's error.
    static let likeEscape: Unicode.Scalar = "!"

    /// `value` with the escape character and each of the dialect's
    /// `likeWildcards` preceded by `likeEscape`, so the pattern matches the
    /// value as typed. Built on Unicode scalars, so a `%` followed by a
    /// combining mark, which `Character` comparison sees as a different
    /// character, is still escaped.
    static func likePattern(_ value: String, dialect: any SQLDialect) -> String {
        let wildcards = dialect.likeWildcards
        var pattern = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            if scalar == likeEscape || wildcards.contains(scalar) { pattern.append(likeEscape) }
            pattern.append(scalar)
        }
        return String(pattern)
    }

    /// Combine every valid condition with AND. Empty when none are valid.
    public static func whereClause(_ conditions: [Condition], dialect: any SQLDialect) -> String {
        conditions.compactMap { render($0, dialect: dialect) }.joined(separator: " AND ")
    }
}
