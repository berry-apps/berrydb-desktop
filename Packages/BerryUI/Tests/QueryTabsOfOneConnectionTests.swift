import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import BerryStore
import Foundation
import Synchronization
import Testing

@testable import BerryUI

/// Answers each query with one document and holds the rest back until
/// `release` or until its reader is gone, and a write until `release`. As in
/// the drivers, `cancelCurrentQuery` ends the query that was sent last, whoever
/// sent it.
private actor HeldQueries: DataSourceConnection {
    private struct Introspector: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    private struct State {
        var newest: Task<Void, Never>?
        var received = 0
        var stopped: [String] = []
        var isReleased = false
    }

    private final class Log: Sendable { let state = Mutex(State()) }

    nonisolated let id = UUID()
    private nonisolated let log = Log()

    /// The collections of the queries that did not come to their end.
    nonisolated var stopped: [String] { log.state.withLock { $0.stopped.sorted() } }
    /// How many queries and writes were sent.
    nonisolated var received: Int { log.state.withLock { $0.received } }
    nonisolated func release() { log.state.withLock { $0.isReleased = true } }

    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        let name = Self.collection(of: request), log = log
        return AsyncThrowingStream { continuation in
            let task = Task {
                continuation.yield(.items([.object([("from", .string(name))])]))
                do {
                    while !log.state.withLock({ $0.isReleased }) { try await Task.sleep(nanoseconds: 1_000_000) }
                    continuation.yield(.complete(DataSourceStats(itemsReturned: 1, duration: .zero)))
                    continuation.finish()
                } catch {
                    log.state.withLock { $0.stopped.append(name) }
                    continuation.finish(throwing: DataSourceError.cancelled)
                }
            }
            log.state.withLock {
                $0.newest = task
                $0.received += 1
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func collection(of request: DataSourceQuery) -> String {
        switch request {
        case .mongoFind(let name, _, _, _), .mongoAggregate(let name, _), .mongoListIndexes(let name),
             .qdrantSearch(let name, _, _, _, _), .qdrantScroll(let name, _, _, _),
             .esSearch(let name, _, _, _, _), .esScroll(let name, _, _, _): name
        }
    }

    nonisolated func cancelCurrentQuery() { log.state.withLock { $0.newest }?.cancel() }
    func listCollections() async throws -> [CollectionRef] { [] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        log.state.withLock { $0.received += 1 }
        while !log.state.withLock({ $0.isReleased }) { try await Task.sleep(nanoseconds: 1_000_000) }
        return DataSourceWriteResult(affectedCount: 1)
    }
    nonisolated var introspector: any DataSourceIntrospector { Introspector() }
    func ping() async -> Bool { true }
    func close() async {}
}

private struct HeldQueriesDriver: DataSourceDriver {
    static let id = DriverID.mongodb
    static let displayName = "Held"
    static let kind = DataSourceKind.document
    static let capabilities = DataSourceCapabilities(write: true)

    func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection { HeldQueries() }
}

/// A query tab of any of the three stores.
@MainActor
private struct QueryTab {
    let run: @MainActor @Sendable () -> Void
    let cancel: @MainActor @Sendable () -> Void
    let isRunning: @MainActor @Sendable () -> Bool
    let buffer: @MainActor @Sendable () -> DataSourceResultBuffer?

    init(_ text: String, on session: DataSourceSession) {
        let writes: @Sendable ([DataSourceChangeSet]) async -> DataSourceBatchOutcome = { _ in
            DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled)
        }
        switch session.kind {
        case .document:
            let state = MongoShellTabState(title: "Shell", text: text)
            run = { state.run(session: session, presenter: GateTestPrompter(.approve), applyWrites: writes) }
            cancel = { state.cancel() }
            isRunning = { state.isRunning }
            buffer = { state.results.last?.buffer }
        case .vector:
            let state = QdrantQueryTabState(title: "Points", rawJSON: text)
            state.mode = .json
            run = { state.run(session: session, applyWrites: writes) }
            cancel = { state.cancel() }
            isRunning = { state.isRunning }
            buffer = { state.buffer }
        case .search:
            let state = ElasticsearchQueryTabState(title: "Search", rawJSON: text)
            run = { state.run(session: session, applyWrites: writes) }
            cancel = { state.cancel() }
            isRunning = { state.isRunning }
            buffer = { state.buffer }
        }
    }
}

/// Tabs and windows send their queries on the one connection they share.
@MainActor
@Suite("Query tabs of one connection")
struct QueryTabsOfOneConnectionTests {
    struct Example: Sendable {
        let kind: DataSourceKind
        let first: String
        let second: String
    }

    nonisolated static let examples = [
        Example(kind: .document, first: "db.first.find({});", second: #"db.second.aggregate([{ $out: "copy" }]);"#),
        Example(kind: .document, first: "db.first.find({});", second: #"db.second.aggregate([{ $merge: "copy" }]);"#),
        Example(kind: .vector, first: #"{ "collection": "first" }"#, second: #"{ "collection": "second" }"#),
        Example(kind: .search, first: #"{ "index": "first" }"#, second: #"{ "index": "second" }"#),
    ]

    @Test(arguments: examples)
    func stopEndsOnlyTheQueryOfItsTab(example: Example) async throws {
        let connection = HeldQueries()
        let session = GateTestSessions.dataSource(connection, kind: example.kind)
        let first = QueryTab(example.first, on: session), second = QueryTab(example.second, on: session)
        for tab in [first, second] {
            tab.run()
            try await until { await tab.buffer()?.itemCount == 1 }
        }

        first.cancel()
        try await until { await !first.isRunning() }
        try await until { !connection.stopped.isEmpty }
        // As when a tab closes that runs nothing.
        first.cancel()
        #expect(second.isRunning())
        connection.release()
        try await until { await !second.isRunning() }
        #expect(connection.stopped == ["first"])
        #expect(first.buffer()?.state == .cancelled)
        #expect(second.buffer()?.state == .complete)
    }

    /// A query tab in the active pane, with the first document of its answer.
    private func runningShell(_ text: String, in workspace: WorkspaceViewModel) async throws -> MongoShellTabState {
        let session = try #require(workspace.dataSourceSession)
        workspace.newMongoShellTab(text: text)
        guard case .mongoShell(let state)? = workspace.activeTab else { throw DriverError.unsupported("no shell opened") }
        state.run(session: session, presenter: GateTestPrompter(.approve), applyWrites: { _ in
            DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled)
        })
        try await until { await state.results.last?.buffer.itemCount == 1 }
        return state
    }

    private func withWorkspace(_ body: (WorkspaceViewModel, HeldQueries) async throws -> Void) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            workspace.dataSourceDriver = { _ in HeldQueriesDriver.self }
            await workspace.connectDataSource(profile: ConnectionProfile(driverID: DriverID.mongodb.rawValue, name: "shop"))
            let session = try #require(workspace.dataSourceSession, "\(workspace.errorMessage ?? "no session")")
            let connection = try #require(session.connection as? HeldQueries)
            try await body(workspace, connection)
            await workspace.closingGraphWork?.value
        }
    }

    /// The window of the other tab goes on with the connection.
    @Test func theQueryOfAShellEndsWithItsWindow() async throws {
        try await withWorkspace { workspace, connection in
            let apart = try await runningShell(#"db.apart.aggregate([{ $merge: "copy" }]);"#, in: workspace)
            let tab = try #require(workspace.activeTabID)
            workspace.detachTab(tab)
            let inside = try await runningShell("db.inside.find({});", in: workspace)

            workspace.closeWorkspace()
            try await until { await !inside.isRunning }
            try await until { !connection.stopped.isEmpty }
            #expect(apart.isRunning)
            connection.release()
            try await until { await !apart.isRunning }
            #expect(connection.stopped == ["inside"])
            #expect(apart.results.last?.buffer.state == .complete)
            workspace.closeDetachedTab(tab)
        }
    }

    struct Script: Sendable {
        let kind: DataSourceKind
        let text: String
        let writes: Bool
    }

    nonisolated static let scripts = [
        Script(kind: .document, text: "db.inside.insertMany([{ a: 1 }, { a: 2 }, { a: 3 }]);", writes: true),
        Script(kind: .document, text: #"db.inside.aggregate([{ $merge: "copy" }]);"#, writes: true),
        Script(kind: .document, text: "db.inside.find({}); db.inside.deleteOne({ a: 1 });", writes: true),
        Script(kind: .document, text: "db.inside.find({});", writes: false),
        Script(kind: .vector, text: #"{ "op": "delete", "collection": "inside", "ids": [1, 2, 3] }"#, writes: true),
        Script(kind: .vector, text: #"{ "collection": "inside" }"#, writes: false),
        Script(kind: .search, text: #"{ "op": "delete", "index": "inside", "id": "1" }"#, writes: true),
        Script(kind: .search, text: #"{ "index": "inside" }"#, writes: false),
    ]

    /// Runs `script` in a new tab of the active pane, which it returns with
    /// whether it still runs.
    private func start(
        _ script: Script, in workspace: WorkspaceViewModel
    ) throws -> (tab: WorkspaceTab, isRunning: @MainActor @Sendable () -> Bool) {
        let session = try #require(workspace.dataSourceSession)
        let writes: @Sendable ([DataSourceChangeSet]) async -> DataSourceBatchOutcome = {
            await workspace.applyDataSourceWrites($0, presenter: GateTestPrompter(.approve))
        }
        switch script.kind {
        case .document: workspace.newMongoShellTab(text: script.text)
        case .vector: workspace.newQdrantQueryTab(rawJSON: script.text)
        case .search: workspace.newElasticsearchQueryTab(rawJSON: script.text)
        }
        let tab = try #require(workspace.activeTab)
        switch tab {
        case .mongoShell(let state):
            state.run(session: session, presenter: GateTestPrompter(.approve), applyWrites: writes)
            return (tab, { state.isRunning })
        case .qdrantQuery(let state):
            state.mode = .json
            state.run(session: session, applyWrites: writes)
            return (tab, { state.isRunning })
        case .elasticsearchQuery(let state):
            state.run(session: session, applyWrites: writes)
            return (tab, { state.isRunning })
        default: throw DriverError.unsupported("no query tab opened")
        }
    }

    /// What was sent stays, and the rest of the script is not sent.
    @Test(arguments: scripts)
    func aScriptThatWritesIsNamedBeforeItsWindowCloses(script: Script) async throws {
        try await withWorkspace { workspace, connection in
            _ = try await runningShell("db.apart.find({});", in: workspace)
            let other = try #require(workspace.activeTabID)
            workspace.detachTab(other)
            let (tab, isRunning) = try start(script, in: workspace)
            try await until { connection.received == 2 }

            let named = script.writes ? [UnsavedWork.Item.runningScript(in: tab.title)] : []
            for work in [workspace.unsavedWork(before: .closingWindow), workspace.unsavedWork(in: [tab], before: .closingTabs)] {
                #expect(work.items == named)
                #expect(work.mayFinishOnServer == script.writes)
            }

            workspace.closeWorkspace()
            connection.release()
            try await until { await !isRunning() }
            #expect(connection.received == 2)
            #expect(workspace.unsavedWork(in: [tab], before: .closingTabs).items.isEmpty)
            workspace.closeDetachedTab(other)
        }
    }

    @Test func thePageOfACollectionEndsWithItsWindow() async throws {
        try await withWorkspace { workspace, connection in
            let apart = try await runningShell("db.apart.find({});", in: workspace)
            let tab = try #require(workspace.activeTabID)
            workspace.detachTab(tab)
            workspace.openCollection(CollectionRef(name: "users"))
            guard case .collection(let users)? = workspace.activeTab else { throw DriverError.unsupported("no collection opened") }
            try await until { await users.buffer.itemCount == 1 }

            workspace.closeWorkspace()
            #expect(users.buffer.state == .cancelled)
            try await until { !connection.stopped.isEmpty }
            #expect(apart.isRunning)
            connection.release()
            try await until { await !apart.isRunning }
            #expect(connection.stopped == ["users"])
            workspace.closeDetachedTab(tab)
        }
    }
}
