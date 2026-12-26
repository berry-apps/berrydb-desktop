import BerryAI
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Records the ES|QL that reaches it and answers with two rows, or with
/// nothing at all.
private actor SearchConnection: RowQueryConnection {
    private struct Introspector: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []
        private var ends = 0
        private var reads = 0
        var queries: [String] { lock.withLock { texts } }
        var ended: Int { lock.withLock { ends } }
        var searches: Int { lock.withLock { reads } }
        func add(_ text: String) { lock.withLock { texts.append(text) } }
        func end() { lock.withLock { ends += 1 } }
        func search() { lock.withLock { reads += 1 } }
    }

    nonisolated let id = UUID()
    private nonisolated let log = Log()
    private nonisolated let holds: Bool
    nonisolated var queries: [String] { log.queries }
    /// How many streams ended, also those the reader left.
    nonisolated var ended: Int { log.ended }
    nonisolated var searches: Int { log.searches }

    init(holds: Bool = false) { self.holds = holds }

    nonisolated func rows(of query: String) -> AsyncThrowingStream<ResultEvent, Error> {
        log.add(query)
        return AsyncThrowingStream { [log, holds] continuation in
            continuation.onTermination = { _ in log.end() }
            if holds { return }
            continuation.yield(.columns([ColumnMeta(name: "service", declaredType: "keyword"), ColumnMeta(name: "n", declaredType: "long")]))
            continuation.yield(.rows([[.text("api"), .int(2)], [.text("web"), .int(1)]]))
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero, notices: [.partial(reason: nil)])))
            continuation.finish()
        }
    }

    func listCollections() async throws -> [CollectionRef] { [CollectionRef(name: "logs")] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        log.search()
        return AsyncThrowingStream {
            $0.yield(.items([.object([("_id", .string("1"))])]))
            $0.yield(.complete(DataSourceStats(itemsReturned: 1, duration: .zero)))
            $0.finish()
        }
    }
    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult { DataSourceWriteResult(affectedCount: 1) }
    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { Introspector() }
    func ping() async -> Bool { true }
    func close() async {}
}

private struct SearchDriver: DataSourceDriver {
    static let id = DriverID.elasticsearch
    static let displayName = "Search"
    static let kind = DataSourceKind.search
    static let capabilities = DataSourceCapabilities(write: true)
    func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection { SearchConnection() }
}

@MainActor
@Suite("ES|QL in the Elasticsearch tab")
struct ElasticsearchRowsTabTests {
    private let read = "FROM logs | STATS n = COUNT(*) BY service"
    private let paid = "FROM logs | COMPLETION a WITH {\"inference_id\": \"m\"}"

