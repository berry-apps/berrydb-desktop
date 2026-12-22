import BerryDataSourceKit
import BerryCore
import Foundation
import Testing
@testable import BerryUI

private final class QueryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DataSourceQuery?
    var current: DataSourceQuery? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); defer { lock.unlock() }; value = newValue }
    }
}

private struct StubIntrospector: DataSourceIntrospector {
    func collections() async throws -> [CollectionRef] { [] }
    func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
}

/// Mirrors `CollectionTabStateTests.RecordingConnection` (same fixture shape,
/// same project convention) but also yields a fixed document batch for
/// `.query`, so `find`/`aggregate` results are observable in the test.
private actor RecordingConnection: DataSourceConnection {
    nonisolated let id = UUID()
    private nonisolated let box = QueryBox()
    var lastQuery: DataSourceQuery? { box.current }
    var writes: [DataSourceChangeSet] = []
    var fixedItems: [BerryDocument] = []

    func listCollections() async throws -> [CollectionRef] { [] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}

    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        box.current = request
        return AsyncThrowingStream { continuation in
            continuation.yield(.complete(DataSourceStats(itemsReturned: 0, duration: .zero)))
            continuation.finish()
        }
    }

    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        writes.append(change)
        return DataSourceWriteResult(affectedCount: 1)
    }

    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { StubIntrospector() }
    func ping() async -> Bool { true }
    func close() async {}
}

@MainActor
@Suite("MongoShellTabState")
struct MongoShellTabStateTests {
    private func makeSession(connection: RecordingConnection) -> DataSourceSession {
        DataSourceSession(
            profileID: nil, isProduction: false, connection: connection, kind: .document,
            capabilities: DataSourceCapabilities(write: true), driverDisplayName: "MongoDB", displayName: "test"
        )
    }

