import Foundation

/// Why a change of an item is no request that keeps what somebody else wrote.
public enum DynamoDBChangeProblem: Error, Equatable, Sendable {
    /// DynamoDB changes no key. The item would have to be written anew and
    /// the old one deleted.
    case keyChanged(String)
    case noKey(String)
    case keyType(String, expected: DynamoDBKeyType)
    /// The condition would be longer than DynamoDB takes. It is not left out
    /// or shortened, since the write could then replace a newer value.
    case tooManyAttributes(Int)
    case request(DynamoDBRequestProblem)
}

/// The writes of an item editor. Each has a condition, so that it only
/// succeeds on the item the user saw.
public enum DynamoDBItemChange {
    /// Writes a new item, and fails when its key is taken.
    public static func insert(_ item: DynamoDBItem, keys: DynamoDBKeySchema) throws(DynamoDBChangeProblem) -> DynamoDBItemRequest {
        _ = try key(of: item, keys: keys)
        var placeholders = Placeholders()
        return try request(.putItem, table: keys.table, [
            "Item": item.mapValues(\.json),
            "ConditionExpression": "attribute_not_exists(\(placeholders.name(keys.partitionKey.name)))",
        ], placeholders)
    }

    /// Changes the attributes of `original` that differ in `edited` and no
    /// other. Nil when none does. The write fails when the item is gone or
    /// when one of these attributes no longer has the value of `original`.
    ///
    /// `=` compares values of every type, lists and maps too
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_Condition.html).
    public static func update(
        from original: DynamoDBItem, to edited: DynamoDBItem, keys: DynamoDBKeySchema
    ) throws(DynamoDBChangeProblem) -> DynamoDBItemRequest? {
        let primaryKey = try key(of: original, keys: keys)
        for name in primaryKey.keys.sorted() where edited[name] != original[name] { throw .keyChanged(name) }
        let changed = Set(original.keys).union(edited.keys).filter { original[$0] != edited[$0] }.sorted()
        guard !changed.isEmpty else { return nil }

        var placeholders = Placeholders()
        // An UpdateItem without it would create an item that is gone.
        var conditions = ["attribute_exists(\(placeholders.name(keys.partitionKey.name)))"]
        var assignments: [String] = []
        var removals: [String] = []
        for name in changed {
            conditions.append(unchanged(name, in: original, &placeholders))
            let attribute = placeholders.name(name)
            if let value = edited[name] {
                assignments.append("\(attribute) = \(placeholders.value(value))")
            } else {
                removals.append(attribute)
            }
        }
        var clauses: [String] = []
        if !assignments.isEmpty { clauses.append("SET " + assignments.joined(separator: ", ")) }
        if !removals.isEmpty { clauses.append("REMOVE " + removals.joined(separator: ", ")) }
        return try request(.updateItem, table: keys.table, [
            "Key": primaryKey.mapValues(\.json),
            "UpdateExpression": clauses.joined(separator: " "),
            "ConditionExpression": try condition(conditions),
        ], placeholders)
    }

    /// Deletes `item`, and fails when it is gone or one of the attributes
    /// given here has another value by then.
    public static func delete(_ item: DynamoDBItem, keys: DynamoDBKeySchema) throws(DynamoDBChangeProblem) -> DynamoDBItemRequest {
        let primaryKey = try key(of: item, keys: keys)
        var placeholders = Placeholders()
        var conditions = ["attribute_exists(\(placeholders.name(keys.partitionKey.name)))"]
        for name in item.keys.sorted() where primaryKey[name] == nil { conditions.append(unchanged(name, in: item, &placeholders)) }
        return try request(.deleteItem, table: keys.table, [
            "Key": primaryKey.mapValues(\.json), "ConditionExpression": try condition(conditions),
        ], placeholders)
    }

    /// Reads the whole item as it is now. An index can hold a part of it, and
    /// an older version.
    public static func reread(_ item: DynamoDBItem, keys: DynamoDBKeySchema) throws(DynamoDBChangeProblem) -> DynamoDBItemRequest {
        let primaryKey = try key(of: item, keys: keys)
        return try request(.getItem, table: keys.table, ["Key": primaryKey.mapValues(\.json), "ConsistentRead": true], Placeholders())
    }

    /// The primary key of `item` in the table.
    public static func key(of item: DynamoDBItem, keys: DynamoDBKeySchema) throws(DynamoDBChangeProblem) -> DynamoDBItem {
        var key: DynamoDBItem = [:]
        for attribute in [keys.partitionKey] + (keys.sortKey.map { [$0] } ?? []) {
            guard let value = item[attribute.name] else { throw .noKey(attribute.name) }
            guard value.typeTag == attribute.type.rawValue else { throw .keyType(attribute.name, expected: attribute.type) }
            key[attribute.name] = value
        }
        return key
    }

    // MARK: - Expressions

    private static func unchanged(_ name: String, in item: DynamoDBItem, _ placeholders: inout Placeholders) -> String {
        guard let value = item[name] else { return "attribute_not_exists(\(placeholders.name(name)))" }
        return "\(placeholders.name(name)) = \(placeholders.value(value))"
    }

    /// An expression has at most 4 KB and 300 operators, where each
    /// comparison, function and `AND` counts
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Constraints.html#limits-expression-parameters).
    private static func condition(_ conditions: [String]) throws(DynamoDBChangeProblem) -> String {
        let expression = conditions.joined(separator: " AND ")
        guard conditions.count * 2 - 1 <= 300, expression.utf8.count <= 4096 else {
            throw .tooManyAttributes(conditions.count - 1)
        }
        return expression
    }

    private static func request(
        _ operation: DynamoDBOperation, table: String, _ parts: [String: Any], _ placeholders: Placeholders
    ) throws(DynamoDBChangeProblem) -> DynamoDBItemRequest {
        var body = parts
        body["TableName"] = table
        body["ReturnConsumedCapacity"] = "TOTAL"
        if !placeholders.names.isEmpty { body["ExpressionAttributeNames"] = placeholders.names }
        if !placeholders.values.isEmpty { body["ExpressionAttributeValues"] = placeholders.values }
        do throws(DynamoDBRequestProblem) {
            return try DynamoDBItemRequest(operation, body: body)
        } catch {
            throw .request(error)
        }
    }
}
