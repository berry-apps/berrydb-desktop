import SwiftUI

/// Moves a page by keys, pressed in it or in a list beside it, and brings a
/// part of it into sight.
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

    /// Where the wanted view stands in what the scroll view shows.
    fileprivate struct Sight: Equatable {
        /// The step after which it stood there.
        let step: Int
        let height: CGFloat
        /// What is shown, from the top of the view on.
        let shown: ClosedRange<CGFloat>

        /// Whether it can be seen from top to bottom, or fills the page.
        var isWhole: Bool {
            let page = shown.upperBound - shown.lowerBound, seen = min(shown.upperBound, height) - max(shown.lowerBound, 0)
            return seen > 0 && seen >= min(height, page) - 1
        }

        /// How far the page has to move for the view to stand as wanted.
        func distance(to anchor: UnitPoint?) -> CGFloat {
            let page = shown.upperBound - shown.lowerBound
            if let anchor { return (height - page) * anchor.y - shown.lowerBound }
            return shown.lowerBound > 0 || height > page ? -shown.lowerBound : max(0, height - shown.upperBound)
        }
    }

    static let keys: Set<KeyEquivalent> = [.upArrow, .downArrow, .pageUp, .pageDown, .home, .end, .space]

    var position = ScrollPosition(edge: .top)
    /// Changes with every step of a scroll, which no view has to draw.
    @ObservationIgnored var extent = Extent()
    /// Counts what a person did to move the page.
    private(set) var timesMoved = 0
    /// More steps to one view than that lead nowhere.
    let most: Int
    /// Counts the scrolls to a view, of all that were brought into sight.
    private(set) var steps = 0
    /// Of the view it is on the way to, once that was made.
    @ObservationIgnored fileprivate var sight: Sight?
    /// The view it is on the way to.
    private(set) var goal: AnyHashable?

    init(most: Int = 20) { self.most = most }

    func scroll(_ press: KeyPress) -> KeyPress.Result { scroll(press.key, shift: press.modifiers.contains(.shift)) }

    func scroll(_ key: KeyEquivalent, shift: Bool = false) -> KeyPress.Result {
        guard let target = target(of: key, shift: shift) else { return .ignored }
        wasMoved()
        position.scrollTo(y: target)
        return .handled
    }

    /// The person has the last word on where the page stands.
    func wasMoved() {
        timesMoved += 1
        stop()
    }

    func stop() { if goal != nil { goal = nil } }

    /// Scrolls until all of a view is in sight that has `comesIntoSight`.
    ///
    /// SwiftUI guesses how high the rows of a lazy stack are that it has not
    /// made yet, from those that it has made. One scroll can end beside the
    /// view, and the same scroll ends there each time. So as soon as the view
    /// is made, the page moves by the distance that is left.
    ///
    /// A later layout, with better guesses, can move the view far away again.
    /// The stack then drops it, and what it said last stays as it was. So the
    /// way ends with a step that moved nothing and in which the view spoke.
    /// - Returns: whether it is in sight, or nil when the task was cancelled,
    ///   or the page was moved or sent elsewhere on the way.
    @discardableResult
    func bring(_ id: some Hashable, anchor: UnitPoint? = nil, by proxy: ScrollViewProxy) async -> Bool? {
        let wanted = AnyHashable(id)
        goal = wanted
        sight = nil
        for _ in 0..<most {
            steps += 1
            let step = steps, start = extent
            if let sight, sight.step == step - 1, case let left = sight.distance(to: anchor), abs(left) >= 1 {
                position.scrollTo(y: min(max(0, start.offset + left), start.end))
            } else {
                proxy.scrollTo(id, anchor: anchor)
            }
            let isThere = await isInSight(after: step, from: start)
            // First of all, since another view that is wanted by now stays so.
            guard goal == wanted, steps == step else { return nil }
            guard !Task.isCancelled else {
                stop()
                return nil
            }
            guard isThere, extent == start else { continue }
            stop()
            return true
        }
        stop()
        return false
    }

    /// Waits until the page is laid out after a step and has come to rest.
    /// The looks are counted and not the time, since a busy machine comes to a
    /// layout later. They also end where none comes: a scroll to where the
    /// page stands already moves nothing. The step that ends the way takes a
    /// tenth of a second: macOS 15 laid the rows out again 75 ms after the
    /// view was in sight.
    private func isInSight(after step: Int, from start: Extent) async -> Bool {
        var last = start, isLaidOut = false, looksInSight = 0
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, goal != nil, steps == step else { return false }
            if extent != last {
                (last, isLaidOut) = (extent, true)
            } else if isWholeInSight(after: step) {
                looksInSight += 1
                if isLaidOut || looksInSight == 6 { return true }
            } else if isLaidOut {
                return false
            }
        }
        return isWholeInSight(after: step)
    }

    private func isWholeInSight(after step: Int) -> Bool { sight.map { $0.step == step && $0.isWhole } ?? false }

    /// The last step, for the view that the page is on the way to.
    fileprivate func step(to id: some Hashable) -> Int? { goal == AnyHashable(id) ? steps : nil }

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
    /// - Parameter onMove: runs after a person moved it, by keys or otherwise.
    func scrolledByKeys(_ scroller: PageScroller, isOn: Bool = true, onMove: @escaping () -> Void = {}) -> some View {
        modifier(KeyScrolling(scroller: scroller, isOn: isOn, onMove: onMove))
    }

    /// Tells `PageScroller.bring` when all of this view is in sight.
    func comesIntoSight(as id: some Hashable, of scroller: PageScroller) -> some View {
        modifier(SightReport(id: id, scroller: scroller))
    }
}

private struct SightReport<ID: Hashable>: ViewModifier {
    let id: ID
    let scroller: PageScroller

    func body(content: Content) -> some View {
        // With the number a view that stays in sight reports each step.
        let step = scroller.step(to: id)
        content.onGeometryChange(for: PageScroller.Sight?.self) { view in
            guard let step, let shown = view.bounds(of: .scrollView) else { return nil }
            return PageScroller.Sight(step: step, height: view.size.height, shown: shown.minY...shown.maxY)
        } action: { sight in
            if step != nil { scroller.sight = sight }
        }
    }
}

private struct KeyScrolling: ViewModifier {
    @Bindable var scroller: PageScroller
    let isOn: Bool
    let onMove: () -> Void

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
            .onScrollPhaseChange { _, phase in if phase != .idle, phase != .animating { scroller.wasMoved() } }
            .onChange(of: scroller.timesMoved) { onMove() }
            // Focusable so that the keys work after a click beside the text.
            // Like other scrolling text, it draws no focus ring.
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(keys: PageScroller.keys, phases: [.down, .repeat]) { isOn ? scroller.scroll($0) : .ignored }
    }
}
