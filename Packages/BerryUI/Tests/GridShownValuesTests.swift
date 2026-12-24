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
}
