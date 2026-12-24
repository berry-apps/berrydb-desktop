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
        let url = try #require(URL(string: "https://example.invalid"))
        let license = LicenseManager(client: LicenseClient(baseURL: url))
        let ai = AIPanelController(license: license, backendURL: url, store: try BerryStore(path: ":memory:"))
        let workspace = WorkspaceView(viewModel: vm, license: license, aiController: ai)
        let window = FrontWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1_200, height: 500), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Panes(workspace: workspace))
        // A window that is not there gets no clicks. This one cannot be seen.
        window.alphaValue = 0
        window.setFrameOrigin(CGPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
        return (workspace, window)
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
