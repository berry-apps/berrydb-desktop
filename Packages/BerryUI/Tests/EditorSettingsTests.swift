import AppKit
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Font and size of the editors", .serialized)
struct EditorSettingsTests {
    private let defaults: UserDefaults
    private let settings: EditorSettings

    init() throws {
        let name = "EditorSettingsTests-\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        settings = EditorSettings(defaults: defaults)
    }

    private func attributes(_ name: NSAttributedString.Key, in host: EditorHost) -> [AnyHashable?] {
        var found: [AnyHashable?] = []
        host.textView.textStorage?.enumerateAttribute(name, in: NSRange(location: 0, length: host.string.length)) { value, _, _ in
            found.append(value as? AnyHashable)
        }
        return found
    }

    private func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags = .command, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0
        ))
    }

    @Test func theStyleIsKeptAndStaysWithinItsLimits() {
        settings.style = EditorStyle(family: "Menlo", size: 20, tabWidth: 2, wrapsLines: false)
        #expect(EditorSettings(defaults: defaults).style == settings.style)
        defaults.set(4_000, forKey: "berry.editor.fontSize")
        defaults.set(0, forKey: "berry.editor.tabWidth")
        let read = EditorSettings(defaults: defaults).style
        #expect(read.size == 72 && read.tabWidth == 1)
    }

    @Test func aChangeReachesEveryOpenEditorAndNotTheText() throws {
        let hosts = [EditorHost("SELECT 1;\nSELECT 2;", settings: settings), EditorHost("SELECT đơn", settings: settings)]
        for host in hosts {
            host.select(6)
            host.type(" id,")
            host.textView.breakUndoCoalescing()
            while (host.textView.undoManager?.groupingLevel ?? 0) > 0 { host.textView.undoManager?.endUndoGrouping() }
        }
        let texts = hosts.map(\.text), heights = hosts.map { $0.editor.gutter.lines[0].height }, widths = hosts.map(\.editor.gutter.width)
        settings.style.size = 26
        settings.style.family = "Menlo"
        for (index, host) in hosts.enumerated() {
            host.layOut()
            #expect(host.textView.font?.familyName == "Menlo" && host.textView.font?.pointSize == 26)
            #expect(host.editor.gutter.lines[0].height > 1.5 * heights[index] && host.editor.gutter.width > widths[index])
            host.expectNumbersBesideTheirLines()
            #expect(host.text == texts[index] && host.textView.string == texts[index])
            #expect(host.textView.selectedRange() == NSRange(location: 10, length: 0))
            // The step before the change is still the last one, and what it
            // puts back and what is typed next look like the rest.
            host.textView.undoManager?.undo()
            #expect(host.string.length == (texts[index] as NSString).length - 4)
            #expect(host.textView.undoManager?.canUndo == false)
            host.textView.undoManager?.redo()
            #expect(host.text == texts[index])
            host.type("x")
            for attribute in [NSAttributedString.Key.font, .paragraphStyle] {
                #expect(Set(attributes(attribute, in: host)).count == 1)
            }
            #expect(host.fallbacks == 0)
        }
    }

    @Test func aTextSetFromOutsideHasTheStyle() {
        settings.style = EditorStyle(family: "Menlo", size: 18, tabWidth: 8, wrapsLines: true)
        let host = EditorHost("SELECT 1", settings: settings)
        for text in ["", "a\tb", "\tc\n\td"] {
            host.textView.string = text
            host.type("x")
            #expect(attributes(.font, in: host) == [settings.style.font])
            #expect(attributes(.paragraphStyle, in: host) == [settings.style.paragraphStyle])
        }
    }

    @Test func aMissingFontGivesTheStandardOne() {
        let host = EditorHost("SELECT 1", settings: settings)
        settings.style.family = "Berry No Such Font"
        #expect(settings.style.isFontMissing)
        #expect(host.textView.font == .monospacedSystemFont(ofSize: 13, weight: .regular))
        // The name is kept, for Settings to say and for the day it is back.
        #expect(EditorSettings(defaults: defaults).style.family == "Berry No Such Font")
        settings.style.family = ""
        #expect(!settings.style.isFontMissing)
    }

    @Test func fixedWidthFontsAreListedOnTheirOwn() {
        let families = EditorStyle.installedFamilies()
        #expect(families.fixedWidth.contains("Menlo") && families.other.contains("Helvetica"))
        #expect(Set(families.fixedWidth).isDisjoint(with: families.other))
    }

    @Test(arguments: [2, 4, 8]) func aTabIsAsWideAsItsCharacters(_ width: Int) throws {
        settings.style.tabWidth = width
        let host = EditorHost("\tx\n" + String(repeating: " ", count: width) + "x", settings: settings)
        let places = [1, 3 + width].map { host.textView.firstRect(forCharacterRange: NSRange(location: $0, length: 1), actualRange: nil).minX }
        #expect(abs(places[0] - places[1]) < 0.5)
    }

    @Test func aLongLineWrapsOnlyWhenItShould() async throws {
        let host = EditorHost("a\n" + String(repeating: "word ", count: 80) + "end", settings: settings)
        let rows = host.editor.gutter.lines[1].height / host.editor.gutter.lines[0].height
        try #require(rows > 3)
        settings.style.wrapsLines = false
        host.layOut()
        #expect(host.editor.gutter.lines[1].height == host.editor.gutter.lines[0].height)
        host.editor.lastFind.query.text = "end"
        host.editor.perform(.next)
        for _ in 0..<1_000 where host.editor.finder?.isSearching == true { try await Task.sleep(nanoseconds: 5_000_000) }
        host.layOut()
        let match = try #require(host.textView.findHighlights.first)
        #expect(host.textView.visibleRect.contains(match.frame))
        settings.style.wrapsLines = true
        host.layOut()
        #expect(host.editor.gutter.lines.last.map { $0.height / 3 > host.editor.gutter.lines[0].height / rows } == true)
        #expect(host.textView.visibleRect.minX == 0 && host.textView.frame.width == host.editor.scrollView.contentSize.width)
    }

    // MARK: Larger and smaller

    @Test func theKeysChangeTheTabWithTheKeyboard() throws {
        let one = EditorHost("SELECT 1", settings: settings), two = EditorHost("SELECT 1", settings: settings)
        func size(_ host: EditorHost) -> CGFloat? { host.textView.font?.pointSize }
        #expect(!one.window.performKeyEquivalent(with: try key("+", in: one.window)))
        one.window.makeFirstResponder(one.textView)
        for (characters, modifiers, expected) in [
            ("+", [.command, .shift], 14), ("=", .command, 16), ("-", .command, 14), ("-", .command, 13), ("-", .command, 12), ("0", .command, 13),
        ] as [(String, NSEvent.ModifierFlags, CGFloat)] {
            #expect(one.window.performKeyEquivalent(with: try key(characters, modifiers, in: one.window)))
            #expect(size(one) == expected)
        }
        #expect(size(two) == 13 && settings.style.size == 13)
        #expect(!one.window.performKeyEquivalent(with: try key("9", in: one.window)))
        // Also while the keyboard is in the Find bar.
        one.editor.perform(.find)
        #expect(one.window.performKeyEquivalent(with: try key("+", in: one.window)))
        settings.style.size = 20
        #expect(size(one) == 22 && size(two) == 20)
        // Steps past the limit need not be taken back.
        for _ in 0..<40 { one.editor.perform(.larger) }
        #expect(size(one) == 72)
        one.editor.perform(.smaller)
        #expect(try #require(size(one)) < 72)
        #expect(one.textView.undoManager?.canUndo == false && one.text == "SELECT 1")
    }

    /// The tabs of a pane share one view.
    @Test func theSizeStaysWithItsTab() async throws {
        let one = EditorDocument(title: "One", text: "a"), two = EditorDocument(title: "Two", text: "b")
        let host = try PaneHost(one)
        host.editor.perform(.larger)
        #expect(host.editor.textView.font?.pointSize == 14)
        try await host.show(two)
        #expect(host.editor.textView.font?.pointSize == 13)
        try await host.show(one)
        #expect(host.editor.textView.font?.pointSize == 14)
        #expect(one.text == "a" && two.text == "b")
    }

    @Test func theErrorFollowsTheFont() throws {
        let host = EditorHost("SELECT nmae", settings: settings)
        host.editor.errorMark = try #require(ErrorMark(
            .init(sql: host.text, range: NSRange(location: 0, length: 11)), place: NSRange(location: 7, length: 4), among: [], in: host.text, driver: .sqlite
        ))
        host.layOut()
        let before = try #require(host.textView.errorUnderlines.first)
        settings.style.size = 26
        host.layOut()
        let after = try #require(host.textView.errorUnderlines.first)
        #expect(abs(after.width - 2 * before.width) < 1 && after.minY > before.minY)
        #expect(host.editor.gutter.error?.place == 1)
    }

    // MARK: Colors

    @Test func increasedContrastMakesTheColorsStronger() throws {
        func contrast(_ color: NSColor, _ name: NSAppearance.Name) throws -> CGFloat {
            func luminance(_ color: NSColor) -> CGFloat {
                guard let rgb = color.usingColorSpace(.sRGB) else { return 0 }
                func linear(_ part: CGFloat) -> CGFloat { part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4) }
                return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
            }
            var result: CGFloat = 0
            try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                let (text, ground) = (luminance(color), luminance(.textBackgroundColor))
                result = (max(text, ground) + 0.05) / (min(text, ground) + 0.05)
            }
            return result
        }
        typealias Colors = SQLSyntaxHighlighter
        for color in [
            Colors.keywordColor, Colors.functionColor, Colors.typeColor, Colors.quotedIdentifierColor, Colors.stringColor, Colors.numberColor,
            Colors.commentColor, EditorColors.lineNumber,
        ] {
            for (normal, strong) in [(NSAppearance.Name.aqua, NSAppearance.Name.accessibilityHighContrastAqua), (.darkAqua, .accessibilityHighContrastDarkAqua)] {
                let increased = try contrast(color, strong)
                #expect(try increased >= 7 && increased > contrast(color, normal))
            }
        }
    }
}
