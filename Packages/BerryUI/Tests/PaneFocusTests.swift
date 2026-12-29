import AppKit
import BerryDriverKit
import BerryDriverSQLite
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Which pane the commands work on, with the panes of the workspace, a real
/// editor and real grids in a window.
@MainActor
@Suite("Focused pane", .serialized, .oneKeyboard)
struct PaneFocusTests {
    @MainActor
    private struct Desk {
        let vm: WorkspaceViewModel
        let workspace: WorkspaceView
        let window: NSWindow

        func views<V: NSView>(_ type: V.Type, in view: NSView? = nil) -> [V] {
            guard let view = view ?? window.contentView else { return [] }
            return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }

        /// The one whose middle is in the pane at `index` of two.
        func view<V: NSView>(_ type: V.Type, inPane index: Int) -> V? {
            let middle = window.frame.width / 2
            return views(type).first { ($0.shownRectInWindow.midX > middle) == (index == 1) }
        }

        /// - Parameter next: What waits behind the click when the app was busy.
        func click(_ view: NSView, at point: CGPoint, next: @escaping @MainActor () -> Void = {}) throws {
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(
                    with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ))
            }
            let down = try event(.leftMouseDown), up = try event(.leftMouseUp)
            // A grid follows the mouse until it is let go, and AppKit then
            // stops the run loop. That has to be one of its own, or the
            // process of the tests ends.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
                MainActor.assumeIsolated {
                    NSApplication.shared.postEvent(up, atStart: true)
                    // The tests are never the app in front, whose first click
                    // only a view that asks for it gets.
                    if view.acceptsFirstMouse(for: down) { window.sendEvent(down) } else { view.mouseDown(with: down) }
                    window.sendEvent(up)
                    next()
                }
            }
            for _ in 0..<5 { CFRunLoopRunInMode(.defaultMode, 0.05, false) }
        }

        /// ⌘R as the app delivers it: the window first, then the Query menu.
        /// Nobody is so fast that the last change is not drawn yet.
        func pressCommandR() async throws {
            func isDrawn() -> Bool {
                zip([0, 1], vm.groups).allSatisfy { index, group in
                    view(PaneKeyboard.PaneView.self, inPane: index)?.looksFocused == (group.id == vm.focusedGroupID)
                }
            }
            try await wait("The focused pane is drawn as focused", until: isDrawn)
            window.contentView?.layoutSubtreeIfNeeded()
            sendCommandR(to: workspace.menuActions)
        }

        /// Whether a view of the window took the key, rather than the menu.
        @discardableResult
        func sendCommandR(to menu: WorkspaceMenuActions) -> Bool {
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "r", charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15
            ) else { return false }
            if window.performKeyEquivalent(with: event) { return true }
            if menu.focusedTabIsQueryable { menu.runAll() }
            return false
        }
    }

    /// Two panes side by side: `first`, and to the right of it `second`.
    private func withPanes(_ first: Pane, _ second: Pane, _ body: (Desk) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PaneFocusTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.openSampleDatabase(dataDirectory: folder)
        defer { vm.disconnect() }
        for pane in [first, second] {
            switch pane {
            case .table(let name): vm.select(try #require(vm.objects.first { $0.name == name }))
            case .diagram(let name): vm.openDiagram(of: try #require(vm.objects.first { $0.name == name }))
            case .editor: vm.newEditorTab(text: "SELECT 1")
            }
        }
        let group = try #require(vm.groups.first)
        vm.dropTab("\(group.id)::\(try #require(vm.activeTabID))", onto: group.id, zone: .right)

        let (workspace, window) = try WorkspacePanes.open(vm)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        let desk = Desk(vm: vm, workspace: workspace, window: window)
        try await wait("The rows and the cards are there") {
            window.contentView?.layoutSubtreeIfNeeded()
            return vm.tabs.allSatisfy { tab in
                switch tab {
                case .table(let state): state.buffer.rowCount > 0 && desk.views(NSTableView.self).contains { $0.numberOfRows > 0 }
                case .diagram(let state): state.reading != nil
                default: true
                }
            }
        }
        try await body(desk)
    }

    private enum Pane { case table(String), diagram(String), editor }

    private func table(_ index: Int, in desk: Desk) throws -> TableTabState {
        guard case .table(let state)? = desk.vm.tabs[index] as WorkspaceTab? else { throw DriverError.notConnected }
        // Reloading takes over what is typed, which tells that it ran.
        state.filterClause = "1 = 1"
        return state
    }

    private func editor(_ index: Int, in desk: Desk) throws -> EditorDocument {
        guard case .editor(let document) = desk.vm.tabs[index] else { throw DriverError.notConnected }
        return document
    }

    @Test func aClickOnARowTakesCommandRFromTheEditorBesideIt() async throws {
        try await withPanes(.table("orders"), .editor) { desk in
            let table = try table(0, in: desk), document = try editor(1, in: desk)
            let text = try #require(desk.view(RunnableTextView.self, inPane: 1))
            desk.window.makeFirstResponder(text)
            try await wait("The editor's pane is focused") { desk.vm.focusedGroupID == desk.vm.groups[1].id }

            let grid = try #require(desk.view(GridTableView.self, inPane: 0))
            // Return then opens the cell that was clicked.
            let column = try #require(grid.columnIndexes(in: grid.visibleRect).dropFirst().first)
            try desk.click(grid, at: CGPoint(x: grid.rect(ofColumn: column).midX, y: grid.rect(ofRow: 1).midY))
            #expect(grid.lastColumn == column)
            #expect(grid.selectedRow == 1)
            #expect(desk.window.firstResponder === grid)
            try await wait("The table's pane is focused") { desk.vm.focusedGroupID == desk.vm.groups[0].id }
            try await desk.pressCommandR()
            #expect(table.loadedFilter == "1 = 1")
            #expect(document.results.isEmpty && !document.isRunning)
        }
    }

    /// It has a column and no row, and Return keeps opening the cell that was
    /// clicked.
    @Test func aClickOnAHeaderSortsAndLeavesTheColumnOfReturn() async throws {
        try await withPanes(.table("orders"), .editor) { desk in
            let state = try table(0, in: desk)
            let grid = try #require(desk.view(GridTableView.self, inPane: 0))
            let column = try #require(grid.columnIndexes(in: grid.visibleRect).dropFirst().first)
            try desk.click(grid, at: CGPoint(x: grid.rect(ofColumn: column).midX, y: grid.rect(ofRow: 1).midY))
            #expect(grid.lastColumn == column)
            let header = try #require(grid.headerView)
            try desk.click(header, at: CGPoint(x: header.headerRect(ofColumn: 0).midX, y: header.bounds.midY))
            try await wait("The rows are sorted") { state.loadedSort != nil }
            #expect(grid.lastColumn == column)
        }
    }

    /// AppKit follows the mouse with gestures only in a table that leaves
    /// this to it.
    @Test func theGridLeavesTheMouseToAppKit() {
        let selector = #selector(NSResponder.mouseDown(with:))
        #expect(class_getMethodImplementation(GridTableView.self, selector) == class_getMethodImplementation(NSTableView.self, selector))
    }

    /// The app was busy, and both were waiting for it: nothing is drawn in
    /// between, and the menu is the one from before the click.
    @Test func commandRRightBehindAClickDoesNotRunTheEditorBesideIt() async throws {
        try await withPanes(.table("orders"), .editor) { desk in
            let document = try editor(1, in: desk)
            let text = try #require(desk.view(RunnableTextView.self, inPane: 1))
            desk.window.makeFirstResponder(text)
            try await wait("The editor's pane is focused") { desk.vm.focusedGroupID == desk.vm.groups[1].id }

            let grid = try #require(desk.view(NSTableView.self, inPane: 0)), menu = desk.workspace.menuActions
            var isSent = false
            try desk.click(grid, at: CGPoint(x: 20, y: grid.rect(ofRow: 1).midY)) {
                desk.sendCommandR(to: menu)
                isSent = true
            }
            #expect(isSent)
            #expect(document.results.isEmpty && !document.isRunning)
        }
    }

    /// The keyboard is then in the field editor of the window, which is one
    /// for all panes.
    @Test func aCellInEditingFocusesItsPane() async throws {
        try await withPanes(.table("orders"), .editor) { desk in
            let document = try editor(1, in: desk)
            let text = try #require(desk.view(RunnableTextView.self, inPane: 1))
            desk.window.makeFirstResponder(text)
            try await wait("The editor's pane is focused") { desk.vm.focusedGroupID == desk.vm.groups[1].id }

            try await wait("A cell can be edited") { desk.view(EditableCellField.self, inPane: 0)?.isEditable == true }
            let cell = try #require(desk.view(EditableCellField.self, inPane: 0))
            desk.window.makeFirstResponder(cell)
            try #require(cell.currentEditor() != nil)
            try await wait("The table's pane is focused") { desk.vm.focusedGroupID == desk.vm.groups[0].id }
            try await desk.pressCommandR()
            #expect(document.results.isEmpty && !document.isRunning)
        }
    }

    @Test func theGoToLineBoxLeavesTheKeyboardInTheOtherPane() async throws {
        try await withPanes(.table("orders"), .editor) { desk in
            let text = try #require(desk.view(RunnableTextView.self, inPane: 1))
            desk.window.makeFirstResponder(text)
            try await wait("The editor's pane is focused") { desk.vm.focusedGroupID == desk.vm.groups[1].id }
            desk.workspace.menuActions.goToLine()
            try await wait("The box has the keyboard") { desk.views(GoToLineBox.self).first?.field.currentEditor() != nil }
            #expect(desk.vm.focusedGroupID == desk.vm.groups[1].id)

            desk.vm.focusTab(desk.vm.tabs[0].id, inGroup: desk.vm.groups[0].id)
            try await wait("The box is gone") { desk.views(GoToLineBox.self).isEmpty }
            #expect(desk.window.firstResponder === desk.view(NSTableView.self, inPane: 0))
            #expect(desk.vm.focusedGroupID == desk.vm.groups[0].id)
        }
    }

    @Test func aSplitGivesTheKeyboardToTheNewEditor() async throws {
        try await withPanes(.table("orders"), .editor) { desk in
            let text = try #require(desk.view(RunnableTextView.self, inPane: 1))
            desk.window.makeFirstResponder(text)
            desk.vm.splitRight(desk.vm.groups[1].id)
            try await wait("The new editor has the keyboard") {
                desk.window.firstResponder is RunnableTextView && desk.window.firstResponder !== text
            }
            // What the pane before it still had to do is done.
            try await Task.sleep(for: .milliseconds(100))
            #expect(desk.window.firstResponder is RunnableTextView && desk.window.firstResponder !== text)
            #expect(desk.vm.focusedGroupID == desk.vm.groups[2].id)
        }
    }

    @Test func commandRReloadsTheTableLeftWhenTheEditorBesideItIsClosed() async throws {
        try await withPanes(.table("orders"), .editor) { desk in
            let table = try table(0, in: desk), id = desk.vm.tabs[1].id
            let text = try #require(desk.view(RunnableTextView.self, inPane: 1))
            desk.window.makeFirstResponder(text)
            try await wait("The editor's pane is focused") { desk.vm.focusedGroupID == desk.vm.groups[1].id }
            desk.vm.closeTab(id: id)
            try await wait("The editor is gone") { desk.views(RunnableTextView.self).isEmpty }
            #expect(desk.vm.groups.map(\.id) == [desk.vm.focusedGroupID])
            try await desk.pressCommandR()
            #expect(table.loadedFilter == "1 = 1")
        }
    }

    @Test func commandRReloadsTheTableThatWasClicked() async throws {
        try await withPanes(.table("orders"), .table("customers")) { desk in
            let left = try table(0, in: desk), right = try table(1, in: desk)
            #expect(desk.vm.focusedGroupID == desk.vm.groups[1].id)
            let grid = try #require(desk.view(NSTableView.self, inPane: 0))
            try desk.click(grid, at: CGPoint(x: 20, y: grid.rect(ofRow: 1).midY))
            try await wait("The clicked table's pane is focused") { desk.vm.focusedGroupID == desk.vm.groups[0].id }
            try await desk.pressCommandR()
            #expect(left.loadedFilter == "1 = 1")
            #expect(right.loadedFilter == nil)
        }
    }

    /// Also when the canvas has had the keyboard since it was opened.
    @Test func commandRReloadsTheDiagramOrTheTableBesideIt() async throws {
        try await withPanes(.table("orders"), .diagram("orders")) { desk in
            let table = try table(0, in: desk)
            guard case .diagram(let diagram) = desk.vm.tabs[1] else { return }
            let canvas = try #require(desk.view(DiagramCanvasView.self, inPane: 1))
            try await wait("The canvas has the keyboard") { desk.window.firstResponder === canvas }
            // The button that takes the keys may still be drawn as disabled:
            // the first reading has only just ended.
            let menu = desk.workspace.menuActions
            try await wait("A button takes ⌘R") { desk.sendCommandR(to: menu) }
            #expect(diagram.isReading)
            #expect(table.loadedFilter == nil)
            try await wait("The diagram was read again") { !diagram.isReading }

            let grid = try #require(desk.view(NSTableView.self, inPane: 0))
            try desk.click(grid, at: CGPoint(x: 20, y: grid.rect(ofRow: 1).midY))
            try await wait("The table's pane is focused") { desk.vm.focusedGroupID == desk.vm.groups[0].id }
            try await desk.pressCommandR()
            #expect(!diagram.isReading)
            #expect(table.loadedFilter == "1 = 1")

            try desk.click(canvas, at: CGPoint(x: canvas.visibleRect.midX, y: canvas.visibleRect.midY))
            try await wait("The diagram's pane is focused") { desk.vm.focusedGroupID == desk.vm.groups[1].id }
        }
    }

    /// As a click on the tab of the other pane does.
    @Test func theKeyboardFollowsTheFocusToTheOtherPane() async throws {
        try await withPanes(.table("orders"), .editor) { desk in
            let table = try table(0, in: desk), document = try editor(1, in: desk)
            let text = try #require(desk.view(RunnableTextView.self, inPane: 1))
            desk.window.makeFirstResponder(text)
            try await wait("The editor's pane is focused") { desk.vm.focusedGroupID == desk.vm.groups[1].id }

            desk.vm.focusTab(desk.vm.tabs[0].id, inGroup: desk.vm.groups[0].id)
            try await wait("The grid has the keyboard") { desk.window.firstResponder === desk.view(NSTableView.self, inPane: 0) }
            try await desk.pressCommandR()
            #expect(table.loadedFilter == "1 = 1")
            #expect(document.results.isEmpty && !document.isRunning)

            // And back, with the grid's keyboard given up for the editor.
            desk.vm.focusTab(desk.vm.tabs[1].id, inGroup: desk.vm.groups[1].id)
            try await wait("The editor has the keyboard") { desk.window.firstResponder === text }
            try await desk.pressCommandR()
            try await wait("The editor ran") { !document.results.isEmpty && !document.isRunning }

            // Now there is a grid under the text.
            desk.vm.focusTab(desk.vm.tabs[0].id, inGroup: desk.vm.groups[0].id)
            try await wait("The grid has the keyboard again") { desk.window.firstResponder === desk.view(NSTableView.self, inPane: 0) }
            #expect(desk.views(NSTableView.self).count == 2)
            desk.vm.focusTab(desk.vm.tabs[1].id, inGroup: desk.vm.groups[1].id)
            try await wait("The editor has the keyboard again") { desk.window.firstResponder === text }
        }
    }
}

/// The limit only ends a test that would hang. CI stops a run that prints
/// nothing for five minutes, so it is shorter than that.
@MainActor
private func wait(_ what: Comment, until isTrue: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(240)
    while !isTrue(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(isTrue(), what)
}
