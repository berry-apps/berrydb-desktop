import BerryDriverKit

/// A type, default, condition or query of one side, token by token, with the
/// places where it names the schema of its side.
///
/// Two such texts are read in step. Taking the name of the schema out of each
/// by itself is not enough: `public.citext` in `public` and in `tenant1` would
/// become two texts, and a view in `staging` that still reads `dev.orders`
/// would look like the one in `dev`.
struct SpelledText: Sendable {
    struct Piece: Sendable {
        let kind: CatalogToken.Kind
        /// Under the names the source has for tables and columns.
        let text: String
        /// What is between it and the piece before.
        let space: String
        var reference: Reference?
    }

    /// The name of the own schema or database in front of something, or in a
    /// text that is read as a name: `'app.orders_id_seq'::regclass`.
    struct Reference: Sendable {
        /// With the schema, for a person to read.
        let name: String
        /// Whether it is a table, a view or a sequence. Those have a
        /// counterpart in the schema of the other side, so a text there that
        /// names this one means something else. A type or a function can be
        /// one that both share, such as those of an extension.
        let isOwnObject: Bool
        /// False behind the name of a database when it is not known whether it
        /// is the own one.
        let hasCounterpart: Bool
        /// What is left of the piece without the schema. Empty for a word,
        /// and then the dot behind it goes too.
        let rest: String
    }

    let pieces: [Piece]
    /// Whether it keeps its own line breaks.
    let isQuery: Bool

    /// Two texts as they are compared and shown.
    struct Aligned {
        let source: String
        let target: String
        /// Whether both say the same. The two are then one text, and
        /// otherwise two.
        let agrees: Bool
        /// What both name alike although it belongs to the schema of one.
        var shared: Set<SchemaComparison.SharedName> = []
    }

    /// Both agree when every place does: it has the same characters, or the
    /// name of the own schema on each side. Characters that are the same and
    /// name an object in the schema of one side are no agreement.
    ///
    /// Texts that differ are given without the name of the own schema, so
    /// that a reader sees only what does differ. With `keepsNames` they are
    /// given as they were written.
    static func align(source: SpelledText, target: SpelledText, keepsNames: Bool = false) -> Aligned {
        if let (paired, shared) = agreement(source, target) {
            let text = source.written(without: paired)
            return Aligned(source: text, target: text, agrees: true, shared: shared)
        }
        let (one, other) = (source.ownPlaces(beside: target), target.ownPlaces(beside: source))
        if !keepsNames, source.words(without: one) != target.words(without: other) {
            return Aligned(source: source.written(without: one), target: target.written(without: other), agrees: false)
        }
        if source.words() != target.words() { return Aligned(source: source.written(), target: target.written(), agrees: false) }
        // The same characters, which mean the own schema on one side only.
        return one.isEmpty
            ? Aligned(source: source.written(), target: target.written(without: other), agrees: false)
            : Aligned(source: source.written(without: one), target: target.written(), agrees: false)
    }

    /// The places where both name their own schema, or nil when the texts
    /// differ.
    private static func agreement(
        _ source: SpelledText, _ target: SpelledText
    ) -> (paired: Set<Int>, shared: Set<SchemaComparison.SharedName>)? {
        guard source.pieces.count == target.pieces.count else { return nil }
        var paired: Set<Int> = []
        var shared: Set<SchemaComparison.SharedName> = []
        for (place, (first, second)) in zip(source.pieces, target.pieces).enumerated() {
            if let one = first.reference, let other = second.reference, one.hasCounterpart, other.hasCounterpart, one.rest == other.rest {
                paired.insert(place)
                continue
            }
            guard first.text == second.text else { return nil }
            if let one = first.reference, second.reference == nil {
                if one.isOwnObject { return nil }
                shared.insert(.init(side: .source, name: one.name))
            } else if let other = second.reference, first.reference == nil {
                if other.isOwnObject { return nil }
                shared.insert(.init(side: .target, name: other.name))
            }
        }
        return (paired, shared)
    }

    /// Without the name of the own schema, for a text with no counterpart.
    var alone: String { written(without: Set(pieces.indices.filter { pieces[$0].reference != nil })) }

    /// Where the name of the own schema says nothing to a reader. What
    /// `other` names in the same way keeps it, or it would look different.
    private func ownPlaces(beside other: SpelledText) -> Set<Int> {
        Set(pieces.indices.filter { place in
            guard let reference = pieces[place].reference else { return false }
            let length = reference.rest.isEmpty ? 3 : 1
            return reference.isOwnObject || !other.holds(pieces[place...].prefix(length).map(\.text))
        })
    }

    private func holds(_ words: [String]) -> Bool {
        pieces.indices.contains { place in pieces[place...].prefix(words.count).map(\.text) == words }
    }

    // MARK: - Writing

    private func kept(without places: Set<Int>) -> [Piece] {
        var result: [Piece] = []
        var space = ""
        var isDot = false
        for (place, piece) in pieces.enumerated() {
            if isDot {
                isDot = false
                space += piece.space
                continue
            }
            var text = piece.text
            if places.contains(place), let reference = piece.reference {
                text = reference.rest
                isDot = text.isEmpty
            }
            guard !text.isEmpty else {
                space += piece.space
                continue
            }
            result.append(Piece(kind: piece.kind, text: text, space: space + piece.space))
            space = ""
        }
        return result
    }

    private func words(without places: Set<Int> = []) -> [String] { kept(without: places).map(\.text) }

    private func written(without places: Set<Int> = []) -> String {
        let pieces = kept(without: places)
        return isQuery ? pieces.map { $0.space + $0.text }.joined() : Self.joined(pieces)
    }

    /// One spacing for all, which depends on the words and not on the spaces
    /// that were between them.
    static func joined(_ pieces: [Piece]) -> String {
        var result = ""
        var last: Piece?
        for piece in pieces {
            if let last, needsSpace(last, piece) { result += " " }
            result += piece.text
            last = piece
        }
        return result
    }

    private static func needsSpace(_ first: Piece, _ second: Piece) -> Bool {
        if [".", ":", "(", "["].contains(first.text) || [".", ":", ",", ")", "(", "[", "]"].contains(second.text) { return false }
        // Two signs of an operator, as in `>=`, but not the two that would
        // begin a comment.
        if first.text == "-", second.text == "-" { return true }
        return !(first.kind == .symbol && second.kind == .symbol) || [")", "]", ","].contains(first.text)
    }
}
