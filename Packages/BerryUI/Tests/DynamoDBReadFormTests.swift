import BerryDriverKit
import Foundation
import Testing

@testable import BerryUI

@Suite("DynamoDB read form")
struct DynamoDBReadFormTests {
    static let details = DynamoDBTableDetails(
        keys: DynamoDBKeySchema(
            table: "orders", partitionKey: .init(name: "customer", type: .string), sortKey: .init(name: "placed", type: .number),
            indexes: [
                .init(name: "by_status", partitionKey: .init(name: "status", type: .string), sortKey: .init(name: "placed", type: .number)),
            ]
        ),
        size: .init(itemCount: 1_200_000, bytes: 4_096_000), indexSizes: ["by_status": .init(itemCount: 10, bytes: 4096)],
        globalIndexes: ["by_status"]
    )

    private static func filled() -> DynamoDBReadForm {
        var form = DynamoDBReadForm(table: "orders")
        form.partitionText = "c 1"
        form.sortComparison = .between
        form.sortText = "1"
        form.sortUpperText = "12345678901234567890123456789012345678"
        var filter = DynamoDBReadForm.FilterRow()
        filter.attribute = "size"
        filter.comparison = .notEqual
        form.filters = [filter]
        form.isAscending = false
        return form
    }

    private static func problem(_ form: DynamoDBReadForm, _ details: DynamoDBTableDetails? = details) -> DynamoDBReadForm.Problem? {
        do throws(DynamoDBReadForm.Problem) {
            _ = try form.request(details: details)
            return nil
        } catch {
            return error
        }
    }

    @Test func theFieldsMakeAQueryThatReadsBackAsTheSameFields() throws {
        let form = Self.filled()
        let request = try form.request(details: Self.details)
        #expect(request.operation == .query)
        #expect(request.limit == 100)
        let read = try #require(DynamoDBRead(request))
        #expect(read.key?.map(\.attribute) == ["customer", "placed"])
        #expect(read.key?.last?.values == [.number("1"), .number("12345678901234567890123456789012345678")])
        #expect(read.filters == [.init("size", .notEqual, .string(""))])
        #expect(DynamoDBReadForm(read, keys: Self.details.keys) == form)
        #expect(DynamoDBReadForm(read, keys: nil) == form)
    }

    @Test func aFieldThatIsMissingOrWrongIsNamed() {
        #expect(Self.problem(DynamoDBReadForm()) == .noTable)
        #expect(Self.problem(DynamoDBReadForm(table: "orders")) == .noKeyValue("customer"))
        #expect(Self.problem(Self.filled(), nil) == .keysUnknown)
        var form = Self.filled()
        form.sortText = "one"
        #expect(Self.problem(form) == .notOfType(attribute: "placed", .number))
        form = Self.filled()
        form.limit = 0
        #expect(Self.problem(form) == .limit)
        form = Self.filled()
        form.filters[0].attribute = ""
        #expect(Self.problem(form) == .noAttribute)
        form = Self.filled()
        form.index = "gone"
        #expect(Self.problem(form) == .noIndex("gone"))
    }

    /// DescribeTable can be denied where Scan is allowed.
    @Test func aScanNeedsNoKeys() throws {
        var form = DynamoDBReadForm(table: "orders")
        form.isScan = true
        #expect(try form.request(details: nil).operation == .scan)
    }

    @Test func aGlobalIndexIsNotAskedForAConsistentRead() throws {
        var form = DynamoDBReadForm(table: "orders")
        form.partitionText = "open"
        form.isConsistent = true
        #expect(try form.request(details: Self.details).isConsistentRead)
        form.index = "by_status"
        let request = try form.request(details: Self.details)
        #expect(!request.isConsistentRead)
        #expect(DynamoDBRead(request)?.key?.first?.attribute == "status")
    }

    @Test func anotherComparisonTakesItsTypes() {
        var row = DynamoDBReadForm.FilterRow()
        row.type = .bool
        row.comparison = .beginsWith
        #expect(row.type == .string)
        #expect(!DynamoDBReadForm.sortComparisons(for: .number).contains(.beginsWith))
        #expect(DynamoDBReadForm.sortComparisons(for: .string).contains(.beginsWith))
    }

    @Test func whatTheFieldsCannotShowIsNoForm() throws {
        let list = DynamoDBRead(table: "orders", filters: [.init("tags", .equal, .list([]))], limit: 10)
        #expect(DynamoDBReadForm(list, keys: nil) == nil)
        #expect(DynamoDBReadForm(DynamoDBRead(table: "orders"), keys: nil) == nil, "without a limit")
        let otherType = DynamoDBRead(table: "orders", key: [.init("customer", .equal, .number("1"))], limit: 10)
        #expect(DynamoDBReadForm(otherType, keys: Self.details.keys) == nil)
    }

    @Test func theLimitIsReadAsItIsTyped() {
        var form = DynamoDBReadForm(table: "orders")
        #expect(form.limitText == "100")
        form.limitText = " 10 "
        #expect(form.limit == 10)
        form.isScan = true
        for text in ["", "x", "0", "10x"] {
            form.limitText = text
            #expect(form.limitText == text, "a mistyped letter does not empty the field")
            #expect(Self.problem(form) == .limit)
        }
    }
}
