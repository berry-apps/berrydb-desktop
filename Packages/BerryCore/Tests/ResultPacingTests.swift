import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// A driver stops reading a result while its stream is not being read, so
/// what passes a result on has to stop with its own reader. Otherwise the
/// rest of a large result waits in memory between the two.
@Suite("Results passed on at the reader's pace")
struct ResultPacingTests {
    private static let batches = 200

    /// Hands out batches one at a time and counts them.
    private final class Source: @unchecked Sendable {
        private let lock = NSLock()
        private var given = 0
        var count: Int { lock.withLock { given } }

        var stream: AsyncThrowingStream<ResultEvent, any Error> {
            AsyncThrowingStream { [self] in
                lock.withLock {
                    guard given < ResultPacingTests.batches else { return nil }
                    given += 1
                    return .rows([[.int(Int64(given))]])
                }
            }
        }
    }

    private actor ReadOnlySource: ReadOnlyExecuting {
        nonisolated let id = UUID()
        nonisolated let source: Source
        init(_ source: Source) { self.source = source }

        nonisolated func executeReadOnly(
            _ sql: String, timeout: Duration
        ) -> AsyncThrowingStream<ResultEvent, any Error> { source.stream }
        nonisolated func executeReadOnly(
            _ sql: String, parameters: [SQLParameter], timeout: Duration
        ) -> AsyncThrowingStream<ResultEvent, any Error> { source.stream }
        nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, any Error> { source.stream }
        func prepareReadOnly() async throws {}
        nonisolated func cancelCurrentQuery() {}
        func setDatabase(_ name: String) async throws {}
        nonisolated var introspector: any Introspector { RecordedConnection().introspector }
        func ping() async -> Bool { true }
        func close() async {}
    }

    /// Reads every batch and looks after each at how far `source` is ahead.
    private func expectPaced(
        _ stream: AsyncThrowingStream<ResultEvent, any Error>, from source: Source,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        var read = 0
        var furthest = 0
        for try await event in stream {
            guard case .rows(let rows) = event else { continue }
            read += 1
            #expect(rows == [[.int(Int64(read))]], sourceLocation: sourceLocation)
            // Time for a source that nothing holds back to run ahead.
            if read == 1 { try await Task.sleep(nanoseconds: 50_000_000) }
            furthest = max(furthest, source.count - read)
        }
        #expect(read == Self.batches, sourceLocation: sourceLocation)
        #expect(furthest <= 8, "\(furthest) batches ahead", sourceLocation: sourceLocation)
    }

    @Test func aStatementOfTheApp() async throws {
        let source = Source()
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .mysql, name: "paced"),
            connection: RecordedConnection(), capabilities: Capabilities(), dialect: TestSQLDialect(),
            driverDisplayName: "Paced", tunnel: nil, recordHistory: false
        )
        try await expectPaced(
            QueryService.execute("SELECT 1", on: session, autoLimit: nil, via: { _ in source.stream }), from: source
        )
    }

    @Test func aStatementOnAReadOnlyConnection() async throws {
        let source = Source()
        let connection = PooledReadOnlyConnection(ReadOnlySource(source))
        try await expectPaced(connection.executeReadOnly("SELECT 1", timeout: .seconds(60)), from: source)
    }
}
