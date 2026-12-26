import Foundation
import Testing

@testable import BerryDriverKit

@Suite("DynamoDB item requests")
struct DynamoDBItemRequestTests {
    private static let number = "-12345678901234567890123456789012345678"

    private static let everyType: DynamoDBItem = [
        "id": .string("a"), "empty": .string(""), "number": .number(number), "small": .number("1E-130"),
        "blob": .binary(Data([0x00, 0xFF])), "yes": .bool(true), "nothing": .null,
        "list": .list([.number(number), .list([]), .map([:]), .string("")]),
        "map": .map(["status": .numberSet(["3", number]), "deep": .map(["b": .binarySet([Data([1])])])]),
        "tags": .stringSet(["x", "y"]), "quote \" and \n": .string("tab\t“”\u{202E}"),
    ]

    @Test func textKeepsEveryType() throws {
        let text = DynamoDBJSON.text(of: Self.everyType, first: ["id"])
        #expect(try DynamoDBJSON.item(text: text) == Self.everyType)
        #expect(text.hasPrefix("{\n  \"id\": {\"S\": \"a\"},\n"))
        #expect(text.contains(Self.number))
    }

    @Test func textOfARequestIsReadBackAsTheSameRequest() throws {
        let request = try DynamoDBItemRequest(.putItem, body: [
            "TableName": "orders", "Item": Self.everyType.mapValues(\.json), "ConditionExpression": "attribute_not_exists(id)",
        ])
        #expect(request.text.hasPrefix("{\n  \"Operation\": \"PutItem\",\n"))
        let read = try DynamoDBItemRequest(text: request.text)
        #expect(read == request)
        #expect(read.operation == .putItem)
        #expect(read.body["Operation"] == nil)
        #expect(read.onlyAdds)
    }

