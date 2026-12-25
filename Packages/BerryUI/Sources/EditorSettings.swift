import AppKit
import Observation

/// How every query editor sets its text.
struct EditorStyle: Equatable {
    static let sizes: ClosedRange<Double> = 9...72
    static let tabWidths = 1...16

    /// The family of the font; empty for the standard one.
    var family = ""
    var size: Double = 13
    /// In characters.
    var tabWidth = 4
    var wrapsLines = true

    /// Nil when the family is not installed.
    @MainActor static func font(_ family: String, size: Double) -> NSFont? {
        guard !family.isEmpty else { return .monospacedSystemFont(ofSize: size, weight: .regular) }
        let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
        return font?.familyName == family ? font : nil
    }

    /// Larger or smaller in tenths, so that a few keys are enough for a
    /// projector.
    func zoomed(by steps: Int) -> EditorStyle {
        var zoomed = self
        if steps != 0 { zoomed.size = (size * pow(1.1, Double(steps))).rounded().clamped(to: Self.sizes) }
        return zoomed
    }

    @MainActor var isFontMissing: Bool { Self.font(family, size: size) == nil }
    @MainActor var font: NSFont { Self.font(family, size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular) }

    @MainActor var paragraphStyle: NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.tabStops = []
        style.defaultTabInterval = CGFloat(tabWidth) * (" " as NSString).size(withAttributes: [.font: font]).width
        return style
    }

    /// The families for code first. A font says itself whether all of its
    /// characters have one width.
    @MainActor static func installedFamilies() -> (fixedWidth: [String], other: [String]) {
        let manager = NSFontManager.shared
        let names = manager.availableFontNames(with: .fixedPitchFontMask) ?? []
        let fixed = Set(names.compactMap { NSFont(name: $0, size: 13)?.familyName })
        let all = manager.availableFontFamilies.filter { !$0.hasPrefix(".") }
        return (all.filter(fixed.contains), all.filter { !fixed.contains($0) })
    }
}

/// The style of the query editors as it is kept.
@MainActor
@Observable
final class EditorSettings {
    static let shared = EditorSettings(defaults: .standard)
    static let didChange = Notification.Name("EditorSettingsDidChange")

    private enum Key {
        static let family = "berry.editor.fontFamily", size = "berry.editor.fontSize"
        static let tabWidth = "berry.editor.tabWidth", wrapsLines = "berry.editor.wrapsLines"
    }

    private let defaults: UserDefaults

    var style: EditorStyle {
        didSet {
            guard style != oldValue else { return }
            defaults.set(style.family, forKey: Key.family)
            defaults.set(style.size, forKey: Key.size)
            defaults.set(style.tabWidth, forKey: Key.tabWidth)
            defaults.set(style.wrapsLines, forKey: Key.wrapsLines)
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        var style = EditorStyle()
        style.family = defaults.string(forKey: Key.family) ?? style.family
        style.size = (defaults.object(forKey: Key.size) as? Double ?? style.size).clamped(to: EditorStyle.sizes)
        style.tabWidth = (defaults.object(forKey: Key.tabWidth) as? Int ?? style.tabWidth).clamped(to: EditorStyle.tabWidths)
        style.wrapsLines = defaults.object(forKey: Key.wrapsLines) as? Bool ?? style.wrapsLines
        self.style = style
    }
}

private extension Comparable {
    func clamped(to limits: ClosedRange<Self>) -> Self { min(max(self, limits.lowerBound), limits.upperBound) }
}
