import BerryDriverKit
import Foundation

/// The fields of a DynamoDB read as they are typed. `request` is made of them,
/// and `init?(_:keys:)` fills them from one.
struct DynamoDBReadForm: Equatable {
    /// The types a value can be typed in for.
    enum ValueType: String, CaseIterable, Identifiable {
        case string = "S"
        case number = "N"
        case bool = "BOOL"
        case null = "NULL"
        case binary = "B"

        var id: String { rawValue }

        init(_ key: DynamoDBKeyType) {
            switch key {
            case .string: self = .string
            case .number: self = .number
            case .binary: self = .binary
            }
        }

        /// Nil when `text` is no value of the type. The text of a string is
        /// taken as it is, the empty one and spaces too.
        func value(of text: String) -> DynamoDBAttributeValue? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch self {
            case .string: return .string(text)
            case .number: return Self.isNumber(trimmed) ? .number(trimmed) : nil
            case .bool: return Bool(trimmed).map(DynamoDBAttributeValue.bool)
            case .null: return .null
            case .binary: return trimmed.isEmpty ? nil : Data(base64Encoded: trimmed).map(DynamoDBAttributeValue.binary)
            }
        }

        private static func isNumber(_ text: String) -> Bool {
            text.range(of: #"^[+-]?([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil
        }
    }

    /// Why the fields are no request yet.
    enum Problem: Error, Equatable {
        case noTable
        /// A Query names the attributes of the key, which are not known here.
        case keysUnknown
        case noKeyValue(String)
        case noAttribute
        case notOfType(attribute: String, ValueType)
        case noIndex(String)
        case limit
        case request(DynamoDBRequestProblem)
    }

    struct FilterRow: Equatable, Identifiable {
        let id = UUID()
        var attribute = ""
        var comparison = DynamoDBRead.Filter.Comparison.equal {
            didSet {
                let types = Self.types(for: comparison)
                if let first = types.first, !types.contains(type) { type = first }
            }
        }
        var type = ValueType.string
        var text = ""
        var upperText = ""

        /// Two rows are equal when they say the same.
        static func == (left: Self, right: Self) -> Bool { left.fields == right.fields }

        private var fields: [String] { [attribute, comparison.rawValue, type.rawValue, text, upperText] }

        /// The types `comparison` takes.
        static func types(for comparison: DynamoDBRead.Filter.Comparison) -> [ValueType] {
            switch comparison {
            case .equal, .notEqual: ValueType.allCases
            case .less, .lessOrEqual, .greater, .greaterOrEqual, .between, .contains: [.string, .number, .binary]
            case .beginsWith: [.string, .binary]
            case .exists, .notExists: []
            }
        }
    }

    var table = ""
    var index: String?
    var isScan = false
    var partitionText = ""
    /// Nil reads every sort key.
    var sortComparison: DynamoDBRead.Filter.Comparison?
    var sortText = ""
    var sortUpperText = ""
    var filters: [FilterRow] = []
    var isAscending = true
    var isConsistent = false
    /// The limit as it is typed, kept also when it is no number, so that the
    /// field never shows another text than the one that is checked. A field
    /// with a number format would only give it back when the focus leaves,
    /// which a click on a button does not cause, and the request would still
    /// have the earlier one.
    var limitText = String(DynamoDBReadForm.defaultLimit)

    /// The items one request reads at most, 0 when the text is no number.
    var limit: Int {
        get { Int(limitText.trimmingCharacters(in: .whitespaces)) ?? 0 }
        set { limitText = String(newValue) }
    }

    static let defaultLimit = 100

    init(table: String = "") { self.table = table }

    /// The keys a Query on the chosen index compares, those of the table
    /// without one. Nil when the table has no such index.
    static func queryKeys(
        of keys: DynamoDBKeySchema, index: String?
    ) -> (partition: DynamoDBKeyAttribute, sort: DynamoDBKeyAttribute?)? {
        guard let index else { return (keys.partitionKey, keys.sortKey) }
        return keys.index(named: index).map { ($0.partitionKey, $0.sortKey) }
    }

    /// The comparisons a sort key of `type` takes: a number begins with
    /// nothing.
    static func sortComparisons(for type: DynamoDBKeyType) -> [DynamoDBRead.Filter.Comparison] {
        DynamoDBRead.sortKeyComparisons.filter { type != .number || $0 != .beginsWith }
    }

    // MARK: - To a request

    /// Without `details` only a Scan can be made.
    func request(details: DynamoDBTableDetails?) throws(Problem) -> DynamoDBItemRequest {
        let asked = try read(details: details)
        do throws(DynamoDBRequestProblem) {
            return try asked.request()
        } catch {
            throw .request(error)
        }
    }

