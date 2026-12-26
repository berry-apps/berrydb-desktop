import Foundation

/// A Query or a Scan as a form holds it. `request` writes the body for it,
/// and `init?(_:)` reads one back.
///
/// Every name and value goes through a placeholder, so reserved words and any
/// character work as names
/// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Expressions.ExpressionAttributeNames.html).
public struct DynamoDBRead: Sendable, Equatable {
    public struct Filter: Sendable, Equatable {
        public enum Comparison: String, CaseIterable, Sendable {
            case equal = "="
            case notEqual = "<>"
            case less = "<"
            case lessOrEqual = "<="
            case greater = ">"
            case greaterOrEqual = ">="
            case between = "BETWEEN"
            case beginsWith = "begins_with"
            case contains = "contains"
            case exists = "attribute_exists"
            case notExists = "attribute_not_exists"

            /// How many values the comparison takes.
            public var operandCount: Int {
                switch self {
                case .exists, .notExists: 0
                case .between: 2
                default: 1
                }
            }
        }

        public var attribute: String
        public var comparison: Comparison
        /// As many as `comparison` takes.
        public var values: [DynamoDBAttributeValue]

        public init(_ attribute: String, _ comparison: Comparison, _ values: DynamoDBAttributeValue...) {
            self.init(attribute, comparison, values: values)
        }

        public init(_ attribute: String, _ comparison: Comparison, values: [DynamoDBAttributeValue]) {
            self.attribute = attribute
            self.comparison = comparison
            self.values = values
        }
    }

    public var table: String
    public var index: String?
    /// The key conditions of a Query, the partition key first; nil for a
    /// Scan. A sort key takes the comparisons up to `beginsWith` without
    /// `notEqual`
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Query.KeyConditionExpressions.html).
    public var key: [Filter]?
    public var filters: [Filter]
    public var isAscending: Bool
    public var isConsistent: Bool
    /// The items one request evaluates at most, before the filter.
    public var limit: Int?

    public init(
        table: String, index: String? = nil, key: [Filter]? = nil, filters: [Filter] = [], isAscending: Bool = true,
        isConsistent: Bool = false, limit: Int? = nil
    ) {
        self.table = table
        self.index = index
        self.key = key
        self.filters = filters
        self.isAscending = isAscending
        self.isConsistent = isConsistent
        self.limit = limit
    }

    public static let sortKeyComparisons: [Filter.Comparison] = [
        .equal, .less, .lessOrEqual, .greater, .greaterOrEqual, .between, .beginsWith,
    ]

    // MARK: - To a request

    public func request() throws(DynamoDBRequestProblem) -> DynamoDBItemRequest {
        var expressions = Placeholders()
        var body: [String: Any] = ["TableName": table, "ReturnConsumedCapacity": "TOTAL"]
        if let index { body["IndexName"] = index }
        if let limit { body["Limit"] = limit }
        if isConsistent { body["ConsistentRead"] = true }
        if let key {
            body["KeyConditionExpression"] = expressions.conjunction(of: key)
            body["ScanIndexForward"] = isAscending
        }
        if !filters.isEmpty { body["FilterExpression"] = expressions.conjunction(of: filters) }
        // DynamoDB refuses an empty map of placeholders.
        if !expressions.names.isEmpty { body["ExpressionAttributeNames"] = expressions.names }
        if !expressions.values.isEmpty { body["ExpressionAttributeValues"] = expressions.values }
        return try DynamoDBItemRequest(key == nil ? .scan : .query, body: body)
    }

    // MARK: - From a request

    private static let knownParts: Set<String> = [
        "TableName", "IndexName", "Limit", "ConsistentRead", "KeyConditionExpression", "ScanIndexForward",
        "FilterExpression", "ExpressionAttributeNames", "ExpressionAttributeValues", "ReturnConsumedCapacity",
    ]

    /// Nil for a request that holds anything the form has no field for, such
    /// as an `OR` or a projection: shown in part, it would be sent in part.
    public init?(_ request: DynamoDBItemRequest) {
        let body = request.body
        guard request.operation == .query || request.operation == .scan,
              Set(body.keys).isSubset(of: Self.knownParts)
        else { return nil }
        let names = body["ExpressionAttributeNames"] as? [String: String] ?? [:]
        let rawValues = body["ExpressionAttributeValues"] as? [String: Any] ?? [:]
        guard let values = try? rawValues.mapValues({ try DynamoDBAttributeValue(json: $0) }) else { return nil }

        func conditions(in part: String) -> [Filter]?? {
            guard let text = body[part] else { return .some(nil) }
            guard let text = text as? String,
                  var reader = DynamoDBConditionReader(text, names: names, values: values),
                  let filters = reader.conjunction()
            else { return nil }
            return .some(filters)
        }
        guard let key = conditions(in: "KeyConditionExpression"), let filters = conditions(in: "FilterExpression"),
              (key == nil) == (request.operation == .scan)
        else { return nil }
        self.init(
            table: request.table, index: request.index, key: key, filters: filters ?? [],
            isAscending: body["ScanIndexForward"] as? Bool ?? true, isConsistent: request.isConsistentRead,
            limit: request.limit
        )
    }
}

/// The names and values of the expressions of one request.
struct Placeholders {
    private(set) var names: [String: String] = [:]
    private(set) var values: [String: Any] = [:]
    private var nameOf: [String: String] = [:]

