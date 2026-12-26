import BerryCore
import BerryDataSourceKit
import Foundation
import Observation
import Testing

@testable import BerryUI

/// Stop in the MongoDB, Elasticsearch and Qdrant shells. A write that was sent
/// cannot be taken back, so its result is told; nothing more is sent.
@MainActor
@Suite("Stop in the document shells")
struct ShellStopTests {
    /// What was sent. `stop` runs while write `stopsAt` is under way.
    @MainActor
    private final class Sent {
        private(set) var writes = 0
        private(set) var queries = 0
        var stopsAt: Int?
        var stop: () -> Void = {}

        func write() {
            writes += 1
            if writes == stopsAt { stop() }
        }
        func query() { queries += 1 }
    }

    /// A write ends early when its task is cancelled, as a request does. A
    /// query gives one item and no end.
    private actor Connection: DataSourceConnection {
        struct NoIntrospector: DataSourceIntrospector {
            func collections() async throws -> [CollectionRef] { [] }
            func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
        }

        nonisolated let id = UUID()
        private let sent: Sent
        init(_ sent: Sent) { self.sent = sent }

        func listCollections() async throws -> [CollectionRef] { [] }
        func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
        nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
            AsyncThrowingStream { continuation in
                Task { @MainActor in
                    sent.query()
                    continuation.yield(.items([.object([("a", .int(1))])]))
                }
            }
        }
        func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
            await sent.write()
            try await Task.sleep(nanoseconds: 1_000_000)
            return DataSourceWriteResult(affectedCount: 1)
        }
        nonisolated func cancelCurrentQuery() {}
        nonisolated var introspector: any DataSourceIntrospector { NoIntrospector() }
        func ping() async -> Bool { true }
        func close() async {}
    }

    /// Approves after calling `stop`.
    private struct StoppingPrompter: WritePrompter {
        let stop: @MainActor @Sendable () -> Void
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            await stop()
            return .approved(typed: prompt.expectedTypedName)
        }
    }

    private let sent: Sent
    private let session: DataSourceSession

    init() {
        sent = Sent()
        session = DataSourceSession(
            profileID: nil, isProduction: false, connection: Connection(sent), kind: .document,
            capabilities: DataSourceCapabilities(write: true), driverDisplayName: "Test", displayName: "test"
        )
    }

    private func apply(
        _ changes: [DataSourceChangeSet], presenter: any WritePrompter = GateTestPrompter(.approve)
    ) async -> DataSourceBatchOutcome {
        await DataSourceWriteGate.apply(changes, on: session, presenter: presenter)
    }

    private func wait(until isDone: () -> Bool) async throws {
        for _ in 0..<15_000 where !isDone() { try await Task.sleep(nanoseconds: 10_000_000) }
        try #require(isDone())
    }

    private func row(_ buffer: DataSourceResultBuffer?) -> [String: BerryDocument] {
        guard case .object(let fields)? = buffer?.items.first else { return [:] }
        return Dictionary(uniqueKeysWithValues: fields)
    }

    private func stopped(after count: Int, of total: Int) -> [String: BerryDocument] {
        [
            "acknowledged": .bool(false), "cancelled": .bool(true),
            "count": .int(Int64(count)), "total": .int(Int64(total)),
        ]
    }

    private func done(_ count: Int) -> [String: BerryDocument] {
        ["acknowledged": .bool(true), "count": .int(Int64(count))]
    }

    private static let deletes = """
        db.users.deleteOne({ a: 1 });
        db.users.deleteOne({ a: 2 });
        db.users.deleteOne({ a: 3 });
        """
    private static let bulk = """
        db.users.insertMany([{ a: 1 }, { a: 2 }, { a: 3 }]);
        db.users.deleteOne({ a: 1 });
        """

    @Test func aStopDuringAWriteStartsNoFurtherStatement() async throws {
        let state = MongoShellTabState(title: "Shell", text: Self.deletes)
        sent.stopsAt = 1
        var whileWriting: DataSourceResultBuffer.State?
        sent.stop = {
            state.cancel()
            whileWriting = state.results.last?.buffer.state
        }
        state.run(session: session, applyWrites: { await apply($0) })
        try await wait { !state.isRunning }
        #expect(sent.writes == 1)
        #expect(whileWriting == .running, "nobody knows yet what becomes of the write")
        #expect(state.results.count == 1)
        #expect(row(state.results.first?.buffer) == done(1))

        // The next run is not a stopped one.
        state.run(session: session, applyWrites: { await apply($0) })
        try await wait { !state.isRunning }
        #expect(sent.writes == 4)
    }

    /// Stop comes as soon as the result shows something.
    @Test func aFinishedWriteIsNotShownAsCancelled() async throws {
        let state = MongoShellTabState(title: "Shell", text: "db.users.deleteOne({ a: 1 });")
        sent.stopsAt = 1
        sent.stop = {
            guard let buffer = state.results.first?.buffer else { return }
            withObservationTracking { _ = buffer.items } onChange: {
                Task(priority: .high) { @MainActor in state.cancel() }
            }
        }
        state.run(session: session, applyWrites: { await apply($0) })
        try await wait { !state.isRunning }
        #expect(state.results.first?.buffer.state == .complete)
    }

    @Test(arguments: [1, 2, 3])
    func aStopEndsAWriteOfManyDocumentsBetweenTwo(stopsAt: Int) async throws {
        let state = MongoShellTabState(title: "Shell", text: Self.bulk)
        sent.stopsAt = stopsAt
        sent.stop = state.cancel
        state.run(session: session, applyWrites: { await apply($0) })
        try await wait { !state.isRunning }
        #expect(sent.writes == stopsAt)
        #expect(state.results.count == 1)
        #expect(row(state.results.first?.buffer) == (stopsAt == 3 ? done(3) : stopped(after: stopsAt, of: 3)))
    }

    @Test func aStopBeforeTheFirstStatementSendsNothing() async throws {
        let state = MongoShellTabState(title: "Shell", text: Self.deletes)
        state.run(session: session, applyWrites: { await apply($0) })
        state.cancel()
        try await wait { !state.isRunning }
        #expect(sent.writes == 0)
    }

    /// The question of a write, and the one of an aggregation that writes.
    @Test(arguments: [
        "db.users.drop(); db.users.deleteOne({ a: 1 });",
        #"db.users.aggregate([{ $out: "copy" }]); db.users.deleteOne({ a: 1 });"#,
    ])
    func aStopDuringTheConfirmationSendsNothing(script: String) async throws {
        let state = MongoShellTabState(title: "Shell", text: script)
        let prompter = StoppingPrompter { state.cancel() }
        state.run(session: session, presenter: prompter, applyWrites: { await apply($0, presenter: prompter) })
        try await wait { !state.isRunning }
        #expect(sent.writes == 0)
        #expect(sent.queries == 0)
        #expect(state.results.count == 1)
        #expect(row(state.results.first?.buffer) == stopped(after: 0, of: 1))
    }

    @Test func aStoppedReadIsCancelledAndNothingFollows() async throws {
        let state = MongoShellTabState(title: "Shell", text: "db.users.find({});\n" + Self.deletes)
        state.run(session: session, applyWrites: { await apply($0) })
        try await wait { state.results.first?.buffer.itemCount == 1 }
        state.cancel()
        try await wait { !state.isRunning }
        #expect(state.results.map(\.buffer.state) == [.cancelled])
        #expect(sent.writes == 0)
    }

    /// An aggregation that writes is read like a query. It has ended here,
    /// but its stream is still open.
    @Test func aQueryThatHadEndedIsNotShownAsCancelled() async throws {
        let buffer = DataSourceResultBuffer()
        let (open, continuation) = AsyncThrowingStream.makeStream(of: DataSourceEvent.self)
        continuation.yield(.complete(DataSourceStats(itemsReturned: 0, duration: .zero)))
        buffer.consume(open)
        try await wait { buffer.stats != nil }
        buffer.cancel()
        await buffer.waitUntilFinished()
        #expect(buffer.state == .complete)
    }

    /// Stopped before the first point, between two and in the last one.
    @Test(arguments: [0, 1, 3])
    func aStopEndsAQdrantWriteBetweenTwoPoints(stopsAt: Int) async throws {
        let script = #"{ "op": "delete", "collection": "docs", "ids": [1, 2, 3] }"#
        let state = QdrantQueryTabState(title: "Q", rawJSON: script)
        state.mode = .json
        sent.stopsAt = stopsAt
        sent.stop = state.cancel
        state.run(session: session, applyWrites: { await apply($0) })
        if stopsAt == 0 { state.cancel() }
        try await wait { !state.isRunning }
        #expect(sent.writes == stopsAt)
        #expect(row(state.buffer) == (stopsAt == 3 ? done(3) : stopped(after: stopsAt, of: 3)))
    }

    @Test(arguments: [0, 1])
    func anElasticsearchWriteIsSentOrNotAndSaysSo(stopsAt: Int) async throws {
        let state = ElasticsearchQueryTabState(title: "E", rawJSON: #"{ "op": "delete", "index": "logs", "id": "abc" }"#)
        sent.stopsAt = stopsAt
        sent.stop = state.cancel
        state.run(session: session, applyWrites: { await apply($0) })
        if stopsAt == 0 { state.cancel() }
        try await wait { !state.isRunning }
        #expect(sent.writes == stopsAt)
        #expect(row(state.buffer) == (stopsAt == 1 ? done(1) : stopped(after: 0, of: 1)))
    }
}
