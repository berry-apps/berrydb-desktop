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
        #expect(below.minY >= -0.5, "the designer goes on \(-below.minY) points below its pane")
    }
}
