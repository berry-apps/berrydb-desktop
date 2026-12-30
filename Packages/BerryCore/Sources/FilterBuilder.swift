import BerryDriverKit
import Foundation

/// Visual filter builder: turns a list of column/operator/value
/// conditions into a WHERE fragment for the grid. Values are emitted as quoted
/// string literals — engines coerce them for numeric comparisons — built by
/// the dialect's `stringLiteral`, the escaping every other generated
/// statement uses. A time is written as a grid edit sends it, since how a
/// server reads another form can depend on the session: without a zone it is
/// one of the zone the column is shown in. A text that the server could read as
/// another time is refused (`refusal(of:input:)`). `contains` and `startsWith` match
/// the typed value as text: the dialect's `likePattern` escapes its wildcards.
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

        fileprivate var matchesText: Bool { self == .contains || self == .startsWith }

        /// The operators for a column. The text of a moment is in UTC in the
        /// grid and in the time zone of the session on the server, so one that
        /// matches the text would match another one than is shown.
        public static func offered(for input: ColumnInput?) -> [Operator] {
            guard case .temporal(let column)? = input?.input, column.clock == .moment else { return allCases }
            return allCases.filter { !$0.matchesText }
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

    /// Why the value of `condition` cannot be compared with a column of days
    /// or times, nil when it can. A server may read a text in no known form as
    /// another time, and SQL Server rounds one with more digits than the
    /// column keeps.
    public static func refusal(of condition: Condition, input: ColumnInput?) -> CellInput.Refusal? {
        guard condition.op.needsValue, !condition.op.matchesText, !condition.value.isEmpty,
              let entry = input?.input, case .temporal = entry
        else { return nil }
        do {
            _ = try entry.sent(condition.value, forComparison: true)
            return nil
        } catch {
            return error
        }
    }

    /// Whether PostgreSQL reads the refused value of `condition` as a day by
    /// the clock of its session. In the grid a time without a zone can be one
    /// in UTC, so such a word is left to the raw WHERE field
    /// (https://www.postgresql.org/docs/current/datatype-datetime.html#DATATYPE-DATETIME-SPECIAL-VALUES).
    public static func isWordForDay(_ condition: Condition, input: ColumnInput?) -> Bool {
        guard case .temporal(let column)? = input?.input, column.takesWordsForDays else { return false }
        return ["yesterday", "today", "tomorrow"].contains(condition.value.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// Render one condition, or nil when it can't form a valid predicate
    /// (no column, a value operator with an empty value, or a value that is
    /// refused). `input` is how the column is entered, nil when its type is
    /// not known.
    public static func render(_ condition: Condition, dialect: any SQLDialect, input: ColumnInput? = nil) -> String? {
        let column = condition.column.trimmingCharacters(in: .whitespaces)
        guard !column.isEmpty else { return nil }
        let ident = dialect.quoteIdentifier(column)

        switch condition.op {
        case .isNull: return "\(ident) IS NULL"
        case .isNotNull: return "\(ident) IS NOT NULL"
        default:
            guard !condition.value.isEmpty, refusal(of: condition, input: input) == nil else { return nil }
            let value = condition.value
            let written = literal(of: value, dialect: dialect, input: input)
            switch condition.op {
            case .equals: return "\(ident) = \(written)"
            case .notEquals: return "\(ident) <> \(written)"
            case .greater: return "\(ident) > \(written)"
            case .greaterOrEqual: return "\(ident) >= \(written)"
            case .less: return "\(ident) < \(written)"
            case .lessOrEqual: return "\(ident) <= \(written)"
            case .contains: return textMatch(ident, value, .contains, dialect: dialect)
            case .startsWith: return textMatch(ident, value, .prefix, dialect: dialect)
            case .isNull, .isNotNull: return nil   // handled above
            }
        }
    }

    private static func literal(of value: String, dialect: any SQLDialect, input: ColumnInput?) -> String {
        guard let input, case .temporal = input.input, let sent = try? input.input.sent(value, forComparison: true) else {
            return dialect.stringLiteral(value)
        }
        if let moments = dialect as? any MomentLiteralWriting, moments.isMomentType(input.type),
           let moment = moments.comparedMomentLiteral(sent) { return moment }
        return dialect.literalWriter(to: input.type)(.text(sent))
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
        if let pattern = dialect.likePattern(value, match: match) { return "\(ident) LIKE \(dialect.likeLiteral(pattern))" }
        let function = switch match {
        case .contains: "contains"
        case .prefix: "begins_with"
        }
        return "\(function)(\(ident), \(dialect.stringLiteral(value)))"
    }

    /// Combine every valid condition with AND. Empty when none are valid.
    /// `inputs` holds how the columns are entered, by their names.
    public static func whereClause(
        _ conditions: [Condition], dialect: any SQLDialect, inputs: [String: ColumnInput] = [:]
    ) -> String {
        conditions.compactMap { render($0, dialect: dialect, input: inputs[$0.column]) }.joined(separator: " AND ")
    }
}
