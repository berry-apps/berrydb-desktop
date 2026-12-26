import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverDynamoDB

@Suite("DynamoDBConnection — item requests")
struct DynamoDBItemRequestConnectionTests {
    private func makeConnection(
        host: String, handler: @escaping DynamoDBStubURLProtocol.Handler
    ) async throws -> DynamoDBConnection {
        let session = DynamoDBStubURLProtocol.session(host: host, handler: handler)
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test", host: host, port: 8000, tlsMode: .disable,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        )
        return try await DynamoDBConnection(config: config, session: session)
    }

    private static func target(_ request: URLRequest) -> String {
        request.value(forHTTPHeaderField: "X-Amz-Target") ?? ""
    }

    private static func newHost() -> String { "dynamo-\(UUID().uuidString)".lowercased() }

    private static func ok(_ request: URLRequest, _ json: Any) -> (HTTPURLResponse, Data) {
        (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(json))
    }

    @Test func theBodyIsSentAsItIs() async throws {
        let host = Self.newHost()
        let sent = Box<[(String, [String: Any])]>([])
        let connection = try await makeConnection(host: host) { request, body in
            sent.mutate { $0.append((Self.target(request), dynamoStubBody(body))) }
            return Self.ok(request, [
                "Items": [["id": ["S": "a"], "n": ["N": "12345678901234567890123456789012345678"]]],
                "Count": 1, "ScannedCount": 40, "LastEvaluatedKey": ["id": ["S": "a"]],
                "ConsumedCapacity": ["TableName": "orders", "CapacityUnits": 2.5],
            ])
        }
        let request = try DynamoDBRead(table: "orders", filters: [.init("n", .exists)], limit: 40).request()
        let response = try await connection.send(request)
        let last = try #require(sent.wrappedValue.last)
        #expect(last.0 == "DynamoDB_20120810.Scan")
        #expect(try DynamoDBItemRequest(.scan, body: last.1) == request)
        #expect(sent.wrappedValue.count == 2, "the ping and one page")
        #expect(response == DynamoDBItemResponse(
            items: [["id": .string("a"), "n": .number("12345678901234567890123456789012345678")]],
            lastEvaluatedKey: ["id": .string("a")], capacityUnits: 2.5, count: 1, scannedCount: 40
        ))
    }

    /// What ends a request: an answer with this status, or no answer.
    enum Ending: Sendable {
        case status(Int)
        case lost(URLError.Code)
    }

    /// How `operation` failed, and how often it was sent.
    private func failure(
        of operation: DynamoDBOperation, ending: Ending
    ) async throws -> (error: DriverError?, sent: Int) {
        let sent = Box(0)
        let target = "DynamoDB_20120810.\(operation.rawValue)"
        let connection = try await makeConnection(host: Self.newHost()) { request, _ in
            guard Self.target(request) == target else { return Self.ok(request, ["TableNames": []]) }
            sent.mutate { $0 += 1 }
            switch ending {
            case .lost(let code):
                throw URLError(code)
            case .status(let status):
                return (dynamoStubResponse(request.url!, status: status), dynamoStubJSON(["Message": "no"]))
            }
        }
        let request = try DynamoDBItemRequest(operation, body: ["TableName": "orders", "Key": ["id": ["S": "a"]]])
        do {
            _ = try await connection.send(request)
            return (nil, sent.wrappedValue)
        } catch {
            return (error as? DriverError, sent.wrappedValue)
        }
    }

    @Test(arguments: [DynamoDBOperation.putItem, .updateItem, .deleteItem])
    func aWriteThatMayHaveBeenCarriedOutSaysSoAndIsNotSentAgain(operation: DynamoDBOperation) async throws {
        for ending in [Ending.status(500), .status(503), .lost(.networkConnectionLost), .lost(.timedOut)] {
            let (error, sent) = try await failure(of: operation, ending: ending)
            #expect(error?.isWriteOutcomeUnknown == true, "\(ending): \(String(describing: error))")
            let isAnswered = if case .status = ending { true } else { false }
            #expect(error?.isAnsweredWithUnknownOutcome == isAnswered, "\(ending)")
            #expect(sent == 1, "\(ending)")
        }
    }

    @Test func aRefusedOrUnsentWriteAndAReadHaveFailed() async throws {
        let refused = try await failure(of: .updateItem, ending: .status(400))
        let unsent = try await failure(of: .updateItem, ending: .lost(.cannotConnectToHost))
        let read = try await failure(of: .scan, ending: .status(500))
        for error in [refused.error, unsent.error, read.error] {
            #expect(error?.isWriteOutcomeUnknown == false, "\(String(describing: error))")
        }
        guard case .queryFailed(_, let code, _)? = read.error else {
            Issue.record("\(String(describing: read.error))")
            return
        }
        #expect(code == 500)
    }

    @Test func theErrorOfTheServerIsKept() async throws {
        let connection = try await makeConnection(host: Self.newHost()) { request, _ in
            guard Self.target(request).hasSuffix("PutItem") else { return Self.ok(request, ["TableNames": []]) }
            return (dynamoStubResponse(request.url!, status: 400), dynamoStubJSON([
                "__type": "com.amazonaws.dynamodb.v20120810#ConditionalCheckFailedException",
                "Message": "The conditional request failed",
            ]))
        }
        let request = try DynamoDBItemRequest(.putItem, body: ["TableName": "orders", "Item": ["id": ["S": "a"]]])
        do {
            _ = try await connection.send(request)
            Issue.record("the write succeeded")
        } catch {
            guard case .queryFailed(_, _, let fields)? = error as? DriverError else {
                Issue.record("\(error)")
                return
            }
            #expect(fields?.code == "ConditionalCheckFailedException")
        }
    }

    @Test func anErrorDoesNotShowTheSessionToken() async throws {
        let host = Self.newHost()
        let session = DynamoDBStubURLProtocol.session(host: host) { request, _ in
            guard Self.target(request).hasSuffix("Scan") else { return Self.ok(request, ["TableNames": []]) }
            return (dynamoStubResponse(request.url!, status: 400), dynamoStubJSON([
                "__type": "com.amazon.coral.service#InvalidSignatureException",
                "message": "The Canonical String should have been 'POST x-amz-security-token:fakeSessionToken'",
            ]))
        }
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test", host: host, port: 8000, tlsMode: .disable, awsAccessKeyID: "fakeAccessKeyId",
            awsSecretAccessKey: "fakeSecretAccessKey", awsSessionToken: "fakeSessionToken", awsRegion: "us-east-1"
        )
        let connection = try await DynamoDBConnection(config: config, session: session)
        do {
            _ = try await connection.send(DynamoDBRead(table: "orders").request())
            Issue.record("the read succeeded")
        } catch {
            #expect(error.localizedDescription.contains("InvalidSignatureException"))
            #expect(!error.localizedDescription.contains("fakeSessionToken"))
        }
    }

    /// Another tab's Stop calls `cancelCurrentQuery`.
    @Test func onlyItsOwnTaskStopsARequest() async throws {
        let started = AsyncStream<Void>.makeStream()
        let stopped = AsyncStream<Void>.makeStream()
        let connection = try await makeConnection(host: Self.newHost()) { request, _ in
            guard Self.target(request).hasSuffix("Scan") else { return Self.ok(request, ["TableNames": []]) }
            started.continuation.yield()
            throw DynamoDBStubURLProtocol.Suspend { stopped.continuation.yield() }
        }
        let request = try DynamoDBRead(table: "orders").request()
        let hasEnded = Box(false)
        let read = Task {
            defer { hasEnded.mutate { $0 = true } }
            return try await connection.send(request)
        }
        for await _ in started.stream { break }
        connection.cancelCurrentQuery()
        #expect(!hasEnded.wrappedValue)
        read.cancel()
        for await _ in stopped.stream { break }
        await #expect(throws: DriverError.self) { try await read.value }
    }

    @Test func detailsHaveSizesAndTheKindOfEachIndex() async throws {
        var table = DynamoDBPartitionQueryTests.describedOrders
        table["ItemCount"] = 1_200_000
        table["TableSizeBytes"] = 5_000_000_000
        table["LocalSecondaryIndexes"] = [[
            "IndexName": "by_date", "ItemCount": 10, "IndexSizeBytes": 300,
            "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"], ["AttributeName": "status", "KeyType": "RANGE"]],
        ] as [String: Any]]
        let received = dynamoStubBody(dynamoStubJSON(table))
        let details = try DynamoDBPartitionQueryRequest.tableDetails(describedTable: received, name: "orders")
        #expect(details.size == .init(itemCount: 1_200_000, bytes: 5_000_000_000))
        #expect(details.size(ofIndex: "by_date") == .init(itemCount: 10, bytes: 300))
        #expect(details.size(ofIndex: "by_status") == nil)
        #expect(details.globalIndexes == ["by_status"])
    }
}
