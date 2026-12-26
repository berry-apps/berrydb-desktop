import AppKit
import SwiftUI
import Testing

@testable import BerryUI

/// Buttons that a person needs to go on, in the lowest panes there are.
@MainActor
@Suite("Buttons in low panes")
struct LowPaneTests {
    /// Where the marker of `view` is in a pane of `size`.
    private func markedFrame(in view: some View, size: CGSize) async throws -> CGRect {
        var frame: CGRect?
        _ = try await ViewSnapshot.picture(of: view, size: size) { host in
            host.layoutSubtreeIfNeeded()
            frame = ViewSnapshot.markedFrame(in: host)
        }
        return try #require(frame)
    }

    /// The footer ends where the designer does. What the designer needs more
    /// than its pane has pushes the marker below it out at the bottom.
    @Test(arguments: [false, true])
    func theDesignerNeedsNoMoreThanTheLowestPane(isBlocked: Bool) async throws {
        let draft = TableDesignerPictures.draft(isBlocked: isBlocked)
        let size = CGSize(width: 320, height: 190)
        let designer = VStack(spacing: 0) {
            TableDesignerPictures().designer(draft)
            ViewSnapshot.Marker().frame(height: 1)
        }
        let below = try await markedFrame(in: designer, size: size)
        #expect(below.minY >= -0.5, "what follows the designer is at \(below)")
    }

    /// Low and narrow, low, and with room for all.
    @Test(arguments: [CGSize(width: 320, height: 150), CGSize(width: 620, height: 120), CGSize(width: 320, height: 460)])
    func theButtonsOfALongMessageStayInSight(size: CGSize) async throws {
        let message = ContentUnavailableView {
            Label("Not installed", systemImage: "stopwatch")
        } description: {
            Text(verbatim: Array(repeating: "The server has to load the extension first.", count: 6).joined(separator: " "))
        }
        let pane = message.scrollsWhereLow {
            Button("Try Again") {}.background(ViewSnapshot.Marker())
        }
        let button = try await markedFrame(in: pane, size: size)
        #expect(CGRect(origin: .zero, size: size).contains(button), "the button is at \(button)")
        #expect(button.height > 10)
    }
}
