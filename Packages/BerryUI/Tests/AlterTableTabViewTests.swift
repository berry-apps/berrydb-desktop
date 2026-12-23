import AppKit
import BerryCore
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Edit Table tabs", .serialized)
struct AlterTableTabViewTests {
    /// Shows the active "Edit Table" tab where a pane does: in one place that
    /// stays the same while the tab changes.
    private struct Pane: View {
        let viewModel: WorkspaceViewModel

        var body: some View {
            if case .alterTable(let original) = viewModel.tab(for: viewModel.activeTabID ?? "") {
                AlterTableTabView(viewModel: viewModel, original: original, groupID: viewModel.focusedGroupID)
            }
        }
    }

    /// A designer that keeps the columns of the tab before it compares them
    /// with this tab's table, and applying drops every column of that table.
    @Test func eachTabShowsTheColumnsOfItsOwnTable() async throws {
        let store = FileManager.default.temporaryDirectory
            .appendingPathComponent("berry-alter-tabs-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: store) }
        let viewModel = try WorkspaceViewModel(storePath: store)
        viewModel.openAlterTable(TableDesign(name: "users", columns: [ColumnDesign(name: "email")]))

        let host = NSHostingView(rootView: Pane(viewModel: viewModel))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        try await expectFields(["users", "email"], not: ["orders", "total"], in: host)

        viewModel.openAlterTable(TableDesign(name: "orders", columns: [ColumnDesign(name: "total")]))
        try await expectFields(["orders", "total"], not: ["users", "email"], in: host)

        // Applying closes the tab, which shows the one beside it.
        viewModel.closeTab(id: try #require(viewModel.activeTabID))
        try await expectFields(["users", "email"], not: ["orders", "total"], in: host)
    }

    private func expectFields(
        _ shown: Set<String>, not hidden: Set<String>, in host: NSView,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        var texts: Set<String> = []
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            texts = Self.fieldTexts(in: host)
            if shown.isSubset(of: texts), hidden.isDisjoint(with: texts) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(shown.isSubset(of: texts), sourceLocation: sourceLocation)
        #expect(hidden.isDisjoint(with: texts), sourceLocation: sourceLocation)
    }

    private static func fieldTexts(in view: NSView) -> Set<String> {
        var texts: Set<String> = []
        if let field = view as? NSTextField { texts.insert(field.stringValue) }
        for child in view.subviews { texts.formUnion(fieldTexts(in: child)) }
        return texts
    }
}
