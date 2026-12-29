import Foundation

package extension String {
    /// How a search in a list of names compares: without case, accents and the
    /// width of a letter, whatever the language of macOS is. Fold what is
    /// typed and what is searched.
    var foldedForSearch: String {
        // Most names are ASCII, and folding them is several times slower.
        if isASCII { return lowercased() }
        let folded = folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return String(folded.map { Self.plainLetters[$0] ?? $0 }).precomposedStringWithCanonicalMapping
    }

    fileprivate var isASCII: Bool { utf8.allSatisfy { $0 < 0x80 } }

    /// Those that Unicode takes for letters of their own: d, l and o with a
    /// stroke, and the i without a dot, whose capital is the ASCII one.
    private static let plainLetters: [Character: Character] = ["\u{111}": "d", "\u{142}": "l", "\u{F8}": "o", "\u{131}": "i"]
}

/// A name, or what is typed to find it, folded once for many comparisons.
///
/// Public with `found(by:in:)`, so that every module that uses BerryDriverKit
/// finds a name by the same letters as the sidebar and Quick Open do.
public struct SearchText: Sendable, Equatable {
    /// How a text that was found is spelled beside what was typed.
    public enum Likeness: Int, Sendable {
        /// Case is all that can differ.
        case sameLetters
        /// Accents differ, or a blank stands for `_`.
        case folded
    }

    /// With a blank for each `_`: a name of several words is typed either way.
    public let folded: String
    /// Without case alone, where that is another text than `folded`.
    private let lowercased: String?

    /// Folds `text`, so make one for a name that is searched again and again.
    public init(_ text: String) {
        let plain = text.foldedForSearch
        folded = plain.utf8.contains(UInt8(ascii: "_")) ? plain.replacingOccurrences(of: "_", with: " ") : plain
        let lowercased = text.isASCII ? plain : text.lowercased().precomposedStringWithCanonicalMapping
        self.lowercased = lowercased == folded ? nil : lowercased
    }

    /// `name` with what it belongs to before it, as in `schema.name`.
    package init(_ name: SearchText, of owner: SearchText) {
        folded = owner.folded + "." + name.folded
        let isPlain = owner.lowercased == nil && name.lowercased == nil
        lowercased = isPlain ? nil : (owner.lowercased ?? owner.folded) + "." + (name.lowercased ?? name.folded)
    }

    /// How `typed` stands in this text. Nil when it does not.
    public func likeness(to typed: SearchText) -> Likeness? {
        guard folded.range(of: typed.folded, options: .literal) != nil else { return nil }
        if lowercased == nil, typed.lowercased == nil { return .sameLetters }
        let isSame = (lowercased ?? folded).range(of: typed.lowercased ?? typed.folded, options: .literal) != nil
        return isSame ? .sameLetters : .folded
    }
}

public extension Sequence {
    /// The elements with `typed` in one of their names, and all of them when
    /// nothing is typed. A match in an earlier one of `names` comes first, and
    /// within one name a match in the same letters. The order is else that of
    /// the sequence.
    func found(by typed: String, in names: (Element) -> [SearchText]) -> [Element] {
        let typed = SearchText(typed.trimmingCharacters(in: .whitespaces))
        guard !typed.folded.isEmpty else { return Array(self) }
        var ranked: [[Element]] = []
        for element in self {
            for (index, name) in names(element).enumerated() {
                guard let likeness = name.likeness(to: typed) else { continue }
                let rank = index * 2 + likeness.rawValue
                while ranked.count <= rank { ranked.append([]) }
                ranked[rank].append(element)
                break
            }
        }
        return ranked.flatMap { $0 }
    }
}
