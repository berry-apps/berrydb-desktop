import AppKit
import BerryDriverKit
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
        /// A text and the choice of a picker are values, not names.
        private(set) var value: String?
        private(set) var width: CGFloat = 0

        static func == (one: Element, other: Element) -> Bool {
            one.name == other.name && one.isEnabled == other.isEnabled && one.isSelected == other.isSelected
        }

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
            value = element.value(forKey: "accessibilityValue") as? String
            width = (element.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue.width ?? 0
        }
    }

    /// The elements in `view`, which SwiftUI makes only while an assistive
    /// technology asks for them, once `isDone` accepts them.
    private func elements(
        in view: some View, size: CGSize = CGSize(width: 400, height: 100), until isDone: ([Element]) -> Bool = { !$0.isEmpty }
    ) async throws -> [Element] {
        let isAsking = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        // The protocol that replaced this method has no way to set it.
        let setValue = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        NSApplication.shared.perform(setValue, with: true, with: isAsking)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            NSApplication.shared.perform(setValue, with: false, with: isAsking)
        }
        var elements: [Element] = []
        for _ in 0..<30_000 {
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

    /// Neither a slow server nor an error leaves the pane without the name
    /// of what it is about.
    @Test(arguments: [true, false]) func theTabOfAnObjectNamesItFromTheFirstMoment(isAnswered: Bool) async throws {
        let server = ObjectServer()
        if isAnswered { server.fail(.detail, with: DriverError.notConnected) } else { server.ignore([.detail]) }
        let state = ObjectTabState(
            ObjectSamples.object(), at: .overview, driver: .postgres, database: "shop", reader: server.reader, pasteboard: .withUniqueName()
        )
        state.show(.overview)
        if isAnswered { await state.waitUntilRead() }
        #expect(!state.hasContent)
        let view = ObjectTabView(state: state, isConnectionLost: false) { _ in }
        _ = try await elements(in: view, size: CGSize(width: 600, height: 400)) { shown in
            shown.contains { $0.name == "orders" || $0.value == "orders" }
        }
        state.close()
        server.answer()
    }

    /// The part of an approval card that takes Return shows nothing itself.
    @Test func whatTakesReturnInACardSaysWhichCardItIs() async throws {
        let card = Text(verbatim: "DELETE FROM orders").modifier(ReturnInCard(title: "Run this?", action: {}))
        let shown = try await elements(in: card) { $0.count > 1 }
        #expect(shown.contains { $0.name == "Run this?" })
        #expect(shown.allSatisfy { ($0.name ?? $0.value)?.isEmpty == false }, "\(shown)")
    }

    /// Without a choice each place looks as it always did, and a choice holds
    /// for all of them.
    @Test(arguments: [nil, true, false] as [Bool?]) func theChoiceOfButtonLabelsHoldsEverywhere(choice: Bool?) async throws {
        let domain = "IconNameTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        if let choice { defaults.set(choice, forKey: AppPreference.showsButtonLabels) }

        let table = TableTabState(object: SchemaObject(kind: .table, name: "t"))
        let loader = DiagramLoader(
            .table(DiagramServer.object("hub")), session: DiagramServer.hub(children: 1).session(),
            reader: DiagramReader(connections: DiagramServer.connections(), limit: .seconds(600))
        )
        let diagram = DiagramTabState(loader: loader, database: "shop", driver: .postgres, pasteboard: .withUniqueName())
        let places: [(String, AnyView, automatic: Bool)] = [
            (L("Run"), AnyView(QueryTabToolbar(canRun: true, isRunning: false, onRun: {}, onStop: {})), false),
            (L("Export…"), AnyView(TableTabView(state: table, session: nil, confirmReread: { $0() })), true),
            (L("Print…"), AnyView(DiagramTabView(state: diagram, isConnectionLost: false, onTable: { _, _ in })), true),
        ]
        for (name, view, automatic) in places {
            let shown = try await elements(in: view.defaultAppStorage(defaults), size: CGSize(width: 900, height: 400)) {
                $0.contains { $0.name == name && $0.width > 0 }
            }
            let button = try #require(shown.first { $0.name == name })
            #expect((button.width > 30) == (choice ?? automatic), "\(name): \(button.width)")
        }

        let chosen = choice.map { $0 ? L("Show") : L("Hide") } ?? L("Automatic")
        let pane = GeneralSettingsView(
            language: LanguagePreference(defaults: defaults, domain: domain), storeURL: { throw CancellationError() }
        )
        let size = CGSize(width: SettingsPaneLayout.width, height: SettingsPaneLayout.height)
        _ = try await elements(in: pane.defaultAppStorage(defaults), size: size) { $0.contains { $0.value == chosen } }
        #expect(defaults.object(forKey: AppPreference.showsButtonLabels) as? Bool == choice)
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