    private func finish(
        _ tab: ElasticsearchQueryTabState, on session: DataSourceSession, presenter: any WritePrompter
    ) async throws {
        try await within { @MainActor in
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                tab.run(session: session, presenter: presenter, applyWrites: { _ in
                    DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled)
                }, onComplete: { done.resume() })
            }
        }
    }

    /// Runs `text` in a new tab and waits for the end.
    private func run(
        _ text: String, on connection: SearchConnection, protection: ConnectionProtection? = nil,
        presenter: any WritePrompter = GateTestPrompter(.approve)
    ) async throws -> ElasticsearchQueryTabState {
        let tab = ElasticsearchQueryTabState(title: "test", rawJSON: text)
        let session = GateTestSessions.dataSource(connection, protection: protection, kind: .search)
        try await finish(tab, on: session, presenter: presenter)
        return tab
    }

    @Test func theRowsFillTheGridAndCanBeCopied() async throws {
        let connection = SearchConnection()
        let tab = try await run(read, on: connection)
        #expect(connection.queries == [read])
        #expect(tab.ranESQL)
        #expect(tab.rows.columns.map(\.name) == ["service", "n"])
        #expect(tab.rows.rows == [[.text("api"), .int(2)], [.text("web"), .int(1)]])
        #expect(tab.rows.stats?.notices == [.partial(reason: nil)])
        #expect(tab.failure == nil)
        #expect(!tab.isRunning)
    }

    @Test func nothingIsSentWhileTheSSHConnectionIsDown() async throws {
        let connection = SearchConnection()
        let session = GateTestSessions.dataSource(connection, kind: .search)
        session.live.suspend()
        let rows = try #require(await DataSourceWriteGate.rows(of: read, on: session, presenter: nil))
        let error = await #expect(throws: DriverError.self) { for try await _ in rows {} }
        #expect(error?.localizedDescription == DriverError.notSent(.connectionDown).localizedDescription)
        #expect(connection.queries.isEmpty)
    }

    @Test func theAssistantReadsTheRowsOfTheLastRun() async throws {
        let tab = try await run(read, on: SearchConnection())
        func said(_ access: TabAccess) -> String {
            TabFacts(tab, TabReader(names: ["logs"], language: .script, access: access)).part(limit: 200_000).text
        }
        let kept = said(TabAccess()), all = said(TabAccess(givesRows: true, keepsOwnText: true))
        #expect(kept.contains("written in ES|QL") && kept.contains("Loaded: 2 rows."), "\(kept)")
        #expect(!kept.contains("service") && !kept.contains("api"), "\(kept)")
        #expect(all.contains("Row 1: service = api; n = 2"), "\(all)")
    }

    /// The next search shows its documents, not the rows of the query before.
    @Test func aSearchAfterwardsShowsDocuments() async throws {
        let connection = SearchConnection()
        let tab = try await run(read, on: connection)
        tab.rawJSON = #"{"index": "logs", "query": {"match_all": {}}}"#
        let session = GateTestSessions.dataSource(connection, kind: .search)
        try await finish(tab, on: session, presenter: GateTestPrompter(.approve))
        #expect(!tab.ranESQL)
        #expect(tab.buffer.items.count == 1)
        #expect(connection.queries == [read])
        #expect(connection.searches == 1)
    }

    @Test func aSearchWithAnUnknownPartIsNotSent() {
        let connection = SearchConnection()
        let tab = ElasticsearchQueryTabState(title: "test", rawJSON: #"{"index": "logs", "suggest": {}}"#)
        let session = GateTestSessions.dataSource(connection, kind: .search)
        tab.run(session: session, applyWrites: { _ in DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled) })
        #expect(!tab.isRunning)
        #expect(tab.failure?.message.contains("\"suggest\"") == true)
        #expect(connection.searches == 0)
    }

    @Test func aReadIsNeverAskedAbout() async throws {
        for protection in [
            ConnectionProtection(label: .production), ConnectionProtection(confirmation: .everyWrite),
            ConnectionProtection(isReadOnly: true),
        ] {
            let connection = SearchConnection()
            let prompter = GateTestPrompter(.decline)
            let tab = try await run(read, on: connection, protection: protection, presenter: prompter)
            #expect(tab.rows.state == .complete)
            #expect(prompter.prompts.isEmpty)
        }
    }

    @Test func whatIsNotKnownToReadIsAskedAbout() async throws {
        let production = ConnectionProtection(label: .production)
        let declined = SearchConnection(), no = GateTestPrompter(.decline)
        let refused = try await run(paid, on: declined, protection: production, presenter: no)
        #expect(no.levels == [.confirm(.unrecognizedOnProduction)])
        #expect(declined.queries.isEmpty)
        #expect(refused.rows.state == .cancelled)

        let approved = SearchConnection(), yes = GateTestPrompter(.approve)
        _ = try await run(paid, on: approved, protection: production, presenter: yes)
        #expect(yes.prompts.count == 1)
        #expect(approved.queries == [paid])
    }

    @Test func readOnlyModeRefusesWhatIsNotKnownToRead() async throws {
        let connection = SearchConnection(), prompter = GateTestPrompter(.approve)
        let tab = try await run(paid, on: connection, protection: ConnectionProtection(isReadOnly: true), presenter: prompter)
        #expect(connection.queries.isEmpty)
        #expect(prompter.prompts.isEmpty)
        #expect(tab.rows.state == .cancelled)
    }

    @Test func stopEndsTheQuery() async throws {
        let connection = SearchConnection(holds: true)
        let tab = ElasticsearchQueryTabState(title: "test", rawJSON: read)
        let session = GateTestSessions.dataSource(connection, kind: .search)
        tab.run(session: session, applyWrites: { _ in DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled) })
        try await within {
            while connection.queries.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        tab.cancel()
        try await within {
            while connection.ended == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        try await within { @MainActor in
            while tab.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        #expect(tab.rows.state == .cancelled)
    }

    @Test func aNewTabCanStartWithESQL() {
        let tab = ElasticsearchQueryTabState(title: "test", index: "logs")
        #expect(tab.canStartESQL)
        tab.startESQL()
        #expect(tab.rawJSON == ESQL.query(reading: "logs"))
        #expect(!tab.isDirty)
        #expect(!tab.canStartESQL)

        let edited = ElasticsearchQueryTabState(title: "test", index: "logs")
        edited.rawJSON += " "
        #expect(!edited.canStartESQL)
    }

    @Test func historyOpensESQLAndJSONInAQueryTab() async throws {
        // Another suite registers a driver under the same name. The view
        // model looks it up before it waits for anything.
        DataSourceRegistry.register(SearchDriver.self)
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.connectDataSource(profile: ConnectionProfile(driverID: SearchDriver.id.rawValue, name: "search"))
        defer { vm.disconnect() }
        #expect(vm.dataSourceSession?.kind == .search)

        let search = #"{"index": "logs", "query": {"match_all": {}}}"#
        for text in [read, search] {
            vm.openQueryFromHistory(text)
            guard case .elasticsearchQuery(let tab)? = vm.activeTab else {
                Issue.record("no query tab for \(text)")
                continue
            }
            #expect(tab.rawJSON == text)
            #expect(tab.title == "logs")
        }
    }

    /// The assistant and MCP clients run the JSON scripts only.
    @Test func theAssistantDoesNotRunESQL() {
        #expect(throws: (any Error).self) { try AIDataSourceStatement.resolve(read, kind: .search) }
        #expect(throws: (any Error).self) { try AIDataSourceStatement.resolve(paid, kind: .search) }
    }

    @Test func theAssistantGetsTheAggregations() {
        var summary = AIDataSourceStatement.ReadSummary(of: .esSearch(index: "logs", query: .null, from: 0, size: 2))
        summary.add(.items([.object([("id", .int(-1))]), .object([("_id", .string("b"))])]))
        summary.add(.complete(DataSourceStats(itemsReturned: 2, duration: .zero, aggregations: #"{"n":{"value":1}}"#)))
        let told = summary.payload
        #expect(told["result_count"] as? Int == 2)
        #expect(told["aggregations"] as? String == #"{"n":{"value":1}}"#)
        #expect(told["note"] == nil && told["more_available"] == nil)
        // Only a point has ids that are not what they look like.
        #expect((told["sample"] as? [[String: String]])?.first?["document"]?.contains("-1") == true)
    }

    @Test func eachNoticeHasAText() {
        let notices: [ResultNotice] = [
            .partial(reason: nil), .partial(reason: "no copy of the shard"), .limitOfServer(1_000), .maximumOfServer(10_000),
            .unreadable(columns: ["a", "b"]), .warning("as it is"),
        ]
        let texts = notices.map(\.text)
        #expect(Set(texts).count == notices.count)
        #expect(texts[1].contains("no copy of the shard"))
        #expect(texts[4].contains("a, b"))
        #expect(texts[5] == "as it is")
    }
}