    private static let refused: [(String, DynamoDBRequestProblem)] = [
        ("nonsense", .notJSON("")),
        ("[]", .notJSON("")),
        (#"{"TableName": "t"}"#, .noOperation),
        (#"{"Operation": "ExecuteStatement", "TableName": "t"}"#, .unknownOperation("ExecuteStatement")),
        (#"{"Operation": "query", "TableName": "t"}"#, .unknownOperation("query")),
        (#"{"Operation": "Scan"}"#, .noTable),
        (#"{"Operation": "PutItem", "TableName": "t", "Item": {"a": {"SS": []}}}"#, .emptySet(attribute: "a")),
        (#"{"Operation": "PutItem", "TableName": "t", "Item": {"a": {"M": {"b": {"NS": []}}}}}"#, .emptySet(attribute: "a")),
    ]

    @Test(arguments: refused)
    func refusesWhatCannotBeSent(text: String, problem: DynamoDBRequestProblem) {
        do throws(DynamoDBRequestProblem) {
            _ = try DynamoDBItemRequest(text: text)
            Issue.record("read a request")
        } catch {
            if case .notJSON = problem {
                guard case .notJSON = error else {
                    Issue.record("\(error)")
                    return
                }
            } else {
                #expect(error == problem)
            }
        }
    }

    @Test func aNumberWithoutItsTypeIsNamed() {
        do throws(DynamoDBRequestProblem) {
            _ = try DynamoDBJSON.item(text: #"{"price": {"N": 12}}"#)
            Issue.record("read an item")
        } catch {
            guard case .badValue("Item", "price", let reason) = error else {
                Issue.record("\(error)")
                return
            }
            #expect(reason.contains("N is not a string"))
        }
    }

    @Test func sizeFollowsTheRulesOfTheServer() {
        #expect((["shirt-color": .string("R"), "shirt-size": .string("M")] as DynamoDBItem).approximateBytes == 23)
        #expect((["n": .number("1200")] as DynamoDBItem).approximateBytes == 1 + 1 + 1)
        #expect((["m": .map(["a": .bool(true)])] as DynamoDBItem).approximateBytes == 1 + 3 + 1 + 1 + 1)
        #expect((["b": .binary(Data(count: 1000))] as DynamoDBItem).approximateBytes == 1001)
    }

    @Test func nestedNumbersKeepTheirDigitsInTheGrid() {
        guard case .json(let text) = DynamoDBAttributeValue.list([.number(Self.number)]).gridValue else {
            Issue.record("not JSON")
            return
        }
        #expect(text.contains(Self.number))
        #expect(DynamoDBAttributeValue.string("").gridValue == .text(""))
        #expect(DynamoDBAttributeValue.number(Self.number).gridValue == .decimal(Self.number))
    }

    @Test func theNextPageStartsAtTheKey() throws {
        let scan = try DynamoDBRead(table: "orders", limit: 10).request()
        let next = try scan.resumed(at: ["id": .string("a")])
        #expect(next.operation == .scan)
        #expect(next.limit == 10)
        #expect(next.body["ExclusiveStartKey"] != nil)
        #expect(scan.body["ExclusiveStartKey"] == nil)
    }
}

@Suite("DynamoDB reads from a form")
struct DynamoDBReadTests {
    private static let query = DynamoDBRead(
        table: "orders", index: "by_status",
        key: [.init("status", .equal, .string("open")), .init("size", .between, .number("1"), .number("5"))],
        filters: [
            .init("name", .contains, .string("AND")), .init("year", .notEqual, .number("2020")), .init("name", .exists),
            .init("gone", .notExists), .init("code", .beginsWith, .string("x")), .init("size", .greater, .number("2")),
        ],
        isAscending: false, isConsistent: true, limit: 50
    )

    @Test func namesAndValuesOnlyStandInPlaceholders() throws {
        let request = try Self.query.request()
        #expect(request.operation == .query)
        #expect(request.body["KeyConditionExpression"] as? String == "#a0 = :v0 AND #a1 BETWEEN :v1 AND :v2")
        #expect(request.body["FilterExpression"] as? String
            == "contains(#a2, :v3) AND #a3 <> :v4 AND attribute_exists(#a2) AND attribute_not_exists(#a4)"
            + " AND begins_with(#a5, :v5) AND #a1 > :v6")
        #expect(request.body["ScanIndexForward"] as? Bool == false)
        #expect(request.body["ConsistentRead"] as? Bool == true)
        #expect(request.body["Limit"] as? Int == 50)
    }

    @Test func aRequestOfTheFormIsReadBack() throws {
        #expect(DynamoDBRead(try Self.query.request()) == Self.query)
        let text = try Self.query.request().text
        #expect(DynamoDBRead(try DynamoDBItemRequest(text: text)) == Self.query)
        let scan = DynamoDBRead(table: "orders", filters: [.init("a", .equal, .null)])
        #expect(DynamoDBRead(try scan.request()) == scan)
    }

    @Test func aScanWithoutAFilterSendsNoPlaceholders() throws {
        let request = try DynamoDBRead(table: "orders").request()
        #expect(request.operation == .scan)
        #expect(request.body["ExpressionAttributeNames"] == nil)
        #expect(request.body["ExpressionAttributeValues"] == nil)
        #expect(request.body["ScanIndexForward"] == nil)
    }

    @Test func aRequestWrittenByHandIsRead() throws {
        let request = try DynamoDBItemRequest(text: #"""
        {"Operation": "Query", "TableName": "orders", "KeyConditionExpression": "pk=:p and begins_with ( #s , :s )",
         "ExpressionAttributeNames": {"#s": "sk"}, "ExpressionAttributeValues": {":p": {"S": "a"}, ":s": {"S": "b"}}}
        """#)
        #expect(DynamoDBRead(request)?.key == [.init("pk", .equal, .string("a")), .init("sk", .beginsWith, .string("b"))])
    }

    @Test(arguments: [
        #""FilterExpression": "a = :a OR b = :a""#, #""FilterExpression": "NOT a = :a""#, #""FilterExpression": "a.b = :a""#,
        #""FilterExpression": "(a = :a)""#, #""FilterExpression": "a = :missing""#, #""FilterExpression": "a = b""#,
        #""FilterExpression": "size(a) > :a""#, #""FilterExpression": "a IN (:a)""#, #""FilterExpression": "a = :a AND""#,
        #""FilterExpression": """#, #""FilterExpression": 1"#, #""ProjectionExpression": "a""#, #""Segment": 0"#,
    ])
    func whatTheFormCannotShowIsNotRead(part: String) throws {
        let text = #"{"Operation": "Scan", "TableName": "t", "ExpressionAttributeValues": {":a": {"S": "x"}}, \#(part)}"#
        #expect(DynamoDBRead(try DynamoDBItemRequest(text: text)) == nil)
    }

    @Test func writesAreNoReads() throws {
        let request = try DynamoDBItemRequest(text: #"{"Operation": "GetItem", "TableName": "t", "Key": {"a": {"S": "x"}}}"#)
        #expect(DynamoDBRead(request) == nil)
    }
}

@Suite("DynamoDB item changes")
struct DynamoDBItemChangeTests {
    private static let keys = DynamoDBKeySchema(
        table: "orders", partitionKey: .init(name: "name", type: .string), sortKey: .init(name: "year", type: .number),
        indexes: []
    )
    private static let item: DynamoDBItem = [
        "name": .string("a"), "year": .number("2020"), "status": .string("open"), "tags": .stringSet(["x"]), "old": .null,
    ]

    private func names(_ request: DynamoDBItemRequest) -> [String: String] {
        request.body["ExpressionAttributeNames"] as? [String: String] ?? [:]
    }

    @Test func anUpdateSendsOnlyWhatChangedAndComparesIt() throws {
        var edited = Self.item
        edited["status"] = .string("closed")
        edited["old"] = nil
        edited["new"] = .number("1.50")
        let request = try #require(try DynamoDBItemChange.update(from: Self.item, to: edited, keys: Self.keys))
        #expect(request.operation == .updateItem)
        #expect(names(request) == ["#a0": "name", "#a1": "new", "#a2": "old", "#a3": "status"])
        #expect(request.body["ConditionExpression"] as? String
            == "attribute_exists(#a0) AND attribute_not_exists(#a1) AND #a2 = :v1 AND #a3 = :v2")
        #expect(request.body["UpdateExpression"] as? String == "SET #a1 = :v0, #a3 = :v3 REMOVE #a2")
        let values = try #require(request.body["ExpressionAttributeValues"] as? [String: Any]).mapValues { try DynamoDBAttributeValue(json: $0) }
        #expect(values == [":v0": .number("1.50"), ":v1": .null, ":v2": .string("open"), ":v3": .string("closed")])
        #expect((request.body["Key"] as? [String: Any])?.count == 2)
    }

    @Test func nothingChangedSendsNothing() throws {
        #expect(try DynamoDBItemChange.update(from: Self.item, to: Self.item, keys: Self.keys) == nil)
    }

    @Test func aKeyIsNotChanged() {
        var edited = Self.item
        edited["year"] = .number("2021")
        #expect(throws: DynamoDBChangeProblem.keyChanged("year")) {
            try DynamoDBItemChange.update(from: Self.item, to: edited, keys: Self.keys)
        }
        edited["year"] = nil
        #expect(throws: DynamoDBChangeProblem.keyChanged("year")) {
            try DynamoDBItemChange.update(from: Self.item, to: edited, keys: Self.keys)
        }
    }

    @Test func anInsertDoesNotReplace() throws {
        let request = try DynamoDBItemChange.insert(Self.item, keys: Self.keys)
        #expect(request.operation == .putItem)
        #expect(request.body["ConditionExpression"] as? String == "attribute_not_exists(#a0)")
        #expect(names(request) == ["#a0": "name"])
        #expect(throws: DynamoDBChangeProblem.noKey("year")) {
            try DynamoDBItemChange.insert(["name": .string("a")], keys: Self.keys)
        }
        #expect(throws: DynamoDBChangeProblem.keyType("year", expected: .number)) {
            try DynamoDBItemChange.insert(["name": .string("a"), "year": .string("1")], keys: Self.keys)
        }
    }

    @Test func aDeleteComparesEveryAttributeItWasGiven() throws {
        let request = try DynamoDBItemChange.delete(Self.item, keys: Self.keys)
        #expect(request.body["ConditionExpression"] as? String
            == "attribute_exists(#a0) AND #a1 = :v0 AND #a2 = :v1 AND #a3 = :v2")
        let onlyKey = try DynamoDBItemChange.delete(["name": .string("a"), "year": .number("1")], keys: Self.keys)
        #expect(onlyKey.body["ConditionExpression"] as? String == "attribute_exists(#a0)")
        #expect(onlyKey.body["ExpressionAttributeValues"] == nil)
    }

    @Test func aConditionThatIsTooLongIsNotLeftOut() throws {
        func item(_ count: Int) -> DynamoDBItem {
            var item: DynamoDBItem = ["name": .string("a"), "year": .number("1")]
            for index in 0..<count { item["c\(index)"] = .bool(true) }
            return item
        }
        #expect(try DynamoDBItemChange.delete(item(149), keys: Self.keys).body["ConditionExpression"] != nil)
        #expect(throws: DynamoDBChangeProblem.tooManyAttributes(150)) {
            try DynamoDBItemChange.delete(item(150), keys: Self.keys)
        }
    }
}
