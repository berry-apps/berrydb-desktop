import AppKit
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Observation
import PDFKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryDiagram
@testable import BerryUI

@MainActor
@Suite("Diagram tab")
struct DiagramTabTests {
    typealias Server = DiagramServer

    private func workspace(_ server: Server, driver: DriverID = .postgres) throws -> WorkspaceViewModel {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.diagramConnections = Server.connections()
        vm.diagramReader = DiagramReader(connections: vm.diagramConnections, limit: .seconds(600))
        vm.session = server.session(driver: driver)
        return vm
    }

    private func diagram(_ vm: WorkspaceViewModel) throws -> DiagramTabState {
        guard case .diagram(let state)? = vm.activeTab else { throw DriverError.notConnected }
        return state
    }

    private func wait(_ location: SourceLocation = #_sourceLocation, until isTrue: () -> Bool) async throws {
        try await Server.wait(location, until: isTrue)
    }

    // MARK: Opening

    @Test func aDiagramOpensInATabOfItsOwnAndOnlyOnce() async throws {
        let vm = try workspace(Server.shop())
        vm.openDiagram(of: Server.object("orders"))
        let state = try diagram(vm)
        try await wait { state.reading != nil }

        #expect(vm.tabs.map(\.title) == ["orders – Diagram"])
        #expect(vm.openTabsSnapshot()?.panes.map(\.kind) == ["diagram"])
        #expect(state.database == "shop")
        #expect(state.drawing?.cards.count == 4)

        vm.openDiagram(of: Server.object("customers"))
        vm.openDiagram(of: Server.object("orders"))
        #expect(vm.tabs.count == 2)
        #expect(try diagram(vm) === state)
        #expect(state.wantsFocus)
    }

    /// Two databases of one server can have a table of the same name.
    @Test func tablesOfTwoDatabasesHaveADiagramEach() throws {
        let vm = try workspace(DiagramServer([:], home: "one", namesCarryDatabase: false), driver: .sqlserver)
        vm.openDiagram(of: Server.object("orders", schema: "dbo", catalog: "one"))
        vm.openDiagram(of: Server.object("orders", schema: "dbo", catalog: "two"))
        #expect(vm.tabs.count == 2)
        #expect(try diagram(vm).database == "two")
        vm.disconnect()
    }

    /// A server that answers soon gets one picture: nothing stands in for it
    /// before, and no card moves.
    @Test func theDiagramAppearsInOneStep() async throws {
        let server = Server.shop()
        let loader = DiagramLoader(
            .table(Server.object("orders")), session: server.session(), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
        )
        // A busy machine can take longer than a person is made to wait.
        let state = DiagramTabState(
            loader: loader, database: "shop", driver: .postgres, patience: .seconds(600), pasteboard: .withUniqueName()
        )
        let changes = Changes()
        changes.watch(state)
        state.load()
        try await wait { state.reading != nil && !changes.cardCounts.isEmpty }

        #expect(changes.cardCounts == [4])
        #expect(!state.showsProgress)
    }

    @Test func aSlowReadingShowsTheTableAloneAndThenOffersToStop() async throws {
        let server = Server.shop()
        server.ignore([.from])
        let vm = try workspace(server)
        vm.openDiagram(of: Server.object("orders"))
        let state = try diagram(vm)

        try await wait { state.drawing != nil }
        #expect(state.drawing?.cards.count == 1)
        #expect(!state.canCopy)
        try await wait { state.showsProgress }
        #expect(state.loader.progress == .columns(tableCount: 4))

        state.loader.stop()
        try await wait { state.reading != nil }
        #expect(state.reading?.interruption == .stopped)
        #expect(state.drawing?.cards.count == 4)
        #expect(!state.showsProgress)

        server.answer()
        state.load()
        try await wait { state.reading?.interruption == nil }
        #expect(state.reading?.model.tables.allSatisfy { $0.state == .loaded } == true)
    }

    @Test(arguments: [true, false])
    func aClosedTabStopsItsReading(byClosing: Bool) async throws {
        let server = Server.shop()
        server.ignore([.touching])
        let vm = try workspace(server)
        vm.openDiagram(of: Server.object("orders"))
        let state = try diagram(vm)
        try await within { await server.waitUntilIgnoring() }

        if byClosing { vm.closeAllTabs() } else { vm.disconnect() }

        #expect(vm.tabs.isEmpty)
        #expect(!state.isReading)
        #expect(vm.diagramLoaders.isEmpty)
        server.answer()
        try await within { await server.waitUntil { $0.contains { $0.connection == 1 && $0.call == .close } } }
        #expect(!server.reads.contains { if case .details = $0 { true } else { false } })
        #expect(state.reading == nil)
    }

    /// The session goes on with a tab in a window of its own.
    @Test func aDiagramInAWindowOfItsOwnGoesOnWhenTheWorkspaceCloses() async throws {
        let server = Server.shop()
        server.ignore([.from])
        let vm = try workspace(server)
        vm.openDiagram(of: Server.object("orders"))
        let state = try diagram(vm)
        let tab = try #require(vm.activeTabID)
        try await within { await server.waitUntilIgnoring() }

        let window = vm.detachTab(tab)
        vm.closeWorkspace()
        server.answer()
        try await wait { state.reading != nil }
        #expect(state.reading?.interruption == nil)
        #expect(!server.reads.contains(.close))

        vm.closeDetachedTab(window)
        try await within { await server.waitUntil { $0.contains { $0.connection == 1 && $0.call == .close } } }
    }

    /// A diagram can be read again, so no step that takes it away asks.
    @Test func aDiagramIsNothingToLose() async throws {
        let vm = try workspace(Server.shop())
        vm.openDiagram(of: Server.object("orders"))
        let state = try diagram(vm)
        try await wait { state.reading != nil }

        #expect(!vm.hasUnsavedChanges(try #require(vm.activeTab)))
        for step in [UnsavedWork.Step.closingTabs, .closingWindow, .disconnecting, .connecting, .reconnecting, .quitting, .resetting] {
            #expect(vm.unsavedWork(before: step).items.isEmpty, "\(step)")
        }
        vm.disconnect()
    }

    // MARK: The view

