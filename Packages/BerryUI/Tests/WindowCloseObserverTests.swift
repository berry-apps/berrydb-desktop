import AppKit
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Window close observer")
struct WindowCloseObserverTests {
    /// The workspace's teardown hangs on this: AppKit posts
    /// `NSWindow.willCloseNotification` for the window the observer's view
    /// sits in, whether the user or the app closes it.
    @Test func closingTheWindowRunsTheActionOnce() async throws {
        var closes = 0
        let hosting = NSHostingView(rootView: Color.clear.background(WindowCloseObserver(onClose: { closes += 1 })))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        // Never ordered on screen, as in the other window tests; closing a
        // window that was never shown still posts the notification.
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        #expect(closes == 0)

        window.close()
        #expect(closes == 1)

        // Another window closing is not this one's close.
        let other = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        other.isReleasedWhenClosed = false
        other.close()
        #expect(closes == 1)
    }

    /// The question about unsaved work is a sheet, so the answer comes long
    /// after the window asked whether it may close.
    @Test func aWindowStaysUntilItMayClose() async throws {
        final class Delegate: NSObject, NSWindowDelegate {
            var allows = true
            var resizes = 0
            func windowShouldClose(_ sender: NSWindow) -> Bool { allows }
            func windowDidResize(_ notification: Notification) { resizes += 1 }
        }
        var closes = 0
        var agree: (@MainActor () -> Void)?
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let delegate = Delegate()
        window.delegate = delegate
        let hosting = NSHostingView(rootView: Color.clear.background(WindowCloseObserver(
            mayClose: { _, close in agree = close }, onClose: { closes += 1 }
        )))
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        // The window's own delegate still gets everything else, and its own
        // refusal counts.
        window.setContentSize(NSSize(width: 300, height: 200))
        #expect(delegate.resizes > 0)
        delegate.allows = false
        window.performClose(nil)
        #expect(agree == nil)

        delegate.allows = true
        window.performClose(nil)
        #expect(closes == 0)
        let close = try #require(agree)
        close()
        #expect(closes == 1)
    }
}
