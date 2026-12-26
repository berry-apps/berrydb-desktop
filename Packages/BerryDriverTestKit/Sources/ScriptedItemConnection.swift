import BerryDriverKit
import Foundation

/// A connection with the item API of DynamoDB that answers each request from
/// a script and records what it was sent. A statement runs without a result.
public actor ScriptedItemConnection: DynamoDBItemRequesting {
    public nonisolated let id = UUID()
    public private(set) var requests: [DynamoDBItemRequest] = []
    private let details: DynamoDBTableDetails
    private var detailsFailures: [any Error]
    private var answers: [Result<DynamoDBItemResponse, any Error>]
    private let waitsAtEnd: Bool
    private let hold: (@Sendable () async -> Void)?
    private nonisolated let recorded = RecordedConnection()

    /// Once `answers` are used up, a request gets an empty response, or with
    /// `waitsAtEnd` none before its task is cancelled. The details of a table
    /// come once each of `detailsFailures` was thrown. A request that was
    /// recorded is answered once `hold` returns.
    public init(
        details: DynamoDBTableDetails, detailsFailures: [any Error] = [],
        answers: [Result<DynamoDBItemResponse, any Error>] = [], waitsAtEnd: Bool = false,
        hold: (@Sendable () async -> Void)? = nil
    ) {
        self.details = details
        self.detailsFailures = detailsFailures
        self.answers = answers
        self.waitsAtEnd = waitsAtEnd
        self.hold = hold
    }

    public func tableDetails(of table: String) async throws -> DynamoDBTableDetails {
        guard detailsFailures.isEmpty else { throw detailsFailures.removeFirst() }
        return details
    }

    public func send(_ request: DynamoDBItemRequest) async throws -> DynamoDBItemResponse {
        requests.append(request)
        await hold?()
        guard !answers.isEmpty else {
            if waitsAtEnd { try await Task.sleep(for: .seconds(3600)) }
            return DynamoDBItemResponse(items: [])
        }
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
