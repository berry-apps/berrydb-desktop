import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

/// Where a statement of the assistant goes: a text the user typed is never
/// replaced by it, and one that arrives in parts does not fill the window with
/// tabs.
@MainActor
@Suite("Statements the assistant puts into tabs", .serialized)
struct ProposalTabTests {
    private actor QuietStore: DataSourceConnection {
        struct NoCollections: DataSourceIntrospector {
            func collections() async throws -> [CollectionRef] { [] }
            func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
        }

        nonisolated let id = UUID()
        func listCollections() async throws -> [CollectionRef] { [] }
        func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
        nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
            AsyncThrowingStream { $0.finish() }
        }
        func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult { DataSourceWriteResult(affectedCount: 0) }
        nonisolated func cancelCurrentQuery() {}
        nonisolated var introspector: any DataSourceIntrospector { NoCollections() }
        func ping() async -> Bool { true }
        func close() async {}
    }

    private struct DocumentDriver: DataSourceDriver {
        static let id: DriverID = .mongodb
        static let displayName = "Documents"
        static let kind: DataSourceKind = .document
        static let capabilities = DataSourceCapabilities(write: true)
        func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection { QuietStore() }
    }

    private struct VectorDriver: DataSourceDriver {
        static let id: DriverID = .qdrant
        static let displayName = "Vectors"
        static let kind: DataSourceKind = .vector
        static let capabilities = DataSourceCapabilities(write: true)
        func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection { QuietStore() }
    }

    private struct SearchDriver: DataSourceDriver {
        static let id: DriverID = .elasticsearch
        static let displayName = "Search"
        static let kind: DataSourceKind = .search
        static let capabilities = DataSourceCapabilities(write: true)
        func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection { QuietStore() }
    }

    enum Store: CaseIterable {
        case sql, document, vector, search

        var statements: (first: String, second: String) {
            switch self {
            case .sql: ("SELECT 1", "SELECT 2 FROM orders")
            case .document: ("db.users.find({})", "db.users.find({ a: 1 })")
            case .vector: (#"{ "collection": "points" }"#, #"{ "collection": "points", "delete": [1] }"#)
            case .search: (#"{ "index": "logs" }"#, #"{ "index": "logs", "size": 5 }"#)
            }
        }
    }

    private func makeWorkspace(_ store: Store, _ file: TemporaryStoreFile) async throws -> WorkspaceViewModel {
        let workspace = try WorkspaceViewModel(storePath: file.path)
        let driver: any DataSourceDriver.Type
        switch store {
        case .sql: return workspace
        case .document: driver = DocumentDriver.self
        case .vector: driver = VectorDriver.self
        case .search: driver = SearchDriver.self
        }
        workspace.secretReader = { _, _ in nil }
        workspace.dataSourceDriver = { _ in driver }
        await workspace.connectDataSource(profile: ConnectionProfile(driverID: driver.id.rawValue, name: "shop"))
        try #require(workspace.dataSourceSession != nil)
        return workspace
    }

    private func openBlankTab(in workspace: WorkspaceViewModel) {
        if workspace.dataSourceSession == nil { workspace.newEditorTab() } else { workspace.newQueryTab() }
    }

    private func texts(of workspace: WorkspaceViewModel) -> [String?] { workspace.tabs.map { $0.proposalTab?.proposalText } }

    @Test(arguments: Store.allCases)
    func aBlankTabTakesTheStatementAndTheNextOneReplacesIt(store: Store) async throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try await makeWorkspace(store, file), (first, second) = store.statements
        openBlankTab(in: workspace)

        workspace.showProposal(first, title: nil)
        #expect(texts(of: workspace) == [first])
        workspace.showProposal(second, title: "orders")
        #expect(texts(of: workspace) == [second])
    }

    @Test(arguments: Store.allCases)
    func aTypedTextStaysAndTheStatementGetsATab(store: Store) async throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try await makeWorkspace(store, file), (first, second) = store.statements
        openBlankTab(in: workspace)
        let mine = try #require(workspace.activeTab?.proposalTab), typed = first + " "
        mine.show(proposal: typed)

        workspace.showProposal(second, title: "orders")
        #expect(texts(of: workspace) == [typed, second])
        #expect(workspace.activeTab?.proposalTab?.title == "orders")

        // The same once the user changed what the assistant wrote.
        let changed = second + " "
        workspace.activeTab?.proposalTab?.show(proposal: changed)
        workspace.showProposal(first, title: nil)
        #expect(texts(of: workspace) == [typed, changed, first])
    }

    @Test(arguments: Store.allCases)
    func theFormOrTextOfATabBehindIsNotTouched(store: Store) async throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try await makeWorkspace(store, file), (first, second) = store.statements
        workspace.showProposal(first, title: nil)
        // Something else is in front.
        workspace.openMermaidDiagram(source: "flowchart\nA --> B")
        workspace.showProposal(second, title: nil)
        #expect(texts(of: workspace) == [first, nil, second])
    }

    @Test(arguments: Store.allCases)
    func theProposalsArriveInOneTab(store: Store) async throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try await makeWorkspace(store, file), (_, whole) = store.statements
        openBlankTab(in: workspace)
        workspace.activeTab?.proposalTab?.show(proposal: "mine")
        for length in [4, 9, 14] { workspace.showPart(ofProposal: String(whole.prefix(length))) }
        #expect(texts(of: workspace) == ["mine", String(whole.prefix(14))])
        workspace.showProposal(whole, title: "orders")
        #expect(texts(of: workspace) == ["mine", whole])
        #expect(workspace.activeTab?.proposalTab?.title == "orders")
        #expect(workspace.activeTab?.proposalTab?.pendingFocus == false)
    }

    /// The parts stop where the user typed, and only the whole statement opens
    /// a tab.
    @Test func typingIntoAnArrivingStatementKeepsWhatWasTyped() throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try WorkspaceViewModel(storePath: file.path)
        workspace.showPart(ofProposal: "SELECT")
        workspace.activeTab?.proposalTab?.show(proposal: "SELECT now()")
        workspace.showPart(ofProposal: "SELECT * FR")
        workspace.showPart(ofProposal: "SELECT * FROM a")
        #expect(texts(of: workspace) == ["SELECT now()"])
        workspace.showProposal("SELECT * FROM a", title: "a")
        #expect(texts(of: workspace) == ["SELECT now()", "SELECT * FROM a"])
    }

    /// Nothing tells from the first parts that a statement is to have a tab
    /// of its own.
    @Test func aStatementForItsOwnTabGivesTheEarlierOneBack() throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try WorkspaceViewModel(storePath: file.path)
        workspace.showProposal("SELECT 1", title: nil)
        workspace.showPart(ofProposal: "SELECT 2")
        workspace.showProposal("SELECT 2 + 2", title: "debug", inNewTab: true)
        #expect(texts(of: workspace) == ["SELECT 1", "SELECT 2 + 2"])

        workspace.showProposal("SELECT 3", title: nil, inNewTab: true)
        #expect(texts(of: workspace) == ["SELECT 1", "SELECT 2 + 2", "SELECT 3"])
    }

    /// Saving changes no text, but from then on Save writes the text there.
    @Test(arguments: Store.allCases)
    func aProposalThatWasSavedStays(store: Store) async throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try await makeWorkspace(store, file), (first, second) = store.statements
        workspace.showProposal(first, title: nil)
        switch try #require(workspace.activeTab) {
        case .editor(let document): document.savedQueryID = UUID()
        case .mongoShell(let state): state.savedQueryID = UUID()
        case .qdrantQuery(let state): state.savedQueryID = UUID()
        case .elasticsearchQuery(let state): state.savedQueryID = UUID()
        default: Issue.record("no tab for a query")
        }
        workspace.showPart(ofProposal: String(second.prefix(6)))
        #expect(texts(of: workspace) == [first, String(second.prefix(6))])
        workspace.showProposal(second, title: nil)
        #expect(texts(of: workspace) == [first, second])
    }

    @Test func aProposalThatWasSavedToAFileStays() throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try WorkspaceViewModel(storePath: file.path)
        workspace.showProposal("SELECT 1", title: nil)
        guard case .editor(let document)? = workspace.activeTab else {
            Issue.record("no editor was opened")
            return
        }
        document.fileURL = URL(fileURLWithPath: file.path).appendingPathExtension("sql")
        workspace.showProposal("SELECT 2", title: nil)
        #expect(texts(of: workspace) == ["SELECT 1", "SELECT 2"])
    }

    /// A tab of a file or a saved query is the user's also while it is empty:
    /// Save would write the statement there.
    @Test func anEmptyTabOfAFileOrASavedQueryIsNotTaken() throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try WorkspaceViewModel(storePath: file.path)
        workspace.newEditorTab()
        guard case .editor(let document)? = workspace.activeTab else {
            Issue.record("no editor was opened")
            return
        }
        document.savedQueryID = UUID()
        workspace.showProposal("SELECT 1", title: nil)
        #expect(texts(of: workspace) == ["", "SELECT 1"])
    }

    /// A new tab has nothing to undo; one that was typed in does, also when
    /// its text is gone.
    @Test(arguments: Store.allCases)
    func aTabThatWasTypedInAndEmptiedIsNotTaken(store: Store) async throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try await makeWorkspace(store, file), (first, _) = store.statements
        openBlankTab(in: workspace)
        #expect(workspace.activeTab?.proposalTab?.proposalPlace.wasEdited == false)
        let tab = try #require(workspace.activeTab)
        for text in ["typed", store == .vector ? QdrantQueryTabState.blankText : ""] {
            switch tab {
            case .editor(let document): document.text = text
            case .mongoShell(let state): state.text = text
            case .qdrantQuery(let state): state.rawJSON = text
            case .elasticsearchQuery(let state): state.rawJSON = text
            default: Issue.record("no tab for a query")
            }
        }
        let mine = try #require(workspace.activeTab?.proposalTab)
        #expect(mine.isBlank)

        workspace.showProposal(first, title: nil)
        #expect(workspace.tabs.count == 2)
        #expect(workspace.activeTab?.proposalTab !== mine)
        #expect(workspace.activeTab?.proposalTab?.proposalText == first)
    }

    private struct EditorHost: View {
        @Bindable var document: EditorDocument
        var body: some View {
            SQLEditorTextView(
                text: $document.text, documentID: document.id, onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {},
                pendingEdit: $document.pendingEdit, textBefore: document.proposalPlace.textBefore
            )
        }
    }

    private func editor(in view: NSView) -> RunnableTextView? {
        if let found = view as? RunnableTextView { return found }
        return view.subviews.lazy.compactMap { self.editor(in: $0) }.first
    }

    private func wait(for text: String, in view: RunnableTextView) async throws {
        for _ in 0..<7_500 where view.string != text { try await Task.sleep(for: .milliseconds(20)) }
        try #require(view.string == text)
    }

    /// The parts of a proposal are one step together.
    @Test func undoBringsBackWhatAProposalTookThePlaceOf() async throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try WorkspaceViewModel(storePath: file.path)
        workspace.newEditorTab()
        guard case .editor(let document)? = workspace.activeTab else {
            Issue.record("no editor was opened")
            return
        }
        let frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: EditorHost(document: document))
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let view = try #require(editor(in: host))

        workspace.showProposal("SELECT 1", title: nil)
        try await wait(for: "SELECT 1", in: view)
        for part in ["SELECT", "SELECT 2 FR"] {
            workspace.showPart(ofProposal: part)
            try await wait(for: part, in: view)
        }
        workspace.showProposal("SELECT 2 FROM a", title: nil)
        try await wait(for: "SELECT 2 FROM a", in: view)

        view.undoManager?.undo()
        #expect(document.text == "SELECT 1")
        #expect(view.undoManager?.canUndo == false)
        view.undoManager?.redo()
        #expect(document.text == "SELECT 2 FROM a")

        // It has steps now, so the next one leaves it alone.
        workspace.showProposal("SELECT 3", title: nil)
        #expect(texts(of: workspace) == ["SELECT 2 FROM a", "SELECT 3"])
    }

    /// What the form has is taken over by the user's switch alone, so a
    /// statement the form cannot show stays as it was written.
    @Test func theFormOfAVectorStoreDoesNotRewriteAStatement() {
        let state = QdrantQueryTabState(title: "points")
        #expect(state.isBlank)
        state.collection = "typed in the form"
        #expect(!state.isBlank)

        state.show(proposal: #"{ "collection": "points", "delete": [1] }"#)
        #expect(state.mode == .json)
        #expect(state.rawJSON == #"{ "collection": "points", "delete": [1] }"#)
        state.switchMode(to: .form)
        #expect(state.proposalText == nil)
        state.switchMode(to: .json)
        #expect(state.rawJSON == state.formJSON)
    }
}
