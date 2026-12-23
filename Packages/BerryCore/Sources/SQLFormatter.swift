import Foundation

/// Lightweight SQL pretty-printer. Token-based, dialect-agnostic:
/// puts major clauses on their own lines, indents parenthesised groups, and
/// preserves strings/comments/identifiers verbatim. Not a full reformatter —
/// it makes hand-written and generated SQL readable without reordering logic.
///
/// Only white space and the letter case of keywords change, so a statement
/// does the same after formatting as before. The result is read again, and
/// one whose tokens differ from those of the text is dropped. The engine is
/// not known here: where engines disagree on where a string or a comment
/// ends, the text is left as it is.
public enum SQLFormatter {
    private static let newlineBefore: Set<String> = [
        "SELECT", "FROM", "WHERE", "GROUP", "ORDER", "HAVING", "LIMIT",
        "OFFSET", "UNION", "INSERT", "UPDATE", "DELETE", "SET", "VALUES",
        "JOIN", "INNER", "LEFT", "RIGHT", "FULL", "CROSS", "ON",
        "RETURNING", "WITH",
    ]
    private static let uppercaseKeywords: Set<String> = {
        var set = newlineBefore
        set.formUnion([
            "AND", "OR", "NOT", "AS", "IN", "IS", "NULL", "LIKE", "BETWEEN",
            "DISTINCT", "INTO", "CREATE", "ALTER", "DROP", "TABLE", "VIEW",
            "INDEX", "BY", "ASC", "DESC", "OUTER",
        ])
        return set
    }()

    private struct Token {
        enum Kind { case word, string, name, lineComment, blockComment, symbol }
        enum Gap { case none, space, newline }

        let kind: Kind
        let text: String
        /// What stood before the token.
        let gap: Gap

        var isComment: Bool { kind == .lineComment || kind == .blockComment }
        /// The keyword the token spells, in upper case. Only ASCII letters:
        /// `uppercased()` also makes `SET` of a word that starts with U+017F.
        var keyword: String? {
            guard kind == .word, text.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
            let upper = text.uppercased()
            return uppercaseKeywords.contains(upper) ? upper : nil
        }
    }

