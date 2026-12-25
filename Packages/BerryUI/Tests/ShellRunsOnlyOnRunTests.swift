import AppKit
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryStore
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Counts what reaches it.
private actor CountingConnection: DataSourceConnection {
    struct NoIntrospector: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    nonisolated let id = UUID()
    private(set) var writes = 0
    private let lock = NSLock()
    nonisolated(unsafe) private var queryCount = 0
    nonisolated var queries: Int { lock.withLock { queryCount } }

    func listCollections() async throws -> [CollectionRef] { [] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        lock.withLock { queryCount += 1 }
        return AsyncThrowingStream { continuation in
            continuation.yield(.items([.object([("a", .int(1))])]))
            continuation.yield(.complete(DataSourceStats(itemsReturned: 1, duration: .zero)))
            continuation.finish()
        }
    }
    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        writes += 1
        return DataSourceWriteResult(affectedCount: 1)
    }
    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { NoIntrospector() }
    func ping() async -> Bool { true }
    func close() async {}
}

private struct CountingDriver: DataSourceDriver {
    static let id: DriverID = .mongodb
    static let displayName = "Counting"
    static let kind: DataSourceKind = .document
    static let capabilities = DataSourceCapabilities(write: true)
    init() {}
    func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection { CountingConnection() }
}

/// A script is sent when the user runs it, never because its tab is shown.
@MainActor
@Suite("Shells run only on Run", .serialized)
struct ShellRunsOnlyOnRunTests {
    @MainActor
    @Observable
    final class Shown {
        var tab: AnyView?
    }

    private struct Pane: View {
        let shown: Shown
        var body: some View {
            if let tab = shown.tab { tab } else { Text(verbatim: "") }
        }
    }

    /// Shows `tab` in a window off screen, hides it and shows it again.
    private func showTwice(_ tab: some View) async throws {
        let shown = Shown()
        let root = NSHostingView(rootView: Pane(shown: shown))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = root
        func hasEditor(_ view: NSView) -> Bool { view is NSScrollView || view.subviews.contains(where: hasEditor) }
        for isShown in [true, false, true] {
            shown.tab = isShown ? AnyView(tab) : nil
            for _ in 0..<3_000 where hasEditor(root) != isShown {
                root.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try #require(hasEditor(root) == isShown)
            // A run that showing the tab set off would come right after it.
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private let storePath = NSTemporaryDirectory() + "berry-shell-run-\(UUID().uuidString).sqlite"

    private func connected() async throws -> (WorkspaceViewModel, CountingConnection) {
        let vm = try WorkspaceViewModel(storePath: storePath)
        // Other suites register a driver under this name as well. The view
        // model looks it up before it waits for anything.
        DataSourceRegistry.register(CountingDriver.self)
        await vm.connectDataSource(profile: ConnectionProfile(driverID: CountingDriver.id.rawValue, name: "shop"))
        return (vm, try #require(vm.dataSourceSession?.connection as? CountingConnection))
    }

    enum Origin: CaseIterable { case typed, savedQuery, artifact, historyOrAssistant }

    @Test(arguments: Origin.allCases)
    func anInsertThatWasNeverRunIsNotSent(origin: Origin) async throws {
        let script = "db.users.insertOne({ a: 1 });"
        let (vm, connection) = try await connected()
        switch origin {
        case .typed:
            vm.newMongoShellTab()
        case .savedQuery:
            vm.openSavedQuery(SavedQuery(profileID: nil, name: "Add", sql: script))
        case .artifact:
            let store = try BerryStore(path: storePath)
            let artifact = Artifact(profileID: UUID(), kind: .mongoShell, title: "Add")
            try store.saveArtifact(artifact)
            try store.appendArtifactVersion(artifactID: artifact.id, payload: script)
            vm.openArtifact(artifact)
        case .historyOrAssistant:
            vm.newMongoShellTab(text: script)
        }
        guard case .mongoShell(let state)? = vm.activeTab else {
            Issue.record("no shell tab was opened")
            return
        }
        state.text = script
        let tab = MongoShellTabView(
            state: state, session: vm.dataSourceSession, isProduction: false, collections: [],
            onApplyWrites: { await vm.applyDataSourceWrites($0) }
        )
        try await showTwice(tab)
        #expect(await connection.writes == 0)
        #expect(state.results.isEmpty)

        state.run(session: try #require(vm.dataSourceSession), applyWrites: { await vm.applyDataSourceWrites($0) })
        for _ in 0..<3_000 where state.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(await connection.writes == 1)
    }

    /// The double-click opens the collection, not a script.
    @Test func aCollectionShowsItsDocumentsOnce() async throws {
        let (vm, connection) = try await connected()
        vm.openCollection(CollectionRef(name: "users"))
        guard case .collection(let state)? = vm.activeTab else {
            Issue.record("no collection tab was opened")
            return
        }
        try await showTwice(CollectionTabView(
            state: state, session: vm.dataSourceSession, isProduction: false,
            onWrite: { await vm.applyDataSourceWrites($0) }
        ))
        #expect(state.buffer.itemCount == 1)
        #expect(connection.queries == 1)
    }

    @Test func theOtherEditorsSendNothingWhenShown() async throws {
        let (vm, connection) = try await connected()
        let qdrant = QdrantQueryTabState(title: "Q", rawJSON: #"{ "op": "delete", "collection": "docs", "ids": [1] }"#)
        qdrant.mode = .json
        try await showTwice(QdrantQueryTabView(
            state: qdrant, session: vm.dataSourceSession, isProduction: false, collections: [],
            onApplyWrites: { await vm.applyDataSourceWrites($0) }
        ))
        try await showTwice(ElasticsearchQueryTabView(
            state: ElasticsearchQueryTabState(title: "E", rawJSON: #"{ "op": "delete", "index": "logs", "id": "abc" }"#),
            session: vm.dataSourceSession, isProduction: false, collections: [],
            onApplyWrites: { await vm.applyDataSourceWrites($0) }
        ))
        #expect(await connection.writes == 0)
        #expect(connection.queries == 0)

        let sql = RecordedConnection(matching: .contains)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "shop"),
            connection: sql, capabilities: Capabilities(), dialect: SQLiteDialect(),
            driverDisplayName: "SQLite", tunnel: nil, recordHistory: false
        )
        let document = EditorDocument(title: "SQL", text: "INSERT INTO t VALUES (1)")
        try await showTwice(EditorTabView(
            document: document, session: session, isProduction: false, confirmReread: { $0() }
        ))
        #expect(!sql.statements.contains { $0.contains("INSERT") })
        #expect(document.results.isEmpty)
    }
}