    func read(details: DynamoDBTableDetails?) throws(Problem) -> DynamoDBRead {
        guard !table.isEmpty else { throw .noTable }
        guard limit > 0 else { throw .limit }
        var key: [DynamoDBRead.Filter]?
        if !isScan { key = try keyConditions(details: details) }
        var conditions: [DynamoDBRead.Filter] = []
        for row in filters { conditions.append(try condition(row)) }
        return DynamoDBRead(
            table: table, index: index, key: key, filters: conditions, isAscending: isAscending,
            isConsistent: isConsistent && Self.takesConsistentRead(index: index, details: details), limit: limit
        )
    }

    /// False for a global index, which answers no strongly consistent read.
    static func takesConsistentRead(index: String?, details: DynamoDBTableDetails?) -> Bool {
        guard let index, let details else { return true }
        return !details.globalIndexes.contains(index)
    }

    private func keyConditions(details: DynamoDBTableDetails?) throws(Problem) -> [DynamoDBRead.Filter] {
        guard let details else { throw .keysUnknown }
        guard let queried = Self.queryKeys(of: details.keys, index: index) else { throw .noIndex(index ?? "") }
        let partition = try keyValue(partitionText, queried.partition)
        var conditions = [DynamoDBRead.Filter(queried.partition.name, .equal, values: [partition])]
        if let sort = queried.sort, let sortComparison {
            var values = [try keyValue(sortText, sort)]
            if sortComparison == .between { values.append(try keyValue(sortUpperText, sort)) }
            conditions.append(DynamoDBRead.Filter(sort.name, sortComparison, values: values))
        }
        return conditions
    }

    /// No key is empty
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Constraints.html#limits-attributes-values).
    private func keyValue(_ text: String, _ attribute: DynamoDBKeyAttribute) throws(Problem) -> DynamoDBAttributeValue {
        guard !text.isEmpty else { throw .noKeyValue(attribute.name) }
        let type = ValueType(attribute.type)
        guard let value = type.value(of: text) else { throw .notOfType(attribute: attribute.name, type) }
        return value
    }

    private func condition(_ row: FilterRow) throws(Problem) -> DynamoDBRead.Filter {
        guard !row.attribute.isEmpty else { throw .noAttribute }
        var values: [DynamoDBAttributeValue] = []
        for text in [row.text, row.upperText].prefix(row.comparison.operandCount) {
            guard let value = row.type.value(of: text) else { throw .notOfType(attribute: row.attribute, row.type) }
            values.append(value)
        }
        return DynamoDBRead.Filter(row.attribute, row.comparison, values: values)
    }

    // MARK: - From a read

    /// Nil when the fields cannot show all of `read`. Without `keys`, the
    /// first comparison for equality is taken for the partition key.
    init?(_ read: DynamoDBRead, keys: DynamoDBKeySchema?) {
        table = read.table
        index = read.index
        isScan = read.key == nil
        isAscending = read.isAscending
        isConsistent = read.isConsistent
        guard let limit = read.limit else { return nil }
        self.limit = limit
        if let key = read.key {
            let queried = keys.flatMap { Self.queryKeys(of: $0, index: read.index) }
            func isPartition(_ filter: DynamoDBRead.Filter) -> Bool {
                guard filter.comparison == .equal else { return false }
                guard let queried else { return true }
                return Self.compares(filter, queried.partition)
            }
            guard key.count <= 2, let position = key.firstIndex(where: isPartition),
                  let text = key[position].values.first.flatMap(Self.text)
            else { return nil }
            partitionText = text
            if key.count == 2 {
                let sort = key[1 - position]
                let texts = sort.values.compactMap(Self.text)
                guard DynamoDBRead.sortKeyComparisons.contains(sort.comparison), let first = texts.first,
                      texts.count == sort.values.count
                else { return nil }
                if let queried {
                    guard let attribute = queried.sort, Self.compares(sort, attribute) else { return nil }
                }
                sortComparison = sort.comparison
                sortText = first
                sortUpperText = texts.count > 1 ? texts[1] : ""
            }
        }
        for filter in read.filters {
            var row = FilterRow()
            row.attribute = filter.attribute
            row.comparison = filter.comparison
            let texts = filter.values.compactMap(Self.text)
            let types = Set(filter.values.map(\.typeTag))
            guard texts.count == filter.values.count, types.count <= 1 else { return nil }
            if let tag = types.first {
                guard let type = ValueType(rawValue: tag) else { return nil }
                row.type = type
                row.text = texts[0]
                row.upperText = texts.count > 1 ? texts[1] : ""
            }
            filters.append(row)
        }
    }

    /// A value of another type than the key's would be sent as the key's.
    private static func compares(_ filter: DynamoDBRead.Filter, _ key: DynamoDBKeyAttribute) -> Bool {
        filter.attribute == key.name && filter.values.allSatisfy { $0.typeTag == key.type.rawValue }
    }

    /// What is typed for a value; nil for a set, a list or a map.
    private static func text(_ value: DynamoDBAttributeValue) -> String? {
        switch value {
        case .string(let text), .number(let text): text
        case .bool(let flag): flag ? "true" : "false"
        case .null: ""
        case .binary(let data): data.base64EncodedString()
        case .list, .map, .stringSet, .numberSet, .binarySet: nil
        }
    }
}
