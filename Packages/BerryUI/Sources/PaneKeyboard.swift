import AppKit
import SwiftUI

/// Keeps the keyboard and the focused pane together. It lies behind the
/// content of a pane, and a SwiftUI gesture there does not notice a click on
/// an AppKit view: without this, Run could act on the editor beside the table
/// a person works in.
///
/// Whatever takes the keyboard focuses its pane. A pane that is focused in
/// another way, such as by a click on its tab, takes the keyboard over from
/// the one before, and no other view of the window loses it.
struct PaneKeyboard: NSViewRepresentable {
    let pane: String
    @Binding var focusedPane: String

    /// The query editor of the focused pane, or of a window without panes,
    /// also one whose text can only be read. Not the sample in Settings, in
    /// which nothing can be selected.
    static func editor(in window: NSWindow) -> NumberedEditorView? {
        view(in: window) { ($0 as? NumberedEditorView)?.textView.isSelectable == true } as? NumberedEditorView
    }

    /// The diagram of the focused pane.
    static func diagram(in window: NSWindow) -> DiagramCanvasView? {
        view(in: window) { $0 is DiagramCanvasView } as? DiagramCanvasView
    }

    private static func view(in window: NSWindow, where isWanted: (NSView) -> Bool) -> NSView? {
        let pane = window.contentView?.firstView { ($0 as? PaneView)?.isFocused == true } as? PaneView
        return window.contentView?.firstView { isWanted($0) && pane?.contains($0) != false }
    }

    func makeNSView(context: Context) -> PaneView { PaneView() }

    func updateNSView(_ view: PaneView, context: Context) {
        view.pane = pane
        view.focusedPane = $focusedPane
        view.looksFocused = focusedPane == pane
    }

    final class PaneView: NSView {
        fileprivate var pane = ""
        fileprivate var focusedPane = Binding.constant("")
        /// What was last drawn, which is a moment behind `isFocused`: another
        /// click can come before it.
        fileprivate(set) var looksFocused = false {
            didSet {
                guard oldValue, !looksFocused else { return }
                DispatchQueue.main.async { [weak self] in self?.handOver() }
            }
        }
        fileprivate var isFocused: Bool { focusedPane.wrappedValue == pane }
        private var observation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observation = window?.observe(\.firstResponder) { [weak self] _, _ in
                // At once: a ⌘R may wait right behind the click, and a moment
                // later the focus may have been given to another pane.
                MainActor.assumeIsolated {
                    guard let self, !self.isFocused, self.hasKeyboard else { return }
                    self.focusedPane.wrappedValue = self.pane
                }
            }
        }

        /// A click on the empty part of a pane is for the gesture.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private var hasKeyboard: Bool { (window?.firstResponder as? NSView).map(contains) ?? false }

        /// By its place in the window: SwiftUI puts the views of all panes
        /// side by side.
        fileprivate func contains(_ view: NSView) -> Bool {
            let visible = view.shownRectInWindow
            return !visible.isEmpty && convert(bounds, to: nil).insetBy(dx: -1, dy: -1).contains(visible)
        }

        private func handOver() {
            guard !isFocused, hasKeyboard, let window else { return }
            let focused = window.contentView?.firstView { ($0 as? PaneView)?.isFocused == true } as? PaneView
            window.makeFirstResponder(focused.flatMap { pane in
                window.contentView?.firstView { ($0 is NSTextView || $0 is NSTableView || $0 is DiagramCanvasView) && pane.contains($0) }
            })
        }
    }
}

extension NSView {
    /// The part of the view that is shown. `visibleRect` alone reaches beyond
    /// the bounds of a view that does not clip what it draws.
    var shownRectInWindow: NSRect { convert(visibleRect.intersection(bounds), to: nil) }

    fileprivate func firstView(where isWanted: (NSView) -> Bool) -> NSView? {
        if isWanted(self) { return self }
        for view in subviews {
            if let found = view.firstView(where: isWanted) { return found }
        }
        return nil
    }
}
