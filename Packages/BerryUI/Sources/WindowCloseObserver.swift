import AppKit
import SwiftUI

/// Runs `onClose` when the window this view sits in is about to close, on
/// AppKit's `NSWindow.willCloseNotification`
/// (https://developer.apple.com/documentation/appkit/nswindow/willclosenotification),
/// which is posted for a close by the user and by the app alike.
///
/// A window's workspace cannot rely on being deallocated instead: its view
/// model and the AI panel controller hold closures that capture each other,
/// so neither is released when the window goes away.
///
/// When the user closes the window, `mayClose` comes first. It lets the
/// window close by calling the closure it is given, at once or after a
/// question.
struct WindowCloseObserver: NSViewRepresentable {
    typealias Permission = @MainActor (_ window: NSWindow, _ close: @escaping @MainActor () -> Void) -> Void

    var mayClose: Permission = { _, close in close() }
    /// Opens the assistant panel, in the window of a workspace.
    var showsAssistant: (@MainActor () -> Void)?
    var onClose: @MainActor () -> Void = {}
    var onOpen: @MainActor (NSWindow) -> Void = { _ in }

    /// Opens the assistant in the frontmost workspace, for a window that
    /// belongs to none. False when no workspace is open.
    static func showAssistant(in windows: [NSWindow] = NSApp.orderedWindows) -> Bool {
        for window in windows {
            guard let show = (window.delegate as? CloseGate)?.showsAssistant else { continue }
            window.makeKeyAndOrderFront(nil)
            show()
            return true
        }
        return false
    }

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView(mayClose: mayClose, onClose: onClose, onOpen: onOpen)
        view.gate.showsAssistant = showsAssistant
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.gate.mayClose = mayClose
        view.gate.showsAssistant = showsAssistant
        view.onClose = onClose
    }

    /// Stands before the window's own delegate, which is SwiftUI's, and
    /// passes everything on to it except whether the window may close.
    final class CloseGate: NSObject, NSWindowDelegate {
        var mayClose: Permission
        var showsAssistant: (@MainActor () -> Void)?
        private weak var next: (any NSWindowDelegate)?

        init(mayClose: @escaping Permission) {
            self.mayClose = mayClose
        }

        @MainActor func stand(before window: NSWindow) {
            guard window.delegate !== self else { return }
            next = window.delegate
            window.delegate = self
        }

        @MainActor func leave(_ window: NSWindow) {
            if window.delegate === self { window.delegate = next }
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard next?.windowShouldClose?(sender) ?? true else { return false }
            let decision = Decision()
            mayClose(sender) {
                // `close()` does not ask the delegate again
                // (https://developer.apple.com/documentation/appkit/nswindow/close()).
                if decision.isPending { decision.closesNow = true } else { sender.close() }
            }
            decision.isPending = false
            return decision.closesNow
        }

        @MainActor private final class Decision {
            var isPending = true
            var closesNow = false
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || next?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            next?.responds(to: selector) == true ? next : super.forwardingTarget(for: selector)
        }
    }

    final class ObserverView: NSView {
        var onClose: @MainActor () -> Void
        private let onOpen: @MainActor (NSWindow) -> Void
        /// Held here because a window does not retain its delegate.
        let gate: CloseGate
        private weak var observedWindow: NSWindow?

        init(
            mayClose: @escaping Permission, onClose: @escaping @MainActor () -> Void,
            onOpen: @escaping @MainActor (NSWindow) -> Void
        ) {
            self.onClose = onClose
            self.onOpen = onOpen
            gate = CloseGate(mayClose: mayClose)
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("not decoded from a nib")
        }

        /// Observes only the window the view is in now, so another window
        /// closing, or this view moving to a new window, is not mistaken for
        /// this window's close. The selector form needs no removal when the
        /// view goes away: since macOS 10.11 the notification center drops
        /// such an observer itself
        /// (https://developer.apple.com/documentation/foundation/notificationcenter/addobserver(_:selector:name:object:)).
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            if let observedWindow {
                center.removeObserver(self, name: NSWindow.willCloseNotification, object: observedWindow)
                gate.leave(observedWindow)
            }
            observedWindow = window
            guard let window else { return }
            gate.stand(before: window)
            onOpen(window)
            center.addObserver(self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: window)
        }

        @objc private func windowWillClose(_ notification: Notification) {
            onClose()
        }
    }
}
