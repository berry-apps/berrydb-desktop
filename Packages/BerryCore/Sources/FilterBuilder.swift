import BerryDriverKit
import Foundation

/// Visual filter builder: turns a list of column/operator/value
/// conditions into a WHERE fragment for the grid. Values are emitted as quoted
/// string literals — engines coerce them for numeric comparisons — built by
/// the dialect's `stringLiteral`, the escaping every other generated
/// statement uses. `contains` and `startsWith` match the typed value as
/// text: the dialect's `likePattern` escapes its wildcards.
/// Anything more expressive (OR, functions, subqueries, a pattern with
/// wildcards) still uses the raw WHERE field, which stays the source of
/// truth.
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
            case .contains: return textMatch(ident, value, .contains, dialect: dialect)
            case .startsWith: return textMatch(ident, value, .prefix, dialect: dialect)
            case .isNull, .isNotNull: return nil   // handled above
            }
        }
    }

    /// A predicate that holds when the column `ident` contains `value` as
    /// typed, or starts with it. A dialect without `LIKE` is PartiQL for
    /// DynamoDB, which has the functions `contains`
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-functions.contains.html)
    /// and `begins_with`
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-functions.beginswith.html).
    /// They compare with the text itself, so nothing but the literal needs
    /// escaping.
    private static func textMatch(
        _ ident: String, _ value: String, _ match: LikeMatch, dialect: any SQLDialect
    ) -> String {
        if let pattern = dialect.likePattern(value, match: match) { return "\(ident) LIKE \(pattern)" }
        let function = switch match {
        case .contains: "contains"
        case .prefix: "begins_with"
        }
        return "\(function)(\(ident), \(dialect.stringLiteral(value)))"
    }

    /// Combine every valid condition with AND. Empty when none are valid.
    public static func whereClause(_ conditions: [Condition], dialect: any SQLDialect) -> String {
        conditions.compactMap { render($0, dialect: dialect) }.joined(separator: " AND ")
    }
}
