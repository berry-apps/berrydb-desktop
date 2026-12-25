import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// How often the Processes view reads the list by itself.
enum RefreshInterval: Int, CaseIterable, Sendable {
    case off = 0
    case twoSeconds = 2
    case fiveSeconds = 5
    case tenSeconds = 10
    case thirtySeconds = 30

    var duration: Duration { .seconds(rawValue) }

    var title: String {
        self == .off ? L("Off") : L("Every \(rawValue) seconds")
    }

    /// The choice for every connection, kept from one time to the next.
    static var saved: RefreshInterval {
        get {
            let stored = UserDefaults.standard.object(forKey: key) as? Int
            return stored.flatMap(RefreshInterval.init(rawValue:)) ?? .fiveSeconds
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    private static let key = "berry.processes.refresh"
}

/// Tells when nobody can see the window the view sits in: it is in the Dock,
/// the app is hidden, or the Mac goes to sleep. A window behind another one
/// counts as seen, since a part of it may be.
struct WindowSightObserver: NSViewRepresentable {
    let onChange: @MainActor (_ isAway: Bool) -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView(onChange: onChange) }

    func updateNSView(_ view: ObserverView, context: Context) { view.onChange = onChange }

    final class ObserverView: NSView {
        var onChange: @MainActor (Bool) -> Void
        private var isAsleep = false
        private var isMinimized = false
        private var isHiddenApp = false
        private var reported = false

        init(onChange: @escaping @MainActor (Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not decoded from a nib") }

        /// The notification centers drop the observer themselves when the view
        /// goes away, see `WindowCloseObserver`.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            let workspace = NSWorkspace.shared.notificationCenter
            center.removeObserver(self)
            workspace.removeObserver(self)
            guard let window else { return }
            let changes: [(Notification.Name, Selector, Any?)] = [
                (NSWindow.didMiniaturizeNotification, #selector(minimized), window),
                (NSWindow.didDeminiaturizeNotification, #selector(restored), window),
                (NSApplication.didHideNotification, #selector(appHidden), nil),
                (NSApplication.didUnhideNotification, #selector(appShown), nil),
            ]
            for (name, selector, object) in changes { center.addObserver(self, selector: selector, name: name, object: object) }
            workspace.addObserver(self, selector: #selector(fellAsleep), name: NSWorkspace.willSleepNotification, object: nil)
            workspace.addObserver(self, selector: #selector(wokeUp), name: NSWorkspace.didWakeNotification, object: nil)
            isMinimized = window.isMiniaturized
            isHiddenApp = NSApp?.isHidden ?? false
            report()
        }

        @objc private func minimized() { isMinimized = true; report() }
        @objc private func restored() { isMinimized = false; report() }
        @objc private func appHidden() { isHiddenApp = true; report() }
        @objc private func appShown() { isHiddenApp = false; report() }
        @objc private func fellAsleep() { isAsleep = true; report() }
        @objc private func wokeUp() { isAsleep = false; report() }

        private func report() {
            let isAway = isMinimized || isHiddenApp || isAsleep
            guard isAway != reported else { return }
            reported = isAway
            onChange(isAway)
        }
    }
}
