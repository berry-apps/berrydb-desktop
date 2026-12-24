import AppKit
import BerryDriverKit
import SwiftUI
import Testing

@testable import BerryDiagram
@testable import BerryUI

@MainActor
@Suite("Diagram with the keyboard and VoiceOver")
struct DiagramKeyboardTests {
    typealias Server = DiagramServer

    private static func id(_ name: String) -> DiagramNodeID { DiagramNodeID(TableRef(database: "public", name: name)) }

    private static func drawing(
        _ tables: [TableDetail] = Server.shopTables, _ keys: [ForeignKeyConstraint] = Server.shopKeys, root: String = "orders",
        omitted: Int = 0
    ) throws -> DiagramDrawing {
        var reading = DiagramReading(root: id(root), model: DiagramModel(details: tables, constraints: keys))
        reading.omittedTables = (0..<omitted).map { TableRef(database: "public", name: "more_\($0)") }
        return try DiagramDrawing(reading)
    }

    private static func hub(children count: Int) throws -> DiagramDrawing {
        let children = (1...count).map { "child_\($0)" }
        return try drawing(
            [Server.table("hub")] + children.map { Server.table($0, columns: ["id", "hub_id"]) },
            children.map { Server.key($0, "hub_id", to: "hub") }, root: "hub"
        )
    }

    /// A canvas in a window that is not on the screen.
    @MainActor
    private struct Canvas {
        let window: NSWindow
        let scroll = DiagramScrollView()
        var view: DiagramCanvasView { scroll.canvas }

        init(_ drawing: DiagramDrawing) {
            let frame = CGRect(x: 0, y: 0, width: 700, height: 460)
            window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            scroll.frame = frame
            window.contentView?.addSubview(scroll)
            scroll.show(drawing, restoring: nil)
        }

        func press(_ key: NSEvent.SpecialKey, _ modifiers: NSEvent.ModifierFlags = []) throws {
            view.keyDown(with: try DiagramKeyboardTests.event(key, modifiers, in: window))
        }

        var selected: DiagramTarget? { view.aids.selected }
    }

