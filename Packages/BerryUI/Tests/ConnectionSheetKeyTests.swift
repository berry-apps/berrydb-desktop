import AppKit
import BerryCore
import BerryDriverKit
import BerryStore
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Tab key in the connection sheet", .serialized, .oneKeyboard)
struct ConnectionSheetKeyTests {
    private static func textFields(in view: NSView) -> [NSTextField] {
        view.subviews.flatMap { [$0 as? NSTextField].compactMap(\.self) + textFields(in: $0) }
    }

    /// Presses Tab until it is back in the first field, and gives back the
    /// texts of the fields it went through.
    private func fields(of profile: ConnectionProfile, tab: ConnectionSheet.ConfigTab) async throws -> [String] {
        let sheet = ConnectionSheet(
            profile: profile, availableDrivers: [.postgres],
            onTest: { _, _ in ConnectionTestReport(steps: [], errorMessage: nil) }, onSave: { _, _ in true }, tab: tab
        )
        let window = WorkspacePanes.openWindow(sheet, size: CGSize(width: 540, height: 660))
        defer { window.close() }
        func settle() async throws {
            for _ in 0..<5 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await settle()
        let content = try #require(window.contentView)
        // A window that another test opens meanwhile can take the keyboard.
        for _ in 0..<20 where !(window.firstResponder is NSTextView) {
            let field = try #require(Self.textFields(in: content).first { $0.stringValue == profile.name })
            window.makeFirstResponder(field)
            try await settle()
        }
        var texts: [String] = []
        for _ in 0..<12 {
            let text = (window.firstResponder as? NSTextView)?.string ?? window.firstResponder.map { "\(type(of: $0))" } ?? "nothing"
            if text == texts.first { break }
            texts.append(text)
            try WorkspacePanes.press("\t", code: 48, in: window)
            try await settle()
        }
        return texts
    }

    @Test func tabGoesThroughTheFieldsOfTheServer() async throws {
        var profile = ConnectionProfile(
            driverID: "postgres", name: "Shop", host: "db.example", port: 5433, username: "app", database: "orders"
        )
        profile.groupName = "Staging"
        let expected = ["Shop", "Staging", "db.example", "5433", "app", "", "orders"]
        var texts: [String] = []
        // A window that another test opens on the way can take the keyboard.
        for _ in 0..<5 where texts != expected { texts = try await fields(of: profile, tab: .general) }
        #expect(texts == expected)
    }
}
