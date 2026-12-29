import AppKit
import Foundation
import Testing

@testable import BerryUI

/// macOS puts Show Tab Bar into the View menu of an app whose windows can be
/// tabs. The app has to leave that on and must not add an item of its own, or
/// the menu shows it twice.
@MainActor
@Suite("View menu")
struct ViewMenuTests {
    @Test func theSystemAddsShowTabBar() {
        #expect(NSWindow.allowsAutomaticWindowTabbing)
    }

    @Test func theAppAddsNoSecondOne() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var read = 0
        for folder in ["App/Sources", "App/Shell", "Packages/BerryUI/Sources"] {
            let files = try #require(FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                read += 1
                let text = try String(contentsOf: file, encoding: .utf8)
                // The action behind the item, the item, and what would take
                // away the one of the system.
                for word in ["toggleTabBar", "\"Show Tab Bar\"", "\"Hide Tab Bar\"", "allowsAutomaticWindowTabbing", "tabbingMode = .disallowed"] {
                    #expect(!text.contains(word), "\(file.lastPathComponent) has \(word)")
                }
            }
        }
        #expect(read > 100)
    }
}
