import BerryDriverKit
import Foundation

/// The four `AttributeValue` scalars `PartiQLDialect.literal(_:)` can render
/// for a ChangeSet edit. A literal outside this set (`X'…'` binary, a bare
/// word such as `inf`) has no faithful native encoding here, so translation
/// returns nil and the original PartiQL error reaches the user instead of a
/// guess.
enum DynamoDBScalar: Equatable, Sendable {
    case string(String)
    /// Verbatim text — DynamoDB `N` is arbitrary precision, never round-tripped through `Double`.
    case number(String)
    case bool(Bool)
    case null
}

/// The IAM action `ExecuteStatement` checks for each statement kind. Policies
/// grant them independently, so a denial is remembered per action.
enum PartiQLAction: Hashable, Sendable {
    case select, insert, update, delete
}

/// One ChangeSet-generated write, decoded from its SQL text.
enum NativeWrite: Equatable, Sendable {
    case insert(table: String, item: [String: DynamoDBScalar])
    /// `values` holds at least one attribute.
    case update(table: String, key: [String: DynamoDBScalar], values: [String: DynamoDBScalar])
    case delete(table: String, key: [String: DynamoDBScalar])

    var partiQLAction: PartiQLAction {
        switch self {
        case .insert: return .insert
        case .update: return .update
        case .delete: return .delete
        }
    }

    var table: String {
        switch self {
        case .insert(let table, _), .update(let table, _, _), .delete(let table, _): return table
        }
    }
}

/// A grid page, decoded from the text `PartiQLDialect.select` renders.
struct NativeSelect: Equatable, Sendable {
    struct Order: Equatable, Sendable {
        let column: String
        let isAscending: Bool
    }

    let table: String
    /// Joined by `AND`.
    var filters: [DynamoDBRead.Filter] = []
    var order: Order?

    /// Whether it is every item in no order, which a Scan answers whatever
    /// the keys are.
    var isWholeTable: Bool { filters.isEmpty && order == nil }

    /// A Query when the filters name one partition key, so that a lookup by
    /// key does not become a Scan, and a Scan otherwise, as PartiQL does
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.select.html).
    /// Nil where neither returns the same rows: DynamoDB orders only the items
    /// of one key by the sort key, and the filter of a Query names no key
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Query.FilterExpression.html).
    func read(keys: DynamoDBKeySchema) -> DynamoDBRead? {
        let partition = keys.partitionKey.name
        guard let position = filters.firstIndex(where: { $0.attribute == partition && $0.comparison == .equal }) else {
            return order == nil ? DynamoDBRead(table: table, filters: filters) : nil
        }
        var rest = filters
        var key = [rest.remove(at: position)]
        let sort = keys.sortKey?.name
        let comparisons = DynamoDBRead.sortKeyComparisons
        if let sort, let position = rest.firstIndex(where: { $0.attribute == sort && comparisons.contains($0.comparison) }) {
            key.append(rest.remove(at: position))
        }
        guard !rest.contains(where: { $0.attribute == partition || $0.attribute == sort }) else { return nil }
        if let order, order.column != sort { return nil }
        return DynamoDBRead(table: table, key: key, filters: rest, isAscending: order?.isAscending ?? true)
    }
}

/// Recognizes the exact statement shapes BerryDB itself generates —
/// `PartiQLDialect.select` for a grid page and `ChangeSet.statements` for
/// edits — so `DynamoDBConnection` can replay them through the native item API
/// when IAM denies `dynamodb:PartiQL*`.
///
/// Deliberately not a PartiQL parser: anything else (projections,
/// `"Table"."Index"`, `OR`, hand-written statements) returns nil and keeps the
/// PartiQL error.
enum PartiQLNativeTranslation {
    /// `SELECT * FROM "Table"` with the conditions of the grid's filter and
    /// its order.
    static func select(_ sql: String) -> NativeSelect? {
        guard var tokens = PartiQLTokens(sql) else { return nil }
        guard tokens.keyword("SELECT"), tokens.word("*"), tokens.keyword("FROM"), let table = tokens.identifier()
        else { return nil }
        var select = NativeSelect(table: table)
        if tokens.keyword("WHERE") {
            repeat {
                guard let filter = tokens.filter() else { return nil }
                select.filters.append(filter)
            } while tokens.keyword("AND")
        }
        if tokens.keyword("ORDER") {
            guard tokens.keyword("BY"), let column = tokens.identifier() else { return nil }
            let isDescending = tokens.keyword("DESC")
            if !isDescending { _ = tokens.keyword("ASC") }
            select.order = NativeSelect.Order(column: column, isAscending: !isDescending)
        }
        return tokens.isAtEnd ? select : nil
    }

