import Foundation

/// The columns and constraints of a CREATE TABLE statement as a server
/// writes it, each with its own characters. Used where the catalog has no
/// other place for a detail: MySQL and MariaDB describe a column anew when it
/// changes, and SQLite keeps a table as the text that made it.
///
/// Not a parser of SQL in general. A text it does not recognise gives nil
/// rather than a guess.
package struct CreateTableText: Sendable {
    /// In the order of the statement.
    package let items: [Item]

    package enum Item: Sendable {
        case column(ColumnClauses)
        /// A constraint or an index of the table.
        case other(name: String?, keyword: String, text: String)
    }

    package var columns: [ColumnClauses] {
        items.compactMap { if case .column(let column) = $0 { column } else { nil } }
    }

    /// `quotesNames` is for MySQL and MariaDB, which quote every name, so that
    /// an item beginning with a bare word is no column. SQLite keeps the
    /// statement as it was typed, and there the words of `reserved` begin a
    /// constraint.
    package init?(_ sql: String, quotesNames: Bool) {
        let tokens = CatalogToken.all(in: sql, readsBackslashes: quotesNames)
        let words = tokens.filter { $0.kind != .comment }
        guard words.first?.isWord("CREATE") == true, words.dropFirst().first?.isWord("VIRTUAL") == false,
              let open = tokens.firstIndex(where: { $0.text == "(" }) else { return nil }
        // A name in front, and nothing else: `CREATE TABLE t AS SELECT (…`.
        guard !tokens[..<open].contains(where: { $0.isWord("AS") }) else { return nil }
        var items: [Item] = []
        var depth = 0
        var start = open + 1
        var isClosed = false
        scan: for index in open..<tokens.count {
            switch tokens[index].text {
            case "(": depth += 1
            case ")":
                depth -= 1
                guard depth == 0 else { continue }
                guard let item = Self.item(tokens[start..<index], quotesNames: quotesNames) else { return nil }
                items.append(item)
                isClosed = true
                break scan
            case "," where depth == 1:
                guard let item = Self.item(tokens[start..<index], quotesNames: quotesNames) else { return nil }
                items.append(item)
                start = index + 1
            default: break
            }
        }
        guard isClosed else { return nil }
        self.items = items
    }

    private static let reserved = ["CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN"]

    private static func item(_ tokens: ArraySlice<CatalogToken>, quotesNames: Bool) -> Item? {
        // A comment in front of the item says nothing about it.
        let tokens = tokens.drop { $0.kind == .comment }
        guard let first = tokens.first else { return nil }
        let isConstraint = quotesNames ? first.kind == .word : reserved.contains { first.isWord($0) }
        guard isConstraint else { return ColumnClauses(tokens).map(Item.column) }
        var rest = tokens
        var name: String?
        if first.isWord("CONSTRAINT") {
            rest = rest.dropFirst()
            // MySQL takes the word without a name.
            if let token = rest.first, !reserved.contains(where: { token.isWord($0) }) {
                name = token.name
                rest = rest.dropFirst()
            }
        }
        guard let keyword = rest.first, keyword.kind == .word else { return nil }
        return .other(name: name, keyword: keyword.text.uppercased(), text: rest.sourceText)
    }
}

