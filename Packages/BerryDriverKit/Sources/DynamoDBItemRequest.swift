import Foundation

/// The attributes of one item by name.
public typealias DynamoDBItem = [String: DynamoDBAttributeValue]

/// The operations of the item API a request may name. The header that selects
/// the operation, and whether the request writes, come from here and never
/// from a request's text. `ExecuteStatement` is left out: its text is
/// PartiQL, which the statement classifier has to read.
public enum DynamoDBOperation: String, CaseIterable, Sendable {
    case query = "Query"
    case scan = "Scan"
    case getItem = "GetItem"
    case putItem = "PutItem"
    case updateItem = "UpdateItem"
    case deleteItem = "DeleteItem"

    public var writes: Bool {
        switch self {
        case .query, .scan, .getItem: false
        case .putItem, .updateItem, .deleteItem: true
        }
    }
}

/// Why a text is no request that can be sent.
public enum DynamoDBRequestProblem: Error, Equatable, Sendable {
    /// With what the JSON reader says about it.
    case notJSON(String)
    case noOperation
    case unknownOperation(String)
    case noTable
    /// The value of `attribute` in the part `part` is no attribute value.
    case badValue(part: String, attribute: String, reason: String)
    /// DynamoDB stores no empty set
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Constraints.html#limits-attributes-values).
    case emptySet(attribute: String)
}

/// One request to the item API: the operation and the JSON body DynamoDB
/// gets. `text` shows the same body, so what is approved is what is sent.
///
/// `@unchecked Sendable`: the body is immutable JSON that is only read.
public struct DynamoDBItemRequest: @unchecked Sendable, Equatable {
    public let operation: DynamoDBOperation
    public let table: String
    public let body: [String: Any]
    /// `{"Operation": "Query", "TableName": …}` with the rest of the body in
    /// alphabetical order.
    public let text: String

    static let operationKey = "Operation"
    /// The parts of a body that hold attribute values by name.
    private static let valueParts = ["Item", "Key", "ExclusiveStartKey", "ExpressionAttributeValues"]

    public init(_ operation: DynamoDBOperation, body: [String: Any]) throws(DynamoDBRequestProblem) {
        guard let table = body["TableName"] as? String, !table.isEmpty else { throw .noTable }
        for part in Self.valueParts {
            guard let raw = body[part] else { continue }
            _ = try DynamoDBJSON.item(raw, part: part)
        }
        self.operation = operation
        self.table = table
        self.body = body
        text = Self.text(of: operation, body: body)
    }

    /// `body` as `text` shows it, also where it is no request yet.
    public static func text(of operation: DynamoDBOperation, body: [String: Any]) -> String {
        DynamoDBJSON.objectText(body, first: [(operationKey, operation.rawValue)])
    }

    public init(text: String) throws(DynamoDBRequestProblem) {
        var body = try DynamoDBJSON.object(text)
        guard let name = body.removeValue(forKey: Self.operationKey) as? String else { throw .noOperation }
        guard let operation = DynamoDBOperation(rawValue: name) else { throw .unknownOperation(name) }
        try self.init(operation, body: body)
    }

    public static func == (left: Self, right: Self) -> Bool { left.text == right.text }

    public var index: String? { body["IndexName"] as? String }

    /// The most items the request reads, nil when only the size of a page
    /// bounds it.
    public var limit: Int? { body["Limit"] as? Int }

    public var isConsistentRead: Bool { body["ConsistentRead"] as? Bool ?? false }

    /// Whether a PutItem asks for nothing but that an attribute is absent, as
    /// the one that adds a new item does. Any other can replace an item with
    /// the same key, also under a condition.
    public var onlyAdds: Bool {
        guard let condition = body["ConditionExpression"] as? String else { return false }
        let pattern = #"^\s*attribute_not_exists\s*\(\s*#?\w+\s*\)\s*$"#
        return condition.range(of: pattern, options: .regularExpression) != nil
    }

    /// The same read from where a page of it stopped.
    public func resumed(at key: DynamoDBItem) throws(DynamoDBRequestProblem) -> DynamoDBItemRequest {
        var body = self.body
        body["ExclusiveStartKey"] = key.mapValues(\.json)
        return try DynamoDBItemRequest(operation, body: body)
    }
}

/// What DynamoDB answered to one `DynamoDBItemRequest`.
public struct DynamoDBItemResponse: Sendable, Equatable {
    /// The items of a Query or Scan, the item of a GetItem, or the attributes
    /// a write was asked to return.
    public let items: [DynamoDBItem]
    /// Where the next page starts, nil at the end.
    public let lastEvaluatedKey: DynamoDBItem?
    /// Nil unless the request asked for it with `ReturnConsumedCapacity`.
    public let capacityUnits: Double?
    /// How many items matched. A request can ask for this number alone.
    public let count: Int?
    /// How many items were read, before the filter.
    public let scannedCount: Int?

