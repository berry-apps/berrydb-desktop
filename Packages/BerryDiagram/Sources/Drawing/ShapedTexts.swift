import CoreGraphics
import CoreText
import Foundation

/// A text as glyphs with their places from its left end, which draws much
/// faster than laying it out for every frame.
struct ShapedText {
    struct Run {
        let font: CTFont
        let glyphs: [CGGlyph]
        let positions: [CGPoint]
    }

    let runs: [Run]
    let width: CGFloat

    /// - Parameter room: the width at which the text is cut: a type in the
    ///   middle, whose end says as much as its start, and a name at its end.
    init(_ text: DiagramScene.Text, fonts: DiagramFonts) {
        var line = fonts.line(text.string, as: text.role)
        var width = CTLineGetTypographicBounds(line, nil, nil, nil)
        if width > text.width + 0.01 {
            let ellipsis = fonts.line("…", as: text.role)
            let type = text.role == .columnType ? CTLineTruncationType.middle : .end
            // Nil when not even the ellipsis fits.
            line = CTLineCreateTruncatedLine(line, text.width, type, ellipsis) ?? ellipsis
            width = CTLineGetTypographicBounds(line, nil, nil, nil)
        }
        self.width = width
        runs = ((CTLineGetGlyphRuns(line) as? [CTRun]) ?? []).map { run in
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
            // Characters that the font does not have are in another one.
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let font = attributes[kCTFontAttributeName as String].map { $0 as! CTFont } ?? fonts.font(text.role)
            return Run(font: font, glyphs: glyphs, positions: positions)
        }
    }
}

/// The texts that were drawn before. Safe to use from several threads: the
/// lock guards the dictionary, and what is in it never changes. It keeps
/// glyphs and not lines, because Core Text allows a `CTLine` to one thread at
/// a time
/// (https://developer.apple.com/library/archive/documentation/StringsTextFonts/Conceptual/CoreText_Programming/Introduction/Introduction.html).
final class ShapedTexts: @unchecked Sendable {
    private struct Key: Hashable {
        let string: String
        let role: DiagramTextRole
        let width: CGFloat
    }

    /// Enough for every text of a diagram of 200 tables with 40 columns.
    private static let limit = 20_000

    let fonts: DiagramFonts
    private let lock = NSLock()
    private var texts: [Key: ShapedText] = [:]
    private let capHeights: [DiagramTextRole: CGFloat]

    init(fonts: DiagramFonts) {
        self.fonts = fonts
        capHeights = Dictionary(uniqueKeysWithValues: DiagramTextRole.allCases.map { ($0, CTFontGetCapHeight(fonts.font($0))) })
    }

    subscript(text: DiagramScene.Text) -> ShapedText {
        let key = Key(string: text.string, role: text.role, width: text.width)
        lock.lock()
        defer { lock.unlock() }
        if let known = texts[key] { return known }
        if texts.count >= Self.limit { texts = [:] }
        let shaped = ShapedText(text, fonts: fonts)
        texts[key] = shaped
        return shaped
    }

    /// The text as it is drawn: cut where it is too long for its room.
    func shown(_ text: DiagramScene.Text) -> String {
        func fits(_ string: String) -> Bool { fonts.width(of: string, as: text.role) <= text.width + 0.01 }
        guard !fits(text.string) else { return text.string }
        func cut(to count: Int) -> String {
            guard text.role == .columnType else { return text.string.prefix(count) + "…" }
            return text.string.prefix(count - count / 2) + "…" + text.string.suffix(count / 2)
        }
        var (least, most) = (0, text.string.count)
        while least < most {
            let middle = (least + most + 1) / 2
            if fits(cut(to: middle)) { least = middle } else { most = middle - 1 }
        }
        return cut(to: least)
    }

    func fontSize(of role: DiagramTextRole) -> CGFloat { CTFontGetSize(fonts.font(role)) }

    func capHeight(of role: DiagramTextRole) -> CGFloat { capHeights[role] ?? 0 }
}
