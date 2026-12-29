import AppKit
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import BerryStore
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Three documents in each collection, with the same fields.
private actor ShelfConnection: DataSourceConnection {
    private struct Introspector: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    nonisolated let id = UUID()
    struct Refused: LocalizedError {
        var errorDescription: String? { "refused by the server" }
    }

    /// The ids of the documents that were deleted.
    private(set) var deleted: [String] = []
    private(set) var isWriting = false
    private var refusal: CheckedContinuation<Void, Never>?
    private var refusesWrites = false

    /// Lets the next write wait until `refuse()`.
    func holdWrites() { refusesWrites = true }

    func refuse() {
        refusal?.resume()
        refusal = nil
    }

    func listCollections() async throws -> [CollectionRef] { [] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}

    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        AsyncThrowingStream {
            if case .mongoFind(let collection, _, _, _) = request {
                $0.yield(.items((0..<3).map { .object([("_id", .string("\(collection) \($0)"))]) }))
            }
            $0.finish()
        }
    }

    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        if refusesWrites {
            await withCheckedContinuation {
                refusal = $0
                isWriting = true
            }
            throw Refused()
        }
        switch change {
        case .delete(_, .string(let id)): deleted.append(id)
        // Of a store of documents whose collation is not known.
        case .deleteByFilter(_, let filter, _):
            if case .string(let id)? = filter["_id"]?["$eq"] { deleted.append(id) }
        default: break
        }
        return DataSourceWriteResult(affectedCount: 1)
    }

    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { Introspector() }
    func ping() async -> Bool { true }
    func close() async {}
}

/// No other test registers a driver under this id.
private struct ShelfDriver: DataSourceDriver {
    static let id = DriverID.elasticsearch
    static let displayName = "Shelf"
    static let kind = DataSourceKind.document
    static let capabilities = DataSourceCapabilities(write: true)
    func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection { ShelfConnection() }
}

/// Tabs of one pane, shown one after the other, whose tables and collections
/// have the same columns and as many rows. That is the ordinary case for
/// collections: each tab reads the first 50 documents.
@MainActor
@Suite("Switching between table and collection tabs", .serialized, .oneKeyboard)
struct TabSwitchTests {
    @MainActor
    private struct Pane {
        let vm: WorkspaceViewModel
        let window: NSWindow

