import AppKit
import SwiftUI
import Testing

@testable import BerryUI

/// What assistive technology gets of the shared icon controls. That every
/// other icon button has a name is checked by scripts/check-ui-texts.py.
@MainActor
@Suite("Names of icon buttons")
struct IconNameTests {
    private struct Element: Equatable {
        let name: String?
        let isEnabled: Bool
        let isSelected: Bool

        init(name: String?, isEnabled: Bool = true, isSelected: Bool = false) {
            self.name = name
            self.isEnabled = isEnabled
            self.isSelected = isSelected
        }

        /// SwiftUI's elements answer the calls of `NSAccessibilityProtocol`
        /// without conforming to it.
        init(_ element: NSObject) {
            name = element.value(forKey: "accessibilityLabel") as? String
            isEnabled = element.value(forKey: "accessibilityEnabled") as? Bool ?? false
            isSelected = element.value(forKey: "accessibilitySelected") as? Bool ?? false
        }
    }

    /// The elements in `view`, which SwiftUI makes only while an assistive
    /// technology asks for them.
    private func elements(in view: some View) async throws -> [Element] {
        let isAsking = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        NSApplication.shared.accessibilitySetValue(true, forAttribute: isAsking)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 100), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            NSApplication.shared.accessibilitySetValue(false, forAttribute: isAsking)
        }
        for _ in 0..<2_000 {
            host.layoutSubtreeIfNeeded()
            let children = host.accessibilityChildren() ?? []
            if !children.isEmpty { return children.compactMap { $0 as? NSObject }.map(Element.init) }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("SwiftUI made no elements")
        return []
    }

    @Test(arguments: [true, false]) func aToolbarButtonKeepsItsNameWithoutItsTitle(showsTitle: Bool) async throws {
        let button = Button {} label: { Label("Run it", systemImage: "play.fill") }
            .buttonStyle(IconButtonStyle(showsLabel: showsTitle))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showsTitle))
        let shown = try await elements(in: VStack { button; button.disabled(true) })
        #expect(shown == [Element(name: "Run it"), Element(name: "Run it", isEnabled: false)])
    }

    @Test func anIconButtonSaysWhatItIsForAndThatItIsOn() async throws {
        let button = Button {} label: { Image(systemName: "trash") }.buttonStyle(.plain)
        let shown = try await elements(in: VStack {
            button.iconName("Delete")
            button.iconName("Delete", spoken: "Delete saved query Monthly sales")
            button.iconName("History").accessibilityAddTraits(.isSelected)
        })
        #expect(shown == [Element(name: "Delete"), Element(name: "Delete saved query Monthly sales"), Element(name: "History", isSelected: true)])
    }
}
