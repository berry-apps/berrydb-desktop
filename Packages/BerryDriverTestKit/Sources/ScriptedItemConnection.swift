import BerryDriverKit
import Foundation

/// A connection with the item API of DynamoDB that answers each request from
/// a script and records what it was sent. A statement runs without a result.
public actor ScriptedItemConnection: DynamoDBItemRequesting {
    public nonisolated let id = UUID()
    public private(set) var requests: [DynamoDBItemRequest] = []
    private let details: DynamoDBTableDetails
    private var answers: [Result<DynamoDBItemResponse, any Error>]
    private nonisolated let recorded = RecordedConnection()

    /// Once `answers` are used up, a request gets an empty response.
    public init(details: DynamoDBTableDetails, answers: [Result<DynamoDBItemResponse, any Error>] = []) {
        self.details = details
        self.answers = answers
    }

    public func tableDetails(of table: String) async throws -> DynamoDBTableDetails { details }

    public func send(_ request: DynamoDBItemRequest) async throws -> DynamoDBItemResponse {
        requests.append(request)
        guard !answers.isEmpty else { return DynamoDBItemResponse(items: []) }
        return try answers.removeFirst().get()
    }

    public nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, any Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
            continuation.finish()
        }
    }


    public nonisolated func cancelCurrentQuery() {}
    public func setDatabase(_ name: String) async throws {}
    public nonisolated var introspector: any Introspector { recorded.introspector }
    public func ping() async -> Bool { true }
    public func close() async {}
}