    static func write(_ sql: String) -> NativeWrite? {
        guard var tokens = PartiQLTokens(sql) else { return nil }
        if tokens.keyword("UPDATE") {
            guard let table = tokens.identifier() else { return nil }
            var values: [String: DynamoDBScalar] = [:]
            while tokens.keyword("SET") {
                guard let column = tokens.identifier(), values[column] == nil, tokens.punct("="),
                      let value = tokens.literal()
                else { return nil }
                values[column] = value
            }
            guard !values.isEmpty, tokens.keyword("WHERE"), let key = tokens.keyEqualities(), tokens.isAtEnd
            else { return nil }
            return .update(table: table, key: key, values: values)
        }
        if tokens.keyword("DELETE") {
            guard tokens.keyword("FROM"), let table = tokens.identifier(), tokens.keyword("WHERE"),
                  let key = tokens.keyEqualities(), tokens.isAtEnd
            else { return nil }
            return .delete(table: table, key: key)
        }
        if tokens.keyword("INSERT") {
            guard tokens.keyword("INTO"), let table = tokens.identifier() else { return nil }
            if tokens.keyword("VALUE") {
                guard let item = tokens.item(), tokens.isAtEnd else { return nil }
                return .insert(table: table, item: item)
            }
            guard tokens.punct("("),
                  let columns = tokens.parenthesizedList({ $0.identifier() }),
                  tokens.keyword("VALUES"), tokens.punct("("),
                  let values = tokens.parenthesizedList({ $0.literal() }),
                  tokens.isAtEnd, !columns.isEmpty, columns.count == values.count,
                  Set(columns).count == columns.count
            else { return nil }
            return .insert(table: table, item: Dictionary(uniqueKeysWithValues: zip(columns, values)))
        }
        return nil
    }
}

/// Minimal lexer over the text `PartiQLDialect` renders: `"identifiers"` and
/// `'strings'` (both with doubled-quote escaping), the punctuation `( ) , = { } :`,
/// and bare words (keywords, numbers, `*`, and anything unexpected).
///
/// It reads by Unicode scalar, so it finds every quote the dialect doubles
/// (`SQLQuoting`). A quote followed by a combining mark is one `Character`,
/// which does not equal the quote, so a lexer over `Character` would end
/// the string `'x''` U+0301 `'` at its doubled quote, and would not see the
/// opening quote of `'` U+0301 `x'` at all.
private struct PartiQLTokens {
    private enum Token: Equatable {
        case identifier(String)
        case string(String)
        case word(String)
        case punct(Unicode.Scalar)
    }

    private static let punctuation: Set<Unicode.Scalar> = ["(", ")", ",", "=", "{", "}", ":"]

    private var tokens: [Token] = []
    private var position = 0

    /// nil on an unterminated quote.
    init?(_ sql: String) {
        let scalars = Array(sql.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            if c.properties.isWhitespace {
                i += 1
            } else if c == "\"" || c == "'" {
                var text = String.UnicodeScalarView()
                var closed = false
                i += 1
                while i < scalars.count {
                    if scalars[i] == c {
                        if i + 1 < scalars.count, scalars[i + 1] == c {
                            text.append(c)
                            i += 2
                            continue
                        }
                        closed = true
                        i += 1
                        break
                    }
                    text.append(scalars[i])
                    i += 1
                }
                guard closed else { return nil }
                tokens.append(c == "\"" ? .identifier(String(text)) : .string(String(text)))
            } else if Self.punctuation.contains(c) {
                tokens.append(.punct(c))
                i += 1
            } else {
                var word = String.UnicodeScalarView()
                while i < scalars.count, !scalars[i].properties.isWhitespace, !Self.punctuation.contains(scalars[i]),
                      scalars[i] != "\"", scalars[i] != "'" {
                    word.append(scalars[i])
                    i += 1
                }
                tokens.append(.word(String(word)))
            }
        }
    }

    var isAtEnd: Bool { position == tokens.count }

    mutating func punct(_ c: Unicode.Scalar) -> Bool { take(.punct(c)) }

