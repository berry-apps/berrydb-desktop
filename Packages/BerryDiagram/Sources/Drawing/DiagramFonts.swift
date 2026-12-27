import CoreGraphics
import CoreText

/// The fonts of a diagram, for measuring and for drawing, so that a text
/// always has the width that the layout made room for.
///
/// The module does not import AppKit, which has the system fonts, so the
/// caller makes them:
///
/// | Role | Font |
/// | --- | --- |
/// | `tableName` | system 13, semibold |
/// | `schemaName` | system 10 |
/// | `columnName` | system 12 |
/// | `primaryKeyName` | system 12, medium |
/// | `columnType` | monospaced system 11 |
/// | `footnote` | system 11 |
/// | `note` | system 12 |
/// | `noteStrong` | system 12, semibold |
/// | `noteEmphasis` | system 12, italic |
/// | `noteCode` | monospaced system 11 |
///
/// Each font is made once and kept, and not made for every text. Core Text
/// allows a font to several threads at a time, which the compiler does not
/// know
/// (https://developer.apple.com/library/archive/documentation/StringsTextFonts/Conceptual/CoreText_Programming/Introduction/Introduction.html).
public struct DiagramFonts: DiagramTextMeasuring, @unchecked Sendable {
    private let fonts: [DiagramTextRole: CTFont]

    public init(_ font: (DiagramTextRole) -> CTFont) {
        fonts = Dictionary(uniqueKeysWithValues: DiagramTextRole.allCases.map { role in (role, Self.made { font(role) }) })
    }

    /// `NSFont.monospacedSystemFont` returns nil now and then when several
    /// threads ask at a time, although its type rules that out: 7 of 1.25
    /// million calls from four threads on macOS 27.3. A text with such a font
    /// ends the app with an exception, so it is asked for again.
    private static func made(_ font: () -> CTFont) -> CTFont {
        while true {
            if let font = unsafeBitCast(font(), to: CTFont?.self) { return font }
        }
    }

    func font(_ role: DiagramTextRole) -> CTFont { fonts[role]! }

    public func width(of text: String, as role: DiagramTextRole) -> CGFloat {
        CTLineGetTypographicBounds(line(text, as: role), nil, nil, nil)
    }

    func line(_ text: String, as role: DiagramTextRole) -> CTLine {
        let attributes = [kCTFontAttributeName: font(role)] as CFDictionary
        return CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attributes))
    }
}
