import CoreGraphics
import CoreText

/// The name of a table where it is all that is left of a card: in one line,
/// somewhat smaller to stay on the card, or in two lines where the name has a
/// place to divide it.
struct NameLabel {
    struct Line {
        let text: ShapedText
        let x: CGFloat
        let baseline: CGFloat
    }

    /// From one baseline to the next, in sizes of the font.
    private static let lineHeight: CGFloat = 1.15

    let lines: [Line]
    /// Of the font of a table's name.
    let scale: CGFloat
    /// With a little room around it.
    let frame: CGRect
    /// Whether the name is on its card as a whole.
    let fits: Bool

    /// The names to draw, with the indexes of their cards. A name goes over
    /// the edge of its card where it has to, as those of cities on a map do,
    /// and one of a table with fewer relationships is left out where it would
    /// run into another.
    static func labels(of scene: DiagramScene, zoom: CGFloat, texts: ShapedTexts) -> [(card: Int, label: NameLabel)] {
        var placed: [(card: Int, label: NameLabel)] = []
        for index in scene.cardsByImportance {
            let label = labels(for: scene.cards[index], zoom: zoom, texts: texts).first { label in
                !placed.contains { $0.label.frame.intersects(label.frame) }
            }
            if let label { placed.append((index, label)) }
        }
        return placed
    }

    /// The ways to write the name of a card, the best one first.
    static func labels(for card: DiagramScene.Card, zoom: CGFloat, texts: ShapedTexts) -> [NameLabel] {
        func shaped(_ string: String) -> ShapedText {
            texts[DiagramScene.Text(string: string, role: .tableName, x: 0, width: .infinity, middle: 0)]
        }
        let fontSize = texts.fontSize(of: .tableName)
        let (largest, smallest) = (DiagramMetrics.nameSize / fontSize / zoom, DiagramMetrics.smallNameSize / fontSize / zoom)
        let capHeight = texts.capHeight(of: .tableName)
        let room = card.frame.insetBy(dx: 1.5 / zoom, dy: 1.5 / zoom)

        let ways = ways(for: card).map { $0.map(shaped) }
        let sizes = ways.map { lines in
            CGSize(
                width: lines.map(\.width).max() ?? 0, height: capHeight + fontSize * lineHeight * CGFloat(lines.count - 1)
            )
        }
        func label(_ way: Int, scale: CGFloat, fits: Bool) -> NameLabel {
            let size = CGSize(width: sizes[way].width * scale, height: sizes[way].height * scale)
            let top = card.frame.midY - size.height / 2
            let lines = ways[way].enumerated().map { index, text in
                Line(
                    text: text, x: card.frame.midX - text.width * scale / 2,
                    baseline: top + (capHeight + fontSize * lineHeight * CGFloat(index)) * scale
                )
            }
            let frame = CGRect(x: card.frame.midX - size.width / 2, y: top, width: size.width, height: size.height)
            return NameLabel(lines: lines, scale: scale, frame: frame.insetBy(dx: -1.5 / zoom, dy: -1.5 / zoom), fits: fits)
        }

        var onCard: [NameLabel] = []
        for (way, size) in sizes.enumerated() {
            let scale = min(largest, room.width / max(size.width, 1), room.height / size.height)
            if scale >= smallest { onCard.append(label(way, scale: scale, fits: true)) }
        }
        // Over the edge, two lines take less room from the names beside them.
        return onCard + [largest, smallest].flatMap { scale in
            ways.indices.reversed().map { label($0, scale: scale, fits: false) }
        }
    }

    /// The lines of each way to write the name. One that two schemas have
    /// needs the schema, whose colour cannot be the only difference.
    static func ways(for card: DiagramScene.Card) -> [[String]] {
        if card.isNameShared, let schema = card.schema?.string {
            return [[schema + "." + card.name.string], [schema + ".", card.name.string]]
        }
        return [[card.name.string], halves(of: card.name.string)].filter { !$0.isEmpty }
    }

    /// The name divided after the underscore nearest to its middle, or before
    /// a capital letter. Empty when it has neither.
    static func halves(of name: String) -> [String] {
        let characters = Array(name)
        guard characters.count > 3 else { return [] }
        let places = (2..<(characters.count - 1)).filter { place in
            let (before, after) = (characters[place - 1], characters[place])
            if before == "_" || before == " " { return true }
            return before.isLowercase && after.isUppercase
        }
        guard let place = places.min(by: { abs(2 * $0 - characters.count) < abs(2 * $1 - characters.count) }) else { return [] }
        return [String(characters[..<place]), String(characters[place...])]
    }
}
