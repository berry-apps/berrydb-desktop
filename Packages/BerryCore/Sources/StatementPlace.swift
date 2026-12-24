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
    /// The server names only the line, and `range` is where it begins.
    package private(set) var isLine = false

    /// `sent` is the text the server got for `statement`: the same, or with
    /// the row limit after it, or with an EXPLAIN before it.
    package init?(_ place: ErrorPlace, in sent: String, of statement: String, driver: DriverID?) {
        let tokens = SQLLexer.lex(statement, driver: driver).statements.flatMap(\.tokens)
        guard let last = tokens.last(where: { $0.kind != .punctuation(";") }) else { return nil }
        let marked: Range<String.Index>
        let line: Int? = switch place {
        case .scalar, .utf8: nil
        case .name(_, let line): line
        case .word(_, let line), .rest(_, let line): line
        }
        if case .name(let name, _) = place, let only = Self.onlyUse(of: name, among: tokens, in: statement) {
            marked = only
        } else {
            let written = statement.utf8[..<last.range.upperBound]
            var word = Self.offset(of: place, in: sent, driver: driver)
            if word == nil, case .word = place, sent.utf8.starts(with: written) {
                // The row limit has a bracket and words the line can have
                // too. It is right by itself, so the user's one is meant.
                word = Self.offset(of: place, in: statement, driver: driver)
            }
            isLine = word == nil
            guard let offset = word ?? line.flatMap({ Self.offset(ofLine: $0, in: sent, driver: driver) }) else { return nil }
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

    /// The first token of a line.
    private static func offset(ofLine line: Int, in text: String, driver: DriverID?) -> Int? {
        tokens(onLine: line, of: text, driver: driver).first.map { text.utf8.distance(from: text.startIndex, to: $0.range.lowerBound) }
    }

    private static func tokens(onLine line: Int, of text: String, driver: DriverID?) -> [SQLToken] {
        var start = text.startIndex
        for _ in 1..<max(line, 1) {
            guard let end = text.utf8[start...].firstIndex(of: UInt8(ascii: "\n")) else { return [] }
            start = text.utf8.index(after: end)
        }
        let end = text.utf8[start...].firstIndex(of: UInt8(ascii: "\n")) ?? text.endIndex
        return SQLLexer.lex(text, driver: driver).statements.flatMap(\.tokens).filter { (start..<end).contains($0.range.lowerBound) }
    }

    /// In bytes from the start of `text`; nil outside it, and for a word that
    /// can be meant in more than one place.
    private static func offset(of place: ErrorPlace, in text: String, driver: DriverID?) -> Int? {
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
        case .word(let word, let line):
            let found = tokens(onLine: line, of: text, driver: driver).filter {
                $0.text(in: text).caseInsensitiveCompare(word) == .orderedSame
            }
            return found.count == 1 ? text.utf8.distance(from: text.startIndex, to: found[0].range.lowerBound) : nil
        case .rest(let rest, let line):
            // The server leaves out what ends the text, and half a letter
            // where it cuts.
            let end = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ";"))
            let rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FFFD}"))
            let whole = String(text.reversed().drop { $0.unicodeScalars.allSatisfy(end.contains) }.reversed())
            let ending = rest.trimmingCharacters(in: end)
            if whole.hasSuffix(ending) { return whole.utf8.count - ending.utf8.count }
            let found = tokens(onLine: line, of: text, driver: driver).filter { text[$0.range.lowerBound...].hasPrefix(rest) }
            return found.count == 1 ? text.utf8.distance(from: text.startIndex, to: found[0].range.lowerBound) : nil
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
