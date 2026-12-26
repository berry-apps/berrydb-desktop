import AppKit
import BerryDriverKit
import Testing

@testable import BerryCore
@testable import BerryDiagram
@testable import BerryUI

@MainActor
@Suite("Diagram canvas")
struct DiagramCanvasTests {
    typealias Server = DiagramServer

    private static func drawing(_ tables: [TableDetail], _ keys: [ForeignKeyConstraint], root: String) throws -> DiagramDrawing {
        let model = DiagramModel(details: tables, constraints: keys)
        return try DiagramDrawing(DiagramReading(root: DiagramNodeID(TableRef(database: "public", name: root)), model: model))
    }

    private static func shop() throws -> DiagramDrawing { try drawing(Server.shopTables, Server.shopKeys, root: "orders") }

    private static func star(of count: Int, columns: Int = 2) throws -> DiagramDrawing {
        let children = (1...count).map { "child_\($0)" }
        return try drawing(
            [Server.table("hub", columns: ["id"] + (1...columns).map { "c\($0)" })] + children.map { Server.table($0, columns: ["id", "hub_id"]) },
            children.map { Server.key($0, "hub_id", to: "hub") }, root: "hub"
        )
    }

    /// The canvas in a window that is not on the screen.
    @MainActor
    private struct Canvas {
        let window: NSWindow
        let scroll = DiagramScrollView()

        init(size: CGSize = CGSize(width: 700, height: 460)) {
            window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            scroll.takeOffScrollers()
            scroll.frame = CGRect(origin: .zero, size: size)
            window.contentView?.addSubview(scroll)
        }

        var visible: CGRect { scroll.contentView.bounds }

