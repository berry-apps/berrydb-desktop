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

/// Tells when nobody can see the window the view sits in, or the Mac goes to
/// sleep. A window is out of sight in the Dock, while its app is hidden,
/// behind other windows that cover all of it, on another Space and on a
/// locked screen
/// (https://developer.apple.com/documentation/appkit/nswindow/occlusionstate-swift.property).
struct WindowSightObserver: NSViewRepresentable {
    let onChange: @MainActor (_ isAway: Bool) -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView(onChange: onChange) }

    func updateNSView(_ view: ObserverView, context: Context) { view.onChange = onChange }

    final class ObserverView: NSView {
        var onChange: @MainActor (Bool) -> Void
        private var isAsleep = false
        private var isOutOfSight = false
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
            center.addObserver(self, selector: #selector(sightChanged), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            workspace.addObserver(self, selector: #selector(fellAsleep), name: NSWorkspace.willSleepNotification, object: nil)
            workspace.addObserver(self, selector: #selector(wokeUp), name: NSWorkspace.didWakeNotification, object: nil)
            // A window that is about to open is not in sight yet either, and
            // no change may follow. One in the Dock stays there.
            isOutOfSight = window.isMiniaturized
            report()
        }

        @objc private func sightChanged() {
            isOutOfSight = window.map { !$0.occlusionState.contains(.visible) } ?? false
            report()
        }

        @objc private func fellAsleep() { isAsleep = true; report() }
        @objc private func wokeUp() { isAsleep = false; report() }

        private func report() {
            let isAway = isOutOfSight || isAsleep
            guard isAway != reported else { return }
            reported = isAway
            onChange(isAway)
        }
    }
}
