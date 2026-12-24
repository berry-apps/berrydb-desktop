import AppKit
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// What a grid draws is what its buffer holds, also when a result with the
/// same columns and as many rows takes its place, as in a shell: SwiftUI then
/// hands the new buffer to the table view of the old one.
@MainActor
@Suite("Values a grid shows", .serialized)
struct GridShownValuesTests {
    private static func views<Found: NSView>(_ type: Found.Type, in view: NSView) -> [Found] {
        [view as? Found].compactMap { $0 } + view.subviews.flatMap { views(type, in: $0) }
    }

    private func window(_ host: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 240), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    private func settle(_ host: NSView) async throws {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
    }

    private func drawn(_ table: NSTableView, row: Int) -> String? {
        (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTextField)?.stringValue
    }

    private func documents(_ name: String, count: Int) async -> DataSourceResultBuffer {
        let buffer = DataSourceResultBuffer()
        buffer.consume(stream(name, count: count))
        await buffer.waitUntilFinished()
        return buffer
    }

    private func stream(_ name: String, count: Int) -> AsyncThrowingStream<DataSourceEvent, Error> {
        AsyncThrowingStream {
            $0.yield(.items((0..<count).map { .object([("name", .string("\(name) \($0)"))]) }))
            $0.finish()
        }
    }

    @Test func anotherResultShowsItsOwnDocuments() async throws {
        let first = await documents("first", count: 3), second = await documents("second", count: 3)
        let host = NSHostingView(rootView: DocumentGridView(buffer: first))
        let window = self.window(host)
        defer { window.contentView = nil }
        try await settle(host)
        let table = try #require(Self.views(NSTableView.self, in: host).first)
        #expect(drawn(table, row: 1) == "first 1")

        host.rootView = DocumentGridView(buffer: second)
        try await settle(host)
        #expect(Self.views(NSTableView.self, in: host).first === table)
        #expect(drawn(table, row: 1) == "second 1")
    }

    @Test func documentsReadAgainReplaceThoseShown() async throws {
        let buffer = await documents("before", count: 3)
        let host = NSHostingView(rootView: DocumentGridView(buffer: buffer))
        let window = self.window(host)
        defer { window.contentView = nil }
        try await settle(host)
        let table = try #require(Self.views(NSTableView.self, in: host).first)

        buffer.consume(stream("after", count: 3))
        await buffer.waitUntilFinished()
        try await settle(host)
        #expect(drawn(table, row: 1) == "after 1")
    }

    /// View and Delete act on what the menu was opened on, whatever is read
    /// before an item is chosen, and Delete counts what it deletes.
    @Test func theMenuKeepsTheDocumentsItWasOpenedOn() async throws {
        let buffer = await documents("before", count: 4)
        var viewed: [BerryDocument] = [], deleted: [[BerryDocument]] = []
        let host = NSHostingView(rootView: DocumentGridView(
            buffer: buffer, onViewDocument: { viewed.append($0) }, onDelete: { deleted.append($0) }
        ))
        let window = self.window(host)
        defer { window.contentView = nil }
        try await settle(host)
        let table = try #require(Self.views(NSTableView.self, in: host).first)
        table.selectRowIndexes([0, 1], byExtendingSelection: false)

        #expect(try table.menu(rightClicking: 3).items.last?.title.contains("1") == true)
        let menu = try table.menu(rightClicking: 1)
        #expect(menu.items.last?.title.contains("2") == true)

        buffer.consume(stream("after", count: 4))
        await buffer.waitUntilFinished()
        try await settle(host)
        #expect(drawn(table, row: 1) == "after 1")
        menu.performActionForItem(at: 0)
        menu.performActionForItem(at: menu.numberOfItems - 1)
        #expect(viewed.map { $0["name"] } == [.string("before 1")])
        #expect(deleted.map { $0.map { $0["name"] } } == [[.string("before 0"), .string("before 1")]])

        let one = try table.menu(rightClicking: 3)
        one.performActionForItem(at: one.numberOfItems - 1)
        #expect(deleted.last?.map { $0["name"] } == [.string("after 3")])
    }

    /// Between a new read and the next drawing the rows on screen are not
    /// those of the buffer.
    @Test func theMenuIsEmptyUntilTheDocumentsReadAgainAreDrawn() async throws {
        final class ClickedTable: NSTableView {
            override var clickedRow: Int { 1 }
        }
        let buffer = await documents("before", count: 3)
        let coordinator = DocumentGridView.Coordinator(), table = ClickedTable(), menu = NSMenu()
        coordinator.tableView = table
        coordinator.parent = DocumentGridView(buffer: buffer, onViewDocument: { _ in })
        coordinator.sync(buffer: buffer)
        coordinator.menuNeedsUpdate(menu)
        #expect(menu.numberOfItems == 1)

        buffer.consume(stream("after", count: 3))
        await buffer.waitUntilFinished()
        coordinator.menuNeedsUpdate(menu)
        #expect(menu.numberOfItems == 0)
        coordinator.sync(buffer: buffer)
        coordinator.menuNeedsUpdate(menu)
        #expect(menu.numberOfItems == 1)
    }

    /// The array grows in place: a grid that kept a copy of it would make the
    /// buffer copy every earlier document for each batch.
    @Test func aBatchDoesNotCopyTheDocumentsBeforeIt() async throws {
        let (stream, batches) = AsyncThrowingStream<DataSourceEvent, Error>.makeStream()
        let buffer = DataSourceResultBuffer()
        buffer.consume(stream)
        let host = NSHostingView(rootView: DocumentGridView(buffer: buffer))
        let window = self.window(host)
        defer { window.contentView = nil }
        func add(_ count: Int) async throws {
            let expected = buffer.itemCount + count
            batches.yield(.items(Array(repeating: .object([("name", .string("x"))]), count: count)))
            try await until { await buffer.itemCount == expected }
            try await settle(host)
        }
        func storage() -> UnsafePointer<BerryDocument>? { buffer.items.withUnsafeBufferPointer { $0.baseAddress } }
        // The second batch leaves room for the third.
        try await add(1_000)
        try await add(1)
        let before = storage()
        try await add(1)
        #expect(storage() == before)
        batches.finish()
    }

    /// The viewer opens on the value the cell shows, also when it is staged.
    @Test func theCellViewerOfAResultShowsAStagedValue() async throws {
        try await SQLiteGridFixture.with([
            "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", "INSERT INTO t VALUES (1, 'stored')",
        ]) { fixture in
            let document = EditorDocument(title: "Viewer", text: "SELECT * FROM t")
            let deadline = ContinuousClock.now + hangLimit
            document.run(.all, on: fixture.session)
            while document.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            let host = NSHostingView(rootView: EditorTabView(
                document: document, session: fixture.session, isProduction: false,
                objects: [SchemaObject(kind: .table, name: "t")], catalog: SchemaCatalog(session: fixture.session),
                confirmReread: { $0() }
            ))
            let window = self.window(host)
            defer { window.contentView = nil }
            let result = try #require(document.results.first)
            while !result.editing.canEdit, ContinuousClock.now < deadline { try await settle(host) }
            result.editing.stageEdit(row: 0, column: 1, text: "staged")
            try await settle(host)
            let table = try #require(Self.views(NSTableView.self, in: host).first)
            let coordinator = try #require(table.delegate as? DataGridView.Coordinator)
            #expect(coordinator.parent?.cellTarget(row: 0, column: 1)?.value == .text("staged"))
            #expect(coordinator.parent?.cellTarget(row: 0, column: 0)?.value == .int(1))
        }
    }
}