        /// The table view of the tab in front.
        func grid() throws -> NSTableView { try #require(window.contentView?.table) }

        /// Waits until the tab in front has `text` in its second row.
        func waitFor(_ text: String, column: Int = 0) async throws {
            try await window.contentView?.waitForCell(text, row: 1, column: column)
        }

        /// Chooses Delete in the menu of a row.
        func delete(row: Int) throws {
            let menu = try grid().menu(rightClicking: row)
            menu.performActionForItem(at: menu.numberOfItems - 1)
        }

        /// Types into a cell and leaves it in editing, as a click on another
        /// tab does.
        func type(_ text: String, row: Int, column: Int) throws {
            let cell = try #require(try grid().view(atColumn: column, row: row, makeIfNecessary: true) as? EditableCellField)
            #expect(window.makeFirstResponder(cell))
            let editor = try #require(cell.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
    }

    private func withPane(_ vm: WorkspaceViewModel, _ body: (Pane) async throws -> Void) async throws {
        let (_, window) = try WorkspacePanes.open(vm)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        try await body(Pane(vm: vm, window: window))
    }

    private func withCollections(_ body: (Pane, ShelfConnection, [WorkspaceTab]) async throws -> Void) async throws {
        DataSourceRegistry.register(ShelfDriver.self)
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.connectDataSource(profile: ConnectionProfile(driverID: ShelfDriver.id.rawValue, name: "shelf"))
        defer { vm.disconnect() }
        let connection = try #require(vm.dataSourceSession?.connection as? ShelfConnection)
        for name in ["books", "films"] { vm.openCollection(CollectionRef(name: name)) }
        for case .collection(let state) in vm.tabs { await state.buffer.waitUntilFinished() }
        try await withPane(vm) { pane in
            try await pane.waitFor("films 1")
            try await body(pane, connection, vm.tabs)
        }
    }

    @Test func aCollectionShowsItsOwnDocumentsAndDeletesTheOneShown() async throws {
        try await withCollections { pane, connection, tabs in
            try pane.grid().selectRowIndexes([1], byExtendingSelection: false)

            pane.vm.activeTabID = tabs[0].id
            try await pane.waitFor("books 1")
            #expect(try pane.grid().selectedRowIndexes.isEmpty)

            let shown = try #require(try pane.grid().text(row: 2))
            try pane.delete(row: 2)
            try await until { await !connection.deleted.isEmpty }
            #expect(await connection.deleted == [shown])
        }
    }

    @Test func aDeleteThatFailsAfterASwitchStillSaysSo() async throws {
        try await withCollections { pane, connection, tabs in
            guard case .collection(let films) = tabs[1] else {
                Issue.record("expected a collection tab")
                return
            }
            await connection.holdWrites()
            try pane.delete(row: 1)
            try await until { await connection.isWriting }
            pane.vm.activeTabID = tabs[0].id
            try await pane.waitFor("books 1")
            await connection.refuse()
            try await until { await films.writeError != nil }
            #expect(films.writeError == "refused by the server")

            films.run()
            #expect(films.writeError == nil)
        }
    }

    private static let tables = ["t", "u"].flatMap {
        ["CREATE TABLE \($0) (id INTEGER PRIMARY KEY, name TEXT)", "INSERT INTO \($0) VALUES (1, '\($0) one'), (2, '\($0) two')"]
    }

    @Test func aTableShowsItsOwnRowsAndKeepsWhatIsTypedInIt() async throws {
        try await SQLiteGridFixture.with(Self.tables) { fixture in
            let first = try await fixture.openTable("t"), second = try await fixture.openTable("u")
            let vm = try WorkspaceViewModel(storePath: ":memory:")
            vm.openTab(.table(second))
            vm.openTab(.table(first))
            try await withPane(vm) { pane in
                try await pane.waitFor("t two", column: 1)
                try pane.grid().selectRowIndexes([0], byExtendingSelection: false)
                try pane.type("typed", row: 1, column: 1)

                vm.activeTabID = WorkspaceTab.table(second).id
                try await pane.waitFor("u two", column: 1)
                pane.window.makeFirstResponder(nil)
                try await until { @MainActor in !first.pendingDisplay.isEmpty || !second.pendingDisplay.isEmpty }
                #expect(second.pendingDisplay.isEmpty)
                #expect(first.pendingDisplay == [1: [1: .text("typed")]])
                #expect(try pane.grid().selectedRowIndexes.isEmpty)
                #expect(try pane.grid().text(row: 1, column: 1) == "u two")

                vm.activeTabID = WorkspaceTab.table(first).id
                try await pane.waitFor("typed", column: 1)
            }
        }
    }

    @Test func aResultKeepsWhatIsTypedInItWhenAnotherEditorIsShown() async throws {
        try await SQLiteGridFixture.with(Self.tables) { fixture in
            let vm = try WorkspaceViewModel(storePath: ":memory:")
            var documents: [EditorDocument] = []
            for name in ["u", "t"] {
                let document = EditorDocument(title: name, text: "SELECT * FROM \(name)")
                document.run(.all, on: fixture.session)
                try await until { await !document.isRunning }
                await document.results.first?.resolveEditing(
                    objects: [SchemaObject(kind: .table, name: name)], catalog: SchemaCatalog(session: fixture.session)
                )
                vm.openTab(.editor(document))
                documents.append(document)
            }
            let second = try #require(documents[0].results.first?.editing), first = try #require(documents[1].results.first?.editing)
            try await withPane(vm) { pane in
                try await pane.waitFor("t two", column: 1)
                try pane.type("typed", row: 1, column: 1)
                vm.activeTabID = WorkspaceTab.editor(documents[0]).id
                try await pane.waitFor("u two", column: 1)
                pane.window.makeFirstResponder(nil)
                try await until { @MainActor in !first.pendingDisplay.isEmpty || !second.pendingDisplay.isEmpty }
                #expect(second.pendingDisplay.isEmpty)
                #expect(first.pendingDisplay == [1: [1: .text("typed")]])
                #expect(try pane.grid().text(row: 1, column: 1) == "u two")
            }
        }
    }
}