        /// Presses a key together with ⌘ on the canvas.
        @discardableResult
        func press(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
            ))
            return scroll.canvas.performKeyEquivalent(with: event)
        }

        /// Presses and releases the button at a point of the scene.
        func click(_ point: CGPoint, count: Int = 1) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: scroll.canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1
                ))
                if type == .leftMouseDown { scroll.canvas.mouseDown(with: event) } else { scroll.canvas.mouseUp(with: event) }
            }
        }

        /// Where a point of the scene is in the window.
        func place(of point: CGPoint) -> CGPoint { scroll.canvas.convert(point, to: nil) }
    }

    private func isClose(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 1 }

    // MARK: What is shown first

    @Test func aSmallDiagramOpensAtItsRealSizeInTheMiddle() throws {
        let drawing = try Self.shop()
        let canvas = Canvas(size: CGSize(width: 2_000, height: 1_400))
        canvas.scroll.show(drawing, restoring: nil)
        #expect(canvas.scroll.magnification == 1)
        #expect(isClose(canvas.visible.midX, drawing.scene.size.width / 2))
        #expect(isClose(canvas.visible.midY, drawing.scene.size.height / 2))
    }

    /// In a layer of 40 cards the text would be too small to read.
    @Test func aLargeDiagramOpensAtTheTableInReadableText() throws {
        let drawing = try Self.star(of: 40)
        let canvas = Canvas()
        canvas.scroll.show(drawing, restoring: nil)
        let root = try #require(drawing.rootFrame)
        #expect(canvas.scroll.magnification == 0.75)
        #expect(canvas.visible.contains(root))
        #expect(isClose(canvas.visible.midY, root.midY))
    }

    @Test func aTableTallerThanTheWindowOpensAtItsName() throws {
        let drawing = try Self.star(of: 2, columns: 200)
        let canvas = Canvas()
        canvas.scroll.show(drawing, restoring: nil)
        let root = try #require(drawing.rootFrame)
        #expect(canvas.visible.minY <= root.minY)
        #expect(canvas.visible.minY > root.minY - 60)
    }

    /// Below 35 percent, names are drawn larger than their cards.
    @Test func allOfALargeDiagramHasRoomForTheNamesAtItsEdge() throws {
        let drawing = try Self.star(of: 40)
        let canvas = Canvas(size: CGSize(width: 500, height: 300))
        canvas.scroll.show(drawing, restoring: nil)
        canvas.scroll.zoomToFit()
        let zoom = canvas.scroll.magnification
        #expect(zoom < 0.35)
        let scene = CGRect(origin: .zero, size: drawing.scene.size)
        #expect(canvas.visible.contains(scene))
        #expect(canvas.scroll.canvas.frame.minX * zoom <= -47)
    }

    /// A tab goes to what a search found before its canvas has a size.
    @Test func aCanvasWithoutASizeGoesToATableLater() throws {
        let drawing = try Self.star(of: 40)
        let canvas = Canvas(size: .zero)
        canvas.scroll.show(drawing, restoring: nil)
        let last = try #require(drawing.cards.last)
        canvas.scroll.go(to: .table(last.id))
        canvas.scroll.setFrameSize(CGSize(width: 700, height: 460))
        #expect(canvas.visible.contains(last.frame))
        #expect(canvas.scroll.canvas.aids.selected == .table(last.id))
    }

    /// A path of several keys is shown at the size of the window it gets, not
    /// from so far away as for one without a size.
    @Test func aCanvasWithoutASizeGoesToAPathLater() throws {
        let drawing = try Self.shop()
        let path = DiagramTarget.keys(drawing.model.lines.prefix(2).map(\.id)), size = CGSize(width: 700, height: 460)
        let sized = Canvas(size: size), later = Canvas(size: .zero)
        for canvas in [sized, later] {
            canvas.scroll.show(drawing, restoring: DiagramViewport(zoom: 1, center: .zero))
            canvas.scroll.go(to: path)
        }
        later.scroll.setFrameSize(size)
        #expect(later.scroll.canvas.aids.selected == path)
        #expect(sized.scroll.magnification > DiagramScene.namesOnlyZoom)
        #expect(abs(later.scroll.magnification - sized.scroll.magnification) < 0.01)
    }

    @Test func aSmallCanvasHasNoRoomForAMap() throws {
        let canvas = Canvas(size: CGSize(width: 480, height: 400)), controls = DiagramCanvasControls()
        controls.view = canvas.scroll
        controls.updateVisible()
        #expect(controls.isSmall)
        canvas.scroll.setFrameSize(CGSize(width: 900, height: 400))
        controls.updateVisible()
        #expect(!controls.isSmall)
        canvas.scroll.setFrameSize(CGSize(width: 900, height: 200))
        controls.updateVisible()
        #expect(controls.isSmall)
    }

    // MARK: Moving

    @Test func theDiagramFollowsTheWindowUntilAPersonZooms() throws {
        let drawing = try Self.shop()
        let canvas = Canvas(size: CGSize(width: 500, height: 400))
        canvas.scroll.show(drawing, restoring: nil)
        let first = canvas.scroll.magnification
        canvas.scroll.setFrameSize(CGSize(width: 1_800, height: 1_200))
        #expect(canvas.scroll.magnification > first)

        canvas.scroll.zoom(to: 0.8, around: CGPoint(x: 100, y: 100))
        let center = CGPoint(x: canvas.visible.midX, y: canvas.visible.midY)
        canvas.scroll.setFrameSize(CGSize(width: 900, height: 700))
        #expect(canvas.scroll.magnification == 0.8)
        let limits = DiagramViewport.margin(at: 0.8)
        #expect(limits == DiagramPicture.margin)
        #expect(isClose(canvas.visible.midX, center.x) || canvas.visible.width >= canvas.scroll.canvas.frame.width)
    }

    /// Two fingers on a trackpad start a scroll also where there is nothing to
    /// scroll to.
    @Test func aScrollThatMovesNothingLeavesTheDiagramFittedToTheWindow() throws {
        let canvas = Canvas()
        canvas.scroll.show(try Self.shop(), restoring: nil)
        let first = canvas.scroll.magnification
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: canvas.scroll)
        canvas.scroll.setFrameSize(CGSize(width: 1_800, height: 1_200))
        #expect(canvas.scroll.magnification > first)
    }

    @Test func aTabThatIsShownAgainIsWhereItWasLeft() async throws {
        let drawing = try Self.star(of: 40)
        let canvas = Canvas()
        var left: DiagramViewport?
        canvas.scroll.onViewport = { viewport, _ in left = viewport }
        canvas.scroll.show(drawing, restoring: nil)
        canvas.scroll.zoom(to: 1.5)
        canvas.scroll.pan(by: CGVector(dx: -60, dy: -90))
        try await Server.wait {
            left.map { isClose($0.center.x, canvas.visible.midX) && isClose($0.center.y, canvas.visible.midY) } ?? false
        }
        let visible = canvas.visible

        // SwiftUI makes the view first and gives it its size later.
        let again = Canvas(size: CGSize(width: 700, height: 460))
        again.scroll.setFrameSize(.zero)
        try #require(left != nil)
        again.scroll.show(drawing, restoring: left)
        again.scroll.setFrameSize(CGSize(width: 700, height: 460))
        #expect(again.scroll.magnification == 1.5)
        #expect(isClose(again.visible.midX, visible.midX))
        #expect(isClose(again.visible.midY, visible.midY))
    }

    @Test func draggingMovesTheDiagramWithThePointer() throws {
        let drawing = try Self.star(of: 40)
        let canvas = Canvas()
        canvas.scroll.show(drawing, restoring: nil)
        let before = canvas.visible.origin
        func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: canvas.window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        canvas.scroll.canvas.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 300, y: 300)))
        canvas.scroll.canvas.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: 300, y: 345)))
        canvas.scroll.canvas.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 300, y: 345)))
        #expect(isClose(canvas.visible.minY, before.y + 45 / 0.75))
    }

    /// A hand that clicks a trackpad often slips a little.
    @Test func aClickThatSlipsStillSelects() throws {
        let (canvas, line) = try shopCanvas()
        let view = canvas.scroll.canvas
        func event(_ type: NSEvent.EventType, _ distance: CGFloat) throws -> NSEvent {
            let place = canvas.place(of: line)
            return try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: place.x + distance, y: place.y), modifierFlags: [], timestamp: 0,
                windowNumber: canvas.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        for (distance, selected) in [(CGFloat(30), DiagramTarget?.none), (2, .keys([Self.ordersKey]))] {
            view.mouseDown(with: try event(.leftMouseDown, 0))
            view.mouseDragged(with: try event(.leftMouseDragged, distance))
            view.mouseUp(with: try event(.leftMouseUp, distance))
            #expect(view.aids.selected == selected)
        }
    }

    // MARK: Keys

    @Test func theZoomKeysWorkOnlyWithFocus() throws {
        let canvas = Canvas(size: CGSize(width: 2_000, height: 1_400))
        canvas.scroll.show(try Self.shop(), restoring: nil)
        #expect(try !canvas.press("+"))
        #expect(canvas.scroll.magnification == 1)

        canvas.window.makeFirstResponder(canvas.scroll.canvas)
        #expect(try canvas.press("="))
        #expect(canvas.scroll.magnification == 1.25)
        try canvas.press("+", [.command, .shift])
        #expect(canvas.scroll.magnification == 1.5625)
        try canvas.press("-")
        #expect(canvas.scroll.magnification == 1.25)
        try canvas.press("0")
        #expect(canvas.scroll.magnification == 1)
        for _ in 0..<20 { try canvas.press("=") }
        #expect(canvas.scroll.magnification == 3)
        try canvas.press("9")
        #expect(canvas.scroll.magnification == 1)
        // Left to the menu.
        #expect(try !canvas.press("c"))
    }

    @Test func theCanvasTakesTheKeyboardOnceItIsInAWindow() async throws {
        let scroll = DiagramScrollView()
        scroll.canvas.takeFocus()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        try await Server.wait { window.firstResponder === scroll.canvas }
    }

    // MARK: Pointing and selecting

    private static let orders = id("orders")
    private static func id(_ name: String) -> DiagramNodeID { DiagramNodeID(TableRef(database: "public", name: name)) }
    private static let ordersKey = DiagramRelationship.id(of: Server.shopKeys[1])

    /// The canvas with the diagram of `orders`, and where the line of its key
    /// to `customers` starts at `orders`.
    private func shopCanvas() throws -> (canvas: Canvas, line: CGPoint) {
        let canvas = Canvas(size: CGSize(width: 2_000, height: 1_400))
        let drawing = try Self.shop()
        canvas.scroll.show(drawing, restoring: nil)
        let mark = try #require(drawing.scene.links[Self.ordersKey]?.line?.marks.first { if case .child = $0.kind { true } else { false } })
        return (canvas, CGPoint(x: mark.point.x + 6 * mark.direction, y: mark.point.y))
    }

    @Test func thePointerLightsALineAndThenSaysWhatItMeans() async throws {
        let (canvas, line) = try shopCanvas()
        var notes: [PlacedDiagramNote?] = []
        canvas.scroll.canvas.onNote = { notes.append($0) }
        canvas.scroll.canvas.point(at: line)
        #expect(canvas.scroll.canvas.aids.pointed == .keys([Self.ordersKey]))
        try await Server.wait { !notes.isEmpty }
        let note = try #require(notes.first ?? nil)
        #expect(note.text.title == "orders.customer_id → customers.id")
        #expect(note.place == canvas.scroll.canvas.convert(line, to: canvas.scroll))

        // Scrolling puts something else under the pointer.
        canvas.scroll.zoom(to: 2)
        #expect(canvas.scroll.canvas.aids.pointed == nil)
        try await Server.wait { notes.count >= 2 }
        #expect(notes.count == 2 && notes[1] == nil)
    }

    /// A pass of the layout puts the diagram on whole pixels.
    @Test(arguments: [CGFloat(0.5), 1, 2])
    func aMoveOfLessThanAPointLeavesWhatIsPointedAt(zoom: CGFloat) throws {
        let canvas = Canvas(size: CGSize(width: 300, height: 200))
        canvas.scroll.show(try Self.shop(), restoring: nil)
        canvas.scroll.zoom(to: zoom)
        let view = canvas.scroll.canvas
        let line = try #require(view.drawing?.scene.place(ofKey: Self.ordersKey)?.start)
        view.point(at: line)
        let pointed = try #require(view.aids.pointed)
        let start = canvas.visible.origin
        func scroll(by distance: CGFloat) {
            canvas.scroll.contentView.scroll(to: CGPoint(x: start.x + distance / zoom, y: start.y))
        }
        scroll(by: 0.4)
        #expect(canvas.visible.origin != start)
        #expect(view.aids.pointed == pointed)
        scroll(by: 0.8)
        #expect(view.aids.pointed == pointed)
        // Small steps add up.
        scroll(by: 1.2)
        #expect(view.aids.pointed == nil)

        // Another drawing at the same place.
        view.point(at: line)
        #expect(view.aids.pointed == pointed)
        canvas.scroll.show(try Self.shop(), restoring: nil)
        #expect(view.aids.pointed == nil)
    }

    /// Also when its tab is left with the keyboard: the next diagram of the
    /// pane is shown with the same note view.
    @Test func aNoteEndsWithAClickElsewhereAndWithItsCanvas() async throws {
        let (canvas, _) = try shopCanvas()
        let view = canvas.scroll.canvas
        var notes: [DiagramNote?] = []
        view.onNote = { notes.append($0?.text) }
        func waitForNotes(_ count: Int) async throws {
            try await Server.wait { notes.count >= count }
            try #require(notes.count == count)
        }
        view.go(to: .keys([Self.ordersKey]))
        try await waitForNotes(1)
        try canvas.click(CGPoint(x: -20, y: -20))
        try await waitForNotes(2)
        view.go(to: .keys([Self.ordersKey]))
        try await waitForNotes(3)
        canvas.scroll.removeFromSuperview()
        try await waitForNotes(4)
        #expect(notes.map { $0 == nil } == [false, true, false, true])
    }

    @Test func aClickSelectsUntilOneBesideItOrEscape() throws {
        let (canvas, line) = try shopCanvas()
        let view = canvas.scroll.canvas
        var selected: [DiagramTarget?] = []
        view.onSelect = { selected.append($0) }
        let frame = try #require(view.drawing?.frame(of: Self.orders))
        try canvas.click(CGPoint(x: frame.midX, y: frame.minY + 10))
        try canvas.click(line)
        try canvas.click(CGPoint(x: -20, y: -20))
        try canvas.click(line)
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: canvas.window.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))
        view.keyDown(with: escape)
        #expect(selected == [.table(Self.orders), .keys([Self.ordersKey]), nil, .keys([Self.ordersKey]), nil])
    }

    /// A new drawing of the same tables, such as after a reload, and a tab
    /// that is opened again.
    @Test func theSelectionStaysWithItsTable() throws {
        let (canvas, _) = try shopCanvas()
        let view = canvas.scroll.canvas
        view.select(.table(Self.orders))
        canvas.scroll.show(try Self.shop(), restoring: nil)
        #expect(view.aids.selected == .table(Self.orders))
        canvas.scroll.show(try Self.star(of: 2), restoring: nil)
        #expect(view.aids.selected == nil)

        let again = Canvas()
        again.scroll.show(try Self.shop(), restoring: nil, selecting: .table(Self.orders))
        #expect(again.scroll.canvas.aids.selected == .table(Self.orders))
    }

    // MARK: Columns

    /// The reader looks at the card that was clicked, so it is the one that
    /// must not move, also in a diagram that was fitted to the window.
    @Test func aCardThatIsOpenedOrFoldedStaysUnderThePointer() throws {
        let hub = Self.id("hub")
        let model = DiagramModel(
            details: [Server.table("hub", columns: ["id"] + (1...199).map { "c\($0)" }), Server.table("child", columns: ["id", "hub_id"])],
            constraints: [Server.key("child", "hub_id", to: "hub")]
        )
        let reading = DiagramReading(root: hub, model: model)
        let folded = try DiagramDrawing(reading)
        let canvas = Canvas()
        canvas.scroll.show(folded, restoring: nil)
        var toggled: [DiagramNodeID] = []
        canvas.scroll.canvas.onToggleColumns = { toggled.append($0) }
        func click(_ drawing: DiagramDrawing) throws -> CGPoint {
            let frame = try #require(drawing.frame(of: hub))
            let line = CGPoint(x: frame.midX, y: frame.maxY - 8)
            canvas.scroll.reveal(CGRect(origin: line, size: .zero))
            let place = canvas.place(of: line)
            try canvas.click(line)
            // The second click of two does not open the rows of the table.
            try canvas.click(line, count: 2)
            return place
        }
        var opened = 0
        canvas.scroll.canvas.onTable = { _, _ in opened += 1 }

        _ = try click(folded)
        let top = canvas.place(of: try #require(folded.frame(of: hub)).origin)
        let open = try DiagramDrawing(reading, expanded: [hub], after: folded, anchor: hub)
        let before = canvas.place(of: CGPoint(x: 0, y: try #require(folded.frame(of: hub)).maxY))
        canvas.scroll.show(open, restoring: nil)
        // Its name is above the window, so the line that was clicked stays.
        #expect(top.y > 460)
        #expect(isClose(canvas.place(of: CGPoint(x: 0, y: try #require(open.frame(of: hub)).maxY)).y, before.y))

        let place = try click(open)
        let again = try DiagramDrawing(reading, after: open, anchor: hub)
        canvas.scroll.show(again, restoring: nil)
        let frame = try #require(again.frame(of: hub))
        #expect(isClose(canvas.place(of: CGPoint(x: frame.midX, y: frame.maxY - 8)).y, place.y))
        #expect(toggled == [hub, hub] && opened == 0)
    }

    // MARK: Menu

    @Test func eachPartOfTheDiagramHasItsCommands() throws {
        let (canvas, _) = try shopCanvas()
        let view = canvas.scroll.canvas
        func titles(_ target: DiagramTarget?) -> [String] { view.menu(for: target).items.filter { !$0.isSeparatorItem }.map(\.title) }
        // The diagram of the root is this one.
        #expect(titles(.table(Self.orders)) == [
            "Open Data", "Add Tables It Refers To", "Add Tables That Refer to It", "Show Path To…", "Copy Name", "Show DDL",
        ])
        #expect(titles(.table(Self.id("addresses"))) == [
            "Open Data", "Open Diagram", "Show All Columns", "Add Tables It Refers To", "Add Tables That Refer to It",
            "Remove from Diagram", "Show Path To…", "Copy Name", "Show DDL",
        ])
        #expect(titles(.keys([Self.ordersKey])) == ["Go to orders", "Go to customers"])

        var actions: [DiagramTableAction] = []
        view.onTable = { action, id in
            #expect(id == Self.id("addresses"))
            actions.append(action)
        }
        var toggled = 0
        view.onToggleColumns = { _ in toggled += 1 }
        let menu = view.menu(for: .table(Self.id("addresses")))
        for index in [0, 1, 2, 10] { menu.performActionForItem(at: index) }
        #expect(actions == [.openData, .openDiagram, .showDDL] && toggled == 1)

        view.menu(for: .keys([Self.ordersKey])).performActionForItem(at: 1)
        #expect(view.aids.selected == .table(Self.id("customers")))
    }

    /// `orders` with everything but `customers`, and two more that are only
    /// counted.
    @Test func whatIsNotOnTheDiagramCanBeAddedFromWhereItIsMissing() throws {
        let customers = TableRef(database: "public", name: "customers")
        let more = ["a", "b"].map { TableRef(database: "public", name: $0) }
        var reading = DiagramReading(
            root: Self.orders, model: DiagramModel(details: Server.shopTables.filter { $0.ref != customers }, constraints: Server.shopKeys)
        )
        reading.omittedTables = more
        let canvas = Canvas(size: CGSize(width: 2_000, height: 1_400))
        canvas.scroll.show(try DiagramDrawing(reading), restoring: nil)
        let (view, drawing) = (canvas.scroll.canvas, try #require(canvas.scroll.canvas.drawing))
        let key = view.menu(for: .keys([Self.ordersKey]))
        try #require(key.items.map(\.title) == ["Go to orders", "Add customers"])
        // Nothing can be read, so nothing is offered.
        #expect(!key.items[1].isEnabled)
        #expect(view.menu(for: .table(Self.id("addresses"))).items.first { $0.title == "Remove from Diagram" }?.isEnabled == false)

        var added: [DiagramAddition] = []
        view.onAdd = { added.append($0) }
        let end = try #require(drawing.scene.openEnds(of: Self.orders).first).area
        try canvas.click(CGPoint(x: end.midX, y: end.midY))
        view.menu(for: .keys([Self.ordersKey])).performActionForItem(at: 1)
        let menu = view.menu(for: .table(Self.orders))
        func perform(_ title: String) throws { menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == title })) }
        try perform("Add Tables It Refers To")
        try perform("Add Tables That Refer to It")
        let list = try #require(menu.items.first { $0.title == "2 more tables" }?.submenu)
        #expect(list.items.map(\.title) == ["a", "b"])
        list.performActionForItem(at: 1)
        let parent = DiagramAddition.tables([customers], nextTo: Self.orders)
        #expect(added == [parent, parent, parent, .children(of: Self.orders), .tables([more[1]], nextTo: Self.orders)])
        #expect(view.menu(for: .table(Self.id("products"))).items.first { $0.title == "Add Tables It Refers To" }?.isEnabled == false)
    }

    /// The table it was added to is where it was on the screen, also where
    /// all of them have room. The new one is selected and shown.
    @Test(arguments: [CGSize(width: 300, height: 120), CGSize(width: 1_400, height: 900)])
    func anAddedTableIsShownWithoutMovingTheOther(size: CGSize) throws {
        func reading(_ names: Set<String>) -> DiagramReading {
            DiagramReading(root: Self.orders, model: DiagramModel(details: Server.shopTables.filter { names.contains($0.ref.name) }, constraints: Server.shopKeys))
        }
        let before = try DiagramDrawing(reading(["orders", "order_items"]))
        let (items, all) = (Self.id("order_items"), reading(["orders", "order_items", "products"]))
        let canvas = Canvas(size: size)
        canvas.scroll.show(before, restoring: nil)
        canvas.scroll.reveal(try #require(before.frame(of: items)))
        let place = canvas.place(of: try #require(before.frame(of: items)).origin)
        let still = try DiagramDrawing(all, after: before, anchor: items)
        canvas.scroll.show(still, restoring: nil)
        let now = canvas.place(of: try #require(still.frame(of: items)).origin)
        #expect(isClose(now.x, place.x) && isClose(now.y, place.y))

        let after = try DiagramDrawing(all, after: still, anchor: items, focus: .table(Self.id("products")))
        canvas.scroll.show(after, restoring: nil)
        #expect(canvas.scroll.canvas.aids.selected == .table(Self.id("products")))
        #expect(canvas.visible.contains(try #require(after.frame(of: Self.id("products"))).origin))

        // In a window with hardly more room than they need, all are shown.
        let whole = canvas.scroll.canvas.frame.size
        let tight = Canvas(size: CGSize(width: whole.width + 4, height: whole.height + 4))
        tight.scroll.show(before, restoring: nil)
        tight.scroll.show(after, restoring: nil)
        #expect(tight.visible.insetBy(dx: -1, dy: -1).contains(tight.scroll.canvas.frame))
        // Read again or fitted, a small diagram is in the middle.
        let again = try DiagramDrawing(all, after: after)
        for isFitted in [false, true] {
            if isFitted { tight.scroll.zoomToFit() } else { tight.scroll.show(again, restoring: nil) }
            #expect(isClose(tight.visible.midX, tight.scroll.canvas.frame.midX) && isClose(tight.visible.midY, tight.scroll.canvas.frame.midY))
        }
    }

    @Test func goingToATableScrollsToIt() throws {
        let drawing = try Self.star(of: 40)
        let canvas = Canvas()
        canvas.scroll.show(drawing, restoring: nil)
        let far = try #require(drawing.cards.filter { !canvas.visible.intersects($0.frame) }.first)
        let key = try #require(drawing.model.relationships.first { $0.child == far.id })
        canvas.scroll.canvas.menu(for: .keys([key.id])).performActionForItem(at: 0)
        #expect(canvas.visible.contains(far.frame))
        // A change of the window's size does not go back.
        canvas.scroll.setFrameSize(CGSize(width: 690, height: 450))
        #expect(canvas.visible.intersects(far.frame))
    }

    @Test func theNoteStaysInTheWindow() {
        let (size, space) = (CGSize(width: 200, height: 80), CGSize(width: 400, height: 300))
        func origin(_ x: CGFloat, _ y: CGFloat) -> CGPoint { BesidePointer.origin(of: size, beside: CGPoint(x: x, y: y), line: .null, rows: [], in: space) }
        #expect(origin(100, 100) == CGPoint(x: 108, y: 120))
        #expect(origin(390, 280) == CGPoint(x: 192, y: 180))
        #expect(origin(-30, 10).x == 8)
        // No room above it or below.
        #expect(BesidePointer.origin(of: size, beside: CGPoint(x: 100, y: 50), line: .null, rows: [], in: CGSize(width: 400, height: 90)) == CGPoint(x: 108, y: 70))
    }

    @Test func theNoteLeavesItsLineUncovered() {
        let size = CGSize(width: 200, height: 80)
        func origin(_ pointer: CGPoint, _ line: CGRect, _ space: CGSize, rows: [CGRect] = []) -> CGPoint {
            BesidePointer.origin(of: size, beside: pointer, line: line, rows: rows, in: space)
        }
        // The line runs down from the pointer: beside it.
        let down = CGRect(x: 290, y: 90, width: 20, height: 150)
        #expect(origin(CGPoint(x: 300, y: 100), down, CGSize(width: 600, height: 400)) == CGPoint(x: 318, y: 120))
        #expect(origin(CGPoint(x: 300, y: 100), down, CGSize(width: 420, height: 400)) == CGPoint(x: 82, y: 120))
        // There it would cover the row at the other end: below the line.
        #expect(origin(CGPoint(x: 300, y: 100), down, CGSize(width: 420, height: 400), rows: [CGRect(x: 90, y: 130, width: 190, height: 22)])
            == CGPoint(x: 212, y: 248))
        // In a narrow pane it runs up from the pointer, which is near the end.
        #expect(origin(CGPoint(x: 100, y: 240), CGRect(x: 90, y: 100, width: 20, height: 150), CGSize(width: 220, height: 300))
            == CGPoint(x: 12, y: 12))
        // It fills the pane: beside the pointer all the same.
        #expect(origin(CGPoint(x: 100, y: 100), CGRect(x: 0, y: 0, width: 400, height: 300), CGSize(width: 400, height: 300))
            == CGPoint(x: 108, y: 120))
    }

    // MARK: Changing the tables

    /// What a canvas asks for, in the order it did.
    private final class Asked {
        var commands: [DiagramSchemaCommand] = []
    }

    private func editing(_ asked: Asked, refusal: String? = nil, edits: SchemaEdits? = nil) -> DiagramSchemaEditing {
        let server = Server(tables: Server.shopTables, keys: Server.shopKeys)
        let loader = DiagramLoader(
            .table(Server.object("orders")), session: server.session(), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
        )
        let state = DiagramTabState(loader: loader, database: "shop", driver: .postgres, pasteboard: .withUniqueName())
        return DiagramSchemaEditing(perform: { asked.commands.append($0) }, refusal: refusal, steps: DiagramUndo(state: state, edits: edits))
    }

    /// A table is dropped by a command of its own, which says so.
    @Test func everyChangeOfATableIsInItsMenu() throws {
        let (canvas, _) = try shopCanvas(), asked = Asked()
        let view = canvas.scroll.canvas
        #expect(!view.menu(for: .table(Self.orders)).items.contains { $0.title == "Edit Table…" })
        view.schema = editing(asked)
        let menu = view.menu(for: .table(Self.orders))
        for title in ["Edit Table…", "Rename Table…", "Add Column…", "New Foreign Key…", "Remove Table from Database"] {
            let item = try #require(menu.items.first { $0.title == title })
            #expect(item.isEnabled)
            _ = item.target?.perform(item.action)
        }
        #expect(asked.commands == [
            .editTable(Self.orders), .renameTable(Self.orders), .addColumn(Self.orders),
            .addKey(from: Self.orders, column: nil, to: nil, referencedColumn: nil), .removeTable(Self.orders),
        ])
        let columns = try #require(menu.items.first { $0.title == "Edit Column" }?.submenu)
        #expect(columns.items.map(\.title) == ["id", "customer_id", "address_id", "status", "total"])
        #expect(view.menu(for: .keys([Self.ordersKey])).items.contains { $0.title == "Edit Foreign Key…" && $0.isEnabled })
        #expect(view.menu(for: nil).items.contains { $0.title == "New Table…" && $0.isEnabled })
    }

    @Test func theMenuSaysWhyNothingCanBeChanged() throws {
        let (canvas, _) = try shopCanvas(), asked = Asked()
        let view = canvas.scroll.canvas
        view.schema = editing(asked, refusal: "because")
        let menu = view.menu(for: .table(Self.orders))
        #expect(menu.items.contains { $0.title == "because" && !$0.isEnabled })
        #expect(menu.items.contains { $0.title == "Edit Table…" && !$0.isEnabled })
    }

    @Test func aLineFromOneColumnToAnotherAsksForAKey() throws {
        let (canvas, _) = try shopCanvas(), asked = Asked()
        let view = canvas.scroll.canvas
        view.schema = editing(asked)
        let scene = try #require(view.drawing?.scene)
        let from = try #require(scene.lines(of: Self.orders).columns.first { $0.name == "status" }?.area)
        let to = try #require(scene.lines(of: Self.id("customers")).columns.first { $0.name == "id" }?.area)
        func drag(from start: CGPoint, to end: CGPoint) throws {
            for (type, point) in [(NSEvent.EventType.leftMouseDown, start), (.leftMouseDragged, end), (.leftMouseUp, end)] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: canvas.place(of: point), modifierFlags: [], timestamp: 0, windowNumber: canvas.window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ))
                switch type {
                case .leftMouseDown: view.mouseDown(with: event)
                case .leftMouseDragged: view.mouseDragged(with: event)
                default: view.mouseUp(with: event)
                }
            }
        }
        let end = CGPoint(x: to.midX, y: to.midY)
        try drag(from: CGPoint(x: from.minX + 4, y: from.midY), to: end)
        #expect(asked.commands == [.addKey(from: Self.orders, column: "status", to: Self.id("customers"), referencedColumn: "id")])
        #expect(view.keyDrag == nil)

        // From the middle of a row the diagram moves, and a line that ends
        // nowhere makes nothing.
        #expect(view.keyStart(at: CGPoint(x: from.midX, y: from.midY)) == nil)
        try drag(from: CGPoint(x: from.minX + 4, y: from.midY), to: CGPoint(x: from.minX - 12, y: from.midY))
        #expect(asked.commands.count == 1)
        view.schema = editing(asked, refusal: "because")
        #expect(view.keyStart(at: CGPoint(x: from.minX + 4, y: from.midY)) == nil)
    }

    /// Also on a diagram that is not kept, where no table can be moved.
    @Test func theKeysTakeBackWhatIsPlanned() throws {
        let edits = SchemaEdits(database: nil, driver: .postgres)
        let draft = edits.take(TableDesign(name: "orders", columns: [ColumnDesign(name: "id")]))
        edits.change { $0 = $0.renaming(table: draft.id, to: "sales", from: $1) }
        let (canvas, _) = try shopCanvas()
        canvas.scroll.canvas.schema = editing(Asked(), edits: edits)
        canvas.window.makeFirstResponder(canvas.scroll.canvas)
        #expect(try canvas.press("z"))
        #expect(draft.design.name == "orders")
        #expect(try canvas.press("z", [.command, .shift]))
        #expect(draft.design.name == "sales")
    }

    /// The menu offers every format, and the keys copy the picture.
    @Test func copyIsOfferedForAFinishedDiagramOnly() throws {
        // A menu sends its actions through the application.
        _ = NSApplication.shared
        let canvas = DiagramCanvasView()
        let keys = NSMenuItem(title: "", action: #selector(DiagramCanvasView.copy(_:)), keyEquivalent: "c")
        let click = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
            clickCount: 1, pressure: 1
        ))
        var menu = try #require(canvas.menu(for: click))
        #expect(menu.items.map(\.title) == ["Copy as Picture", "Copy as Mermaid", "Copy as DBML", "Export…", "Print…", "", "Zoom to Fit", "Show Likely Relationships", "Reload"])
        #expect(menu.items.allSatisfy { !$0.isEnabled || $0.isSeparatorItem })
        #expect(!canvas.validateUserInterfaceItem(keys))

        var copied: [DiagramCopyFormat] = []
        canvas.onCopy = { copied.append($0) }
        var exports = 0
        canvas.onExport = { exports += 1 }
        var prints = 0
        canvas.onPrint = { prints += 1 }
        var reloads = 0
        canvas.onReload = { reloads += 1 }
        menu = try #require(canvas.menu(for: click))
        for index in menu.items.indices where menu.items[index].isEnabled && !menu.items[index].isSeparatorItem {
            menu.performActionForItem(at: index)
        }
        #expect(reloads == 1 && exports == 1 && prints == 1)
        #expect(canvas.validateUserInterfaceItem(keys))
        canvas.copy(nil)
        #expect(copied == [.picture, .mermaid, .dbml, .picture])
    }
}