    /// Operators that mean the same with and without spaces around them. All
    /// others keep what they have: a minus sign can belong to a number, `@`
    /// to a name, and any run of these characters is one operator
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-OPERATORS).
    private static let spacedOperators: Set<String> = ["=", "<", ">", "<=", ">=", "<>", "!=", "||"]

    /// `sql` formatted, or as it is when `formatted` gives up.
    public static func format(_ sql: String) -> String {
        formatted(sql) ?? sql
    }

    /// The new text for `sql`, or for the part of it in `selection`; nil when
    /// formatting could change what the SQL does. A selection is checked as
    /// part of the whole text, since it can start inside a string or a
    /// comment, where the part alone reads as something else.
    public static func formatted(_ sql: String, selection: NSRange? = nil) -> String? {
        let whole = sql as NSString
        let part = selection ?? NSRange(location: 0, length: whole.length)
        let text = whole.substring(with: part)
        guard let before = tokenize(sql), !hasClientCommand(before), let tokens = tokenize(text) else { return nil }
        var output = layOut(tokens)
        if selection != nil {
            // What separates the selection from its neighbours stays.
            guard !tokens.isEmpty else { return text }
            let scalars = text.unicodeScalars
            let leading = scalars.prefix { whitespace.contains($0) }
            let trailing = scalars.reversed().prefix { whitespace.contains($0) }.reversed()
            output = String(leading) + output + String(String.UnicodeScalarView(trailing))
        }
        guard let after = tokenize(whole.replacingCharacters(in: part, with: output)),
              readsTheSame(before, after), !hasClientCommand(after) else { return nil }
        return output
    }

    /// `GO` and `DELIMITER` are commands of clients, which read them by line.
    private static func hasClientCommand(_ tokens: [Token]) -> Bool {
        tokens.indices.contains { index in
            guard index == 0 || tokens[index].gap == .newline else { return false }
            return ["GO", "DELIMITER"].contains(tokens[index].text.uppercased())
        }
    }

    private static func layOut(_ tokens: [Token]) -> String {
        var output = ""
        var indent = 0
        for (index, token) in tokens.enumerated() {
            if token.text == ")" { indent -= 1 }
            if index > 0 {
                output += space(between: index - 1, and: index, of: tokens, indent: max(indent, 0))
            }
            output += standsAlone(index, in: tokens) ? token.keyword ?? token.text : token.text
            if token.text == "(" { indent += 1 }
        }
        return output
    }

    private static func space(between left: Int, and right: Int, of tokens: [Token], indent: Int) -> String {
        let previous = tokens[left], token = tokens[right]
        let asWritten = token.gap == .none ? "" : " "
        // Indent a top-level list (the SELECT/GROUP BY columns) one step
        // under its clause so columns don't sit flush with the keywords.
        // Items already inside parentheses keep the paren's indent.
        let isListItem = previous.text == "," || (previous.isComment && left > 0 && tokens[left - 1].text == ",")
        let newline = "\n" + String(repeating: "    ", count: isListItem && indent == 0 ? 1 : indent)

        // The line of a `--` comment ends where it did, or it would take in
        // the code after it. The other comments keep their place as well.
        if previous.kind == .lineComment { return newline }
        if previous.isComment || token.isComment {
            return token.gap == .newline || startsClause(right, in: tokens) ? newline : asWritten
        }
        // PostgreSQL joins two strings only over a line break
        // (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-STRINGS).
        if previous.kind == .string, token.kind == .string { return token.gap == .newline ? newline : asWritten }

        if token.text == "," { return "" }
        if previous.text == "," { return newline }
        if startsClause(right, in: tokens) { return newline }
        if previous.text == "(" || token.text == ")" || token.text == ";" { return "" }
        if token.text == "(", previous.keyword != nil { return " " }
        if previous.text == ")" || previous.text == ";" {
            return token.kind == .word && !token.text.hasPrefix(".") ? " " : asWritten
        }
        let hasSpacedOperator = spacedOperators.contains(previous.text) || spacedOperators.contains(token.text)
        return hasSpacedOperator ? " " : asWritten
    }

    /// Clause heads (SELECT/FROM/WHERE/JOIN…) break onto their own line,
    /// but keep "LEFT JOIN"/"GROUP BY" adjacency.
    private static func startsClause(_ index: Int, in tokens: [Token]) -> Bool {
        guard let keyword = tokens[index].keyword, newlineBefore.contains(keyword),
              standsAlone(index, in: tokens) else { return false }
        let joinModifiers: Set<String> = ["LEFT", "RIGHT", "INNER", "FULL", "CROSS", "OUTER"]
        return !(keyword == "JOIN" && joinModifiers.contains(tokens[index - 1].keyword ?? ""))
    }

    /// Whether a word touches nothing it could belong to: in `@from`, `N'a'`
    /// or `"a".order` it is part of a name or a literal.
    private static func standsAlone(_ index: Int, in tokens: [Token]) -> Bool {
        if index > 0, tokens[index].gap == .none, !isSeparator(tokens[index - 1]) { return false }
        guard index + 1 < tokens.count, tokens[index + 1].gap == .none else { return true }
        return isSeparator(tokens[index + 1])
    }

    private static func isSeparator(_ token: Token) -> Bool {
        ["(", ")", ",", ";"].contains(token.text) || spacedOperators.contains(token.text)
    }

    /// Whether the two texts hold the same tokens, apart from the case of
    /// keywords, and touch each other in the same places, apart from those
    /// where white space makes no difference.
    private static func readsTheSame(_ before: [Token], _ after: [Token]) -> Bool {
        guard before.count == after.count else { return false }
        for index in before.indices {
            let old = before[index], new = after[index]
            guard old.kind == new.kind else { return false }
            if old.text != new.text {
                guard old.keyword == new.text, standsAlone(index, in: before) else { return false }
            }
            guard index > 0 else { continue }
            let previous = before[index - 1]
            if (old.gap == .none) != (new.gap == .none), !isSeparator(previous), !isSeparator(old) { return false }
            if previous.kind == .string, old.kind == .string, old.gap != new.gap { return false }
        }
        return true
    }

    private static let whitespace = Set(" \t\n\r".unicodeScalars)
    private static let quotes = Set("'\"`".unicodeScalars)
    private static let operatorCharacters = Set("+-*/<>=~!@%^&|?:".unicodeScalars)

    private static func isWord(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.alphanumerics.contains(scalar) || "_.$".unicodeScalars.contains(scalar)
    }

    /// The tokens of `sql`: strings, quoted names and comments whole, `( ) , ;`
    /// one by one, runs of operator characters together. Nil when a string,
    /// a name or a comment has no end, or when engines disagree on where it is.
    private static func tokenize(_ sql: String) -> [Token]? {
        let scalars = Array(sql.unicodeScalars)
        var tokens: [Token] = []
        var i = 0
        var gap = Token.Gap.none

        func has(_ scalar: Unicode.Scalar, at index: Int) -> Bool {
            index < scalars.count && scalars[index] == scalar
        }
        func startsComment(_ index: Int) -> Bool {
            has("-", at: index) ? has("-", at: index + 1) : has("/", at: index) && has("*", at: index + 1)
        }
        func text(_ range: Range<Int>) -> String { String(String.UnicodeScalarView(scalars[range])) }

        while i < scalars.count {
            let start = i, c = scalars[i]
            var kind = Token.Kind.symbol
            if whitespace.contains(c) {
                if c == "\n" || c == "\r" { gap = .newline } else if gap == .none { gap = .space }
                i += 1
                continue
            }
            if quotes.contains(c) {
                kind = c == "'" ? .string : .name
                i += 1
                while !has(c, at: i) || has(c, at: i + 1) {
                    guard i < scalars.count else { return nil }
                    let isBackslash = scalars[i] == "\\"
                    // A quote after a backslash stands inside a string of
                    // MySQL and ends one of most other engines.
                    if isBackslash, has(c, at: i + 1) { return nil }
                    i += isBackslash || scalars[i] == c ? 2 : 1
                }
                i += 1
            } else if c == "#" || (c == "-" && startsComment(i)) {
                kind = .lineComment
                while i < scalars.count, scalars[i] != "\n" { i += 1 }
                // PostgreSQL ends a comment at a carriage return as well.
                if c == "-", scalars[start..<i].dropLast().contains("\r") { return nil }
                // MySQL reads `--` as two minus signs unless white space
                // follows. `#` starts a comment there, the name of a
                // temporary table on SQL Server and an operator on
                // PostgreSQL. The line stays as it is, which suits them all
                // unless it opens something that ends on a later line.
                let isCommentEverywhere = c == "-" && (start + 2 == i || whitespace.contains(scalars[start + 2]))
                // A row of `#` or `-` is passed at once: one call for each
                // would take minutes, and the stack, for a long one. The last
                // two of a row of `-` start a comment on MySQL as well.
                let rowEnd = scalars[start..<i].firstIndex { $0 != c } ?? i
                let rest = c == "-" && rowEnd - start > 2 ? rowEnd - 2 : rowEnd
                if !isCommentEverywhere, tokenize(text(rest..<i)) == nil { return nil }
            } else if startsComment(i) {
                kind = .blockComment
                i += 2
                while !(has("*", at: i) && has("/", at: i + 1)) {
                    // PostgreSQL and SQL Server nest comments, MySQL and
                    // SQLite do not.
                    guard i < scalars.count, !startsComment(i) || scalars[i] == "-" else { return nil }
                    i += 1
                }
                i += 2
            } else if c == "[" {
                // A name of SQL Server and SQLite, or an index or a list.
                kind = .name
                while i < scalars.count, scalars[i] != "]" { i += 1 }
                guard i < scalars.count, !has("]", at: i + 1), let inner = tokenize(text(start + 1..<i)) else { return nil }
                if inner.contains(where: { $0.isComment || $0.text.hasPrefix("[") }) { return nil }
                i += 1
            } else if c == "\\" {
                // Outside a string it starts a psql command, which ends with
                // its line.
                return nil
            } else if isWord(c) {
                kind = .word
                while i < scalars.count, isWord(scalars[i]) { i += 1 }
                // The body of a PostgreSQL function stands between two of
                // these, in a language of its own.
                if c == "$", scalars[start + 1..<i].contains("$") { return nil }
            } else {
                i += 1
                let isOperator = operatorCharacters.contains(c)
                while isOperator, i < scalars.count, operatorCharacters.contains(scalars[i]), !startsComment(i) { i += 1 }
            }
            tokens.append(Token(kind: kind, text: text(start..<i), gap: gap))
            gap = .none
        }
        return tokens
    }
}
