import BerryDriverKit
import Foundation

/// The words of a statement or clause that adds or sets a part of a table, to
/// be compared with what the server shows of that part afterwards. A server
/// writes much of it anew, so only a text that agrees tells something.
/// Letters are compared without their case.
public struct WrittenDefinition: Hashable, Sendable {
    private let own: [String]
    private let driver: DriverID

    init(_ tokens: [SQLToken], in text: String, driver: DriverID) {
        own = Self.words(of: tokens, in: text)
        self.driver = driver
    }

    private static func words(of tokens: [SQLToken], in text: String) -> [String] {
        tokens.compactMap { token -> String? in
            let written = token.text(in: text)
            switch token.kind {
            case .word: return written.lowercased()
            case .quotedIdentifier: return SQLStatementClassifier.unquoted(written).lowercased()
            case .executableComment: return nil
            default: return written == ";" ? nil : written
            }
        }
    }

    private func words(of shown: String) -> [String] {
        let tokens = SQLLexer.lex(shown, driver: driver).statements.flatMap(\.tokens)
        return Self.words(of: tokens, in: shown)
    }

    private func has(_ part: [String]) -> Bool {
        guard !part.isEmpty, part.count <= own.count else { return false }
        return (0...(own.count - part.count)).contains { own[$0...].starts(with: part) }
    }

    /// Whether the words of `clause` stand in it one after the other.
    public func says(_ clause: String) -> Bool { has(words(of: clause)) }

    /// Whether `columns` stand in it as a whole list in parentheses.
    public func lists(_ columns: String) -> Bool { has(["("] + words(of: columns) + [")"]) }

    /// Whether it gives the condition of a check, or ends with that of an
    /// index. The server can put more parentheses around one.
    public func hasCondition(_ shown: String, ofIndex: Bool = false) -> Bool {
        var condition = words(of: shown)
        if condition.first == "check" || condition.first == "where" { condition.removeFirst() }
        condition = Self.withoutParentheses(condition)
        guard !condition.isEmpty else { return false }
        guard ofIndex else { return has(["("] + condition + [")"]) }
        guard let start = own.lastIndex(of: "where") else { return false }
        return Self.withoutParentheses(Array(own[(start + 1)...])) == condition
    }

    /// Without the pairs around all of it.
    private static func withoutParentheses(_ words: [String]) -> [String] {
        var rest = words
        while rest.count > 1, rest.first == "(", rest.last == ")" {
            var depth = 0
            var end = 0
            for (place, word) in rest.enumerated() {
                if word == "(" { depth += 1 }
                if word == ")" { depth -= 1 }
                if depth == 0 {
                    end = place
                    break
                }
            }
            guard end == rest.count - 1 else { break }
            rest = Array(rest.dropFirst().dropLast())
        }
        return rest
    }

    /// Whether it gives a view this query. Some servers show the query alone,
    /// others the whole CREATE VIEW.
    public func isQuery(_ shown: String) -> Bool {
        func query(_ words: [String]) -> [String] { Array(words.drop { $0 != "as" }.dropFirst()) }
        let all = words(of: shown)
        let expected = all.first == "create" ? query(all) : all
        return !expected.isEmpty && query(own) == expected
    }

    /// Whether a foreign key in it refers to these columns. A text that names
    /// no columns means the primary key, which it does not tell.
    public func refers(toTable table: String, schema: String?, columns: String) -> Bool {
        let target = [table.lowercased(), "("] + words(of: columns) + [")"]
        if has(["references"] + target) { return true }
        return schema.map { has(["references", $0.lowercased(), "."] + target) } ?? false
    }
}
