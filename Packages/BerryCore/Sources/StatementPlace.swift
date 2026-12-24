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
        case .name(_, let number): number
        case .word(_, let number), .rest(_, let number): number
        }
        // The server counts in the text that runs, which can be another one.
        if place.isRead, Self.runsText(tokens, of: statement) { return nil }
        if case .name(let name, _) = place, let only = Self.onlyUse(of: name, among: tokens, in: statement) {
            marked = only
        } else {
            let written = statement.utf8[..<last.range.upperBound]
            var word = Self.offset(of: place, in: sent, driver: driver)
            if word == nil, case .word(let text, let number) = place, sent.utf8.starts(with: written) {
                word = Self.offset(of: text, onLine: number, of: sent, limitedFrom: written.count, driver: driver)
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

    /// Whether the statement runs a text or a procedure: `EXEC (@text)` on SQL
    /// Server, and a `PREPARE` inside what MySQL calls. One that creates a
    /// procedure runs nothing of it.
    private static func runsText(_ tokens: [SQLToken], of statement: String) -> Bool {
        let words = tokens.filter { $0.kind == .word }.map { $0.text(in: statement).lowercased() }
        let creates = ["create", "alter"].contains(words.first)
            && words.prefix(4).contains { ["procedure", "proc", "function", "trigger", "event"].contains($0) }
        return !creates && words.contains { ["exec", "execute", "sp_executesql", "call", "prepare"].contains($0) }
    }

    /// Where `word` is wrong in a line that has it more than once, since the
    /// row limit from `end` on has a bracket and words of the user too. Its
    /// first word is the wrong one only when the user's own stand right, as in
    /// a limit behind another one. Nil when it can be either.
    private static func offset(of word: String, onLine line: Int, of sent: String, limitedFrom end: Int, driver: DriverID?) -> Int? {
        let all = SQLLexer.lex(sent, driver: driver).statements.flatMap(\.tokens)
        let inLine = tokens(onLine: line, of: sent, driver: driver).filter {
            $0.text(in: sent).caseInsensitiveCompare(word) == .orderedSame
        }
        let own = inLine.filter { offset(of: $0, in: sent) < end }
        func following(_ token: SQLToken) -> SQLToken? { all.first { $0.range.lowerBound >= token.range.upperBound } }
        guard let limit = all.first(where: { offset(of: $0, in: sent) >= end }), let next = following(limit) else { return nil }
        guard inLine.contains(limit) else {
            // Behind `ORDER BY` the server reads OFFSET as a name and stops
            // at the number.
            let isEither = next.kind == .number && inLine.contains(next)
            return own.count == 1 && !isEither ? offset(of: own[0], in: sent) : nil
        }
        let standRight = own.allSatisfy {
            guard let after = following($0), after.kind == next.kind else { return false }
            return after.kind != .word || after.text(in: sent).caseInsensitiveCompare("by") == .orderedSame
        }
        if standRight { return offset(of: limit, in: sent) }
        // ORDER is no name without quotes, and in brackets `FORCE ORDER` is
        // right. OFFSET can be a column.
        return own.count == 1 && own[0].depth == 0 && word.lowercased() == "order" ? offset(of: own[0], in: sent) : nil
    }

    /// The first token of a line.
    private static func offset(ofLine line: Int, in text: String, driver: DriverID?) -> Int? {
        tokens(onLine: line, of: text, driver: driver).first.map { offset(of: $0, in: text) }
    }

    private static func offset(of token: SQLToken, in text: String) -> Int {
        text.utf8.distance(from: text.startIndex, to: token.range.lowerBound)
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

private extension ErrorPlace {
    /// Read from the words of a message, and not counted by the server.
    var isRead: Bool {
        switch self {
        case .scalar, .utf8: false
        case .name, .word, .rest: true
        }
    }
}

private extension SQLToken {
    var isName: Bool { kind == .word || kind == .quotedIdentifier }

    var isOperator: Bool {
        guard case .punctuation(let scalar) = kind else { return false }
        return "+-*/<>=~!@#%^&|?:".unicodeScalars.contains(scalar)
    }
}
