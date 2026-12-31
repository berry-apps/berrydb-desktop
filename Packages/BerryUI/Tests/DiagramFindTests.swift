import AppKit
import BerryDriverKit
import BerryDriverSQLite
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryDiagram
@testable import BerryUI

@MainActor
@Suite("Finding tables and paths on a diagram tab")
struct DiagramFindTests {
    typealias Server = DiagramServer

    private static func ref(_ name: String) -> TableRef { TableRef(database: "public", name: name) }
    private static func id(_ name: String) -> DiagramNodeID { DiagramNodeID(ref(name)) }
    private static func object(_ name: String) -> SchemaObject { Server.object(name) }

    /// A tab in a window that is not on the screen.
    @MainActor
    private struct Tab {
        let state: DiagramTabState
        let window: NSWindow
        let pasteboard = NSPasteboard.withUniqueName()

        init(_ subject: DiagramSubject, on server: Server = .shop(), objects: [String] = [], size: CGSize = CGSize(width: 900, height: 500)) {
            let loader = DiagramLoader(subject, session: server.session(), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600)))
            state = DiagramTabState(loader: loader, database: "shop", driver: .postgres, pasteboard: pasteboard)
            window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: DiagramTabView(
                state: state, objects: objects.map(DiagramFindTests.object), isConnectionLost: false, onTable: { _, _ in }
            ).frame(width: size.width, height: size.height))
            window.contentView?.layoutSubtreeIfNeeded()
            state.load()
        }

        func canvas() throws -> DiagramCanvasView {
            window.contentView?.layoutSubtreeIfNeeded()
            @MainActor func find(_ view: NSView) -> DiagramCanvasView? {
                if let canvas = view as? DiagramCanvasView { return canvas }
                for inner in view.subviews { if let canvas = find(inner) { return canvas } }
                return nil
            }
            return try #require(window.contentView.flatMap(find))
        }

        func settle(_ location: SourceLocation = #_sourceLocation, until isTrue: () -> Bool) async throws {
            try await Server.wait(location) {
                window.contentView?.layoutSubtreeIfNeeded()
                return isTrue()
            }
        }

        var names: Set<String> { Set(state.reading?.model.tables.map(\.ref.name) ?? []) }
    }

    // MARK: Search

    @Test func aHiddenColumnIsFoundAndShown() async throws {
        let columns = ["id", "customer_id", "address_id"] + (1...30).map { "field_\($0)" }
        let tables = Server.shopTables.map { $0.ref.name == "customers" ? Server.table("customers", columns: columns) : $0 }
        let tab = Tab(.table(Self.object("orders")), on: DiagramServer(tables: tables, keys: Server.shopKeys), size: CGSize(width: 600, height: 300))
        let customers = Self.id("customers")
        try await tab.settle { tab.state.drawing?.cards.count == 4 }
        #expect(tab.state.drawing?.scene.isExpanded(customers) == false)

        EditorCommand.find.send(in: tab.window)
        #expect(tab.state.finder.isShown)
        try await tab.settle { tab.state.finder.outline != nil }
        tab.state.finder.typed = "field_29"
        try await tab.settle { tab.state.finder.found?.total == 1 }
        // The name of the column is not drawn from this far away either.
        let scroll = try #require(try tab.canvas().enclosingScrollView as? DiagramScrollView)
        scroll.zoom(to: 0.2)
        EditorCommand.next.send(in: tab.window)
        try await tab.settle { tab.state.drawing?.scene.isExpanded(customers) == true && tab.state.selection == .table(customers) }

        let row = try #require(tab.state.drawing?.scene.lines(of: customers).columns.first { $0.name == "field_29" }?.area)
        try await tab.settle { scroll.contentView.bounds.contains(CGPoint(x: row.midX, y: row.midY)) }
        #expect(scroll.magnification >= DiagramScene.everythingZoom - 0.001)
        #expect(try tab.canvas().aids.found == [customers: ["field_29"]])
        tab.state.finder.close()
        try await tab.settle { (try? tab.canvas().aids.found.isEmpty) == true }
    }

    @Test func returnGoesFromMatchToMatchAndRound() async throws {
        let finder = DiagramFinder()
        finder.update(DiagramModel(details: Server.shopTables, constraints: Server.shopKeys), besides: [], catalog: nil)
        finder.typed = "customer_id"
        try await Server.wait { finder.found != nil }
        let matches = ["addresses", "orders"].map { DiagramOutlineItem.column("customer_id", of: Self.id($0)) }
        #expect((0..<3).map { _ in finder.step() } == [matches[0], matches[1], matches[0]])
        #expect(finder.step(isBack: true) == matches[1])
        #expect(finder.found.map { DiagramText.found($0, current: finder.current) } == "2 of 2")
    }

    /// What was typed last is what is found, whatever takes longer.
    @Test func typingDoesNotWaitForASearch() async throws {
        let finder = DiagramFinder()
        let others = (0..<5000).map { Self.object("table_\($0)") }
        finder.update(DiagramModel(details: Server.shopTables, constraints: []), besides: others, catalog: nil)
        for end in 1...10 { finder.typed = String("table_4999".prefix(end)) }
        // Nothing was looked for while the letters were taken.
        #expect(finder.found == nil)
        try await Server.wait { finder.found?.absentTotal == 1 }
        #expect(finder.absentItems == [.absent(Self.ref("table_4999"))])
        finder.typed = "table"
        try await Server.wait { finder.found?.absentTotal == 5000 }
        #expect(finder.absentItems.count == DiagramOutline.listLimit)
    }

    @Test func tablesThatAreNotOnTheDiagramAreListedAndAdded() async throws {
        let tab = Tab(.table(Self.object("orders")), objects: ["orders", "products", "secrets", "customers"])
        try await tab.settle { tab.state.drawing?.cards.count == 4 }
        tab.state.finder.open()
        try await tab.settle { tab.state.finder.outline != nil }
        #expect(tab.state.finder.outline?.absent.map(\.name) == ["products", "secrets"])
        tab.state.add(.tables([Self.ref("products")], nextTo: Self.id("orders")))
        try await tab.settle { tab.names.contains("products") && tab.state.finder.outline?.absent.map(\.name) == ["secrets"] }
    }

    // MARK: The list and the canvas

    @Test func theListFollowsTheCanvas() async throws {
        let tab = Tab(.table(Self.object("orders")))
        try await tab.settle { tab.state.drawing?.cards.count == 4 }
        tab.state.finder.open()
        try await tab.settle { tab.state.finder.outline != nil }
        let canvas = try tab.canvas(), finder = tab.state.finder
        canvas.select(.table(Self.id("customers")))
        #expect(finder.item == .table(Self.id("customers")))
        let key = DiagramRelationship.id(of: Server.shopKeys[1])
        canvas.select(.keys([key]))
        #expect(finder.item == .key(key, of: Self.id("orders")))
        // The line is in the list only when the table is open there.
        #expect(finder.items.contains(.key(key, of: Self.id("orders"))))
        canvas.select(nil)
        #expect(finder.item == nil)
        // The line of a column stays when its table is selected with it.
        finder.item = .column("total", of: Self.id("orders"))
        canvas.go(to: .table(Self.id("orders")), column: "total")
        #expect(finder.item == .column("total", of: Self.id("orders")))
    }

    @Test func theListHasEveryColumnAndBothEndsOfAKey() {
        let outline = DiagramOutline(DiagramModel(details: Server.shopTables, constraints: Server.shopKeys), besides: [], catalog: nil)
        let items = outline.items(expanded: [Self.id("customers"), Self.id("orders")])
        #expect(items.contains(.column("status", of: Self.id("orders"))))
        let key = DiagramRelationship.id(of: Server.shopKeys[1])
        #expect(items.contains(.key(key, of: Self.id("customers"))) && items.contains(.key(key, of: Self.id("orders"))))
        #expect(outline.tables.map(\.ref.name) == ["addresses", "customers", "order_items", "orders", "products", "secrets"])
    }

    // MARK: Paths

    @Test func aPathAddsTheTablesBetweenAndLightsItsKeys() async throws {
        let tab = Tab(.group([Self.ref("customers"), Self.ref("secrets")], name: "two", schema: "public", catalog: nil))
        try await tab.settle { tab.state.canChange && tab.state.drawing != nil }
        tab.state.showPath(from: Self.id("customers"), to: Self.ref("products"))
        try await tab.settle { tab.names == ["customers", "secrets", "orders", "order_items", "products"] }
        let keys = [1, 3, 4].map { DiagramRelationship.id(of: Server.shopKeys[$0]) }
        try await tab.settle { tab.state.selection == .keys(keys) }
        #expect(tab.state.path?.names == ["customers", "orders", "order_items", "products"])
        tab.state.copyPathJoin()
        let join = try #require(tab.pasteboard.string(forType: .string))
        #expect(join.contains("JOIN") && join.split(separator: "\n").count == 5)
    }

    @Test func theNextPathTakesThePlaceOfTheOneBefore() async throws {
        let tables = ["a", "b", "c", "d"].map { Server.table($0) }
        let keys = [Server.key("b", "a_id", to: "a"), Server.key("c", "a_id", to: "a"), Server.key("d", "b_id", to: "b"), Server.key("d", "c_id", to: "c")]
        let tab = Tab(
            .group([Self.ref("a"), Self.ref("d")], name: "ends", schema: "public", catalog: nil),
            on: DiagramServer(tables: tables, keys: keys)
        )
        try await tab.settle { tab.state.canChange && tab.state.drawing != nil }
        tab.state.showPath(from: Self.id("a"), to: Self.ref("d"))
        try await tab.settle { tab.names == ["a", "b", "d"] && tab.state.canChange }
        tab.state.stepPath(isBack: false)
        try await tab.settle { tab.names == ["a", "c", "d"] && tab.state.canChange }
        tab.state.stepPath(isBack: false)
        try await tab.settle { tab.names == ["a", "b", "d"] && tab.state.canChange }

        // A table added in between stays.
        tab.state.add(.tables([Self.ref("c")], nextTo: Self.id("a")))
        try await tab.settle { tab.names.count == 4 && tab.state.canChange }
        tab.state.stepPath(isBack: true)
        try await tab.settle { tab.state.selection == .keys([1, 3].map { DiagramRelationship.id(of: keys[$0]) }) }
        #expect(tab.names.count == 4)
    }

    /// The canvas takes a wish away in the next turn of the main queue. One
    /// made in between is another one.
    @Test func aWishMadeWhileTheOneBeforeIsMetIsNotLost() async throws {
        let tab = Tab(.table(Self.object("orders")))
        try await tab.settle { tab.state.drawing?.cards.count == 4 && tab.state.canChange }
        let keys = Server.shopKeys.map { DiagramTarget.keys([DiagramRelationship.id(of: $0)]) }
        withObservationTracking { _ = tab.state.selection } onChange: {
            // Comes before the turn in which the canvas takes the first one away.
            DispatchQueue.main.async { tab.state.wanted = keys[0] }
        }
        tab.state.wanted = keys[1]
        let deadline = ContinuousClock.now + .seconds(20)
        while tab.state.selection != keys[0], ContinuousClock.now < deadline {
            tab.window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(tab.state.selection == keys[0])
    }

    @Test func tablesWithoutAPathAreNamedAndNothingMoves() async throws {
        let tab = Tab(.table(Self.object("orders")))
        try await tab.settle { tab.state.drawing?.cards.count == 4 && tab.state.canChange }
        try tab.canvas().select(.table(Self.id("customers")))
        let before = tab.state.drawing?.id
        tab.state.showPath(from: Self.id("orders"), to: Self.ref("secrets"))
        try await tab.settle { tab.state.message == "No chain of foreign keys connects orders and secrets." }
        #expect(tab.state.drawing?.id == before && tab.state.path == nil)
        #expect(tab.state.selection == .table(Self.id("customers")))
    }

    // MARK: Of a statement

    @Test func theTablesOfAStatementOpenAsADiagram() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DiagramFindTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.openSampleDatabase(dataDirectory: folder)
        defer { vm.disconnect() }
        let document = EditorDocument(title: "Query", text: """
            SELECT 1;
            SELECT * FROM orders o JOIN customers c ON c.id = o.customer_id JOIN nowhere n ON n.id = o.id;
            """)
        document.cursorLocation = 30
        vm.showTables(of: document)
        guard case .diagram(let state)? = vm.activeTab else { throw DriverError.notConnected }
        try await Server.wait { state.reading != nil }
        #expect(state.reading.map { Set($0.model.tables.map(\.ref.name)) } == ["orders", "customers"])
        #expect(state.unknownNames == ["nowhere"])

        // The next statement of the same tab takes its place.
        state.remove(DiagramNodeID(TableRef(name: "customers")))
        try await Server.wait { state.reading?.model.tables.count == 1 && state.canChange }
        document.text = "SELECT * FROM customers, products"
        document.cursorLocation = 0
        vm.showTables(of: document)
        #expect(vm.tabs.count { if case .diagram = $0 { true } else { false } } == 1)
        try await Server.wait { state.reading.map { Set($0.model.tables.map(\.ref.name)) } == ["customers", "products"] }
        #expect(state.unknownNames.isEmpty)

        document.text = "SELECT * FROM nowhere"
        vm.showTables(of: document)
        #expect(vm.quickActionError?.contains("nowhere") == true)
        #expect(state.reading?.model.tables.count == 2)
    }
}
