import BerryDriverKit
import Foundation

/// The part of a statement its server stopped at. A place that does not fit
/// the statement as the app reads it gives none: a wrong one would send the
/// user to a word that is right.
package struct StatementPlace: Equatable {
    /// In UTF-16 units of the statement.
    package let range: NSRange
    /// What the app added to the statement, when the server stopped there.
    /// The range is then the last word of the user.
    package private(set) var addition: String?

    /// `sent` is the text the server got for `statement`: the same, or with
    /// the row limit after it, or with an EXPLAIN before it.
    package init?(_ place: ErrorPlace, in sent: String, of statement: String, driver: DriverID?) {
        let tokens = SQLLexer.lex(statement, driver: driver).statements.flatMap(\.tokens)
        guard let last = tokens.last(where: { $0.kind != .punctuation(";") }) else { return nil }
        let marked: Range<String.Index>
        switch place {
        case .name(let name):
            guard let only = Self.onlyUse(of: name, among: tokens, in: statement) else { return nil }
            marked = only
        case .scalar, .utf8:
            guard let offset = Self.offset(of: place, in: sent) else { return nil }
            let written = statement.utf8[..<last.range.upperBound]
            let start: Int
            if sent.utf8.starts(with: written) {
                start = 0
            } else if sent.hasSuffix(statement) {
                start = sent.utf8.count - statement.utf8.count
            } else {
                return nil
            }
            if offset >= start + written.count {
                marked = last.range
                let added = sent.dropFirst(sent.commonPrefix(with: statement).count)
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ";")))
                if start == 0, !added.isEmpty { addition = added }
            } else {
                // Every server names the start of a token, so anything else
                // was counted in another way.
                guard offset >= start, let index = tokens.firstIndex(where: {
                    $0.range.lowerBound == statement.utf8.index(statement.startIndex, offsetBy: offset - start)
                }) else { return nil }
                marked = Self.whole(from: index, of: tokens)
            }
        }
        range = NSRange(marked, in: statement)
    }

    /// In bytes from the start of `text`; nil outside it.
    private static func offset(of place: ErrorPlace, in text: String) -> Int? {
        switch place {
        case .scalar(let number):
            let scalars = text.unicodeScalars
            guard number > 0, let index = scalars.index(scalars.startIndex, offsetBy: number - 1, limitedBy: scalars.endIndex)
            else { return nil }
            return text.utf8.distance(from: text.startIndex, to: index)
        case .utf8(let offset):
            return (0...text.utf8.count).contains(offset) ? offset : nil
        case .name:
            return nil
        }
    }

    /// All of `a.b.c` or of `<>`, of which servers name the first part, also
    /// when a later one is wrong.
    private static func whole(from index: Int, of tokens: [SQLToken]) -> Range<String.Index> {
        var end = index
        if tokens[index].isName {
            while end + 2 < tokens.count, tokens[end + 1].kind == .punctuation("."), tokens[end + 2].isName { end += 2 }
        } else if tokens[index].isOperator {
            while end + 1 < tokens.count, tokens[end + 1].isOperator,
                  tokens[end + 1].range.lowerBound == tokens[end].range.upperBound { end += 1 }
        }
        return tokens[index].range.lowerBound..<tokens[end].range.upperBound
    }

    /// Where the statement writes `name`, if it does so once. Either can have
    /// a qualifier the other leaves out.
    private static func onlyUse(of name: String, among tokens: [SQLToken], in statement: String) -> Range<String.Index>? {
        let name = name.lowercased()
        var found: Range<String.Index>?
        for index in tokens.indices where tokens[index].isName && (index == 0 || tokens[index - 1].kind != .punctuation(".")) {
            let range = whole(from: index, of: tokens)
            let written = tokens[index...].prefix { $0.range.lowerBound < range.upperBound }.filter(\.isName)
                .map { $0.kind == .word ? $0.text(in: statement) : SQLStatementClassifier.unquoted($0.text(in: statement)) }
                .joined(separator: ".").lowercased()
            guard written == name || written.hasSuffix("." + name) || name.hasSuffix("." + written) else { continue }
            guard found == nil else { return nil }
            found = range
        }
        return found
    }
}

private extension SQLToken {
    var isName: Bool { kind == .word || kind == .quotedIdentifier }

    var isOperator: Bool {
        guard case .punctuation(let scalar) = kind else { return false }
        return "+-*/<>=~!@#%^&|?:".unicodeScalars.contains(scalar)
    }
}
