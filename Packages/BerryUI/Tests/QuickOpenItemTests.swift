import AppKit
import BerryDataSourceKit
import BerryDriverKit
import Testing

@testable import BerryUI

@Suite("QuickOpenItem.filter (global ⌘P quick-open)", .oneKeyboard)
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
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            }
            try await DiagramServer.wait { !opened.isEmpty }
            #expect(opened == ["active_users"])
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

    /// Where rows show the schema, it can be typed as it is written.
    @Test func aQualifiedNameIsFoundWhereSchemasAreShown() {
        func names(_ query: String, matchesSchema: Bool) -> [String] {
            QuickOpenItem.filter(objects: objects, collections: [], query: query, matchesSchema: matchesSchema).map(\.name)
        }
        #expect(names("Public.us", matchesSchema: true) == ["users"])
        #expect(names("active", matchesSchema: true) == ["active_users"])
        #expect(names("public.us", matchesSchema: false).isEmpty)
    }

    @Test func aGivenNameIsFoundAfterTheNamesOfTheDatabase() {
        let search = ObjectSearch(objects, given: [objects[0]: ObjectSearch.GivenName("Active people")])
        func names(_ query: String) -> [String] {
            QuickOpenItem.filter(objects: objects, collections: [], query: query, search: search).map(\.name)
        }
        #expect(names("people") == ["users"])
        #expect(names("act") == ["active_users", "users"])
    }

    @Test func accentsDoNotMatterInACollectionEither() {
        let items = QuickOpenItem.filter(objects: [], collections: [CollectionRef(name: "Đơn_hàng")], query: "don_hang")
        #expect(items.map(\.name) == ["Đơn_hàng"])
    }

    @Test func theSameLettersComeFirstInCollectionsToo() {
        let names = ["DON_VI", "Đơn_giá"].map { CollectionRef(name: $0) }
        #expect(QuickOpenItem.filter(objects: [], collections: names, query: "đơn").map(\.name) == ["Đơn_giá", "DON_VI"])
    }

    @Test func noMatchReturnsEmpty() {
        let items = QuickOpenItem.filter(objects: objects, collections: collections, query: "zzz")
        #expect(items.isEmpty)
    }
}