    public init(
        items: [DynamoDBItem], lastEvaluatedKey: DynamoDBItem? = nil, capacityUnits: Double? = nil, count: Int? = nil,
        scannedCount: Int? = nil
    ) {
        self.items = items
        self.lastEvaluatedKey = lastEvaluatedKey
        self.capacityUnits = capacityUnits
        self.count = count
        self.scannedCount = scannedCount
    }

    public init(_ operation: DynamoDBOperation, json: [String: Any]) throws {
        switch operation {
        case .query, .scan: items = try (json["Items"] as? [Any] ?? []).map(Self.item)
        case .getItem: items = try json["Item"].map { [try Self.item($0)] } ?? []
        case .putItem, .updateItem, .deleteItem: items = try json["Attributes"].map { [try Self.item($0)] } ?? []
        }
        lastEvaluatedKey = try json["LastEvaluatedKey"].map(Self.item)
        capacityUnits = (json["ConsumedCapacity"] as? [String: Any])?["CapacityUnits"] as? Double
        count = json["Count"] as? Int
        scannedCount = json["ScannedCount"] as? Int
    }

    private static func item(_ raw: Any) throws -> DynamoDBItem {
        guard let map = raw as? [String: Any] else {
            throw DriverError.queryFailed(message: "DynamoDB returned a malformed item", code: nil)
        }
        return try map.mapValues { try DynamoDBAttributeValue(json: $0) }
    }
}

/// What `DescribeTable` says about a table that a read of it depends on. The
/// server updates the counts and sizes about every six hours
/// (https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_TableDescription.html).
public struct DynamoDBTableDetails: Sendable, Equatable {
    public struct Size: Sendable, Equatable {
        public let itemCount: Int64
        public let bytes: Int64

        public init(itemCount: Int64, bytes: Int64) {
            self.itemCount = itemCount
            self.bytes = bytes
        }
    }

    public let keys: DynamoDBKeySchema
    public let size: Size?
    public let indexSizes: [String: Size]
    /// These answer no strongly consistent read
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_Scan.html#DDB-Scan-request-ConsistentRead).
    public let globalIndexes: Set<String>

    public init(keys: DynamoDBKeySchema, size: Size?, indexSizes: [String: Size] = [:], globalIndexes: Set<String> = []) {
        self.keys = keys
        self.size = size
        self.indexSizes = indexSizes
        self.globalIndexes = globalIndexes
    }

    public func size(ofIndex index: String?) -> Size? {
        guard let index else { return size }
        return indexSizes[index]
    }
}

/// A connection that sends requests to the item API as they are. Found with
/// `as? any DynamoDBItemRequesting`. Each call is one request: `send` follows
/// no `LastEvaluatedKey`, and never sends a write twice. Cancelling the task
/// that calls it ends the request, so one tab stops only its own.
public protocol DynamoDBItemRequesting: DriverConnection {
    func tableDetails(of table: String) async throws -> DynamoDBTableDetails
    func send(_ request: DynamoDBItemRequest) async throws -> DynamoDBItemResponse
}

/// DynamoDB JSON as text, in which every value names its type. Numbers are
/// strings there, so none passes through a `Double`.
public enum DynamoDBJSON {
    public static func text(of item: DynamoDBItem, first names: [String] = []) -> String {
        let object: [String: Any] = item.mapValues(\.json)
        let leading: [(String, Any)] = names.compactMap { name in object[name].map { (name, $0) } }
        return objectText(object.filter { !names.contains($0.key) }, first: leading)
    }

    public static func item(text: String) throws(DynamoDBRequestProblem) -> DynamoDBItem {
        try item(object(text), part: "Item")
    }

