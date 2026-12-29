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
        ComparedTexts(
            comparison: TextComparison(before, after), beforeTitle: beforeTitle, afterTitle: afterTitle, marksAlike: marksAlike
        )
    }
}

/// The same for texts that were compared before, off the main actor.
struct ComparedTexts: View {
    let comparison: TextComparison
    var beforeTitle: String?
    var afterTitle: String?
    var marksAlike = false

    var body: some View {
        HStack(alignment: .top, spacing: BerryTheme.Space.md) {
            ComparedText(beforeTitle ?? L("Before"), comparison.before) { text in
                if marksAlike { return Self.underline(&text, .yellow) }
                text.strikethroughStyle = .single
                text.backgroundColor = Color.red.opacity(0.15)
            }
            Divider()
            ComparedText(afterTitle ?? L("After"), comparison.after) { text in Self.underline(&text, marksAlike ? .yellow : .green) }
        }
    }

    private static func underline(_ text: inout AttributedString, _ color: Color) {
        text.underlineStyle = .single
        text.backgroundColor = color.opacity(0.15)
    }
}

/// One side of a comparison, or a text that is compared with nothing.
struct ComparedText: View {
    private let title: String
    private let text: AttributedString

    init(_ title: String, _ pieces: [TextComparison.Piece], mark: (inout AttributedString) -> Void = { _ in }) {
        self.title = title
        text = pieces.reduce(into: AttributedString()) { text, piece in
            var part = AttributedString(piece.text)
            if piece.isDifferent { mark(&part) }
            if piece.linesLeftOut > 0 {
                part = AttributedString(L("Equal lines that are not shown: \(piece.linesLeftOut)") + "\n")
                part.foregroundColor = Color.secondary
            }
            text += part
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(text).font(.callout.monospaced()).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What two texts have in common, word by word.
struct TextComparison: Equatable, Sendable {
    struct Piece: Equatable, Sendable {
        var text: String
        let isDifferent: Bool
        /// Lines that both texts have and that are left out here. Then `text`
        /// is empty.
        var linesLeftOut = 0
    }

    let before: [Piece]
    let after: [Piece]
    /// A part was too large to be compared, so all of it is marked, also the
    /// lines in it that both texts have.
    var isCoarse = false
    /// The end of what differs is left out.
    var isCut = false

    /// The work grows with the words times the differences, so texts of more
    /// words than this are compared by line.
    static let maximumWords = 1_000

    init(_ before: String, _ after: String) {
        var old = Self.words(before)
        var new = Self.words(after)
        let isByLine = max(old.count, new.count) > Self.maximumWords
        if isByLine { (old, new) = (Self.lines(before), Self.lines(after)) }
        var removed: Set<Int> = []
        var inserted: Set<Int> = []
        for change in new.map(Self.key).difference(from: old.map(Self.key)) {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }
        self.before = Self.pieces(old, removed)
        self.after = Self.pieces(new, inserted)
        // One line beside another says nothing about what differs in them.
        isCoarse = isByLine && old.count == 1 && new.count == 1 && !removed.isEmpty
    }

    init(before: [Piece], after: [Piece], isCoarse: Bool, isCut: Bool) {
        self.before = before
        self.after = after
        self.isCoarse = isCoarse
        self.isCut = isCut
    }

    /// Spacing alone is not a difference.
    static func key(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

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

    /// SQL Server keeps the line ends of Windows, which are one `Character`
    /// that is not `"\n"`.
    static func lines(_ text: String) -> [String] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { $0 + "\n" }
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
