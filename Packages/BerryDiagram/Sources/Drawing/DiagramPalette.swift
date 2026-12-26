import CoreGraphics

/// A colour in sRGB. A `CGColor` is made from it while drawing, so that a
/// palette is a plain value.
public struct DiagramColor: Sendable, Hashable {
    public let red, green, blue: UInt8

    public init(_ hex: UInt32) {
        red = UInt8(hex >> 16 & 0xFF)
        green = UInt8(hex >> 8 & 0xFF)
        blue = UInt8(hex & 0xFF)
    }

    private init(red: UInt8, green: UInt8, blue: UInt8) {
        (self.red, self.green, self.blue) = (red, green, blue)
    }

    /// This colour with `share` of another one over it.
    func covered(by other: DiagramColor, share: Double) -> DiagramColor {
        func mix(_ from: UInt8, _ to: UInt8) -> UInt8 {
            UInt8((Double(from) + (Double(to) - Double(from)) * share).rounded())
        }
        return DiagramColor(red: mix(red, other.red), green: mix(green, other.green), blue: mix(blue, other.blue))
    }

    var cgColor: CGColor {
        CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }
}

/// The colours of a diagram. Text has a contrast of at least 4.5 to what is
/// behind it, and lines one of at least 3
/// (https://www.w3.org/TR/WCAG22/#contrast-minimum). No colour is the only
/// sign of anything: keys differ in shape, and a schema has its name on the
/// card.
public struct DiagramPalette: Sendable, Equatable {
    public var canvas: DiagramColor
    public var card: DiagramColor
    public var header: DiagramColor
    public var border: DiagramColor
    public var text: DiagramColor
    public var secondaryText: DiagramColor
    public var line: DiagramColor
    public var key: DiagramColor
    /// The columns that a card seen from far away does not name.
    public var bar: DiagramColor
    /// The table the diagram was opened from.
    public var rootHeader: DiagramColor
    public var rootText: DiagramColor
    public var rootSecondaryText: DiagramColor
    /// What is pointed at or selected.
    public var accent: DiagramColor
    /// The ring around what a search found.
    public var found: DiagramColor
    /// The ground of a note, on which `text` is written.
    public var note: DiagramColor
    /// How much of the canvas is in the colours of what does not belong to the
    /// selection.
    public var veil: Double
    /// One for each schema when there are several.
    public var groups: [DiagramColor]

    public static let light = DiagramPalette(
        canvas: .init(0xF5F5F7), card: .init(0xFFFFFF), header: .init(0xF0F1F4), border: .init(0xC9CCD2),
        text: .init(0x1D1D1F), secondaryText: .init(0x5F636B), line: .init(0x7A808A), key: .init(0x8A5A00),
        bar: .init(0xE1E3E8), rootHeader: .init(0x3A3F4A), rootText: .init(0xFFFFFF), rootSecondaryText: .init(0xC9CCD2),
        accent: .init(0x007AFF), found: .init(0xC25E00), note: .init(0xFFF4CC), veil: 0.65,
        groups: [0x2F6FDE, 0x0F7F86, 0x2E7D32, 0x6B7300, 0xB35300, 0xC22F45, 0x7B4BC9, 0x5F6673].map { DiagramColor($0) }
    )

    public static let dark = DiagramPalette(
        canvas: .init(0x1E1E1E), card: .init(0x2A2A2D), header: .init(0x343438), border: .init(0x48484D),
        text: .init(0xF2F2F4), secondaryText: .init(0xA6ABB5), line: .init(0x8B919C), key: .init(0xF0B84A),
        bar: .init(0x44444A), rootHeader: .init(0xDDE1E8), rootText: .init(0x1D1D1F), rootSecondaryText: .init(0x5F636B),
        accent: .init(0x0A84FF), found: .init(0xFFB340), note: .init(0x453C1E), veil: 0.65,
        groups: [0x6FA3FF, 0x4CC3CB, 0x6CCB74, 0xC3CC4B, 0xFFA35C, 0xFF8093, 0xB794FF, 0xA8AFBD].map { DiagramColor($0) }
    )

    /// For a picture that goes into a document or a chat, where the grey of
    /// the canvas would be a grey box. It is the light one whatever the
    /// appearance of the app.
    public static let picture: DiagramPalette = {
        var palette = light
        palette.canvas = .init(0xFFFFFF)
        return palette
    }()

    /// The palette for a Mac that is set to increase contrast. Nothing is
    /// made fainter there.
    public var withIncreasedContrast: DiagramPalette {
        var palette = self
        palette.border = line
        palette.line = secondaryText
        palette.veil = 0
        return palette
    }

    /// For what does not belong to the selection. A see-through layer over the
    /// picture looks the same, but to blend every pixel took most of a frame.
    var faint: DiagramPalette {
        func faint(_ color: DiagramColor) -> DiagramColor { color.covered(by: canvas, share: veil) }
        return DiagramPalette(
            canvas: canvas, card: faint(card), header: faint(header), border: faint(border), text: faint(text),
            secondaryText: faint(secondaryText), line: faint(line), key: faint(key), bar: faint(bar), rootHeader: faint(rootHeader),
            rootText: faint(rootText), rootSecondaryText: faint(rootSecondaryText), accent: faint(accent), found: found, note: faint(note),
            veil: veil, groups: groups.map(faint)
        )
    }

    /// The ground of a row whose key is pointed at or selected.
    var litRow: DiagramColor { card.covered(by: accent, share: 0.16) }

    /// The ground of a row that a search found.
    var foundRow: DiagramColor { card.covered(by: found, share: 0.12) }

    /// The ground of an area: the canvas with a little of its colour.
    func area(_ color: Int) -> DiagramColor { canvas.covered(by: groups[color % groups.count], share: 0.1) }

    /// The ground of a card's header: the colour of its schema over the plain
    /// one, light enough to read text on.
    func header(ofGroup group: Int?) -> DiagramColor {
        guard let group else { return header }
        return header.covered(by: groups[group % groups.count], share: 0.12)
    }
}