    @Test func runProducesOneResultPerStatement() async {
        let connection = RecordingConnection()
        let state = MongoShellTabState(title: "Untitled")
        state.text = #"""
        db.users.find({});
        db.users.insertOne({ name: "A" });
        """#
        state.run(session: makeSession(connection: connection), applyWrites: { changes in
            for change in changes { _ = try? await connection.write(change) }
            return DataSourceBatchOutcome(succeeded: changes.count, outcome: .succeeded)
        })
        while state.isRunning { await Task.yield() }
        #expect(state.results.count == 2)
        #expect(state.results[0].buffer.state == .complete)
        #expect(state.results[1].buffer.state == .complete)
    }

    @Test func runStopsAtTheFirstParseError() async {
        let connection = RecordingConnection()
        let state = MongoShellTabState(title: "Untitled")
        state.text = "not mongo shell syntax at all"
        state.run(session: makeSession(connection: connection), applyWrites: { DataSourceBatchOutcome(succeeded: $0.count, outcome: .succeeded) })
        while state.isRunning { await Task.yield() }
        #expect(state.results.count == 1)
        guard case .failed = state.results[0].buffer.state else {
            Issue.record("expected the sole result to have failed")
            return
        }
    }

    @Test func writeStatementRoutesThroughTheSuppliedApplyWriteClosure() async {
        let connection = RecordingConnection()
        let state = MongoShellTabState(title: "Untitled")
        state.text = #"db.users.deleteOne({ email: "a@x.com" });"#
        var captured: DataSourceChangeSet?
        state.run(session: makeSession(connection: connection), applyWrites: { changes in
            captured = changes.first
            return DataSourceBatchOutcome(succeeded: changes.count, outcome: .succeeded)
        })
        while state.isRunning { await Task.yield() }
        guard case .deleteByFilter(let collection, let filter, let multi) = captured else {
            Issue.record("expected applyWrites to receive .deleteByFilter")
            return
        }
        #expect(collection == "users")
        #expect(filter == .object([("email", .string("a@x.com"))]))
        #expect(multi == false)
        #expect(state.results[0].buffer.itemCount == 1) // synthetic ack row
    }

    /// An aggregation with a `$out` stage writes, so on a production
    /// connection it is confirmed before it is sent; declined, it is
    /// reported as cancelled and never reaches the connection.
    @Test func aggregationThatWritesIsConfirmedOnProductionBeforeItIsSent() async {
        let connection = RecordingConnection()
        let session = DataSourceSession(
            profileID: nil, isProduction: true, connection: connection, kind: .document,
            capabilities: DataSourceCapabilities(write: true), driverDisplayName: "MongoDB", displayName: "test"
        )
        let state = MongoShellTabState(title: "Untitled")
        state.text = #"db.users.aggregate([{ $match: {} }, { $out: "copy" }]);"#
        let noWrites: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome = {
            DataSourceBatchOutcome(succeeded: $0.count, outcome: .succeeded)
        }

        let declined = GateTestPrompter(.decline)
        state.run(session: session, presenter: declined, applyWrites: noWrites)
        while state.isRunning { await Task.yield() }
        #expect(declined.levels == [.typedConfirm(objectName: "copy", reason: .dropOnProduction)])
        #expect(await connection.lastQuery == nil)
        guard case .object(let fields)? = state.results.last?.buffer.items.first else {
            Issue.record("expected a synthetic result row")
            return
        }
        #expect(fields.contains { $0.0 == "cancelled" && $0.1 == .bool(true) })

        state.run(session: session, presenter: GateTestPrompter(.approve), applyWrites: noWrites)
        while state.isRunning { await Task.yield() }
        #expect(await connection.lastQuery != nil)
    }

    @Test func writeErrorFailsThatStatementsResult() async {
        let connection = RecordingConnection()
        let state = MongoShellTabState(title: "Untitled")
        state.text = #"db.users.deleteOne({ email: "a@x.com" });"#
        state.run(session: makeSession(connection: connection), applyWrites: { _ in
            DataSourceBatchOutcome(succeeded: 0, outcome: .failed("boom"))
        })
        while state.isRunning { await Task.yield() }
        guard case .failed(let message) = state.results[0].buffer.state else {
            Issue.record("expected the result to have failed")
            return
        }
        #expect(message == "boom")
    }

    @Test func writeCancelledByUserIsNotReportedAsAcknowledged() async {
        let connection = RecordingConnection()
        let state = MongoShellTabState(title: "Untitled")
        state.text = #"db.users.deleteOne({ email: "a@x.com" });"#
        state.run(session: makeSession(connection: connection), applyWrites: { _ in
            DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled)
        })
        while state.isRunning { await Task.yield() }
        guard case .complete = state.results[0].buffer.state else {
            Issue.record("expected the result to complete (cancel is not a failure)")
            return
        }
        // The synthetic row must NOT claim acknowledged: true.
        let items = state.results[0].buffer.items
        guard case .object(let fields)? = items.first else {
            Issue.record("expected a synthetic result row")
            return
        }
        guard case .bool(let acknowledged)? = fields.first(where: { $0.0 == "acknowledged" })?.1 else {
            Issue.record("expected an 'acknowledged' field")
            return
        }
        #expect(acknowledged == false)
    }

    /// The operations of one `bulkWrite` are handed over together, so they
    /// are approved once, and a batch that stopped part-way reports only
    /// the writes that ran.
    @Test func bulkWriteIsHandedOverAsOneBatchAndReportsOnlyTheWritesThatRan() async {
        let connection = RecordingConnection()
        let state = MongoShellTabState(title: "Untitled")
        state.text = #"""
        db.users.bulkWrite([
          { insertOne: { document: { name: "A" } } },
          { deleteMany: { filter: {} } },
          { insertOne: { document: { name: "B" } } }
        ]);
        """#
        var batches: [Int] = []
        state.run(session: makeSession(connection: connection), applyWrites: { changes in
            batches.append(changes.count)
            return DataSourceBatchOutcome(succeeded: 1, outcome: .cancelled)
        })
        while state.isRunning { await Task.yield() }
        #expect(batches == [3])
        guard case .complete = state.results[0].buffer.state else {
            Issue.record("expected the result to complete (cancel is not a failure)")
            return
        }
        let items = state.results[0].buffer.items
        guard case .object(let fields)? = items.first else {
            Issue.record("expected a synthetic result row")
            return
        }
        guard case .int(let count)? = fields.first(where: { $0.0 == "count" })?.1 else {
            Issue.record("expected a 'count' field")
            return
        }
        #expect(count == 1)
    }
}
