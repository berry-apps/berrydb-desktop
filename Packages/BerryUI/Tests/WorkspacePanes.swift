import AppKit
import BerryDriverTestKit
import BerryLicense
import BerryStore
import SwiftUI
import Testing

@testable import BerryUI

/// The panes of a workspace, with their tabs, in a window nobody sees.
@MainActor
enum WorkspacePanes {
    /// Takes clicks as the window in front does.
    private final class FrontWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private struct Panes: View {
        let workspace: WorkspaceView
        var body: some View { workspace.paneContainer }
    }

    /// The caller takes the window off the screen and its content away.
    static func open(_ vm: WorkspaceViewModel) throws -> (workspace: WorkspaceView, window: NSWindow) {
        let workspace = try makeWorkspace(vm)
        let window = FrontWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1_200, height: 500), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(rootView: Panes(workspace: workspace))
        show(window)
        return (workspace, window)
    }

    /// The whole of a workspace window, as small as it gets: with the
    /// sidebar, and the toolbar over the top of the content.
    static func openSmallestWindow(
        _ vm: WorkspaceViewModel, sidebarTab: WorkspaceView.SidebarTab = .objects, showsAIPanel: Bool = false,
        columnVisibility: NavigationSplitViewVisibility = .all, crashReports: CrashReports = .shared, defaults: UserDefaults = .standard
    ) throws -> (workspace: WorkspaceView, window: NSWindow) {
        let workspace = try makeWorkspace(
            vm, sidebarTab: sidebarTab, showsAIPanel: showsAIPanel, columnVisibility: columnVisibility, crashReports: crashReports
        )
        let least = WorkspaceView.minimumSize
        return (workspace, openWindow(workspace.frame(minWidth: least.width, minHeight: least.height).defaultAppStorage(defaults), size: least))
    }

    /// A window of the app around `content`, with `size` below its toolbar.
    static func openWindow(_ content: some View, size: CGSize) -> NSWindow {
        let window = FrontWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false
        )
        window.toolbarStyle = .unifiedCompact
        let host = NSHostingController(rootView: content)
        host.sceneBridgingOptions = .all
        window.contentViewController = host
        // As the app opens it, before a person makes it smaller.
        window.setContentSize(CGSize(width: 1_240, height: 800))
        show(window)
        window.contentView?.layoutSubtreeIfNeeded()
        resize(window, to: size)
        return window
    }

    /// Types a key as a person does: the app gives it to the view with the
    /// keyboard, and to a default button only when that one leaves it. Keys
    /// for a window that was never made key get lost without a word.
    static func press(_ characters: String, code: UInt16, in window: NSWindow) throws {
        window.makeKey()
        NSApplication.shared.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code
        )))
    }

    /// Leaves `size` below the toolbar of `window`.
    static func resize(_ window: NSWindow, to size: CGSize) {
        let bar = window.frame.height - window.contentLayoutRect.height
        window.setFrame(CGRect(origin: window.frame.origin, size: CGSize(width: size.width, height: size.height + bar)), display: true)
    }

    private static func makeWorkspace(
        _ vm: WorkspaceViewModel, sidebarTab: WorkspaceView.SidebarTab = .connections, showsAIPanel: Bool = false,
        columnVisibility: NavigationSplitViewVisibility = .all, crashReports: CrashReports = .shared
    ) throws -> WorkspaceView {
        let url = try #require(URL(string: "https://example.invalid"))
        let license = LicenseManager(client: LicenseClient(baseURL: url))
        let ai = AIPanelController(license: license, backendURL: url, store: try BerryStore(path: ":memory:"))
        return WorkspaceView(
            viewModel: vm, license: license, aiController: ai,
            sidebarTab: sidebarTab, showsAIPanel: showsAIPanel, columnVisibility: columnVisibility, crashReports: crashReports
        )
    }

    /// A window that is not there gets no clicks. This one cannot be seen.
    private static func show(_ window: NSWindow) {
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.setFrameOrigin(CGPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
    }
}

extension NSView {
    /// The first table view in here.
    var table: NSTableView? { (self as? NSTableView) ?? subviews.lazy.compactMap(\.table).first }

    /// Waits until the first table view shows `text`. SwiftUI hands on a
    /// change in its own time, on a busy machine after seconds.
    func waitForCell(_ text: String, row: Int, column: Int = 0) async throws {
        try await until { @MainActor in
            self.layoutSubtreeIfNeeded()
            return self.table?.text(row: row, column: column) == text
        }
    }
}

extension NSTableView {
    func text(row: Int, column: Int = 0) -> String? {
        guard row < numberOfRows, column < numberOfColumns else { return nil }
        return (view(atColumn: column, row: row, makeIfNecessary: true) as? NSTextField)?.stringValue
    }

    /// The context menu that a right click on `row` opens.
    func menu(rightClicking row: Int) throws -> NSMenu {
        let place = convert(NSPoint(x: 5, y: rect(ofRow: row).midY), to: nil)
        let click = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: place, modifierFlags: [], timestamp: 0,
            windowNumber: window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        let menu = try #require(self.menu(for: click))
        menu.delegate?.menuNeedsUpdate?(menu)
        return menu
    }
}
