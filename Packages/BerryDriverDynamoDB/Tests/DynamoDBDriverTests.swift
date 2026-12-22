import BerryDriverKit
import Testing

@testable import BerryDriverDynamoDB

@Suite("DynamoDB driver")
struct DynamoDBDriverTests {
    /// The editor offers Commit and Rollback, and the import a single
    /// transaction, to a driver that declares transactions.
    @Test func capabilitiesDeclareNoTransactions() {
        #expect(!DynamoDBDriver.capabilities.transactions)
        #expect(DynamoDBDriver.dialect.transactions == .none)
    }
}