    static func object(_ text: String) throws(DynamoDBRequestProblem) -> [String: Any] {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: Data(text.utf8))
        } catch {
            let reason = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String
            throw .notJSON(reason ?? error.localizedDescription)
        }
        guard let object = parsed as? [String: Any] else { throw .notJSON("{ … }") }
        return object
    }

    static func item(_ raw: Any, part: String) throws(DynamoDBRequestProblem) -> DynamoDBItem {
        guard let map = raw as? [String: Any] else {
            throw .badValue(part: part, attribute: "", reason: "expected an object")
        }
        var item: DynamoDBItem = [:]
        for (name, entry) in map {
            let value: DynamoDBAttributeValue
            do {
                value = try DynamoDBAttributeValue(json: entry)
            } catch {
                throw .badValue(part: part, attribute: name, reason: Self.reason(error))
            }
            guard !value.holdsEmptySet else { throw .emptySet(attribute: name) }
            item[name] = value
        }
        return item
    }

    private static func reason(_ error: any Error) -> String {
        if case .queryFailed(let message, _, _)? = error as? DriverError { return message }
        return error.localizedDescription
    }

    /// `object` with `first` before its other members, which are sorted.
    static func objectText(_ object: [String: Any], first: [(String, Any)]) -> String {
        let rest: [(String, Any)] = object.keys.sorted().map { name in (name, object[name] ?? NSNull()) }
        return block(first + rest, depth: 0)
    }

    private static func block(_ members: [(String, Any)], depth: Int) -> String {
        guard !members.isEmpty else { return "{}" }
        let indent = String(repeating: "  ", count: depth + 1)
        let lines = members.map { "\(indent)\(leaf($0.0)): \(value($0.1, depth: depth + 1))" }
        return "{\n" + lines.joined(separator: ",\n") + "\n" + String(repeating: "  ", count: depth) + "}"
    }

    private static func value(_ value: Any, depth: Int) -> String {
        if let object = value as? [String: Any] {
            // `{"S": "x"}` reads best in one line.
            if object.count == 1, let (name, inner) = object.first, !(inner is [String: Any]), !(inner is [Any]) {
                return "{\(leaf(name)): \(leaf(inner))}"
            }
            return block(object.keys.sorted().map { name in (name, object[name] ?? NSNull()) }, depth: depth)
        }
        if let list = value as? [Any] {
            guard !list.isEmpty else { return "[]" }
            let indent = String(repeating: "  ", count: depth + 1)
            let lines = list.map { indent + Self.value($0, depth: depth + 1) }
            return "[\n" + lines.joined(separator: ",\n") + "\n" + String(repeating: "  ", count: depth) + "]"
        }
        return leaf(value)
    }

    private static func leaf(_ value: Any) -> String {
        let options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: options) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }
}

extension DynamoDBAttributeValue {
    var holdsEmptySet: Bool {
        switch self {
        case .stringSet(let values), .numberSet(let values): values.isEmpty
        case .binarySet(let values): values.isEmpty
        case .list(let items): items.contains(where: \.holdsEmptySet)
        case .map(let members): members.values.contains(where: \.holdsEmptySet)
        case .string, .number, .binary, .bool, .null: false
        }
    }

    /// The tag of the type in DynamoDB JSON.
    public var typeTag: String {
        switch self {
        case .string: "S"
        case .number: "N"
        case .binary: "B"
        case .bool: "BOOL"
        case .null: "NULL"
        case .list: "L"
        case .map: "M"
        case .stringSet: "SS"
        case .numberSet: "NS"
        case .binarySet: "BS"
        }
    }

    /// The value for a grid cell. Sets, lists and maps are their DynamoDB
    /// JSON, which keeps the types inside and every digit of a number.
    public var gridValue: BerryValue {
        switch self {
        case .string(let text): return .text(text)
        case .number(let text): return Int64(text).map(BerryValue.int) ?? .decimal(text)
        case .binary(let data): return .bytes(data)
        case .bool(let flag): return .bool(flag)
        case .null: return .null
        case .list, .map, .stringSet, .numberSet, .binarySet:
            let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
            let data = (try? JSONSerialization.data(withJSONObject: json, options: options)) ?? Data()
            return .json(String(decoding: data, as: UTF8.self))
        }
    }

    /// Roughly the bytes DynamoDB counts for the value
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/CapacityUnitCalculations.html).
    var approximateBytes: Int {
        switch self {
        case .string(let text): text.utf8.count
        case .number(let text): Self.numberBytes(text)
        case .binary(let data): data.count
        case .bool, .null: 1
        case .list(let items): items.reduce(3) { $0 + $1.approximateBytes + 1 }
        case .map(let members): members.reduce(3) { $0 + $1.key.utf8.count + $1.value.approximateBytes + 1 }
        case .stringSet(let values): values.reduce(0) { $0 + $1.utf8.count }
        case .numberSet(let values): values.reduce(0) { $0 + Self.numberBytes($1) }
        case .binarySet(let values): values.reduce(0) { $0 + $1.count }
        }
    }

    /// One byte for two significant digits and one more. Zeros at either end
    /// are not stored.
    private static func numberBytes(_ text: String) -> Int {
        let mantissa = text.prefix(while: { $0 != "e" && $0 != "E" }).filter(\.isNumber)
        let withoutLeading = mantissa.drop(while: { $0 == "0" })
        let digits = withoutLeading.reversed().drop(while: { $0 == "0" }).count
        return (digits + 1) / 2 + 1
    }
}

extension DynamoDBItem {
    /// The largest item DynamoDB stores
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Constraints.html#limits-items-size).
    public static var maximumBytes: Int { 400 * 1024 }

    /// An estimate: the server counts, and refuses an item that is too large.
    public var approximateBytes: Int {
        reduce(0) { $0 + $1.key.utf8.count + $1.value.approximateBytes }
    }
}
