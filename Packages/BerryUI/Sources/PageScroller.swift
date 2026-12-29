import SwiftUI

/// Moves a page of text by keys, pressed in it or in a list beside it.
@MainActor
@Observable
final class PageScroller {
    /// Where the scroll view stands.
    struct Extent: Equatable {
        var offset: CGFloat = 0
        /// The height it shows at once.
        var page: CGFloat = 0
        /// The largest offset.
        var end: CGFloat = 0
    }

    static let keys: Set<KeyEquivalent> = [.upArrow, .downArrow, .pageUp, .pageDown, .home, .end, .space]

    var position = ScrollPosition(edge: .top)
    /// Changes with every step of a scroll, which no view has to draw.
    @ObservationIgnored var extent = Extent()

    func scroll(_ press: KeyPress) -> KeyPress.Result {
        guard let target = target(of: press.key, shift: press.modifiers.contains(.shift)) else { return .ignored }
        position.scrollTo(y: target)
        return .handled
    }

    /// The offset a key leads to, or nil for a key that does not scroll.
    func target(of key: KeyEquivalent, shift: Bool = false) -> CGFloat? {
        let line: CGFloat = 40
        // A page keeps some lines of the one before in view.
        let page = max(line, extent.page - line)
        let target: CGFloat
        switch key {
        case .upArrow: target = extent.offset - line
        case .downArrow: target = extent.offset + line
        case .pageUp: target = extent.offset - page
        case .pageDown: target = extent.offset + page
        case .space: target = extent.offset + (shift ? -page : page)
        case .home: target = 0
        case .end: target = extent.end
        default: return nil
        }
        return min(max(0, target), extent.end)
    }
}

extension View {
    /// Lets the keys that scroll text move this `ScrollView`, which does not
    /// take them itself.
    func scrolledByKeys(_ scroller: PageScroller, isOn: Bool = true) -> some View {
        modifier(KeyScrolling(scroller: scroller, isOn: isOn))
    }
}

private struct KeyScrolling: ViewModifier {
    @Bindable var scroller: PageScroller
    let isOn: Bool

    func body(content: Content) -> some View {
        content
            .scrollPosition($scroller.position)
            .onScrollGeometryChange(for: PageScroller.Extent.self) { geometry in
                let page = geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom
                return PageScroller.Extent(
                    offset: geometry.contentOffset.y + geometry.contentInsets.top,
                    page: page,
                    end: max(0, geometry.contentSize.height - page))
            } action: { _, new in
                scroller.extent = new
            }
            // Focusable so that the keys work after a click beside the text.
            // Like other scrolling text, it draws no focus ring.
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(keys: PageScroller.keys, phases: [.down, .repeat]) { isOn ? scroller.scroll($0) : .ignored }
    }
}
