import AppKit
import BerryKeyValueKit
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Redis browser layout", .serialized, .oneKeyboard)
struct KeyValueBrowserLayoutTests {
    @Test func wrappingTheToolbarPreservesThePatternFieldAndFocus() throws {
        let view = KeyValueBrowserView(model: KeyBrowserModel(
            capabilities: .init(numberedDatabases: true), database: 0,
            settings: KeyBrowserSettings(profileID: nil, defaults: .standard), access: FakeKeyValueStore().access
        ))
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        letTheViewUpdate()
        let field = try #require(findPatternField(in: host))
        #expect(window.makeFirstResponder(field))
        let responder = try #require(window.firstResponder)
        for width in [480.0, 900, 600, 900] {
            window.setContentSize(NSSize(width: width, height: 600))
            host.layoutSubtreeIfNeeded()
            letTheViewUpdate()
            #expect(findPatternField(in: host) === field)
            #expect(window.firstResponder === responder)
        }
    }

    /// Runs the run loop instead of suspending, which would let another test
    /// in: SwiftUI takes the focus from a field here when a test puts it into
    /// a field of its own window.
    private func letTheViewUpdate() { CFRunLoopRunInMode(.defaultMode, 0.05, false) }

    private func findPatternField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        for child in view.subviews {
            if let field = findPatternField(in: child) { return field }
        }
        return nil
    }
}