    /// The tabs of a pane are shown in one place of the view, where SwiftUI
    /// keeps what it has when only the values change.
    @Test func aDiagramOpenedOverAnotherHasAnEmptyCanvasWithTheKeyboard() async throws {
        let first = try await state(Server.shop(), of: "orders", on: .withUniqueName())
        let slow = Server.shop()
        slow.ignore([.touching])
        let loader = DiagramLoader(
            .table(Server.object("customers")), session: slow.session(), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
        )
        let second = DiagramTabState(
            loader: loader, database: "shop", driver: .postgres, patience: .seconds(600), pasteboard: .withUniqueName()
        )
        let pane = Pane(first)
        let host = NSHostingView(rootView: PaneView(pane: pane))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await wait { (window.firstResponder as? DiagramCanvasView)?.drawing?.id == first.drawing?.id }

        // The sidebar has the keyboard when its menu opens the next diagram.
        window.makeFirstResponder(nil)
        second.load()
        pane.front = second
        host.layoutSubtreeIfNeeded()

        try await wait { window.firstResponder is DiagramCanvasView }
        #expect((window.firstResponder as? DiagramCanvasView)?.drawing == nil)
        second.cancel()
        slow.answer()
    }

    // MARK: Reloading

    /// The person looks at one table of a large diagram while the database
    /// gets another one.
    @Test func reloadingShowsANewTableAndMovesNothingElse() async throws {
        let server = Server.hub(children: 20)
        let state = try await state(server, of: "hub", on: .withUniqueName())
        let before = try #require(state.drawing)
        let seen = try #require(before.cards.first { $0.id.rawValue.hasSuffix("child_012") }).frame
        state.viewport = DiagramViewport(zoom: 1.5, center: CGPoint(x: seen.midX + 7, y: seen.midY - 3))
        let readAt = try #require(state.reading).readAt

        server.add(Server.table("child_005b", columns: ["id", "hub_id"]), keys: [Server.key("child_005b", "hub_id", to: "hub")])
        state.load()
        #expect(state.drawing?.id == before.id)
        try await wait { state.drawing?.id != before.id }

        let after = try #require(state.drawing)
        #expect(after.cards.count == before.cards.count + 1)
        #expect(try #require(state.reading).readAt > readAt)
        let now = try #require(after.cards.first { $0.id.rawValue.hasSuffix("child_012") }).frame
        #expect(state.viewport == DiagramViewport(zoom: 1.5, center: CGPoint(x: now.midX + 7, y: now.midY - 3)))
        // The tables that stay are in the same columns, in the same order.
        func columns(_ drawing: DiagramDrawing) -> [[DiagramNodeID]] {
            Dictionary(grouping: drawing.cards.filter { !$0.id.rawValue.hasSuffix("child_005b") }, by: \.frame.minX)
                .sorted { $0.key < $1.key }.map { $0.value.sorted { $0.frame.minY < $1.frame.minY }.map(\.id) }
        }
        #expect(columns(after) == columns(before))
        state.cancel()
    }

    @Test func reloadingAnUnchangedDatabaseMovesNothing() async throws {
        let state = try await state(Server.shop(), of: "orders", on: .withUniqueName())
        let before = try #require(state.drawing)
        state.load()
        try await wait { state.drawing?.id != before.id }
        #expect(state.drawing?.cards == before.cards)
        #expect(state.viewport == nil)
        state.cancel()
    }

    /// What is on the screen is better than the half of it that a broken
    /// connection leaves.
    @Test(arguments: [true, false])
    func aReloadThatDoesNotEndKeepsTheDiagram(isStopped: Bool) async throws {
        let server = Server.shop()
        let state = try await state(server, of: "orders", on: .withUniqueName())
        let before = try #require(state.drawing)
        let reading = try #require(state.reading)
        if isStopped {
            server.ignore([.details])
        } else {
            server.fail(.details, with: DriverError.connectionLost("gone"))
        }

        state.load()
        if isStopped {
            try await wait { state.showsProgress }
            state.loader.stop()
        }
        try await wait { !state.isReading }
        try await Task.sleep(for: .milliseconds(100))

        #expect(state.drawing?.id == before.id)
        #expect(state.reading == reading)
        #expect(!state.showsProgress)
        #expect(state.canCopy)
        #expect(state.reloadFailure == (isStopped ? nil : "The diagram was not reloaded. " + DriverError.connectionLost("gone").localizedDescription))

        server.answer()
        server.fail(.details, with: nil)
        state.load()
        try await wait { state.reading != reading }
        #expect(state.reading?.interruption == nil)
        #expect(state.reloadFailure == nil)
        #expect(state.message?.hasPrefix("Reloaded at ") == true)
        state.load()
        #expect(state.message == nil)
        state.cancel()
    }

    // MARK: Adding and taking off

    private static func id(_ name: String) -> DiagramNodeID { DiagramNodeID(TableRef(database: "public", name: name)) }
    private static let products = TableRef(database: "public", name: "products")

    private func names(_ state: DiagramTabState) -> Set<String> { Set(state.reading?.model.tables.map(\.ref.name) ?? []) }

    @Test func anAddedTableStaysAndMovesNothing() async throws {
        let state = try await state(Server.shop(), of: "orders", on: .withUniqueName())
        let before = try #require(state.drawing)
        state.add(.tables([Self.products], nextTo: Self.id("order_items")))
        #expect(!state.canChange)
        try await wait { state.drawing?.id != before.id }

        let after = try #require(state.drawing)
        #expect(names(state) == ["orders", "addresses", "customers", "order_items", "products"])
        #expect(state.message == "1 table added.")
        #expect(after.focus == .table(Self.id("products")) && after.anchor == Self.id("order_items"))
        func heights(_ drawing: DiagramDrawing) -> [CGFloat] {
            before.cards.compactMap { card in drawing.frame(of: card.id).map { $0.minY - (drawing.rootFrame?.minY ?? 0) } }
        }
        #expect(heights(after) == heights(before))

        state.load()
        try await wait { state.drawing?.id != after.id }
        #expect(names(state).contains("products") && state.drawing?.cards == after.cards)
        state.cancel()
    }