/// One column of a CREATE TABLE statement, cut into clauses.
package struct ColumnClauses: Sendable, Hashable {
    package enum Kind: Sendable, Hashable {
        case characterSet, collation, generated, null, notNull, defaultValue, onUpdate
        /// By its first word, or empty for a comment, which MySQL runs when it
        /// begins with `/*!` and a version.
        case other(String)
    }

    package struct Clause: Sendable, Hashable {
        package let kind: Kind
        package let text: String
        /// Without the words that begin the clause.
        package let value: String
    }

    package let name: String
    /// The name as the statement quotes it.
    package let quotedName: String
    package var type: String
    package private(set) var clauses: [Clause]

    init?(_ tokens: ArraySlice<CatalogToken>) {
        guard let first = tokens.first, first.kind != .symbol, first.kind != .comment else { return nil }
        name = first.name
        quotedName = first.text
        var pieces: [ArraySlice<CatalogToken>] = []
        let rest = tokens.dropFirst()
        var start = rest.startIndex
        var depth = 0
        /// The token before, and for a group in parentheses its end.
        var previous: CatalogToken?
        for index in rest.indices {
            let token = rest[index]
            if token.text == "(" { depth += 1 }
            if token.text == ")" { depth -= 1 }
            guard depth == 0 else { continue }
            if index > start || pieces.isEmpty, Self.begins(token, after: previous) {
                pieces.append(rest[start..<index])
                start = index
            }
            previous = token
        }
        pieces.append(rest[start...])
        guard depth == 0 else { return nil }
        // The part before the first clause is the type; SQLite needs none.
        type = Self.startsClause(rest.first) ? "" : pieces.removeFirst().sourceText
        clauses = pieces.filter { !$0.isEmpty }.map(Self.clause)
    }

    private static let starters: Set<String> = [
        "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT", "COLLATE", "REFERENCES", "GENERATED", "AS",
        "CHARACTER", "CHARSET", "COMMENT", "AUTO_INCREMENT", "ON", "INVISIBLE", "VISIBLE", "COLUMN_FORMAT", "STORAGE",
        "ENGINE_ATTRIBUTE", "SECONDARY_ENGINE_ATTRIBUTE", "COMPRESSED", "WITHOUT", "WITH", "REF_SYSTEM_ID", "SRID",
    ]

    private static func startsClause(_ token: CatalogToken?) -> Bool {
        guard let token else { return true }
        return token.kind == .comment || (token.kind == .word && starters.contains(token.text.uppercased()))
    }

    /// `previous` decides for a word that is the value or a part of the
    /// clause before it: `DEFAULT NULL`, `SET NULL`, `ALWAYS AS`.
    private static func begins(_ token: CatalogToken, after previous: CatalogToken?) -> Bool {
        guard startsClause(token) else { return false }
        guard let previous, previous.kind == .word else { return true }
        let joining = ["DEFAULT", "SET", "NOT", "ALWAYS", "UPDATE", "DELETE", "COLLATE", "COMMENT", "CONSTRAINT"]
        return token.kind == .comment || !joining.contains(previous.text.uppercased())
    }

    private static func clause(_ tokens: ArraySlice<CatalogToken>) -> Clause {
        let text = tokens.sourceText
        guard let first = tokens.first, first.kind == .word else { return Clause(kind: .other(""), text: text, value: text) }
        let second = tokens.dropFirst().first
        func value(after count: Int) -> String { tokens.dropFirst(count).sourceText }
        switch first.text.uppercased() {
        case "NULL": return Clause(kind: .null, text: text, value: "")
        case "NOT" where second?.isWord("NULL") == true: return Clause(kind: .notNull, text: text, value: "")
        case "DEFAULT": return Clause(kind: .defaultValue, text: text, value: value(after: 1))
        case "COLLATE": return Clause(kind: .collation, text: text, value: value(after: 1))
        case "CHARACTER": return Clause(kind: .characterSet, text: text, value: value(after: 2))
        case "CHARSET": return Clause(kind: .characterSet, text: text, value: value(after: 1))
        case "GENERATED": return Clause(kind: .generated, text: text, value: value(after: 3))
        case "AS": return Clause(kind: .generated, text: text, value: value(after: 1))
        case "ON" where second?.isWord("UPDATE") == true: return Clause(kind: .onUpdate, text: text, value: value(after: 2))
        case let word: return Clause(kind: .other(word), text: text, value: value(after: 1))
        }
    }

    /// The expression of a generated column, and whether it is stored.
    package var generation: (expression: String, isStored: Bool)? {
        guard let text = value(of: .generated), let end = text.lastIndex(of: ")") else { return nil }
        let kind = text[text.index(after: end)...].trimmingCharacters(in: .whitespaces).uppercased()
        return (String(text[...end]), kind == "STORED" || kind == "PERSISTENT")
    }

    package func value(of kind: Kind) -> String? { clauses.first { $0.kind == kind }?.value }

    package func has(_ kind: Kind) -> Bool { clauses.contains { $0.kind == kind } }

    package var isNullable: Bool { !has(.notNull) }

    /// The default as SQL; nil for none and for NULL, which is the same.
    package var defaultValue: String? {
        value(of: .defaultValue).flatMap { $0.uppercased() == "NULL" ? nil : $0 }
    }

    /// The whole definition, without the name.
    package var definition: String {
        ([type] + clauses.map(\.text)).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Everything but the parts a caller compares by themselves.
    package var remainder: [Clause] {
        clauses.filter { ![.null, .notNull, .defaultValue].contains($0.kind) }
    }

    // MARK: Changing one part

    /// NULL is written out: a `timestamp` that says nothing is NOT NULL on a
    /// server that has `explicit_defaults_for_timestamp` off
    /// (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_explicit_defaults_for_timestamp).
    package mutating func setNullable(_ isNullable: Bool) {
        clauses.removeAll { $0.kind == .null || $0.kind == .notNull }
        if !isNullable, defaultValue == nil { clauses.removeAll { $0.kind == .defaultValue } }
        let text = isNullable ? "NULL" : "NOT NULL"
        clauses.insert(Clause(kind: isNullable ? .null : .notNull, text: text, value: ""), at: endOfType)
    }

    package mutating func setDefault(_ value: String?) {
        clauses.removeAll { $0.kind == .defaultValue }
        guard let value else { return }
        let position = clauses.lastIndex { $0.kind == .null || $0.kind == .notNull }.map { $0 + 1 } ?? endOfType
        clauses.insert(Clause(kind: .defaultValue, text: "DEFAULT \(value)", value: value), at: position)
    }

    package mutating func removeCharacterSet() {
        clauses.removeAll { $0.kind == .characterSet || $0.kind == .collation }
    }

    /// Puts `text` in the place of the clauses of this kind, or removes them
    /// when it is nil. A collation takes the character set with it, which it
    /// implies.
    package mutating func set(_ kind: Kind, to text: String?) {
        clauses.removeAll { clause in
            // MySQL hides this one from older servers: `/*!80023 INVISIBLE */`.
            let isHidden = clause.kind == .other("") && kind == .other("INVISIBLE") && clause.text.contains("INVISIBLE")
            return clause.kind == kind || isHidden
        }
        if kind == .collation { removeCharacterSet() }
        guard let text else { return }
        // MariaDB takes the check of a column only behind everything else
        // (`field_spec` in https://github.com/MariaDB/server/blob/11.8/sql/sql_yacc.yy).
        let end = clauses.firstIndex { $0.kind == .other("CHECK") } ?? clauses.count
        clauses.insert(Clause(kind: kind, text: text, value: text), at: kind == .collation ? 0 : end)
    }

    /// The character set belongs directly behind the type.
    private var endOfType: Int { clauses.prefix { $0.kind == .characterSet || $0.kind == .collation }.count }
}

/// A piece of SQL text. Quotes inside a string or a name are doubled in what
/// a server writes, also where the session gives a backslash no meaning
/// (checked with MySQL 8.4 and MariaDB 11.8). Only for a string inside an
/// expression MySQL and MariaDB write `\'` (`String::print` in their
/// sources).
package struct CatalogToken: Sendable {
    package enum Kind: Sendable { case word, string, quotedName, comment, symbol }

    package let kind: Kind
    package let source: Substring

    package var text: String { String(source) }

    package func isWord(_ word: String) -> Bool {
        kind == .word && source.compare(word, options: .caseInsensitive) == .orderedSame
    }

    /// The name without its quotes.
    package var name: String {
        guard kind == .quotedName || kind == .string, let open = source.first, source.count >= 2 else { return text }
        let close: Character = open == "[" ? "]" : open
        let inner = String(source.dropFirst().dropLast())
        return inner.replacingOccurrences(of: "\(close)\(close)", with: String(close), options: .literal)
    }

    /// `readsBackslashes` is for text of MySQL and MariaDB, where a backslash
    /// in a string belongs to the character behind it. A quote counts by its
    /// first scalar: with a combining mark behind it, it is another
    /// `Character` and still a quote for the server. `[` begins a name on SQL
    /// Server and SQLite; on PostgreSQL it holds what is in an array, which
    /// `readsArrays` is for.
    package static func all(in sql: String, readsBackslashes: Bool = false, readsArrays: Bool = false) -> [CatalogToken] {
        var tokens: [CatalogToken] = []
        var index = sql.startIndex
        func end(after open: String.Index, closing close: Unicode.Scalar) -> String.Index {
            var index = sql.index(after: open)
            while index < sql.endIndex {
                let next = sql.index(after: index)
                let scalars = sql[index].unicodeScalars
                if scalars.first == close {
                    guard scalars.count == 1, next < sql.endIndex, sql.unicodeScalars[next] == close else { return next }
                    index = sql.index(after: next)
                } else if readsBackslashes, close == "'", sql[index] == "\\", next < sql.endIndex {
                    index = sql.index(after: next)
                } else {
                    index = next
                }
            }
            return sql.endIndex
        }
        while index < sql.endIndex {
            let character = sql[index]
            let rest = sql[index...]
            var stop = sql.index(after: index)
            let kind: Kind
            switch character {
            case _ where character.isWhitespace:
                index = stop
                continue
            case "'": (kind, stop) = (.string, end(after: index, closing: "'"))
            case "\"": (kind, stop) = (.quotedName, end(after: index, closing: "\""))
            case "`": (kind, stop) = (.quotedName, end(after: index, closing: "`"))
            case "[" where !readsArrays: (kind, stop) = (.quotedName, end(after: index, closing: "]"))
            case "-" where rest.hasPrefix("--"):
                (kind, stop) = (.comment, rest.firstIndex(where: \.isNewline) ?? sql.endIndex)
            case "/" where rest.hasPrefix("/*"):
                (kind, stop) = (.comment, rest.dropFirst(2).range(of: "*/")?.upperBound ?? sql.endIndex)
            case _ where character.isLetter || character.isNumber || character == "_" || character == "$":
                kind = .word
                stop = rest.firstIndex { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "$") } ?? sql.endIndex
            default: kind = .symbol
            }
            tokens.append(CatalogToken(kind: kind, source: sql[index..<stop]))
            index = stop
        }
        return tokens
    }
}

package extension [CatalogToken] {
    /// What stands in the parentheses that hold all of it. Nil without them,
    /// and for `(a + b) * c`, which only begins with one.
    var insideParentheses: ArraySlice<CatalogToken>? {
        guard count > 2, first?.text == "(", last?.text == ")" else { return nil }
        var depth = 0
        for (place, token) in enumerated() {
            if token.text == "(" { depth += 1 }
            if token.text == ")" { depth -= 1 }
            if depth == 0, place < count - 1 { return nil }
        }
        return self[1..<(count - 1)]
    }
}

package extension ArraySlice where Element == CatalogToken {
    /// The characters from the first token to the last, spaces included.
    var sourceText: String {
        guard let first, let last else { return "" }
        return String(first.source.base[first.source.startIndex..<last.source.endIndex])
    }
}
