import AppKit
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Names of the database that need more than one line")
struct DatabaseTextTests {
    /// Takes what a window in front does, and is not on the screen.
    private final class FrontWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private nonisolated static let names = [
        "orders_customer_id_placed_at_idx", "ma_dinh_danh_khach_hang_theo_he_thong_cu",
        "khach_hang_da_mua_hang_trong_chuong_trinh_khuyen_mai_cuoi_nam_2026",
    ]

    /// Digits are never hyphenated, and in this font they are as wide as
    /// letters: a name that needs more lines has something added to it, or
    /// leaves room.
    @Test(arguments: names)
    func aNameTakesNoMoreLinesThanItsLettersNeed(_ name: String) {
        func height(_ text: Text, _ width: CGFloat) -> CGFloat {
            let view = text.font(.system(.title2, design: .monospaced).weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            return NSHostingView(rootView: view.frame(width: width)).fittingSize.height
        }
        for width in stride(from: CGFloat(90), through: 400, by: 7) {
            let digits = Text(verbatim: String(repeating: "0", count: name.count))
            #expect(height(Text(databaseText: name), width) == height(digits, width), "at \(width)")
        }
    }

    /// Also one with a hyphen of its own, and letters of two code points.
    @Test(arguments: names + ["customer-identification_e\u{301}tat_é", "“Khách hàng” → 顧客_👩‍👧"])
    func theShownAndTheCopiedNameAreTheName(_ name: String) throws {
        #expect(Array(String(AttributedString(name).withoutHyphens.characters).utf8) == Array(name.utf8))

        let view = NSHostingView(rootView: Text(databaseText: name).textSelection(.enabled).frame(width: 150))
        let window = FrontWindow(
            contentRect: CGRect(origin: .zero, size: view.fittingSize), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil }
        view.layoutSubtreeIfNeeded()
        // SwiftUI puts a view of its own over text that can be selected.
        let text = try #require(view.subviews.first)
        window.makeFirstResponder(text)
        #expect(text.tryToPerform(#selector(NSResponder.selectAll(_:)), with: nil))
        let source = try #require(text.validRequestor(forSendType: .string, returnType: nil) as? any NSServicesMenuRequestor)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(source.writeSelection?(to: board, types: [.string]) == true)
        let copy = try #require(board.string(forType: .string))
        #expect(Array(copy.utf8) == Array(name.utf8))
    }

    /// The word at the end of the row needs little, so a name of an index
    /// gets more room than one of a column.
    @Test func anIndexUsesTheRoomOfItsRow() {
        for total in [650, 900, 1_600] as [CGFloat] {
            let widths = ObjectListWidths(total: total)
            #expect(widths.ofIndexes[0] > widths.name)
            #expect(abs(widths.ofIndexes.reduce(0, +) - widths.ofKeys.reduce(0, +)) <= 1)
        }
    }
}