    @Test func aTableThatIsTakenOffStaysAwayAndTheKeyboardGoesOn() async throws {
        let state = try await state(Server.shop(), of: "orders", on: .withUniqueName())
        let before = try #require(state.drawing)
        state.remove(before.root!)
        #expect(state.canChange)

        let order = before.tablesInOrder
        let next = try #require(order.firstIndex(of: Self.id("addresses")).map { order[$0 + 1] })
        state.selection = .table(Self.id("addresses"))
        state.remove(Self.id("addresses"))
        try await wait { state.drawing?.id != before.id }
        let after = try #require(state.drawing)
        #expect(names(state) == ["orders", "customers", "order_items"])
        #expect(after.focus == .table(next))
        #expect(state.message == "addresses taken off the diagram.")

        state.load()
        try await wait { state.drawing?.id != after.id }
        #expect(names(state) == ["orders", "customers", "order_items"])
        state.cancel()
    }

    /// No key leads to `secrets`, and `products` was added before.
    @Test func whatWasTakenOffIsPutBack() async throws {
        let state = try await state(Server.shop(), of: "orders", on: .withUniqueName())
        func change(_ body: () -> Void) async throws {
            let shown = state.drawing?.id
            body()
            try await wait { state.canChange && state.drawing?.id != shown }
        }
        try await change { state.add(.tables([TableRef(database: "public", name: "products")], nextTo: Self.id("order_items"))) }
        let before = names(state)
        try await change { state.remove(Self.id("products")) }
        try await change { state.remove(Self.id("customers")) }
        #expect(state.reading?.choice.removed.count == 2)
        try await change { state.add(.takenOff) }
        #expect(names(state) == before && state.reading?.choice.removed.isEmpty == true)
        #expect(state.message == "2 tables put back.")
        state.cancel()
    }