    mutating func word(_ w: String) -> Bool { take(.word(w)) }

    /// Case-insensitive, as PartiQL keywords are.
    mutating func keyword(_ k: String) -> Bool {
        guard position < tokens.count, case .word(let w) = tokens[position], w.uppercased() == k
        else { return false }
        position += 1
        return true
    }

    mutating func identifier() -> String? {
        guard position < tokens.count, case .identifier(let name) = tokens[position] else { return nil }
        position += 1
        return name
    }

    /// Inverse of `PartiQLDialect.literal(_:)` for its scalar cases.
    mutating func literal() -> DynamoDBScalar? {
        guard position < tokens.count else { return nil }
        let scalar: DynamoDBScalar?
        switch tokens[position] {
        case .string(let s):
            scalar = .string(s)
        case .word(let w):
            switch w.uppercased() {
            case "TRUE": scalar = .bool(true)
            case "FALSE": scalar = .bool(false)
            case "NULL": scalar = .null
            default: scalar = Self.isNumber(w) ? .number(w) : nil
            }
        default:
            scalar = nil
        }
        if scalar != nil { position += 1 }
        return scalar
    }

    /// `"a" >= 'x'`, `contains("a", 'x')` or `begins_with("a", 'x')`. Nil for
    /// `<>` and the tests for NULL: a filter expression holds `<>` true for an
    /// item without the attribute, and PartiQL is not known to.
    mutating func filter() -> DynamoDBRead.Filter? {
        for function in [DynamoDBRead.Filter.Comparison.contains, .beginsWith] where word(function.rawValue) {
            guard punct("("), let name = identifier(), punct(","), case .string(let text)? = literal(), punct(")")
            else { return nil }
            return DynamoDBRead.Filter(name, function, .string(text))
        }
        guard let name = identifier() else { return nil }
        if punct("=") {
            guard let value = literal(), value != .null else { return nil }
            return DynamoDBRead.Filter(name, .equal, value.typedValue)
        }
        for comparison in [DynamoDBRead.Filter.Comparison.less, .greater] where word(comparison.rawValue) {
            // The lexer takes the `=` of `<=` and `>=` for a token of its own.
            let orEqual: DynamoDBRead.Filter.Comparison = comparison == .less ? .lessOrEqual : .greaterOrEqual
            let read = punct("=") ? orEqual : comparison
            switch literal() {
            case .string(let text)?: return DynamoDBRead.Filter(name, read, .string(text))
            case .number(let text)?: return DynamoDBRead.Filter(name, read, .number(text))
            case .bool?, .null?, nil: return nil
            }
        }
        return nil
    }

    /// `"k1" = lit AND "k2" = lit …` — ChangeSet's WHERE over every key column.
    /// NULL never identifies a DynamoDB key (ChangeSet renders it `IS NULL`,
    /// which fails the `=` match here as well).
    mutating func keyEqualities() -> [String: DynamoDBScalar]? {
        var key: [String: DynamoDBScalar] = [:]
        repeat {
            guard let name = identifier(), punct("="), let value = literal(),
                  value != .null, key[name] == nil
            else { return nil }
            key[name] = value
        } while keyword("AND")
        return key
    }

    /// `{'a': lit, 'b': lit …}`, the item `PartiQLDialect.insertStatement`
    /// writes. Nil when an attribute repeats: which value DynamoDB would keep
    /// is not this code's to guess.
    mutating func item() -> [String: DynamoDBScalar]? {
        guard punct("{") else { return nil }
        var item: [String: DynamoDBScalar] = [:]
        repeat {
            guard position < tokens.count, case .string(let name) = tokens[position], item[name] == nil else { return nil }
            position += 1
            guard punct(":"), let value = literal() else { return nil }
            item[name] = value
        } while punct(",")
        return punct("}") ? item : nil
    }

    /// Comma-separated elements up to the closing `)`; the opening `(` is
    /// already consumed.
    mutating func parenthesizedList<T>(_ element: (inout PartiQLTokens) -> T?) -> [T]? {
        var items: [T] = []
        repeat {
            guard let item = element(&self) else { return nil }
            items.append(item)
        } while punct(",")
        return punct(")") ? items : nil
    }

    private mutating func take(_ token: Token) -> Bool {
        guard position < tokens.count, tokens[position] == token else { return false }
        position += 1
        return true
    }

