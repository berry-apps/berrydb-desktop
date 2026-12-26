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
public struct DiagramFonts: DiagramTextMeasuring {
    let font: @Sendable (DiagramTextRole) -> CTFont

    public init(_ font: @escaping @Sendable (DiagramTextRole) -> CTFont) {
        self.font = font
    }

    public func width(of text: String, as role: DiagramTextRole) -> CGFloat {
        CTLineGetTypographicBounds(line(text, as: role), nil, nil, nil)
    }

    func line(_ text: String, as role: DiagramTextRole) -> CTLine {
        let attributes = [kCTFontAttributeName: font(role)] as CFDictionary
        return CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attributes))
    }
}