    static func event(_ key: NSEvent.SpecialKey, _ modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) throws -> NSEvent {
        let text = String(key.unicodeScalar)
        return try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 0
        ))
    }

    // MARK: Between tables

    @Test func everyTableIsReachedAndShown() throws {
        for drawing in [try Self.drawing(), try Self.hub(children: 40)] {
            let canvas = Canvas(drawing)
            try canvas.press(.downArrow)
            #expect(canvas.selected == .table(drawing.root!))
            var passed: Set<DiagramNodeID> = []
            for key in [NSEvent.SpecialKey.upArrow, .downArrow] {
                for _ in drawing.cards {
                    try canvas.press(key)
                    guard case .table(let table)? = canvas.selected else { throw Missing() }
                    passed.insert(table)
                    #expect(canvas.scroll.contentView.bounds.contains(try #require(drawing.frame(of: table))))
                }
            }
            #expect(passed == Set(drawing.cards.map(\.id)))
        }
    }

    private struct Missing: Error {}

    @Test func leftAndRightLeadToTheNextLayer() throws {
        let drawing = try Self.hub(children: 9)
        let canvas = Canvas(drawing)
        try canvas.press(.leftArrow)
        try canvas.press(.leftArrow)
        #expect(canvas.selected == .table(Self.id("hub")))
        try canvas.press(.rightArrow)
        guard case .table(let child)? = canvas.selected else { throw Missing() }
        let (hub, frame) = (try #require(drawing.rootFrame), try #require(drawing.frame(of: child)))
        #expect(frame.minX > hub.maxX && frame.maxY >= hub.minY && frame.minY <= hub.maxY)
        try canvas.press(.leftArrow)
        #expect(canvas.selected == .table(Self.id("hub")))
    }

    /// Such a card stands for tables that are not there.
    @Test func theCardOfTablesLeftOutIsPassed() throws {
        let drawing = try Self.drawing(omitted: 3)
        #expect(drawing.cards.count == drawing.tablesInOrder.count + 1)
        #expect(!drawing.tablesInOrder.contains(DiagramDrawing.omittedCard))
    }

    // MARK: Along the keys

    @Test func aRelationIsFollowedToItsOtherEnd() async throws {
        let canvas = Canvas(try Self.drawing())
        var note: DiagramNote?
        canvas.view.onNote = { note = $0?.text }
        try canvas.press(.downArrow)

        let own = Set([1, 2].map { DiagramTarget.keys([DiagramRelationship.id(of: Server.shopKeys[$0])]) })
        try canvas.press(.leftArrow, .option)
        let first = try #require(canvas.selected)
        for _ in 0..<150_000 where note == nil { try await Task.sleep(for: .milliseconds(2)) }
        #expect(note?.title.hasPrefix("orders.") == true)
        try canvas.press(.downArrow)
        let second = try #require(canvas.selected)
        #expect(Set([first, second]) == own)
        try canvas.press(.downArrow)
        #expect(canvas.selected == second)
        // Option is often still down from the step onto the line.
        try canvas.press(.upArrow, .option)
        #expect(canvas.selected == first)

        try canvas.press(.leftArrow, .option)
        guard case .table(let parent)? = canvas.selected else { throw Missing() }
        #expect([Self.id("customers"), Self.id("addresses")].contains(parent))

        canvas.view.select(.table(Self.id("orders")))
        try canvas.press(.rightArrow, .option)
        #expect(canvas.selected == .keys([DiagramRelationship.id(of: Server.shopKeys[3])]))
        try canvas.press(.rightArrow)
        #expect(canvas.selected == .table(Self.id("order_items")))
    }

    /// The keys of a table that others refer to are passed from top to bottom.
    @Test func theChildrenOfATableArePassedInOrder() throws {
        let drawing = try Self.hub(children: 9)
        let canvas = Canvas(drawing)
        try canvas.press(.downArrow)
        try canvas.press(.rightArrow, .option)
        var heights: [CGFloat] = []
        for _ in 1...9 {
            guard case .keys(let ids)? = canvas.selected else { throw Missing() }
            heights.append(try #require(drawing.scene.place(ofKey: ids[0])).start.y)
            try canvas.press(.downArrow)
        }
        #expect(heights == heights.sorted() && Set(heights).count == 9)
    }

    @Test func aKeyWhoseParentIsNotThereCanBeReadToo() throws {
        let tables = Server.shopTables.filter { $0.ref.name != "customers" }
        let canvas = Canvas(try Self.drawing(tables, [Server.shopKeys[1]]))
        try canvas.press(.downArrow)
        try canvas.press(.leftArrow, .option)
        let key = DiagramTarget.keys([DiagramRelationship.id(of: Server.shopKeys[1])])
        #expect(canvas.selected == key)
        try canvas.press(.leftArrow)
        #expect(canvas.selected == key)
        try canvas.press(.rightArrow)
        #expect(canvas.selected == .table(Self.id("orders")))
    }

    // MARK: Other keys

    @Test func returnOpensTheRows() throws {
        let canvas = Canvas(try Self.drawing())
        var opened: [DiagramNodeID] = []
        canvas.view.onTable = { action, id in if action == .openData { opened.append(id) } }
        try canvas.press(.carriageReturn)
        try canvas.press(.downArrow)
        // With Control, it opens the context menu.
        try canvas.press(.carriageReturn, .control)
        try canvas.press(.carriageReturn)
        #expect(opened == [Self.id("orders")])
    }

    /// The root stays: the diagram is about it.
    @Test func deleteTakesATableOffAndReturnAddsTheOtherEndOfAKey() throws {
        let canvas = Canvas(try Self.drawing(Server.shopTables.filter { $0.ref.name != "customers" }))
        var (removed, added) = ([DiagramNodeID](), [DiagramAddition]())
        canvas.view.onRemove = { removed.append($0) }
        canvas.view.onAdd = { added.append($0) }
        canvas.view.select(.table(Self.id("addresses")))
        for key in [NSEvent.SpecialKey.delete, .deleteForward] { try canvas.press(key) }
        try canvas.press(.delete, .command)
        #expect(removed == [Self.id("addresses"), Self.id("addresses")])
        canvas.view.select(.table(canvas.scroll.canvas.drawing!.root!))
        try canvas.press(.delete)
        #expect(removed.count == 2)

        for index in [0, 2] {
            canvas.view.select(.keys([DiagramRelationship.id(of: Server.shopKeys[index])]))
            try canvas.press(.carriageReturn)
        }
        #expect(added == [.tables([TableRef(database: "public", name: "customers")], nextTo: Self.id("addresses"))])
        let button = try #require(elements(of: canvas).first { $0.target == .table(Self.id("addresses")) }?.accessibilityChildren() as? [DiagramElement])
            .first { $0.accessibilityLabel() == "Add customers" }
        #expect(try #require(button).accessibilityPerformPress() && added.count == 2)
    }

    @Test func theMenuOpensAtWhatIsSelected() throws {
        let drawing = try Self.hub(children: 40)
        let canvas = Canvas(drawing)
        let visible = canvas.scroll.contentView.bounds
        #expect(abs(canvas.view.menuPlace.x - visible.midX) < 1)
        try canvas.press(.downArrow)
        #expect(try #require(drawing.rootFrame).contains(canvas.view.menuPlace))
        // Scrolled away by hand.
        canvas.scroll.pan(by: CGVector(dx: 0, dy: -100_000))
        #expect(canvas.scroll.contentView.bounds.insetBy(dx: -1, dy: -1).contains(canvas.view.menuPlace))
    }

    /// In SwiftUI, as in the app. One press, however many tables there are.
    @Test func tabLeavesTheCanvas() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let loader = DiagramLoader(
            .table(Server.object("hub")), session: Server.hub(children: 12).session(), reader: DiagramReader(connections: Server.connections())
        )
        let state = DiagramTabState(loader: loader, database: "shop", driver: .postgres, pasteboard: pasteboard)
        state.load()
        for _ in 0..<150_000 where state.drawing == nil || state.isReading { try await Task.sleep(for: .milliseconds(2)) }
        let host = NSHostingView(rootView: VStack {
            TextField("before", text: .constant(""))
            DiagramTabView(state: state, isProduction: false, isConnectionLost: false, onTable: { _, _ in })
            TextField("after", text: .constant(""))
        })
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        func canvas(in view: NSView) -> DiagramCanvasView? {
            if let canvas = view as? DiagramCanvasView { return canvas }
            for part in view.subviews {
                if let found = canvas(in: part) { return found }
            }
            return nil
        }
        var found = canvas(in: host)
        for _ in 0..<150_000 where found?.drawing == nil {
            try await Task.sleep(for: .milliseconds(2))
            found = canvas(in: host)
        }
        let view = try #require(found)
        for key in [NSEvent.SpecialKey.tab, .backTab] {
            #expect(window.makeFirstResponder(view))
            view.keyDown(with: try Self.event(key, key == .backTab ? .shift : [], in: window))
            #expect(window.firstResponder !== view, "\(key)")
        }
    }

    // MARK: VoiceOver

    private func elements(of canvas: Canvas) throws -> [DiagramElement] {
        try #require(canvas.view.accessibilityChildren() as? [DiagramElement])
    }

    @Test func tablesColumnsAndRelationsAreRead() throws {
        let orders = TableDetail(
            ref: TableRef(database: "public", name: "orders"),
            columns: [true, false].map {
                ColumnInfo(name: $0 ? "id" : "customer_id", declaredType: "integer", isNullable: !$0, defaultValue: nil, isPrimaryKey: $0)
            },
            indexes: [], foreignKeys: [], uniqueKeys: []
        )
        let canvas = Canvas(try Self.drawing([Server.table("customers"), orders], [Server.shopKeys[1]], omitted: 2))
        #expect(canvas.view.accessibilityRole() == .group)
        let elements = try elements(of: canvas)
        #expect(elements.map { $0.accessibilityLabel() } == [
            "customers, table in schema public, 2 columns, 1 relationship",
            "orders, table in schema public, 2 columns, 1 relationship",
            "2 more tables",
            "orders.customer_id references customers.id, optional, many to one",
        ])
        try #require(elements.count == 4)
        #expect(elements[3].accessibilityHelp()?.hasPrefix("A row in orders can refer to one row in customers, or to none.") == true)
        let columns = try #require(elements[1].accessibilityChildren() as? [DiagramElement])
        #expect(columns.map { $0.accessibilityLabel() } == ["id, integer, Primary key", "customer_id, integer, Foreign key, may be NULL"])
        #expect(columns.allSatisfy { $0.accessibilityParent() as AnyObject === elements[1] })
        // The elements stay the same ones while the diagram does.
        #expect(try self.elements(of: canvas)[0] === elements[0])
    }

    /// Where VoiceOver draws its frame, also after a scroll and a zoom.
    @Test func theFramesFollowTheCanvas() throws {
        let drawing = try Self.hub(children: 40)
        let canvas = Canvas(drawing)
        let elements = try elements(of: canvas)
        for zoom in [0.75, 1.5] {
            canvas.scroll.zoom(to: zoom)
            canvas.scroll.pan(by: CGVector(dx: -30, dy: -60))
            for table in [try #require(drawing.root), Self.id("child_7")] {
                let card = try #require(elements.first { $0.target == .table(table) })
                let frame = try #require(drawing.frame(of: table))
                let shown = canvas.window.convertToScreen(canvas.view.convert(frame, to: nil))
                #expect(card.accessibilityFrame() == shown)
                #expect(abs(shown.width - frame.width * zoom) < 0.5)
                let column = try #require((card.accessibilityChildren() as? [DiagramElement])?.first)
                #expect(shown.insetBy(dx: -1, dy: -1).contains(column.accessibilityFrame()))
                #expect(abs(column.accessibilityFrame().height - 22 * zoom) < 0.5)
            }
        }
    }

    @Test func voiceOverSelectsAndOpensCards() throws {
        let canvas = Canvas(try Self.drawing())
        let elements = try elements(of: canvas)
        let addresses = try #require(elements.first { $0.target == .table(Self.id("addresses")) })
        #expect(addresses.accessibilityPerformPress())
        #expect(canvas.selected == addresses.target && addresses.isAccessibilityFocused())
        #expect(canvas.view.accessibilityFocusedUIElement as AnyObject === addresses)
        let line = try #require(elements.last)
        line.setAccessibilityFocused(true)
        #expect(canvas.selected == line.target && !addresses.isAccessibilityFocused())

        #expect(addresses.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilityPerformShowMenu)))
        let parts = try #require(addresses.accessibilityChildren() as? [DiagramElement])
        #expect(!parts[0].isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilityPerformPress)))
        var toggled: [DiagramNodeID] = []
        canvas.view.onToggleColumns = { toggled.append($0) }
        let more = try #require(parts.last)
        #expect(more.accessibilityRole() == .button && more.accessibilityLabel() == "1 more column")
        #expect(more.accessibilityPerformPress())
        #expect(toggled == [Self.id("addresses")])
    }

    /// Otherwise Return would go to the editor or to the other pane.
    @Test func theKeyboardFollowsVoiceOverAndTheMenu() throws {
        let canvas = Canvas(try Self.drawing())
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        canvas.window.contentView?.addSubview(field)
        let elements = try elements(of: canvas)
        let (card, line) = (elements[0], try #require(elements.last))
        let steps: [() -> Void] = [
            { card.setAccessibilityFocused(true) }, { _ = line.accessibilityPerformPress() },
            { canvas.view.menu(for: line.target).performActionForItem(at: 0) },
        ]
        for step in steps {
            #expect(canvas.window.makeFirstResponder(field))
            #expect(!elements.contains { $0.isAccessibilityFocused() })
            step()
            #expect(canvas.window.firstResponder === canvas.view)
            #expect(elements.count { $0.isAccessibilityFocused() } == 1)
        }
    }

    @Test func theDescriptionsAreThereInVietnamese() throws {
        let vi = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj").flatMap(Bundle.init(path:)))
        let model = DiagramModel(details: Server.shopTables, constraints: Server.shopKeys)
        #expect(DiagramText.description(of: model.tables[0], in: model, bundle: vi) == "customers, bảng trong schema public, 2 cột, 2 quan hệ")
        #expect(DiagramText.description(of: model.relationships[1], in: model, bundle: vi)
            == "orders.customer_id tham chiếu customers.id, bắt buộc, nhiều dòng tới một dòng")
    }
}
