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
        let window = window(host)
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
        let window = window(host)
        defer { window.contentView = nil }
        try await settle(host)
        let table = try #require(Self.views(NSTableView.self, in: host).first)

        buffer.consume(stream("after", count: 3))
        await buffer.waitUntilFinished()
        try await settle(host)
        #expect(drawn(table, row: 1) == "after 1")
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
            let window = window(host)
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
