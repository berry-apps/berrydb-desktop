import AppKit
import BerryDriverKit
import BerryDriverSQLite
import SwiftUI
import Testing

@testable import BerryUI

/// The toolbar while a window gets wider and narrower.
@MainActor
@Suite("Toolbar in windows of any width", .serialized)
struct ToolbarWidthTests {
    nonisolated static let all = "all"

    private func problems(in bar: NSToolbar, width: Double, isStandard: Bool, showsTitles: Bool) -> [String] {
        let visible = Set((bar.visibleItems ?? []).map(ObjectIdentifier.init))
        // Without the line beside the sidebar, which is never among those.
        let hidden = bar.items.filter { !visible.contains(ObjectIdentifier($0)) && !($0 is NSTrackingSeparatorToolbarItem) }
        var found = hidden.filter { $0.label.isEmpty || $0.menuFormRepresentation?.title != $0.label }.map { "“\($0.label)” is lost" }
        // How much fits differs with the look of the buttons before macOS 26.
        if isStandard, #available(macOS 26, *) {
            // With names or without, all that fits as an icon stays.
            let stays: Set = ["History", "Documentation", "Import and Backup", "AI"]
            found += hidden.map(\.label).filter { width >= 1_240 || stays.contains($0) }.map { "“\($0)” is in the overflow menu" }
            if width > 2_000, showsTitles {
                let history = bar.items.first { $0.label == "History" }?.view?.frame.width ?? 0
                if history < 50 { found.append("no names, with room for them") }
            }
        }
        return found
    }

    @Test(arguments: [(nil, false), (nil, true), (all, false)] as [(String?, Bool)])
    func whatDoesNotFitIsInTheOverflowMenu(stored: String?, showsTitles: Bool) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let domain = "ToolbarWidthTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(stored == Self.all ? ToolbarButtons(stored: nil).all.map(\.id).joined(separator: ",") : stored, forKey: AppPreference.toolbarButtons)
        defaults.set(showsTitles, forKey: AppPreference.showsButtonLabels)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer { try? FileManager.default.removeItem(at: folder) }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.openSampleDatabase(dataDirectory: folder)
        defer { vm.disconnect() }
        vm.newEditorTab(text: "SELECT 1;")
        let (_, window) = try WorkspacePanes.openSmallestWindow(vm, defaults: defaults)
        defer {
            window.orderOut(nil)
            window.contentViewController = nil
        }
        for width in [900.0, 1_240, 2_200, 900] {
            WorkspacePanes.resize(window, to: CGSize(width: width, height: 560))
            // The toolbar follows the window in its own time.
            let deadline = ContinuousClock.now + .seconds(60)
            var found = ["not looked at yet"], timesRight = 0
            while timesRight < 3, ContinuousClock.now < deadline {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                found = problems(in: try #require(window.toolbar), width: width, isStandard: stored == nil, showsTitles: showsTitles)
                timesRight = found.isEmpty ? timesRight + 1 : 0
            }
            #expect(found.isEmpty, "at \(width): \(found.joined(separator: "; "))")
            if !found.isEmpty { return }
            guard let folder = ViewSnapshot.folder, let view = window.contentView?.superview else { continue }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let name = "toolbar-\(stored ?? "standard")-\(showsTitles ? "titles" : "icons")-\(Int(width)).png"
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name))
        }
    }
}
