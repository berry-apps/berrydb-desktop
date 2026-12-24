import AppKit
import BerryDiagram
import BerryDriverKit
import Testing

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
        let visible = canvas.visible
        for _ in 0..<50 where left?.center != CGPoint(x: visible.midX, y: visible.midY) { try await Task.sleep(for: .milliseconds(2)) }

        // SwiftUI makes the view first and gives it its size later.
        let again = Canvas(size: CGSize(width: 700, height: 460))
        again.scroll.setFrameSize(.zero)
        again.scroll.show(drawing, restoring: try #require(left))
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
        for _ in 0..<100 where window.firstResponder !== scroll.canvas { try await Task.sleep(for: .milliseconds(2)) }
        #expect(window.firstResponder === scroll.canvas)
    }

    /// The menu offers every format, and the keys copy the picture.
    @Test func copyIsOfferedForAFinishedDiagramOnly() throws {
        let canvas = DiagramCanvasView()
        let keys = NSMenuItem(title: "", action: #selector(DiagramCanvasView.copy(_:)), keyEquivalent: "c")
        let click = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
            clickCount: 1, pressure: 1
        ))
        let menu = try #require(canvas.menu(for: click))
        #expect(menu.items.map(\.title) == ["Copy as Picture", "Copy as Mermaid", "Copy as DBML"])
        menu.update()
        #expect(menu.items.allSatisfy { !$0.isEnabled })
        #expect(!canvas.validateUserInterfaceItem(keys))

        var copied: [DiagramCopyFormat] = []
        canvas.onCopy = { copied.append($0) }
        menu.update()
        for index in menu.items.indices { menu.performActionForItem(at: index) }
        #expect(canvas.validateUserInterfaceItem(keys))
        canvas.copy(nil)
        #expect(copied == [.picture, .mermaid, .dbml, .picture])
    }
}
