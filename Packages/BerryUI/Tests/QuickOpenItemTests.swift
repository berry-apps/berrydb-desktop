import AppKit
import BerryDataSourceKit
import BerryDriverKit
import Testing

@testable import BerryUI

@Suite("QuickOpenItem.filter (global ⌘P quick-open)")
struct QuickOpenItemTests {
    private let objects = [
        SchemaObject(kind: .table, name: "users", database: "public"),
        SchemaObject(kind: .view, name: "active_users", database: "public"),
    ]
    private let collections = [CollectionRef(name: "orders")]

    @Test func emptyQueryReturnsEverythingObjectsFirst() {
        let items = QuickOpenItem.filter(objects: objects, collections: collections, query: "")
        #expect(items.map(\.name) == ["users", "active_users", "orders"])
    }

    /// Return would open a table that is not on the screen.
    @MainActor @Test func aCompactSearchOpensNothingBeforeSomethingIsTyped() async throws {
        var opened: [String] = []
        let view = QuickOpenView(objects: objects, collections: [], isCompact: true, onSelect: { opened.append($0.name) }, onCancel: {})
        _ = try await ViewSnapshot.picture(of: view, size: CGSize(width: 420, height: 360)) { host in
            for typed in ["", "act"] {
                let editor = try ViewSnapshot.editor(in: host)
                editor.insertText(typed, replacementRange: NSRange(location: 0, length: 0))
                try await Task.sleep(for: .milliseconds(100))
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                try await Task.sleep(for: .milliseconds(100))
                #expect(opened == (typed.isEmpty ? [] : ["active_users"]))
            }
        }
    }

    @Test func queryMatchesCaseInsensitiveSubstringAcrossBoth() {
        let items = QuickOpenItem.filter(objects: objects, collections: collections, query: "US")
        #expect(items.map(\.name) == ["users", "active_users"])
    }

    @Test func queryMatchesCollections() {
        let items = QuickOpenItem.filter(objects: objects, collections: collections, query: "ord")
        #expect(items.map(\.name) == ["orders"])
    }

    @Test func noMatchReturnsEmpty() {
        let items = QuickOpenItem.filter(objects: objects, collections: collections, query: "zzz")
        #expect(items.isEmpty)
    }
}
