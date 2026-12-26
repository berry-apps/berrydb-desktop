import SwiftUI

/// Two texts of one thing side by side, with what only one of them has
/// marked: struck through before, underlined after, so the difference does
/// not rest on a colour. Where neither is the older one both are underlined.
struct TextComparisonView: View, Equatable {
    let before: String
    let after: String
    /// What stands above each text where it is not a matter of time.
    var beforeTitle: String?
    var afterTitle: String?
    /// For two texts of which none came before the other.
    var marksAlike = false

    /// With `equatable()` the texts are compared once, not at each redraw of
    /// what is around them.
    nonisolated static func == (one: Self, other: Self) -> Bool {
        guard one.before == other.before, one.after == other.after else { return false }
        guard one.beforeTitle == other.beforeTitle, one.afterTitle == other.afterTitle else { return false }
        return one.marksAlike == other.marksAlike
    }

    var body: some View {
        let comparison = TextComparison(before, after)
        HStack(alignment: .top, spacing: BerryTheme.Space.md) {
            side(beforeTitle ?? L("Before"), comparison.before) { text in
                if marksAlike { return Self.underline(&text, .yellow) }
                text.strikethroughStyle = .single
                text.backgroundColor = Color.red.opacity(0.15)
            }
            Divider()
            side(afterTitle ?? L("After"), comparison.after) { text in Self.underline(&text, marksAlike ? .yellow : .green) }
        }
    }

    private static func underline(_ text: inout AttributedString, _ color: Color) {
        text.underlineStyle = .single
        text.backgroundColor = color.opacity(0.15)
    }

    private func side(_ title: String, _ pieces: [TextComparison.Piece], mark: (inout AttributedString) -> Void) -> some View {
        let text = pieces.reduce(into: AttributedString()) { text, piece in
            var part = AttributedString(piece.text)
            if piece.isDifferent { mark(&part) }
            text += part
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(text).font(.callout.monospaced()).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What two texts have in common, word by word.
struct TextComparison: Equatable {
    struct Piece: Equatable {
        var text: String
        let isDifferent: Bool
    }

    let before: [Piece]
    let after: [Piece]

    /// The work grows with the words times the differences, so texts of more
    /// words than this are compared by line.
    static let maximumWords = 1_000

    init(_ before: String, _ after: String) {
        var old = Self.words(before)
        var new = Self.words(after)
        if max(old.count, new.count) > Self.maximumWords { (old, new) = (Self.lines(before), Self.lines(after)) }
        var removed: Set<Int> = []
        var inserted: Set<Int> = []
        // Spacing alone is not a difference.
        let key = { (text: String) in text.trimmingCharacters(in: .whitespacesAndNewlines) }
        for change in new.map(key).difference(from: old.map(key)) {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }
        self.before = Self.pieces(old, removed)
        self.after = Self.pieces(new, inserted)
    }

    /// Each word or sign with the spacing behind it.
    private static func words(_ text: String) -> [String] {
        var words: [String] = []
        var isWord = false
        for character in text {
            let continues = character.isLetter || character.isNumber || character == "_"
            if character.isWhitespace, !words.isEmpty {
                words[words.count - 1].append(character)
                isWord = false
            } else if continues, isWord {
                words[words.count - 1].append(character)
            } else {
                words.append(String(character))
                isWord = continues
            }
        }
        return words
    }

    private static func lines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { $0 + "\n" }
    }

    private static func pieces(_ parts: [String], _ different: Set<Int>) -> [Piece] {
        var pieces: [Piece] = []
        for (place, part) in parts.enumerated() {
            let isDifferent = different.contains(place)
            if pieces.last?.isDifferent == isDifferent {
                pieces[pieces.count - 1].text += part
            } else {
                pieces.append(Piece(text: part, isDifferent: isDifferent))
            }
        }
        return pieces
    }
}
