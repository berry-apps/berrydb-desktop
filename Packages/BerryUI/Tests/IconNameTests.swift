import AppKit
import SwiftUI
import Testing

@testable import BerryUI

/// What assistive technology gets of the shared icon controls. That every
/// other icon button has a name is checked by scripts/check-ui-texts.py.
/// One test at a time, because asking for the elements is a state of the app.
@MainActor
@Suite("Elements for assistive technology", .serialized)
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
    /// technology asks for them, once `isDone` accepts them.
    private func elements(
        in view: some View, size: CGSize = CGSize(width: 400, height: 100), until isDone: ([Element]) -> Bool = { !$0.isEmpty }
    ) async throws -> [Element] {
        let isAsking = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        NSApplication.shared.accessibilitySetValue(true, forAttribute: isAsking)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            NSApplication.shared.accessibilitySetValue(false, forAttribute: isAsking)
        }
        var elements: [Element] = []
        for _ in 0..<2_000 {
            host.layoutSubtreeIfNeeded()
            elements = Self.elements(below: host)
            if isDone(elements) { return elements }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("The elements did not come: \(elements)")
        return elements
    }

    /// All of them, from the outside in.
    private static func elements(below parent: NSObject) -> [Element] {
        guard parent.responds(to: #selector(NSView.accessibilityChildren)) else { return [] }
        let children = parent.value(forKey: "accessibilityChildren") as? [NSObject] ?? []
        return children.flatMap { [Element($0)] + elements(below: $0) }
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

    /// The row that asks for a restart follows the choice, and looking at the
    /// pane leaves alone what System Settings stored.
    @Test func theLanguagePaneAsksForARestartWhenOneIsNeeded() async throws {
        let domain = "IconNameTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let stored = ["en-GB", "vi-VN"]
        defaults.set(stored, forKey: "AppleLanguages")
        let language = LanguagePreference(defaults: defaults, domain: domain, systemLanguages: ["en-US"], running: "en")
        let pane = GeneralSettingsView(language: language, storeURL: { throw CancellationError() }).defaultAppStorage(defaults)
        let size = CGSize(width: SettingsPaneLayout.width, height: SettingsPaneLayout.height)
        let restart = L("Restart BerryDB")
        var steps: [(LanguagePreference.Choice, asks: Bool)] = [(.vietnamese, true), (.system, false), (.vietnamese, true), (.english, false)]
        _ = try await elements(in: pane, size: size) { shown in
            let asks = shown.contains { $0.name == restart }
            guard let step = steps.first else { return true }
            if language.choice != step.0 {
                // Before the first choice nothing was written.
                if steps.count == 4, shown.isEmpty { return false }
                if steps.count == 4 { #expect(!asks && defaults.stringArray(forKey: "AppleLanguages") == stored) }
                language.choice = step.0
            } else if asks == step.asks {
                steps.removeFirst()
            }
            return false
        }
        #expect(steps.isEmpty)
    }
}
