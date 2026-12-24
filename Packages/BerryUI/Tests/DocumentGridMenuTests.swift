import AppKit
import BerryDataSourceKit
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Context menu of the document grid", .serialized)
struct DocumentGridMenuTests {
    private func read(_ name: String, into buffer: DataSourceResultBuffer) async {
        buffer.consume(AsyncThrowingStream {
            $0.yield(.items((0..<4).map { .object([("name", .string("\(name) \($0)"))]) }))
            $0.finish()
        })
        await buffer.waitUntilFinished()
    }

    private func settle(_ host: NSView) async throws {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
    }

    private func table(in view: NSView) -> NSTableView? {
        (view as? NSTableView) ?? view.subviews.lazy.compactMap { self.table(in: $0) }.first
    }

    /// The menu that a right click on `row` opens.
    private func menu(_ table: NSTableView, row: Int) throws -> NSMenu {
        let place = table.convert(NSPoint(x: 5, y: table.rect(ofRow: row).midY), to: nil)
        let click = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: place, modifierFlags: [], timestamp: 0,
            windowNumber: table.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        let menu = try #require(table.menu(for: click))
        menu.delegate?.menuNeedsUpdate?(menu)
        return menu
    }

    /// View and Delete act on what the menu was opened on, whatever is read
    /// before an item is chosen, and Delete counts what it deletes.
    @Test func theMenuKeepsTheDocumentsItWasOpenedOn() async throws {
        let buffer = DataSourceResultBuffer()
        await read("before", into: buffer)
        var viewed: [BerryDocument] = [], deleted: [[BerryDocument]] = []
        let host = NSHostingView(rootView: DocumentGridView(
            buffer: buffer, onViewDocument: { viewed.append($0) }, onDelete: { deleted.append($0) }
        ))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 240), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        try await settle(host)
        let table = try #require(self.table(in: host))
        table.selectRowIndexes([0, 1], byExtendingSelection: false)

        #expect(try self.menu(table, row: 3).items.last?.title.contains("1") == true)
        let menu = try self.menu(table, row: 1)
        #expect(menu.items.last?.title.contains("2") == true)

        await read("after", into: buffer)
        menu.performActionForItem(at: 0)
        menu.performActionForItem(at: menu.numberOfItems - 1)
        #expect(viewed.map { $0["name"] } == [.string("before 1")])
        #expect(deleted.map { $0.map { $0["name"] } } == [[.string("before 0"), .string("before 1")]])

        try await settle(host)
        let one = try self.menu(table, row: 3)
        one.performActionForItem(at: one.numberOfItems - 1)
        #expect(deleted.last?.map { $0["name"] } == [.string("after 3")])
    }
}