    /// The menu of the canvas and that of a table, which the keyboard and
    /// VoiceOver open, offer it while something is taken off.
    @Test func puttingBackIsInBothMenus() throws {
        // A menu sends its actions through the application.
        _ = NSApplication.shared
        let canvas = DiagramCanvasView()
        func titles(_ target: DiagramTarget?) -> [String] { canvas.menu(for: target).items.map(\.title) }
        let title = "Put Back Tables Taken Off"
        #expect(!titles(nil).contains(title) && !titles(.table(Self.id("orders"))).contains(title))
        var count = 0
        canvas.onPutBack = { count += 1 }
        for target in [nil, DiagramTarget.table(Self.id("orders"))] {
            let menu = canvas.menu(for: target)
            menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == title }))
        }
        #expect(count == 2)
    }

    @Test func aReloadKeepsAChangeThatIsNotYetOnTheScreen() async throws {
        let state = try await state(Server.shop(), of: "orders", on: .withUniqueName())
        state.remove(Self.id("customers"))
        #expect(!state.canChange)
        state.load()
        try await wait { state.canChange }
        #expect(names(state) == ["orders", "addresses", "order_items"])
        state.cancel()
    }

    /// Its keys are still there, only not on the diagram.
    @Test func aDiagramWithoutTheOthersDoesNotSayThatThereAreNone() async throws {
        let state = try await state(Server.hub(children: 1), of: "hub", on: .withUniqueName())
        state.remove(Self.id("child_001"))
        try await wait { state.drawing?.cards.count == 1 }
        let reading = try #require(state.reading)
        #expect(DiagramText.notice(for: reading, of: "hub", on: .postgres) == nil)
        state.cancel()
    }

    @Test func whatCouldNotBeAddedIsSaidAndCanBeTriedAgain() async throws {
        let server = Server.shop()
        let state = try await state(server, of: "orders", on: .withUniqueName())
        let before = try #require(state.drawing)
        server.fail(.details, with: DriverError.connectionLost("gone"))
        state.add(.children(of: Self.id("customers")))
        try await wait { state.reloadFailure != nil }
        #expect(state.reloadFailure == "No tables were added. " + DriverError.connectionLost("gone").localizedDescription)
        #expect(state.drawing?.id == before.id)

        server.fail(.details, with: nil)
        server.add(Server.table("notes", columns: ["id", "customer_id"]), keys: [Server.key("notes", "customer_id", to: "customers")])
        state.tryAgain()
        try await wait { state.drawing?.id != before.id }
        #expect(names(state).contains("notes") && state.reloadFailure == nil)
        #expect(state.message == "1 table added.")

        let shown = state.drawing?.id
        state.add(.children(of: Self.id("customers")))
        try await wait { state.drawing?.id != shown }
        #expect(state.message == "No other table refers to customers.")
        state.cancel()
    }

    @Test func theNumberOfAddedTablesIsSaid() throws {
        let vi = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj").flatMap(Bundle.init(path:)))
        #expect(DiagramText.added(40, further: 220, to: "hub", on: .postgres) == "40 tables added. 220 more tables refer to hub.")
        #expect(DiagramText.added(40, further: 220, to: "hub", on: .postgres, bundle: vi) == "Đã thêm 40 bảng. Còn 220 bảng nữa trỏ tới hub.")
    }

    /// MySQL, MariaDB and SQL Server leave out keys without a sign.
    @Test func aTableIsNotSaidToHaveNoOthersWhereTheServerHidesThem() {
        #expect(DiagramText.added(0, further: 0, to: "hub", on: .postgres) == "No other table refers to hub.")
        #expect(DiagramText.added(0, further: 0, to: "hub", on: .mysql) == "No other table that this account can see refers to hub.")
    }

    // MARK: Columns of a card

    /// What a person opened stays open when the tables are read again, and a
    /// copied text lists what the cards do.
    @Test func aCardThatWasOpenedStaysOpen() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let state = try await state(Server.shop(), of: "orders", on: pasteboard)
        let customers = DiagramNodeID(TableRef(database: "public", name: "customers"))
        func isOpen() -> Bool? { state.drawing?.scene.isExpanded(customers) }
        #expect(isOpen() == false)

        state.toggleColumns(of: customers)
        try await wait { isOpen() == true }
        let open = state.drawing?.id
        state.load()
        try await wait { state.drawing?.id != open }
        #expect(isOpen() == true)

        state.copy(as: .mermaid)
        try await wait { state.message?.hasPrefix("Copied") == true }
        let text = try #require(pasteboard.string(forType: .string))
        #expect(text.contains("integer name"))

        // Before what was read again is on the screen, too.
        let readAt = state.reading?.readAt
        state.load()
        try await wait { !state.isReading }
        state.toggleColumns(of: customers)
        try await wait { isOpen() == false && state.reading?.readAt != readAt }
        state.cancel()
    }

    // MARK: Commands

    /// What a person does in the first minute, with the real driver.
    @Test func theMenuOpensTheTableOfTheTabOrOfTheSidebar() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DiagramTabTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.openSampleDatabase(dataDirectory: folder)
        #expect(vm.diagramTarget == nil)
        let whole = try #require(vm.diagramSchema)
        vm.openDiagram(whole)
        let schema = try diagram(vm)
        try await wait { schema.reading != nil }
        #expect(schema.reading?.model.tables.count == vm.objects.count { $0.kind == .table })
        #expect(schema.reading?.interruption == nil && schema.drawing?.root == nil)
        #expect(schema.database == whole.name && vm.activeTab?.title == whole.name + " – Diagram")
        vm.openDiagram(whole)
        // Opening the diagram in front once more would do nothing.
        #expect(vm.tabs.count == 1 && vm.diagramSchema == nil)
        vm.closeAllTabs()
        func object(_ name: String) throws -> SchemaObject { try #require(vm.objects.first { $0.name == name }) }

        vm.selectedObjectIDs = [try object("customers").id]
        #expect(vm.diagramTarget?.name == "customers" && vm.diagramSchema == nil)
        vm.selectedObjectIDs = [try object("customers").id, try object("orders").id]
        #expect(vm.diagramTarget == nil)

        vm.select(try object("product_revenue"))
        #expect(vm.diagramTarget == nil)
        vm.select(try object("orders"))
        #expect(vm.printDiagram == nil)
        vm.openDiagram(of: try #require(vm.diagramTarget))
        let state = try diagram(vm)
        #expect(vm.printDiagram == nil)
        try await wait { state.reading != nil }
        #expect(vm.printDiagram != nil)

        #expect(state.reading?.model.tables.map(\.ref.name) == ["orders", "addresses", "customers", "order_items", "payments", "shipments"])
        #expect(state.reading?.model.tables.allSatisfy { $0.state == .loaded } == true)
        // Opening the diagram in front once more would do nothing.
        #expect(vm.diagramTarget == nil)
        vm.selectedObjectIDs = [try object("customers").id]
        #expect(vm.diagramTarget?.name == "customers")

        let payments = try #require(state.reading?.model.tables.first { $0.ref.name == "payments" })
        vm.select(try #require(vm.table(payments.id, on: state)))
        #expect(vm.activeTab?.id == WorkspaceTab.tableID(of: try object("payments")))

        #expect(vm.printDiagram == nil)

        // The screen without a tab offers it for the table still selected.
        vm.closeAllTabs()
        #expect(vm.diagramTarget?.name == "customers")
        vm.disconnect()
    }

    @Test func eachSchemaHasADiagramOfItsOwn() throws {
        let vm = try workspace(Server.shop())
        let (orders, rates) = (Server.object("orders"), Server.object("rates", schema: "tax"))
        for table in [orders, rates] { vm.openDiagram(try #require(vm.diagramSchema(of: table))) }
        vm.openDiagram(of: orders)
        #expect(vm.tabs.map(\.title) == ["public – Diagram", "tax – Diagram", "orders – Diagram"])
        vm.disconnect()
    }

    @Test func aSchemaSaysWhatIsNotOnItsDiagram() async throws {
        let vi = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj").flatMap(Bundle.init(path:)))
        func notice(_ tables: [TableDetail], _ keys: [ForeignKeyConstraint] = [], toChoose: [TableRef] = [], on driver: DriverID = .postgres) -> String? {
            var reading = DiagramReading(root: nil, model: DiagramModel(details: tables, constraints: keys))
            reading.tablesToChoose = toChoose
            return DiagramText.notice(for: reading, of: "public", on: driver)
        }
        #expect(notice(Server.shopTables, Server.shopKeys) == nil)
        #expect(notice(Server.shopTables)?.hasPrefix("public has no foreign keys, so no lines") == true)
        #expect(notice(Server.shopTables, on: .mysql)?.hasPrefix("This account can see no foreign keys in public") == true)
        #expect(notice([]) == "public has no tables.")
        #expect(notice([], toChoose: (0..<5_120).map { TableRef(name: "t\($0)") })?.hasSuffix("\(5_120.formatted()) tables, too many for one diagram. Choose the table to start with. Related tables can be added to its diagram.") == true)
        var overview = DiagramReading(root: nil, model: DiagramModel(details: [], constraints: []))
        overview.tablesToChoose = [TableRef(name: "a"), TableRef(name: "b")]
        overview.groups = [DiagramNodeID(rawValue: "g"): try DiagramGrouping(tables: overview.tablesToChoose, keys: [], largest: 200, count: 60).groups[0]]
        overview.groupsHaveKeys = true
        let count = "public has 2 tables, too many for one diagram. Open a group to see its tables, or type the name of a table."
        #expect(DiagramText.notice(for: overview, of: "public", on: .postgres) == count)
        overview.groupsHaveKeys = false
        #expect(DiagramText.notice(for: overview, of: "public", on: .postgres)
            == count + " public has no foreign keys, so no lines are drawn between the tables.")
        #expect(DiagramText.notice(for: overview, of: "public", on: .mysql)
            == count + " This account can see no foreign keys in public, so no lines are drawn between the tables.")
        // They can have keys to the tables of other groups.
        let group = DiagramReading(root: nil, model: DiagramModel(details: Server.shopTables, constraints: []))
        #expect(DiagramText.notice(for: group, of: "shop_*", isGroup: true, on: .mysql)
            == "No foreign key was found between these tables, so no lines are drawn. Their keys and columns are shown.")
        #expect(DiagramText.progress(.portion(50, of: 120), of: "public", bundle: vi) == "Đang đọc bảng 51 trên 120…")
        #expect(DiagramText.summary(ofSchema: "public", tableCount: 30) == "Diagram of public with 30 tables")
    }

    /// A table is chosen from the names, before any of them was read.
    @Test func aLargeSchemaOffersItsTablesToStartWith() async throws {
        let server = Server.large(tables: 2_000)
        let vm = try workspace(server)
        vm.openDiagram(.schema("public", name: "public", catalog: nil))
        let schema = try diagram(vm)
        try await wait { schema.reading != nil }
        let names = try #require(schema.reading).tablesToChoose
        #expect(names.count == 2_000 && schema.drawing?.cards.count == 60)
        #expect(DiagramText.tableCount(of: try #require(schema.reading)).contains(2_000.formatted()))
        vm.openDiagram(of: try #require(vm.table(DiagramNodeID(names[7]), on: schema)))
        let table = try diagram(vm)
        try await wait { table.reading != nil }
        #expect(vm.tabs.count == 2 && table.subject.name == names[7].name)
        #expect(table.reading?.model.tables.first?.state == .loaded)
        vm.disconnect()
    }

    /// The tables that are left over can again be too many. They are not
    /// grouped a second time.
    @Test func manyOtherTablesAreAListOfNames() async throws {
        let vm = try workspace(Server.large(tables: 2_000))
        vm.openDiagram(.schema("public", name: "public", catalog: nil))
        let schema = try diagram(vm)
        try await wait { schema.reading != nil }
        let card = try #require(schema.reading?.model.tables.last).id
        vm.openDiagram(try #require(schema.group(card)))
        let others = try diagram(vm)
        try await wait { others.reading != nil }
        let reading = try #require(others.reading)
        #expect(others.subject.name == "Other tables" && reading.tablesToChoose.count == 525 && !others.hasGroups)
        #expect(DiagramText.notice(for: reading, of: others.subject.name, isGroup: true, on: .postgres)?.hasPrefix("These are 525 tables, too many") == true)
        let name = try #require(reading.tablesToChoose.last)
        vm.openDiagram(of: try #require(vm.table(DiagramNodeID(name), on: others)))
        let table = try diagram(vm)
        try await wait { table.reading != nil }
        #expect(vm.tabs.count == 3 && table.subject.name == name.name)
        vm.disconnect()
    }

    /// The overview stays where it is, and the group has a tab of its own.
    @Test func aGroupIsOpenedAsADiagramOfItsTables() async throws {
        let server = Server.large(tables: 210)
        let vm = try workspace(server)
        vm.openDiagram(.schema("public", name: "public", catalog: nil))
        let schema = try diagram(vm)
        try await wait { schema.reading != nil }
        #expect(!schema.canChange && schema.copyFormats == [.picture] && schema.summary == "Diagram of public with 9 groups of tables")
        let card = try #require(schema.reading?.model.tables.first { $0.ref.name.hasPrefix("billing_*") })
        #expect(schema.group(DiagramNodeID(TableRef(database: "public", name: "billing_item"))) == nil)

        let read = server.reads.count
        vm.openDiagram(try #require(schema.group(card.id)))
        let group = try diagram(vm)
        try await wait { group.canChange }
        #expect(vm.tabs.map(\.title) == ["public – Diagram", "billing_* – Diagram"])
        let tables = try #require(group.reading).model.tables
        #expect(tables.count == 25 && tables.allSatisfy { $0.state == .loaded && $0.ref.name.hasPrefix("billing_") })
        // Only what is shown.
        #expect(Array(server.reads.dropFirst(read)) == [.keys(.from(tables.map(\.ref)), database: "shop"), .details(tables.map(\.ref), database: "shop")])
        vm.openDiagram(try #require(schema.group(card.id)))
        #expect(vm.tabs.count == 2)
        vm.disconnect()
    }

    /// The overview was read again and has a new table in the group. Its open
    /// tab shows it too, without what a person took off.
    @Test func aGroupIsOpenedWithTheTablesItHasNow() async throws {
        let server = Server.large(tables: 210)
        let vm = try workspace(server)
        vm.openDiagram(.schema("public", name: "public", catalog: nil))
        let schema = try diagram(vm)
        func openBilling() async throws -> DiagramTabState {
            let card = try #require(schema.reading?.model.tables.first { $0.ref.name.hasPrefix("billing_*") }).id
            vm.openDiagram(try #require(schema.group(card)))
            return try diagram(vm)
        }
        try await wait { schema.reading != nil }
        let group = try await openBilling()
        try await wait { group.canChange }
        group.remove(DiagramNodeID(TableRef(database: "public", name: "billing_tag")))
        try await wait { group.canChange && group.reading?.model.tables.count == 24 }

        server.add(Server.table("billing_zone", columns: ["id"]), keys: [])
        let readAt = schema.reading?.readAt
        schema.load()
        try await wait { !schema.isReading && schema.reading?.readAt != readAt }
        #expect(try await openBilling() === group && vm.tabs.count == 2)
        try await wait { group.canChange && group.reading?.model.tables.count == 25 }
        let names = try #require(group.reading).model.tables.map(\.ref.name)
        #expect(names.contains("billing_zone") && !names.contains("billing_tag"))
        vm.disconnect()
    }

    /// Keys lead both ways between two groups, and one line stands for them.
    @Test func theLineBetweenTwoGroupsSaysWhereItsKeysLead() throws {
        func table(_ name: String) -> TableRef { TableRef(database: "public", name: name) }
        let names = ["shop", "stock"].flatMap { area in (0..<4).map { "\(area)_\($0)" } }
        let within = ["shop", "stock"].flatMap { area in (1..<4).map { ("\(area)_\($0)", "\(area)_0") } }
        let keys = (within + [("shop_1", "stock_0"), ("shop_2", "stock_0"), ("stock_1", "shop_0")]).enumerated().map { index, key in
            ForeignKeyConstraint(source: table(key.0), target: table(key.1), ordinal: index, pairs: [], isEnforced: nil, isValidated: nil)
        }
        let grouping = try DiagramGrouping(tables: names.map(table), keys: keys, largest: 200, count: 60)
        let model = DiagramModel(grouping) { DiagramText.title(of: $0) }
        let key = try #require(model.relationships.first)
        let (shop, stock) = ("shop_* · 4 tables", "stock_* · 4 tables")
        #expect(model.relationships.count == 1 && DiagramText.note(for: .keys([key.id]), in: model)
            == DiagramNote(title: "\(shop) → \(stock)", sentences: ["2 foreign keys", "\(stock) → \(shop): 1 foreign key"]))
        #expect(DiagramText.description(of: key, in: model) == "\(shop) references \(stock), 2 foreign keys, \(stock) references \(shop), 1 foreign key")
        let card = try #require(model.tables.first { $0.ref.name == shop })
        #expect(DiagramText.note(for: .table(card.id), in: model) == DiagramNote(title: shop, sentences: ["Most referenced: shop_0"]))
    }

    /// Return, a double click, the menu and VoiceOver open a group. It has no
    /// rows, and nothing is added to it or taken off.
    @Test func theOverviewOffersOnlyWhatAGroupHas() async throws {
        // A menu sends its actions through the application.
        _ = NSApplication.shared
        let vm = try workspace(Server.large(tables: 210))
        vm.openDiagram(.schema("public", name: "public", catalog: nil))
        let state = try diagram(vm)
        try await wait { state.drawing != nil && state.reading != nil }
        let drawing = try #require(state.drawing)
        let card = try #require(drawing.model.tables.first { $0.ref.name.hasPrefix("billing_*") }).id
        let scroll = DiagramScrollView()
        scroll.show(drawing, restoring: nil)
        let canvas = scroll.canvas
        var opened: [DiagramTableAction] = []
        canvas.onTable = { action, id in if id == card { opened.append(action) } }
        let menu = canvas.menu(for: .table(card))
        #expect(menu.items.map(\.title) == ["Open Group"])
        menu.performActionForItem(at: 0)
        canvas.select(.table(card))
        let press = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        canvas.keyDown(with: press)
        let place = try #require(drawing.scene.cards.first { $0.id == card }).frame
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: canvas.convert(CGPoint(x: place.midX, y: place.midY), to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 2, pressure: 1
        ))
        canvas.mouseDown(with: click)
        let element = try #require(drawing.elements(in: canvas).first { $0.target == .table(card) })
        #expect(element.accessibilityRole() == .button && element.accessibilityLabel() == "billing_* · 25 tables, group")
        #expect(element.accessibilityHelp()?.hasPrefix("Most referenced: billing_") == true && element.accessibilityPerformPress())
        #expect(opened == [.openDiagram, .openDiagram, .openDiagram, .openDiagram])

        // The line to the next area can be reached and says how many keys.
        let key = try #require(drawing.model.relationships.first { $0.child == card })
        #expect(drawing.scene.place(ofKey: key.id) != nil)
        #expect(canvas.menu(for: .keys([key.id])).items.count == 2)
        #expect(DiagramText.note(for: .keys([key.id]), in: drawing.model)
            == DiagramNote(title: "billing_* · 25 tables → catalog_* · 25 tables", sentences: ["1 foreign key"]))
        vm.disconnect()
    }

    /// What a person has open does not give way to a list of names because
    /// the schema has grown.
    @Test func anOpenSchemaStaysWhenItPassesTheLimit() async throws {
        let server = Server.large(tables: 200)
        let vm = try workspace(server)
        vm.openDiagram(.schema("public", name: "public", catalog: nil))
        let state = try diagram(vm)
        try await wait { state.canChange }
        let first = try #require(state.reading?.model.tables.first?.id)
        state.remove(first)
        try await wait { state.canChange }
        func grow(by count: Int, _ name: String) async throws {
            for index in 0..<count { server.add(Server.table("\(name)_\(index)"), keys: []) }
            let readAt = state.reading?.readAt
            state.load()
            try await wait { !state.isReading && state.reading?.readAt != readAt }
        }
        try await grow(by: 1, "new")
        #expect(state.drawing?.cards.count == 200 && state.reading?.tablesToChoose.isEmpty == true)

        // Far beyond it there are groups, and no change is forgotten.
        try await grow(by: 200, "more")
        #expect(state.reading?.tablesToChoose.count == 401 && state.reading?.choice.removed == [first])
        #expect(state.message == nil)
        vm.disconnect()
    }

    /// Tables without a line are under the others and do not make them
    /// smaller when the diagram opens. Where the others alone are too many to
    /// be read, it opens at the table that most keys refer to.
    @Test func aSchemaOpensWithTextThatCanBeRead() async throws {
        let window = CGSize(width: 1_000, height: 640)
        func drawing(tables count: Int) async throws -> DiagramDrawing {
            let loader = DiagramLoader(
                .schema("public", name: "public", catalog: nil), session: Server.large(tables: count).session(),
                reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
            )
            let state = DiagramTabState(loader: loader, database: "shop", driver: .postgres, pasteboard: .withUniqueName())
            state.load()
            try await wait { state.drawing != nil }
            return try #require(state.drawing)
        }
        let medium = try await drawing(tables: 25)
        #expect(medium.cards.count { $0.frame.minY >= medium.connectedSize.height } == 2)
        #expect(DiagramViewport.opening(medium, in: window) == .fitting(medium.connectedSize, in: window))

        let large = try await drawing(tables: 200)
        let start = try #require(large.start.flatMap { large.frame(of: $0) })
        let opening = DiagramViewport.opening(large, in: window)
        #expect(large.model.tables.first { $0.id == large.start }?.ref.name.hasSuffix("_account") == true)
        #expect(opening == DiagramViewport(zoom: 0.75, center: CGPoint(x: start.midX, y: start.midY)))

        // All of it would be too small to see, so it fits one way.
        let scroll = DiagramScrollView()
        scroll.frame = CGRect(origin: .zero, size: window)
        scroll.show(large, restoring: nil)
        scroll.zoomToFit()
        let visible = scroll.contentView.bounds
        #expect(scroll.magnification > 0.15)
        #expect(visible.minX <= 0 && visible.maxX >= large.scene.size.width && visible.minY <= 0 && visible.maxY < large.scene.size.height)
    }

    @Test func nothingOpensForAnEngineWithoutForeignKeys() throws {
        let vm = try workspace(Server.shop(), driver: .dynamodb)
        vm.openDiagram(of: Server.object("customers"))
        #expect(vm.tabs.isEmpty)
    }

    @Test func theShortcutIsNotTakenByAnotherCommand() {
        let shortcuts = ShortcutAction.allCases.map { $0.defaultShortcut.display }
        #expect(ShortcutAction.openDiagram.defaultShortcut.display == "⇧⌘D")
        #expect(Set(shortcuts).count == shortcuts.count)
    }

    // MARK: The drawing

    @Test func tablesBeyondTheLimitAreCountedOnACardThatOpensNothing() async throws {
        let vm = try workspace(Server.hub(children: 300))
        vm.openDiagram(of: Server.object("hub"))
        let state = try diagram(vm)
        try await wait { state.reading != nil }
        let drawing = try #require(state.drawing)

        #expect(drawing.cards.count == 42)
        let more = try #require(drawing.cards.first { $0.id == DiagramDrawing.omittedCard })
        #expect(drawing.target(at: CGPoint(x: more.frame.midX, y: more.frame.midY), zoom: 1) == nil)
        let root = try #require(drawing.rootFrame)
        #expect(drawing.target(at: CGPoint(x: root.midX, y: root.midY), zoom: 1) == .table(drawing.root!))
        #expect(drawing.target(at: CGPoint(x: -5, y: -5), zoom: 1) == nil)
        #expect(DiagramText.tableCount(of: try #require(state.reading)) == "41 of 301 tables")
    }

    @Test func aCardStandsForTheTableInTheDatabaseOfTheDiagram() {
        let objects = [
            Server.object("customers", catalog: "two"), Server.object("customers", schema: "archive", catalog: "one"),
            Server.object("customers", catalog: "one"),
        ]
        let id = DiagramNodeID(TableRef(database: "public", name: "customers"))
        #expect(WorkspaceViewModel.table(id, besides: .table(Server.object("orders", catalog: "one")), in: objects) == objects[2])
        #expect(WorkspaceViewModel.table(id, besides: .table(Server.object("orders", catalog: "three")), in: objects) == nil)
    }

    /// The sidebar lists one database of a MySQL server, and a key can lead to
    /// another one.
    @Test func aCardOpensItsTableAlsoWhenTheSidebarDoesNotListIt() async throws {
        let vm = try workspace(Server.shop(), driver: .mysql)
        vm.openDiagram(of: Server.object("orders"))
        let state = try diagram(vm)
        try await wait { state.reading != nil }
        #expect(vm.objects.isEmpty)

        #expect(vm.table(DiagramNodeID(TableRef(database: "public", name: "customers")), on: state) == Server.object("customers"))
        vm.disconnect()
    }

    /// Nothing is there to open.
    @Test func aCardWithoutColumnsOpensNothing() async throws {
        let server = DiagramServer(tables: Server.shopTables.filter { $0.ref.name != "customers" }, keys: Server.shopKeys)
        let vm = try workspace(server)
        vm.openDiagram(of: Server.object("orders"))
        let state = try diagram(vm)
        try await wait { state.reading != nil }

        #expect(vm.table(DiagramNodeID(TableRef(database: "public", name: "customers")), on: state) == nil)
        vm.disconnect()
    }

    // MARK: Copying

    private func state(
        _ server: Server, of table: String, on pasteboard: NSPasteboard,
        picture: @escaping @Sendable (DiagramDrawing) -> DiagramTabState.Picture = { DiagramTabState.picture(of: $0) }
    ) async throws -> DiagramTabState {
        let loader = DiagramLoader(
            .table(Server.object(table)), session: server.session(), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
        )
        let state = DiagramTabState(loader: loader, database: "shop", driver: .postgres, pasteboard: pasteboard, picture: picture)
        state.load()
        try await wait { state.reading != nil }
        return state
    }

    /// The text is of what the server has, unlike what is on the screen.
    @Test func copyingTextSaysThatPlannedChangesAreLeftOut() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let state = try await state(Server.shop(), of: "orders", on: pasteboard)
        let edits = SchemaEdits(database: nil, driver: .postgres)
        let columns = [ColumnDesign(name: "id", type: "integer", isNullable: false, isPrimaryKey: true)]
        _ = edits.take(TableDesign(name: "orders", database: "public", columns: columns))
        edits.change { edited, _ in edited.tables[0].columns.append(ColumnDesign(name: "planned_note", type: "integer")) }
        let before = state.drawing?.id
        state.show(edits.plan)
        try await wait { state.drawing?.id != before }
        state.copy(as: .dbml)
        try await wait { state.message?.hasPrefix("Copied") == true }
        #expect(state.message?.contains("Planned changes are not included.") == true)
        #expect(pasteboard.string(forType: .string)?.contains("planned_note") == false)
    }

    @Test func copyingPutsAPictureOfAllTablesOnThePasteboard() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let state = try await state(Server.shop(), of: "orders", on: pasteboard)
        let size = try #require(state.drawing).scene.size

        state.copy(as: .picture)
        try await wait { state.message != nil }

        #expect(state.message == "Picture of 4 tables copied.")
        #expect(pasteboard.types?.contains(.png) == true)
        #expect(pasteboard.string(forType: .string) == nil)
        let png = try #require(pasteboard.data(forType: .png))
        let picture = try #require(NSBitmapImageRep(data: png))
        #expect(picture.pixelsWide == Int((size.width + 2 * DiagramPicture.margin) * 2))
        // Sharp at every size in a document, and one can search for a table.
        let pdf = try #require(pasteboard.data(forType: .pdf))
        let document = try #require(PDFDocument(data: pdf))
        #expect(document.pageCount == 1)
        #expect(document.page(at: 0)?.bounds(for: .mediaBox).size == picture.size)
        #expect(document.findString("order_items").count == 1)
        try await wait { state.message == nil }
    }

    @Test func aDiagramTooLargeForAPNGIsCopiedAsPDF() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let state = try await state(Server.shop(), of: "orders", on: pasteboard) { (nil, DiagramTabState.picture(of: $0).pdf) }

        state.copy(as: .picture)
        try await wait { state.message != nil }

        #expect(state.message == "Copied as PDF only. The diagram is too large for a PNG picture.")
        #expect(pasteboard.data(forType: .pdf).flatMap(PDFDocument.init(data:))?.pageCount == 1)
        #expect(pasteboard.data(forType: .png) == nil)
        state.cancel()
    }

    @Test func aPictureThatCannotBeMadeLeavesThePasteboardAlone() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("before", forType: .string)
        let state = try await state(Server.shop(), of: "orders", on: pasteboard) { _ in (nil, nil) }

        state.copy(as: .picture)
        try await wait { state.message != nil }

        #expect(state.message == "This diagram is too large to copy as a picture. Open fewer tables.")
        #expect(pasteboard.string(forType: .string) == "before")
        state.cancel()
    }

    /// Nothing is said of DBML, which has all that is on this diagram.
    @Test func copyingATextSaysWhatIsNotInIt() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let state = try await state(Server.shop(), of: "orders", on: pasteboard)

        state.copy(as: .mermaid)
        try await wait { state.message != nil }
        let mermaid = try #require(pasteboard.string(forType: .string))
        #expect(mermaid.contains("erDiagram\n"))
        #expect(mermaid.contains(#"customers ||--o{ orders : "customer_id""#))
        #expect(pasteboard.data(forType: .png) == nil)
        #expect(state.message == "Copied 4 tables as Mermaid. Not included: the schema name, 4 key names.")

        state.copy(as: .dbml)
        try await wait { state.message != nil }
        let dbml = try #require(pasteboard.string(forType: .string))
        #expect(dbml.contains(#"Ref "orders_customer_id_fkey": "public"."customers"."id" <? "public"."orders"."customer_id""#))
        #expect(state.message == "Copied 4 tables as DBML.")
        state.cancel()
    }

    // MARK: Words

    @Test func theNoticeSaysWhatAnAccountMayNotSee() {
        let table = DiagramModel(details: [Server.table("t")], constraints: [])
        let reading = DiagramReading(root: table.tables[0].id, model: table)
        #expect(DiagramText.notice(for: reading, of: "t", on: .postgres) == "No foreign key leaves t, and none points to it.")
        #expect(DiagramText.notice(for: reading, of: "t", on: .mysql) == "No foreign key that this account can see leaves t or points to it.")
        #expect(DiagramText.limit(of: reading, on: .postgres) == nil)
        #expect(DiagramText.limit(of: reading, on: .mysql)?.label == "Only keys this account can see")

        var unnamed = reading
        unnamed.unnamedParentCount = 2
        #expect(DiagramText.limit(of: unnamed, on: .sqlserver)?.label == "2 keys lead to tables this account cannot see")

        var partial = reading
        partial.model.tablesWithHiddenKeys = [table.tables[0].id]
        #expect(DiagramText.limit(of: partial, on: .mysql)?.label == "Keys of 1 table not drawn: some of their columns are hidden")
        #expect(DiagramText.notice(for: partial, of: "t", on: .mysql) == nil)

        // Nothing is known about the keys of a reading that did not end.
        var broken = reading
        broken.interruption = .failed("timeout")
        #expect(DiagramText.notice(for: broken, of: "t", on: .postgres) == "The diagram is not complete. timeout")
        #expect(DiagramText.labels(for: broken).noRelationships == "")
    }

    @Test func whatATextLacksIsCounted() throws {
        let vi = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj").flatMap(Bundle.init(path:)))
        func words(_ kind: TextLoss.Kind, _ count: Int, _ bundle: Bundle = berryModuleBundle) -> [String] {
            DiagramText.notIncluded([TextLoss(kind: kind, subjects: Array(repeating: "t", count: count))], bundle: bundle)
        }
        #expect(DiagramText.notIncluded([]).isEmpty)
        #expect(words(.enforcementNotKnown, 3).isEmpty && words(.columnsLeftOut, 3).isEmpty)
        #expect(words(.tooLongToDraw, 0) == ["Too long for most viewers to draw."])
        #expect(words(.nullability, 1) == ["Not included: that 1 column may be NULL."])
        let losses = [TextLoss(kind: .nullability, subjects: ["a.b", "a.c"]), TextLoss(kind: .keyNames, subjects: ["a.d"])]
        #expect(DiagramText.notIncluded(losses) == ["Not included: that 2 columns may be NULL, 1 key name."])
        #expect(DiagramText.notIncluded(losses, bundle: vi) == [
            "Không có trong văn bản: việc 2 cột có thể NULL, 1 tên khóa.",
        ])
        // Every kind that is said is said in both languages.
        for kind in TextLoss.Kind.allCases {
            for count in [1, 2] {
                let text = words(kind, count), translated = words(kind, count, vi)
                #expect(text.isEmpty == translated.isEmpty)
                if !text.isEmpty { #expect(text != translated && !translated[0].contains(text[0].dropFirst(14).dropLast())) }
            }
        }
    }

    @Test func theWordsAreThereInVietnamese() throws {
        let folder = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let vi = try #require(Bundle(path: folder))
        var reading = DiagramReading(
            root: DiagramNodeID(rawValue: "t"), model: DiagramModel(details: Server.shopTables, constraints: [])
        )
        reading.omittedTables = Array(repeating: TableRef(name: "t"), count: 260)
        #expect(DiagramText.tableCount(of: reading, bundle: vi) == "6 trên 266 bảng")
        #expect(DiagramText.moreTables(260, bundle: vi) == "Còn 260 bảng nữa")
        #expect(DiagramText.labels(for: reading, bundle: vi).moreColumns(3) == "Còn 3 cột nữa")
        #expect(DiagramText.summary(of: "orders", neighbourCount: 5, bundle: vi) == "Sơ đồ của orders và 5 bảng liên quan")
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(DiagramText.readAt(time, isConnectionLost: true, locale: Locale(identifier: "vi"), bundle: vi).hasPrefix("Có thể đã cũ. Đọc lúc"))
    }
}

/// A pane whose tab in front changes.
@MainActor
@Observable
private final class Pane {
    var front: DiagramTabState

    init(_ front: DiagramTabState) { self.front = front }
}

private struct PaneView: View {
    let pane: Pane

    var body: some View {
        DiagramTabView(state: pane.front, isConnectionLost: false, onTable: { _, _ in })
    }
}

/// Counts the cards of each drawing a tab shows.
@MainActor
private final class Changes {
    private(set) var cardCounts: [Int] = []

    func watch(_ state: DiagramTabState) {
        withObservationTracking {
            _ = state.drawing
        } onChange: {
            Task { @MainActor in
                if let drawing = state.drawing { self.cardCounts.append(drawing.cards.count) }
                self.watch(state)
            }
        }
    }
}