    /// Digits/sign/point/exponent only, and parseable. This rejects `inf`/`nan`
    /// (what `String(Double)` renders for non-finite values) and hex floats.
    private static func isNumber(_ w: String) -> Bool {
        w.allSatisfy { "0123456789+-.eE".contains($0) } && Double(w) != nil
    }
}

extension DynamoDBScalar {
    var typedValue: DynamoDBAttributeValue {
        switch self {
        case .string(let s): return .string(s)
        case .number(let n): return .number(n)
        case .bool(let b): return .bool(b)
        case .null: return .null
        }
    }

    var attributeValue: [String: Any] { typedValue.json }
}

/// The native item-API operations a ChangeSet write can become.
enum NativeWriteOperation: String, Sendable {
    case putItem = "PutItem"
    case updateItem = "UpdateItem"
    case deleteItem = "DeleteItem"

    var target: String { "DynamoDB_20120810.\(rawValue)" }
}

/// A native write request. `@unchecked Sendable` for the same reason as
/// `DynamoDBHTTPClient.DynamoDBPage`: an immutable JSON dictionary.
///
/// Every attribute name used in an expression goes through an `ExpressionAttributeNames`
/// placeholder, so reserved words (`Name`, `Status`, …) and any character
/// work. Only placeholders an expression actually uses are sent: DynamoDB
/// rejects unused ones with a ValidationException (verified against
/// dynamodb-local 3.3.0).
struct NativeWriteRequest: @unchecked Sendable {
    let operation: NativeWriteOperation
    let body: [String: Any]

    /// `partitionKey` is required for `.insert` (its `attribute_not_exists`
    /// condition) and ignored otherwise. Throws rather than dropping the
    /// condition, which would turn INSERT into a silent overwrite.
    static func make(for write: NativeWrite, partitionKey: String?) throws -> NativeWriteRequest {
        switch write {
        case .insert(let table, let item):
            guard let partitionKey else {
                throw DriverError.queryFailed(
                    message: "Native INSERT into \(table) needs the table's partition key", code: nil
                )
            }
            // PartiQL INSERT fails on an existing key; a bare PutItem would
            // silently replace the item. Pinned by DynamoDBConformanceTests
            // .nativeInsertOfAnExistingKeyFailsLikePartiQLInsert.
            return NativeWriteRequest(operation: .putItem, body: [
                "TableName": table,
                "Item": item.mapValues(\.attributeValue),
                "ConditionExpression": "attribute_not_exists(#pk)",
                "ExpressionAttributeNames": ["#pk": partitionKey],
            ])
        case .update(let table, let key, let values):
            // PartiQL UPDATE fails on a missing item; a bare UpdateItem would
            // create it. Pinned by DynamoDBConformanceTests
            // .nativeUpdateOfAMissingItemFailsLikePartiQLUpdate. Any key attribute works for attribute_exists — every
            // stored item carries all of them.
            var names = ["#k": key.keys.min() ?? ""]
            var attributes: [String: Any] = [:]
            var assignments: [String] = []
            for (index, column) in values.keys.sorted().enumerated() {
                names["#c\(index)"] = column
                attributes[":v\(index)"] = values[column]?.attributeValue
                assignments.append("#c\(index) = :v\(index)")
            }
            return NativeWriteRequest(operation: .updateItem, body: [
                "TableName": table,
                "Key": key.mapValues(\.attributeValue),
                "UpdateExpression": "SET " + assignments.joined(separator: ", "),
                "ConditionExpression": "attribute_exists(#k)",
                "ExpressionAttributeNames": names,
                "ExpressionAttributeValues": attributes,
            ])
        case .delete(let table, let key):
            // Unconditional: PartiQL DELETE of a missing item succeeds with
            // zero items deleted, and so does DeleteItem. Pinned by
            // DynamoDBConformanceTests.nativeDeleteOfAMissingItemMatchesPartiQL.
            return NativeWriteRequest(operation: .deleteItem, body: [
                "TableName": table,
                "Key": key.mapValues(\.attributeValue),
            ])
        }
    }

    /// The `KeySchema` entry with `KeyType == HASH` in a DescribeTable `Table` object.
    static func partitionKey(ofDescribedTable table: [String: Any]) -> String? {
        ((table["KeySchema"] as? [[String: Any]]) ?? [])
            .first { ($0["KeyType"] as? String) == "HASH" }?["AttributeName"] as? String
    }
}

