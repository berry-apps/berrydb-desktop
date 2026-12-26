import AppKit
import BerryDriverKit
import BerryDriverTestKit
import SwiftUI
import Testing

@testable import BerryUI

/// The grid of a table as its tab shows it, in a window that is not on the
/// screen.
@MainActor
enum GridWindow {
    static func show(
        _ grid: TableTabState, appearance: NSAppearance.Name = .aqua, references: ((ForeignKeyInfo) -> ReferenceSource?)? = nil,
        _ body: @MainActor (NSWindow, GridTableView) async throws -> Void
    ) async throws {
        let view = tab(of: grid, references: references)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = NSHostingView(rootView: view)
        defer { window.contentView = nil }
        window.contentView?.layoutSubtreeIfNeeded()
        try await untilShown { table(in: window.contentView)?.numberOfRows == grid.buffer.rowCount + grid.insertedRows.count }
        let table = try #require(Self.table(in: window.contentView))
        try await body(window, table)
    }

    static func tab(of grid: TableTabState, references: ((ForeignKeyInfo) -> ReferenceSource?)? = nil) -> TableTabView {
        TableTabView(state: grid, session: nil, isProduction: false, references: references, confirmReread: { $0() })
    }

    static func table(in view: NSView?) -> GridTableView? {
        view as? GridTableView ?? view?.subviews.lazy.compactMap { table(in: $0) }.first
    }

    static func untilShown(_ condition: @escaping @MainActor @Sendable () -> Bool) async throws {
        try await until { await condition() }
    }
}
