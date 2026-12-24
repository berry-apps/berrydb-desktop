import BerryCore
import BerryDataSourceKit
import Foundation
import Testing

@testable import BerryUI

/// Stop in the MongoDB, Elasticsearch and Qdrant shells. A write that was sent
/// cannot be taken back, so its result is told; nothing more is sent.
@MainActor
@Suite("Stop in the document shells")
struct ShellStopTests {
    /// Answers no query, so that a read runs until it is stopped.
    private actor SilentConnection: DataSourceConnection {
        struct NoIntrospector: DataSourceIntrospector {
            func collections() async throws -> [CollectionRef] { [] }
            func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
        }

        nonisolated let id = UUID()
        func listCollections() async throws -> [CollectionRef] { [] }
        func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
        nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
            AsyncThrowingStream { continuation in continuation.yield(.items([.object([("a", .int(1))])])) }
        }
        func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
            DataSourceWriteResult(affectedCount: 1)
        }
        nonisolated func cancelCurrentQuery() {}
        nonisolated var introspector: any DataSourceIntrospector { NoIntrospector() }
        func ping() async -> Bool { true }
        func close() async {}
    }

    /// Counts the writes, and stops the run while write `stopsAt` is under way.
    @MainActor
    private final class Writes {
        private(set) var sent = 0
        var stopsAt: Int?
        var stop: @MainActor () -> Void = {}
        /// Stops after the answer to write `stopsAt`, before it is shown.
        var stopsAfterTheAnswer = false
        var outcome = DataSourceWriteOutcome.succeeded

        func apply(_ change: DataSourceChangeSet) async -> DataSourceWriteOutcome {
            sent += 1
            if sent == stopsAt, !stopsAfterTheAnswer { stop() }
            await Task.yield()
            if sent == stopsAt, stopsAfterTheAnswer {
                Task(priority: .high) { @MainActor in stop() }
            }
            return outcome
        }
    }

    private let session = DataSourceSession(
        profileID: nil, isProduction: false, connection: SilentConnection(), kind: .document,
        capabilities: DataSourceCapabilities(write: true), driverDisplayName: "Test", displayName: "test"
    )

    private func wait(until isDone: () -> Bool) async throws {
        for _ in 0..<3_000 where !isDone() { try await Task.sleep(nanoseconds: 10_000_000) }
        try #require(isDone())
    }

    private func row(_ buffer: DataSourceResultBuffer?) throws -> [String: BerryDocument] {
        guard case .object(let fields)? = buffer?.items.first else { return [:] }
        return Dictionary(uniqueKeysWithValues: fields)
    }

    private static let deletes = """
        db.users.deleteOne({ a: 1 });
        db.users.deleteOne({ a: 2 });
        db.users.deleteOne({ a: 3 });
        """
    private static let bulk = """
        db.users.bulkWrite([
          { insertOne: { document: { a: 1 } } }, { insertOne: { document: { a: 2 } } }, { insertOne: { document: { a: 3 } } }
        ]);
        db.users.deleteOne({ a: 1 });
        """

    @Test func aStopDuringAWriteStartsNoFurtherStatement() async throws {
        let state = MongoShellTabState(title: "Shell", text: Self.deletes)
        let writes = Writes()
        writes.stopsAt = 1
        var whileWriting: DataSourceResultBuffer.State?
        writes.stop = {
            state.cancel()
            whileWriting = state.results.last?.buffer.state
        }
        state.run(session: session, applyWrite: { await writes.apply($0) })
        try await wait { !state.isRunning }
        #expect(writes.sent == 1)
        #expect(whileWriting == .running, "nobody knows yet what becomes of the write")
        #expect(state.results.count == 1)
        #expect(try row(state.results.first?.buffer) == ["acknowledged": .bool(true), "count": .int(1)])

        // The next run is not a stopped one.
        state.run(session: session, applyWrite: { await writes.apply($0) })
        try await wait { !state.isRunning }
        #expect(writes.sent == 4)
    }

    @Test(arguments: [1, 2, 3])
    func aStopEndsAWriteOfManyDocumentsBetweenTwo(stopsAt: Int) async throws {
        let state = MongoShellTabState(title: "Shell", text: Self.bulk)
        let writes = Writes()
        writes.stopsAt = stopsAt
        writes.stop = state.cancel
        state.run(session: session, applyWrite: { await writes.apply($0) })
        try await wait { !state.isRunning }
        #expect(writes.sent == stopsAt)
        #expect(state.results.count == 1)
        #expect(try row(state.results.first?.buffer) == (stopsAt == 3
            ? ["acknowledged": .bool(true), "count": .int(3)]
            : ["acknowledged": .bool(false), "cancelled": .bool(true), "count": .int(Int64(stopsAt)), "total": .int(3)]))
    }

    @Test func aStopBeforeTheFirstStatementSendsNothing() async throws {
        let state = MongoShellTabState(title: "Shell", text: Self.deletes)
        let writes = Writes()
        state.run(session: session, applyWrite: { await writes.apply($0) })
        state.cancel()
        try await wait { !state.isRunning }
        #expect(writes.sent == 0)
    }

    @Test func aStoppedReadIsCancelledAndNothingFollows() async throws {
        let state = MongoShellTabState(title: "Shell", text: "db.users.find({});\n" + Self.deletes)
        let writes = Writes()
        state.run(session: session, applyWrite: { await writes.apply($0) })
        try await wait { state.results.first?.buffer.itemCount == 1 }
        state.cancel()
        try await wait { !state.isRunning }
        #expect(state.results.map(\.buffer.state) == [.cancelled])
        #expect(writes.sent == 0)
    }

    @Test(arguments: [0, 1, 3])
    func aStopEndsAQdrantWriteBetweenTwoPoints(stopsAt: Int) async throws {
        let state = QdrantQueryTabState(title: "Q", rawJSON: #"{ "op": "delete", "collection": "docs", "ids": [1, 2, 3] }"#)
        state.mode = .json
        let writes = Writes()
        writes.stopsAt = stopsAt
        var whileWriting: DataSourceResultBuffer.State?
        writes.stop = {
            state.cancel()
            whileWriting = state.buffer.state
        }
        state.run(session: session, applyWrite: { await writes.apply($0) })
        if stopsAt == 0 { state.cancel() }
        try await wait { !state.isRunning }
        #expect(writes.sent == stopsAt)
        #expect(whileWriting == (stopsAt == 0 ? nil : .running))
        #expect(try row(state.buffer) == (stopsAt == 3
            ? ["acknowledged": .bool(true), "count": .int(3)]
            : ["acknowledged": .bool(false), "cancelled": .bool(true), "count": .int(Int64(stopsAt)), "total": .int(3)]))
    }

    @Test(arguments: [0, 1])
    func anElasticsearchWriteIsSentOrNotAndSaysSo(stopsAt: Int) async throws {
        let state = ElasticsearchQueryTabState(title: "E", rawJSON: #"{ "op": "delete", "index": "logs", "id": "abc" }"#)
        let writes = Writes()
        writes.stopsAt = stopsAt
        writes.stop = state.cancel
        state.run(session: session, applyWrite: { await writes.apply($0) })
        if stopsAt == 0 { state.cancel() }
        try await wait { !state.isRunning }
        #expect(writes.sent == stopsAt)
        #expect(try row(state.buffer) == (stopsAt == 1
            ? ["acknowledged": .bool(true), "count": .int(1)]
            : ["acknowledged": .bool(false), "cancelled": .bool(true), "count": .int(0), "total": .int(1)]))
    }

    /// Stop comes when the write is over and its result is being shown.
    @Test(arguments: ["deleteOne({ a: 1 })", "bulkWrite([{ insertOne: { document: { a: 1 } } }])"])
    func aFinishedWriteIsNotShownAsCancelled(script: String) async throws {
        let state = MongoShellTabState(title: "Shell", text: "db.users.\(script);\n" + Self.deletes)
        let writes = Writes()
        writes.stopsAt = 1
        writes.stopsAfterTheAnswer = true
        writes.stop = state.cancel
        state.run(session: session, applyWrite: { await writes.apply($0) })
        try await wait { !state.isRunning }
        #expect(writes.sent == 1)
        #expect(state.results.map(\.buffer.state) == [.complete])
        #expect(try row(state.results.first?.buffer) == ["acknowledged": .bool(true), "count": .int(1)])
    }

    @Test func aFailedWriteIsNotShownAsCancelled() async throws {
        let state = MongoShellTabState(title: "Shell", text: Self.deletes)
        let writes = Writes()
        writes.stopsAt = 1
        writes.stopsAfterTheAnswer = true
        writes.stop = state.cancel
        writes.outcome = .failed("no reply")
        state.run(session: session, applyWrite: { await writes.apply($0) })
        try await wait { !state.isRunning }
        #expect(state.results.map(\.buffer.state) == [.failed("no reply")])
    }

    @Test func aFinishedWriteOfTheOtherShellsIsNotShownAsCancelled() async throws {
        let qdrant = QdrantQueryTabState(title: "Q", rawJSON: #"{ "op": "delete", "collection": "docs", "ids": [1] }"#)
        qdrant.mode = .json
        let elastic = ElasticsearchQueryTabState(title: "E", rawJSON: #"{ "op": "delete", "index": "logs", "id": "abc" }"#)
        let writes = Writes()
        writes.stopsAfterTheAnswer = true
        writes.stopsAt = 1
        writes.stop = qdrant.cancel
        qdrant.run(session: session, applyWrite: { await writes.apply($0) })
        try await wait { !qdrant.isRunning }
        writes.stopsAt = 2
        writes.stop = elastic.cancel
        elastic.run(session: session, applyWrite: { await writes.apply($0) })
        try await wait { !elastic.isRunning }
        for buffer in [qdrant.buffer, elastic.buffer] {
            #expect(buffer.state == .complete)
            #expect(try row(buffer) == ["acknowledged": .bool(true), "count": .int(1)])
        }
    }

    /// A read after a write in the same tab can be stopped again.
    @Test func aReadAfterAWriteCanBeStopped() async throws {
        let state = ElasticsearchQueryTabState(title: "E", rawJSON: #"{ "op": "delete", "index": "logs", "id": "abc" }"#)
        let writes = Writes()
        state.run(session: session, applyWrite: { await writes.apply($0) })
        try await wait { !state.isRunning }
        state.rawJSON = #"{ "op": "search", "index": "logs" }"#
        state.run(session: session, applyWrite: { await writes.apply($0) })
        try await wait { state.buffer.itemCount == 1 && state.isRunning }
        state.cancel()
        try await wait { !state.isRunning }
        #expect(state.buffer.state == .cancelled)
    }
}