    /// Each attribute has one placeholder, however often it is used.
    mutating func name(_ attribute: String) -> String {
        if let known = nameOf[attribute] { return known }
        let placeholder = "#a\(nameOf.count)"
        nameOf[attribute] = placeholder
        names[placeholder] = attribute
        return placeholder
    }

    mutating func value(_ value: DynamoDBAttributeValue) -> String {
        let placeholder = ":v\(values.count)"
        values[placeholder] = value.json
        return placeholder
    }

    mutating func conjunction(of filters: [DynamoDBRead.Filter]) -> String {
        var conditions: [String] = []
        for filter in filters { conditions.append(condition(filter)) }
        return conditions.joined(separator: " AND ")
    }

    mutating func condition(_ filter: DynamoDBRead.Filter) -> String {
        let attribute = name(filter.attribute)
        var operands: [String] = []
        for operand in filter.values { operands.append(value(operand)) }
        switch filter.comparison {
        case .equal, .notEqual, .less, .lessOrEqual, .greater, .greaterOrEqual:
            return "\(attribute) \(filter.comparison.rawValue) \(operands.joined())"
        case .between:
            return "\(attribute) BETWEEN \(operands.joined(separator: " AND "))"
        case .beginsWith, .contains, .exists, .notExists:
            return "\(filter.comparison.rawValue)(\(([attribute] + operands).joined(separator: ", ")))"
        }
    }
}

/// Reads conditions on whole attributes joined by `AND`. Anything else of the
/// expression language, such as `OR`, parentheses or a path into a map, reads
/// as nil.
struct DynamoDBConditionReader {
    private let names: [String: String]
    private let values: [String: DynamoDBAttributeValue]
    private let tokens: [String]
    private var position = 0

    init?(_ text: String, names: [String: String], values: [String: DynamoDBAttributeValue]) {
        guard let tokens = Self.tokens(of: text) else { return nil }
        self.names = names
        self.values = values
        self.tokens = tokens
    }

    mutating func conjunction() -> [DynamoDBRead.Filter]? {
        var filters: [DynamoDBRead.Filter] = []
        repeat {
            guard let filter = condition() else { return nil }
            filters.append(filter)
        } while keyword("AND")
        return position == tokens.count ? filters : nil
    }

    private mutating func condition() -> DynamoDBRead.Filter? {
        guard let first = next() else { return nil }
        if token("(") {
            // The names of functions are case-sensitive.
            guard let function = DynamoDBRead.Filter.Comparison(rawValue: first),
                  [.beginsWith, .contains, .exists, .notExists].contains(function),
                  let path = next(), let name = attribute(path)
            else { return nil }
            var operands: [DynamoDBAttributeValue] = []
            if function.operandCount == 1 {
                guard token(","), let value = operand() else { return nil }
                operands.append(value)
            }
            guard token(")") else { return nil }
            return DynamoDBRead.Filter(name, function, values: operands)
        }
        guard let name = attribute(first), let symbol = next() else { return nil }
        if symbol.uppercased() == "BETWEEN" {
            guard let low = operand(), keyword("AND"), let high = operand() else { return nil }
            return DynamoDBRead.Filter(name, .between, values: [low, high])
        }
        guard let comparison = DynamoDBRead.Filter.Comparison(rawValue: symbol),
              [.equal, .notEqual, .less, .lessOrEqual, .greater, .greaterOrEqual].contains(comparison),
              let value = operand()
        else { return nil }
        return DynamoDBRead.Filter(name, comparison, values: [value])
    }

    private func attribute(_ token: String) -> String? {
        if token.hasPrefix("#") { return names[token] }
        guard let first = token.unicodeScalars.first, first == "_" || first.properties.isAlphabetic,
              !["NOT", "AND", "OR", "IN", "BETWEEN"].contains(token.uppercased())
        else { return nil }
        return token
    }

    private mutating func operand() -> DynamoDBAttributeValue? {
        guard let token = next(), token.hasPrefix(":") else { return nil }
        return values[token]
    }

    private mutating func next() -> String? {
        guard position < tokens.count else { return nil }
        defer { position += 1 }
        return tokens[position]
    }

    private mutating func token(_ expected: String) -> Bool {
        guard position < tokens.count, tokens[position] == expected else { return false }
        position += 1
        return true
    }

    private mutating func keyword(_ word: String) -> Bool {
        guard position < tokens.count, tokens[position].uppercased() == word else { return false }
        position += 1
        return true
    }

    /// Nil at a character no condition on a whole attribute has.
    private static func tokens(of text: String) -> [String]? {
        var tokens: [String] = []
        let scalars = Array(text.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar.properties.isWhitespace {
                index += 1
            } else if scalar == "(" || scalar == ")" || scalar == "," {
                tokens.append(String(Character(scalar)))
                index += 1
            } else {
                let isSymbol = isComparator(scalar)
                guard isSymbol || isWord(scalar) || scalar == "#" || scalar == ":" else { return nil }
                var token = String.UnicodeScalarView()
                repeat {
                    token.append(scalars[index])
                    index += 1
                } while index < scalars.count && (isSymbol ? isComparator(scalars[index]) : isWord(scalars[index]))
                tokens.append(String(token))
            }
        }
        return tokens
    }

    private static func isComparator(_ scalar: Unicode.Scalar) -> Bool { scalar == "=" || scalar == "<" || scalar == ">" }

    private static func isWord(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)
    }
}
