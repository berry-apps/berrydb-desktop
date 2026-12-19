import BerryDriverKit
import Foundation

/// Visual filter builder: turns a list of column/operator/value
/// conditions into a WHERE fragment for the grid. Values are emitted as quoted
/// string literals — engines coerce them for numeric comparisons — built by
/// the dialect's `stringLiteral`, the escaping every other generated
/// statement uses. `contains` and `startsWith` match the typed value as
/// text: the dialect's `likePattern(matching:)` escapes its wildcards.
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
            case .contains: return like(ident, value, anywhere: true, dialect: dialect)
            case .startsWith: return like(ident, value, anywhere: false, dialect: dialect)
            case .isNull, .isNotNull: return nil   // handled above
            }
        }
    }

    /// A `LIKE` predicate on `ident` that holds when the column contains
    /// `value` as typed, or starts with it when `anywhere` is false. The
    /// `ESCAPE` clause is written only when the dialect names an escape
    /// character: Azure Synapse Analytics rejects the clause, and the SQL
    /// Server dialect it connects through escapes with brackets instead.
    private static func like(_ ident: String, _ value: String, anywhere: Bool, dialect: any SQLDialect) -> String {
        let escaped = dialect.likePattern(matching: value)
        let pattern = (anywhere ? "%" : "") + escaped.pattern + "%"
        let predicate = "\(ident) LIKE \(dialect.stringLiteral(pattern))"
        guard let escape = escaped.escape else { return predicate }
        return predicate + " ESCAPE \(dialect.stringLiteral(String(Character(escape))))"
    }

    /// Combine every valid condition with AND. Empty when none are valid.
    public static func whereClause(_ conditions: [Condition], dialect: any SQLDialect) -> String {
        conditions.compactMap { render($0, dialect: dialect) }.joined(separator: " AND ")
    }
}
