import BerryDriverKit
import Foundation

/// Takes out of a failed statement and its error what a reader outside this
/// Mac need not know, and puts it back into what that reader writes.
///
/// A word stays only when it belongs to the language or is a name of the
/// schema. Every literal becomes a word such as `VALUE_1` and every other word
/// one such as `NAME_1`, the same for the same, so the text still shows where
/// something is repeated. What a misspelt word resembles is said beside the
/// text, never the word itself. Comments are dropped.
package struct ValueMask: Sendable {
    package enum Language: Sendable, Equatable {
        case sql(DriverID?)
        /// The MongoDB shell and JSON, where `max` is a word and `Max` is not.
        case script
    }

    /// An error past this many characters is cut before it is read.
    static let messageLimit = 4_000

    private let language: Language
    /// The user sends everything along.
    private let keepsValues: Bool
    /// In front of `VALUE_1` and `NAME_1` when the schema has such a name.
    private let mark: String
    /// Of the language and of the schema, as `key` writes them.
    private let words: Set<String>, nameKeys: Set<String>
    /// As the schema writes them.
    private let names: Set<String>
    private let spellings: Spellings
    /// What was sent for a literal and for any other word, as written.
    private var values: [String: String] = [:], exact: [String: String] = [:]
    /// The spellings of a word without quotes. A server can write it in lower case.
    private var bare: [String: Set<String>] = [:]
    /// The words in all that was left out of the statement.
    private var valueWords: Set<String> = []
    private var valueCount = 0, nameCount = 0
    /// What a placeholder stands for, and what was written for a text with one.
    private var contents: [String: String] = [:], written: [String: String] = [:]
    /// The statement and what was sent for each piece of it.
    private var statement = "", sentPieces: [(range: Range<String.Index>, text: String)] = []

    /// What a misspelt word can mean, and the words that can be values.
    private var candidates: [(new: String, near: [String])] = [], valueNames: Set<String> = []

    /// Lines such as `NAME_1 resembles: FROM`. Of a word that can be a value
    /// the line would tell too much.
    package var resemblances: [String] {
        candidates.filter { !valueNames.contains($0.new) }.map { "\($0.new) resembles: \($0.near.joined(separator: ", "))" }
    }
    /// Whether the statement had comments, which its sent form has not.
    package private(set) var droppedComments = false

    /// Whether an unknown word is compared with every name, for
    /// `resemblances`. A text that nobody wants corrected goes without.
    package var looksForMisspellings = true

    package init(names: [String], language: Language, keepsValues: Bool = false) {
        self.language = language
        self.keepsValues = keepsValues
        self.names = Set(names)
        nameKeys = Set(names.map { Self.key($0, language) })
        words = ValueMaskWords.words(of: language)
        spellings = Spellings(names: self.names, words: language == .script ? words : Set(words.map { $0.uppercased() }))
        let all = names.joined(separator: " ")
        var mark = ""
        while all.range(of: mark + Self.pattern, options: [.regularExpression, .caseInsensitive]) != nil { mark += "X" }
        self.mark = mark
    }

    private static let pattern = "(VALUE|NAME)_[0-9]+"
    /// What the first value and the first other word are called.
    package var examples: (value: String, name: String) { (mark + "VALUE_1", mark + "NAME_1") }

    /// Whether `text` has a word that stands for something left out, and not
    /// for one of `names`. MongoDB itself calls an index `name_1`.
    package static func hasPlaceholder(_ text: String, names: [String], in language: Language) -> Bool {
        let names = Set(names.map { $0.lowercased() })
        let options: NSRegularExpression.Options = language == .script ? [] : .caseInsensitive
        guard let expression = try? NSRegularExpression(pattern: "X*" + pattern, options: options) else { return true }
        let whole = text as NSString
        return expression.matches(in: text, range: NSRange(location: 0, length: whole.length)).contains {
            !names.contains(whole.substring(with: $0.range).lowercased())
        }
    }

    private static func key(_ word: String, _ language: Language) -> String { language == .script ? word : word.lowercased() }
    private func isKnown(_ word: String) -> Bool {
        let key = Self.key(word, language)
        return words.contains(key) || nameKeys.contains(key)
    }

    // MARK: Statement

    /// Whether `mask(statement:)` can tell the values in `text` apart.
    package static func canRead(_ text: String, in language: Language) -> Bool {
        pieces(of: text, in: language).map { !hasTornQuote($0, text.unicodeScalars) } ?? false
    }

    /// Nil when a quote or a comment never closes or a quote closes too early,
    /// or the server decides by its version what is a comment: nothing then
    /// tells what is inside.
    package mutating func mask(statement text: String) -> String? {
        guard !keepsValues else { return text }
        guard let pieces = Self.pieces(of: text, in: language), !Self.hasTornQuote(pieces, text.unicodeScalars) else { return nil }
        let source = text.unicodeScalars
        let inRows = rowValues(in: pieces, of: source)
            .union(Self.typographicQuotes(in: pieces, of: source))
            .union(foreignComments(in: pieces, of: source))
        var sent: [(range: Range<String.Index>, text: String)] = [], index = 0
        while index < pieces.count {
            let piece = pieces[index]
            let last = piece.kind == .number ? Self.lastOfNumbers(at: index, in: pieces, of: source) : index
            let range = piece.range.lowerBound..<pieces[last].range.upperBound
            let place = inRows.contains(index) ? .rowValue : language == .script ? Self.placeInScript(index, in: pieces, of: source) : Place.other
            sent.append((range, self.sent(piece, String(source[range]), inner: String(source[piece.inner]), place)))
            index = last + 1
        }
        (statement, sentPieces) = (text, sent)
        droppedComments = Self.hasComments(pieces, source)
        for content in contents.values { valueWords.formUnion(content.unicodeScalars.split { !Piece.isWord($0) }.map { String($0).lowercased() }) }
        return sentText(sent[...], from: source.startIndex)
    }

    /// Whether a quote has a letter, a digit or another quote right beside it.
    /// Two apostrophes that were not doubled, as in `'Ann's order, Max's list'`,
    /// close every quote, and what stands between them is no word of the
    /// language.
    private static func hasTornQuote(_ pieces: [Piece], _ source: String.UnicodeScalarView) -> Bool {
        func isQuoted(_ piece: Piece) -> Bool { ["'", "\"", "`"].contains(piece.quotes.close) }
        func isLetter(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isAlphabetic || Piece.isDigit(scalar) || scalar == "_" }
        for (last, next) in zip(pieces, pieces.dropFirst()) where last.range.upperBound == next.range.lowerBound {
            if isQuoted(last) {
                if isQuoted(next) || isLetter(source[next.range.lowerBound]) { return true }
            } else if isQuoted(next), isLetter(source[source.index(before: next.range.lowerBound)]) {
                let word = String(source[last.range]).lowercased()
                if !word.hasPrefix("_"), !quotePrefixes.contains(word) { return true }
            }
        }
        return false
    }

    /// What can stand right before a quote, beside the character sets of MySQL
    /// such as `_utf8mb4`.
    private static let quotePrefixes: Set<String> = ["b", "date", "e", "interval", "n", "time", "timestamp", "timestamptz", "x"]

    /// What stands in quotes that no engine reads as such, as in a text that was
    /// pasted from a document. A quote without its other half goes on to the end.
    private static func typographicQuotes(in pieces: [Piece], of source: String.UnicodeScalarView) -> Set<Int> {
        var found: Set<Int> = [], index = 0
        while index < pieces.count {
            let piece = pieces[index], sign = source[piece.range.lowerBound], start = index + 1
            guard piece.kind == .mark || piece.kind == .word, !sign.isASCII, let ends = Self.closers[sign]?.unicodeScalars else {
                index = start
                continue
            }
            let end = pieces[start...].firstIndex { ends.contains(source[$0.range.lowerBound]) } ?? pieces.count
            found.formUnion(start..<end)
            index = end + 1
        }
        return found
    }

    /// The words from `//`, `#` or, on MySQL, a `--` without its blank to the
    /// end of the line. There the engine reads no comment, but its writer did.
    /// `#` begins a name on SQL Server and `#>` is an operator of PostgreSQL.
    private func foreignComments(in pieces: [Piece], of source: String.UnicodeScalarView) -> Set<Int> {
        func isMark(_ marks: String, _ index: Int) -> Bool { Self.isMark(marks, at: index, in: pieces, of: source) }
        func touchesNext(_ index: Int) -> Bool {
            index + 1 < pieces.count && pieces[index].range.upperBound == pieces[index + 1].range.lowerBound
        }
        func beginsComment(_ index: Int) -> Bool {
            let isTouching = touchesNext(index)
            if isMark("/", index) { return isTouching && isMark("/", index + 1) }
            if isMark("-", index) {
                guard isTouching, isMark("-", index + 1), touchesNext(index + 1) else { return false }
                return pieces[index + 2].kind == .word
            }
            guard source[pieces[index].range.lowerBound] == "#", language != .sql(.sqlserver) else { return false }
            return !isTouching || !isMark(">-", index + 1)
        }
        var found: Set<Int> = [], index = 0
        while index < pieces.count {
            guard beginsComment(index) else {
                index += 1
                continue
            }
            let lineEnd = source[pieces[index].range.lowerBound...].firstIndex { $0 == "\n" } ?? source.endIndex
            while index < pieces.count, pieces[index].range.lowerBound < lineEnd {
                found.insert(index)
                index += 1
            }
        }
        return found
    }

    private static func hasComments(_ pieces: [Piece], _ source: String.UnicodeScalarView) -> Bool {
        let gaps = zip([source.startIndex] + pieces.map(\.range.upperBound), pieces.map(\.range.lowerBound) + [source.endIndex])
        return gaps.contains { !source[$0..<$1].allSatisfy(\.properties.isWhitespace) }
    }

    package static func hasComments(_ text: String, in language: Language) -> Bool {
        pieces(of: text, in: language).map { hasComments($0, text.unicodeScalars) } ?? false
    }

    /// A value of a row is one whatever word it is.
    private enum Place { case rowValue, value, key, other }

    private mutating func sent(_ piece: Piece, _ text: String, inner: String, _ place: Place) -> String {
        let new: String
        switch piece.kind {
        case .mark: return text
        case .number: new = placeholder(value: text)
        case .text:
            // The words of JSON stand in quotes too, but only as a key.
            let isWord = place == .key && words.contains(inner.hasPrefix("$") ? String(inner.dropFirst()) : inner)
            guard !inner.isEmpty, !isWord else { return text }
            new = piece.quotes.open + placeholder(value: inner) + piece.quotes.close
        case .name:
            guard place == .rowValue || !names.contains(inner) || wasLeftOut(inner) else { return text }
            new = piece.quotes.open + placeholder(name: inner) + piece.quotes.close
        case .word:
            let sign = String(text.prefix { "@$:#?".contains($0) }), word = String(text.dropFirst(sign.count))
            let isOwn = isKnown(word), isValue = place == .rowValue || place == .value
            guard !word.isEmpty, place == .rowValue || !isOwn || wasLeftOut(word) else { return text }
            new = sign + placeholder(bare: word, isValue: isValue || isOwn)
        }
        written[new] = written[new] ?? text
        return new
    }

    /// Whether a value of a statement that was masked before has a word of
    /// `text`. An error quotes it, and a function can put it into a statement
    /// of its own without quotes.
    private func wasLeftOut(_ text: String) -> Bool {
        text.unicodeScalars.split { !Piece.isWord($0) }.contains { valueWords.contains(String($0).lowercased()) }
    }

    private func sentText(_ sent: ArraySlice<(range: Range<String.Index>, text: String)>, from start: String.Index) -> String {
        var result = "", end = start
        for piece in sent {
            let gap = statement.unicodeScalars[end..<piece.range.lowerBound]
            if gap.allSatisfy(\.properties.isWhitespace) {
                result += String(gap)
            } else {
                result += gap.contains("\n") ? "\n" : " "
            }
            result += piece.text
            end = piece.range.upperBound
        }
        return result
    }

    private static func isMark(_ marks: String, at index: Int, in pieces: [Piece], of source: String.UnicodeScalarView) -> Bool {
        pieces.indices.contains(index) && pieces[index].kind == .mark && marks.unicodeScalars.contains(source[pieces[index].range.lowerBound])
    }

    /// What follows a point is a method of the shell, and a key begins an item
    /// of an object. Any other word can be a value that lacks its quotes.
    private static func placeInScript(_ index: Int, in pieces: [Piece], of source: String.UnicodeScalarView) -> Place {
        func isMark(_ marks: String, _ index: Int) -> Bool { Self.isMark(marks, at: index, in: pieces, of: source) }
        if isMark("{,", index - 1), isMark(":", index + 1) { return .key }
        var first = index
        while first > 1, isMark(".", first - 1), pieces[first - 2].kind == .word { first -= 2 }
        return first == 0 || isMark(".", first - 1) && isMark(")", first - 2) ? .other : .value
    }

    private func resembles(_ word: String, _ other: String) -> Bool {
        guard word != other else { return true }
        guard abs(word.count - other.count) <= 2, !isKnown(word) else { return false }
        return Spellings.distance(Array(word.unicodeScalars), Array(other.unicodeScalars)) <= 2
    }

    /// The pieces of a text as the rules for rows read them.
    private struct Tokens {
        /// In lower case, and empty for any other piece.
        let words: [String]
        let marks: [Unicode.Scalar?]
        let kinds: [Piece.Kind]
        /// 1 where a bracket opens and -1 where one closes.
        let steps: [Int]
        /// The statement that is read. Nothing stands outside of it.
        var range: Range<Int>

        init(_ pieces: [Piece], of source: String.UnicodeScalarView) {
            let marks: [Unicode.Scalar?] = pieces.map { $0.kind == .mark ? source[$0.range.lowerBound] : nil }
            words = pieces.map { $0.kind == .word ? String(source[$0.range]).lowercased() : "" }
            kinds = pieces.map(\.kind)
            steps = marks.map { mark in
                if mark == "(" { return 1 }
                return mark == ")" ? -1 : 0
            }
            self.marks = marks
            range = 0..<pieces.count
        }

        func word(_ index: Int) -> String { range.contains(index) ? words[index] : "" }
        func isMark(_ signs: String, _ index: Int) -> Bool {
            guard range.contains(index), let mark = marks[index] else { return false }
            return signs.unicodeScalars.contains(mark)
        }
    }

    /// What can be a value in one statement.
    private struct Rows {
        var found: Set<Int> = []
        /// Where the first rows begin.
        var start: Int?
        var isBalanced = true
        /// Data stands behind the statement, as in a dump of PostgreSQL.
        var isBeforeData = false
    }

    /// All that stands from `VALUES` to the end of its last bracket, in each
    /// statement of a tab. A value that lacks its quotes can be a word of the
    /// language, so only the place counts. When the brackets do not match, the
    /// rows go on to the end of the text, and when a statement has no rows
    /// where some belong, any word can be a value.
    private func rowValues(in pieces: [Piece], of source: String.UnicodeScalarView) -> Set<Int> {
        guard language != .script else { return [] }
        var tokens = Tokens(pieces, of: source), found: Set<Int> = []
        var lastRows: Int?, open: Int?, begin = 0, balance = 0
        for index in 0...pieces.count {
            if index < pieces.count {
                balance += tokens.steps[index]
                let next = index + 1 < pieces.count ? tokens.words[index + 1] : ""
                // SQL Server needs no `;` in front of the next statement.
                let isNext = index > begin && balance == 0 && tokens.words[index] == "insert" && next == "into"
                let isEnd = balance <= 0 && tokens.marks[index] == ";"
                guard isEnd || isNext else { continue }
            }
            tokens.range = begin..<index
            let rows = readRows(of: tokens)
            found.formUnion(rows.found)
            lastRows = rows.start ?? lastRows
            if !rows.isBalanced, let lastRows { open = min(open ?? lastRows, lastRows) }
            if rows.isBeforeData, index < pieces.count { open = min(open ?? index, index) }
            (begin, balance) = (index, 0)
        }
        if let open { found.formUnion(open + 1..<pieces.count) }
        return found.filter { !Self.constants.contains(tokens.words[$0]) }
    }

    private func readRows(of tokens: Tokens) -> Rows {
        let statement = tokens.range
        let first = statement.first { !tokens.words[$0].isEmpty } ?? statement.lowerBound, lead = tokens.word(first)
        let hasInsert = resembles(lead, "insert") || lead == "replace" || tokens.words[statement].contains("into")
        var isUpdate = false
        /// Behind `ON DUPLICATE KEY UPDATE`, where `VALUES(name)` is one.
        func isFunction(_ index: Int) -> Bool {
            guard isUpdate, tokens.isMark("(", index + 1) else { return false }
            return tokens.isMark("=(,+-*/<>", index - 1) || Self.operators.contains(tokens.word(index - 1))
        }
        /// A column can have the name `values`.
        func isColumn(_ index: Int) -> Bool {
            guard !hasInsert, tokens.isMark(",.", index - 1) || Self.columnLeads.contains(tokens.word(index - 1)) else { return false }
            return tokens.word(index + 1) == "from" || tokens.isMark(",.=<>)", index + 1)
        }
        /// DynamoDB writes a row in braces.
        func isBeforeRow(_ index: Int) -> Bool { tokens.isMark("({", index + 1) || tokens.word(index + 1) == "row" }
        func beginsRows(_ index: Int) -> Bool {
            guard !isFunction(index) else { return false }
            let word = tokens.word(index), last = tokens.word(index - 1)
            if word == "values" { return !isColumn(index) && (last != "default" || isBeforeRow(index)) }
            guard word.count > 3, last != "into", isBeforeRow(index) else { return false }
            return word == "value" ? hasInsert : resembles(word, "values")
        }

        var rows = Rows(), begin = -1, depth = 0, balance = 0, lacking: Int?
        var tableEnd = statement.lowerBound
        var isInRows = false, hasRows = false, isOther = false, isMixed = false, hasNext = false
        /// Behind rows that are inserted `on` begins only two clauses, and
        /// `from` none, unless what looked like rows was a function.
        func isFollower(_ index: Int) -> Bool {
            let word = tokens.word(index), next = tokens.word(index + 1)
            guard hasInsert else { return Self.followers.contains(word) }
            if word == "on" { return resembles(next, "conflict") || resembles(next, "duplicate") }
            if word == "from" { return tokens.word(begin) == "value" }
            return Self.followers.contains(word)
        }
        for index in statement {
            let word = tokens.words[index], step = tokens.steps[index]
            balance += step
            if balance < 0 { rows.isBalanced = false }
            if index > first, tokens.isMark(";", index) { isMixed = true }
            if index > first, word == "insert", tokens.word(index + 1) == "into" { hasNext = true }
            if rows.isBeforeData {
                if !Self.copyOptions.contains(word) { rows.found.insert(index) }
            } else if word == "stdin", lead == "copy" || tokens.word(index - 1) == "from" {
                rows.isBeforeData = true
            }
            if word == "values", !isColumn(index), !isFunction(index) { rows.start = rows.start ?? index }
            if index >= tableEnd, let end = endOfRowTable(behind: index, tokens) {
                rows.found.formUnion(index + 1..<end)
                tableEnd = end
            }
            if isInRows {
                depth = max(0, depth + step)
                // A comma between two rows can be missing, and a word there a value.
                if step < 0, depth == 0 {
                    let isLast = index + 1 == statement.upperBound || tokens.isMark(")", index + 1)
                    isInRows = !isLast && !isFollower(index + 1)
                }
                let isBehindRow = tokens.isMark(",", index - 1) && tokens.isMark(")", index - 2)
                let beginsRow = tokens.isMark("(", index + 1) && (isBehindRow || index - 1 == begin)
                if word != "row" || !beginsRow { rows.found.insert(index) }
            } else if beginsRows(index) {
                (isInRows, begin) = (true, index)
                rows.start = rows.start ?? index
                // In or behind the brackets of rows nobody knows it can be a value.
                let isBehindName = tokens.isMark(")", index - 1) || !tokens.steps[statement.lowerBound..<index].contains(1)
                if !hasInsert || balance == 0 && (isBehindName || isBeforeRow(index)) { hasRows = true }
            } else {
                if lacking == nil, lacksRows(index, tokens, beginsRows) { lacking = index }
                if balance == 0, word == "duplicate" { isUpdate = true }
                if balance == 0, Self.others.contains(word), !tokens.isMark(".", index - 1) { isOther = true }
            }
        }
        // A bracket too many can be one of a value. One that does not close
        // hides where the next statement begins, as a `;` in brackets shows.
        let isUnknown = hasInsert && !hasRows && !(isOther && rows.isBalanced)
        let isOpen = isMixed || hasNext && balance != 0
        if isUnknown || isOpen || isRowAlone(tokens) {
            rows.found.formUnion(statement)
        } else if let lacking {
            rows.found.formUnion(lacking..<statement.upperBound)
        }
        // The rows can go on behind a `;` that came too early: without the
        // word `VALUES` when a bracket there does not match, and in any case
        // when no bracket follows that word.
        if isUnknown { rows.start = rows.start ?? statement.lowerBound }
        rows.start = rows.start ?? lacking
        let lacksBracket = isInRows && !isBeforeRow(begin)
        rows.isBalanced = rows.isBalanced && balance == 0 && !lacksBracket
        return rows
    }

    /// A row behind a `;` that came too early, or a line of data. A query can
    /// be in brackets too, but none begins with a number or a text.
    private func isRowAlone(_ tokens: Tokens) -> Bool {
        let statement = tokens.range
        let head = tokens.isMark(";", statement.lowerBound) ? statement.lowerBound + 1 : statement.lowerBound
        guard statement.contains(head) else { return false }
        if tokens.kinds[head] == .number || tokens.kinds[head] == .text { return true }
        if tokens.word(head) == "row", tokens.isMark("(", head + 1) { return true }
        guard tokens.isMark("(,", head) else { return false }
        let lead = statement.first { !tokens.isMark(";(", $0) } ?? head
        return !Self.queries.contains(tokens.word(lead))
    }

    /// Where the brackets behind `FROM`, `USING` or `JOIN` end when they hold
    /// rows that lack `VALUES`. A table or a join begins with no number and no
    /// text, and in two brackets no comma follows its first word.
    private func endOfRowTable(behind index: Int, _ tokens: Tokens) -> Int? {
        guard Self.tableLeads.contains(tokens.words[index]), tokens.isMark("(", index + 1) else { return nil }
        var item = index + 2
        while tokens.isMark("(", item) { item += 1 }
        guard tokens.range.contains(item) else { return nil }
        let isLiteral = tokens.kinds[item] == .number || tokens.kinds[item] == .text
        guard isLiteral || item > index + 2 && tokens.isMark(",", item + 1) else { return nil }
        var end = index + 1, depth = 0
        repeat {
            depth += tokens.steps[end]
            end += 1
        } while depth > 0 && tokens.range.contains(end)
        return end
    }

    /// Whether the word at `index` inserts into a table and the list behind
    /// its name can be the row, as no rows and no query stand behind it.
    private func lacksRows(_ index: Int, _ tokens: Tokens, _ beginsRows: (Int) -> Bool) -> Bool {
        let isInsert = tokens.words[index] == "insert", hasName = !tokens.isMark("(", index + 1)
        guard isInsert || tokens.words[index] == "into" else { return false }
        if isInsert, Self.insertOptions.contains(tokens.word(index + 1)) { return false }
        // That of a MERGE has no name. Elsewhere it is a function of MySQL.
        if isInsert, !hasName, !["matched", "then"].contains(tokens.word(index - 1)) { return false }
        // The first word is the name, whatever it is.
        var place = hasName ? index + 2 : index + 1
        // A name is short, and a text can have thousands of these words.
        let limit = place + 12
        while place < limit, !tokens.isMark("(", place) {
            let isInName = tokens.range.contains(place) && (tokens.marks[place] == nil || tokens.isMark(".", place))
            // Behind a point stands a name, whatever word it is.
            let isEnd = Self.nameEnds.contains(tokens.word(place)) && !tokens.isMark(".", place - 1)
            guard isInName, !isEnd, !beginsRows(place) else { return false }
            place += 1
        }
        guard tokens.isMark("(", place) else { return false }
        var depth = 0, hasText = false
        repeat {
            // No column is a number. A name in the wrong quotes is a text.
            if tokens.kinds[place] == .number { return true }
            if tokens.kinds[place] == .text { hasText = true }
            depth += tokens.steps[place]
            place += 1
        } while depth > 0 && tokens.range.contains(place)
        guard depth == 0 else { return true }
        if beginsRows(place) { return false }
        guard tokens.isMark("(", place) else { return hasText || !Self.heads.contains(tokens.word(place)) }
        let isQuery = tokens.isMark("(", place + 1) || Self.queries.contains(tokens.word(place + 1))
        return hasText || !isQuery
    }

    private static let followers: Set<String> = [
        "as", "delete", "from", "go", "insert", "limit", "on", "order", "output", "returning", "select", "union", "update", "when",
    ]
    /// What a statement that inserts can have instead of rows.
    private static let others: Set<String> = ["copy", "default", "exec", "execute", "fetch", "merge", "select", "set", "table"]
    /// What can follow the list of its columns.
    private static let heads: Set<String> = others.union(["output", "overriding", "with"])
    /// What ends the name of its table.
    private static let nameEnds: Set<String> = others.union(["from", "on", "top", "using", "with"])
    private static let insertOptions: Set<String> = ["into", "on", "or", "top", "with"]
    /// What can stand between `COPY … FROM stdin` and its data, which the
    /// missing `;` would tell apart.
    private static let copyOptions: Set<String> = [
        "as", "binary", "csv", "delimiter", "encoding", "escape", "false", "force", "format", "freeze", "header", "null", "off", "quote", "text",
        "true", "with",
    ]
    private static let tableLeads: Set<String> = ["from", "join", "using"]
    private static let queries: Set<String> = ["select", "table", "values", "with"]
    private static let operators: Set<String> = ["and", "case", "else", "not", "or", "then", "when"]
    private static let columnLeads: Set<String> = ["and", "by", "distinct", "or", "select", "where"]
    private static let constants: Set<String> = [
        "current_date", "current_time", "current_timestamp", "current_user", "default", "false", "localtime", "localtimestamp", "null", "sysdate", "true",
    ]

    /// The last piece of the number at `index`, with what stands right behind
    /// it, or of a list that begins there. A vector is one value.
    private static func lastOfNumbers(at index: Int, in pieces: [Piece], of source: String.UnicodeScalarView) -> Int {
        func isMark(_ mark: String, _ index: Int) -> Bool { Self.isMark(mark, at: index, in: pieces, of: source) }
        func end(of index: Int) -> Int {
            var last = index
            while last + 1 < pieces.count, pieces[last + 1].range.lowerBound == pieces[last].range.upperBound,
                  [.word, .number].contains(pieces[last + 1].kind) || isMark(".", last + 1) {
                last += 1
            }
            return last
        }
        let first = end(of: index)
        var last = first, count = 1
        while isMark(",", last + 1) {
            let next = last + (isMark("-", last + 2) ? 3 : 2)
            guard next < pieces.count, pieces[next].kind == .number else { break }
            (last, count) = (end(of: next), count + 1)
        }
        return count > 8 ? last : first
    }

    // MARK: Error

    /// What closes a quote or a bracket. Some languages write them the other
    /// way round.
    private static let closers: [Unicode.Scalar: String] = [
        "'": "'", "\"": "\"", "`": "`", "(": ")", "[": "]", "{": "}", "«": "»", "»": "«", "‹": "›", "›": "‹", "„": "“”", "“": "”", "”": "”",
        "‚": "‘’", "‘": "’", "’": "’", "´": "´", "＇": "＇", "＂": "＂",
    ]
    private static func isQuoteOrBracket(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return "'\"`()[]{}".unicodeScalars.contains(scalar) }
        return [.openPunctuation, .closePunctuation, .initialPunctuation, .finalPunctuation].contains(scalar.properties.generalCategory)
    }
    private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String { String(String.UnicodeScalarView(scalars)) }

    /// The quotes and brackets of a message, apart from the apostrophes in the
    /// servers' own words.
    private static func marks(in scalars: [Unicode.Scalar]) -> [Int] {
        scalars.indices.filter { index in
            guard isQuoteOrBracket(scalars[index]) else { return false }
            guard scalars[index] == "'" else { return true }
            let start = scalars[..<index].lastIndex { !Piece.isWord($0) }.map { $0 + 1 } ?? 0
            let end = scalars[(index + 1)...].firstIndex { !Piece.isWord($0) } ?? scalars.count
            return !["can't", "doesn't", "field's", "isn't"].contains(string(scalars[start..<end]).lowercased())
        }
    }

    /// What stands in each pair of `marks`. Nil unless they are plain pairs,
    /// one behind the other, as a server writes them: a value can have marks
    /// of its own, and nothing then tells where it ends.
    private static func parts(of scalars: [Unicode.Scalar], _ marks: [Int]) -> [Range<Int>]? {
        guard marks.count.isMultiple(of: 2) else { return nil }
        var parts: [Range<Int>] = []
        for pair in stride(from: 0, to: marks.count, by: 2) {
            let open = marks[pair], close = marks[pair + 1], part = open + 1..<close
            let before = open > 0 ? scalars[open - 1] : " ", after = close + 1 < scalars.count ? scalars[close + 1] : " "
            guard closers[scalars[open]]?.unicodeScalars.contains(scalars[close]) == true,
                  before.properties.isWhitespace || ":=.,".unicodeScalars.contains(before),
                  after.properties.isWhitespace || ":=.,;!?".unicodeScalars.contains(after)
            else { return nil }
            if scalars[open] == scalars[close], let first = scalars[part].first, let last = scalars[part].last,
               first.properties.isWhitespace || last.properties.isWhitespace { return nil }
            parts.append(part)
        }
        return parts
    }

    /// Call after `mask(statement:)`, so that the same thing gets the same
    /// word. What a server puts in quotes or brackets is looked up as a whole.
    /// Where it is in doubt what that is, all from the first mark to the last
    /// is left out: too little of an error is better than a value.
    package mutating func mask(message text: String) -> String {
        let scalars = Array(text.unicodeScalars.prefix(Self.messageLimit)), isCut = text.unicodeScalars.count > scalars.count
        let cut = isCut ? "… (cut)" : ""
        guard !keepsValues else { return Self.string(scalars[...]) + cut }
        let marks = Self.marks(in: scalars)
        guard let first = marks.first, let last = marks.last else { return maskedWords(scalars[...]) + cut }
        guard !isCut, let parts = Self.parts(of: scalars, marks) else {
            var start = first, end = isCut ? scalars.count : last + 1
            while start > 0, !"([{".unicodeScalars.contains(scalars[first]), Piece.isWord(scalars[start - 1]) { start -= 1 }
            while end < scalars.count, Piece.isWord(scalars[end]) { end += 1 }
            let space = start > 0 && !scalars[start - 1].properties.isWhitespace ? " " : ""
            let before = maskedWords(scalars[..<start]), hidden = placeholder(name: Self.string(scalars[start..<end]))
            return before + space + hidden + maskedWords(scalars[end...]) + cut
        }
        var result = "", end = 0
        for part in parts {
            result += maskedWords(scalars[end..<part.lowerBound], isBetween: end > 0) + masked(part: Self.string(scalars[part]))
            end = part.upperBound
        }
        return result + maskedWords(scalars[end...])
    }

    private mutating func masked(part: String) -> String {
        let plain = part.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plain.isEmpty else { return part }
        if let known = known(part) ?? known(plain) { return known }
        let isName = names.contains(plain) || plain.components(separatedBy: ".").allSatisfy(names.contains)
        let isValue = wasLeftOut(plain)
        return isName && !isValue ? part : placeholder(name: plain)
    }

    /// The servers' own words stay, also when a value has one of them: which
    /// one would be plain to see. `isBetween` two parts nothing else does,
    /// since both can belong to one value with quotes in it. `long` is one of
    /// them only in "too long", as it is a name of people as well.
    private mutating func maskedWords(_ scalars: ArraySlice<Unicode.Scalar>, isBetween: Bool = false) -> String {
        func isWord(_ index: Int) -> Bool { index < scalars.endIndex && Piece.isWord(scalars[index]) && !Self.isQuoteOrBracket(scalars[index]) }
        var result = "", last = "", index = scalars.startIndex
        while index < scalars.endIndex {
            guard isWord(index) else {
                result.unicodeScalars.append(scalars[index])
                index += 1
                continue
            }
            let isNumber = Piece.isDigit(scalars[index]), start = index
            while isWord(index) || isNumber && index < scalars.endIndex && ".,".unicodeScalars.contains(scalars[index]) && isWord(index + 1) { index += 1 }
            let word = Self.string(scalars[start..<index]), key = word.lowercased()
            let isFixed = ValueMaskWords.messages.contains(key) || last == "too" && key == "long"
            let canStay = !isNumber && !isBetween && !valueWords.contains(key)
            if isFixed || canStay && isKnown(word) {
                result += word
            } else {
                result += known(word) ?? (isNumber ? placeholder(value: word) : placeholder(name: word))
            }
            last = key
        }
        return result
    }

    private func known(_ text: String) -> String? {
        if let known = values[text] ?? exact[text] { return known }
        guard let spellings = bare[Self.key(text, language)], spellings.count == 1 else { return nil }
        return spellings.first
    }

    /// What was sent for `text`, a part of the statement. Nil when it is no
    /// whole pieces, or was not the same at every place.
    package func sent(for text: String) -> String? {
        guard !keepsValues else { return text }
        let source = statement.unicodeScalars, count = text.unicodeScalars.count
        var found: Set<String> = []
        for first in sentPieces.indices {
            let start = sentPieces[first].range.lowerBound
            guard source[start...].starts(with: text.unicodeScalars) else { continue }
            let stop = source.index(start, offsetBy: count), whole = sentPieces[first...].prefix { $0.range.upperBound <= stop }
            guard whole.last?.range.upperBound == stop else { return nil }
            found.insert(sentText(whole, from: start))
        }
        return found.count == 1 ? found.first : nil
    }

    // MARK: Placeholders

    /// Another spelling is another value. Two that had the same placeholder
    /// would become one in a fix.
    private mutating func placeholder(name: String) -> String {
        if let known = exact[name] { return known }
        nameCount += 1
        let new = "\(mark)NAME_\(nameCount)"
        (exact[name], contents[new]) = (new, name)
        return new
    }

    private mutating func placeholder(bare word: String, isValue: Bool) -> String {
        let count = nameCount, new = placeholder(name: word)
        bare[Self.key(word, language), default: []].insert(new)
        if isValue {
            valueNames.insert(new)
        } else if looksForMisspellings, nameCount > count, nameCount <= 200 {
            // Each look goes through every name of the schema.
            let near = spellings.near(word)
            if !near.isEmpty { candidates.append((new, near)) }
        }
        return new
    }

    private mutating func placeholder(value: String) -> String {
        if let known = values[value] { return known }
        valueCount += 1
        let new = "\(mark)VALUE_\(valueCount)"
        (values[value], contents[new]) = (new, value)
        // An error has the value without the second of two quotes.
        let plain = value.replacingOccurrences(of: "''", with: "'")
        if values[plain] == nil { values[plain] = new }
        return new
    }

    // MARK: Answer

    /// `text` with what was left out in its place. Nil when that cannot be
    /// done: it has a word that stands for nothing, or a value where it would
    /// be read as something else.
    package func restore(_ text: String) -> String? {
        guard !keepsValues else { return text }
        guard let pieces = Self.pieces(of: text, in: language) else { return nil }
        let source = text.unicodeScalars
        func isPlaceholder(_ text: String) -> Bool {
            !nameKeys.contains(Self.key(text, language)) && text.range(of: Self.pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        var result = "", end = source.startIndex
        for piece in pieces {
            let before = String(source[end..<piece.range.lowerBound]), written = String(source[piece.range])
            guard !isPlaceholder(before) else { return nil }
            result += before
            end = piece.range.upperBound
            if let own = self.written[written] {
                result += own
            } else if isPlaceholder(written) {
                guard let restored = restored(piece, written) else { return nil }
                result += restored
            } else {
                result += written
            }
        }
        let rest = String(source[end...])
        return isPlaceholder(rest) ? nil : result + rest
    }

    /// A piece that was not sent like this, as when the answer puts a value in
    /// quotes of another kind.
    private func restored(_ piece: Piece, _ text: String) -> String? {
        if piece.kind == .word {
            guard let number = contents[text], number.unicodeScalars.allSatisfy({ Piece.isDigit($0) || $0 == "." }) else { return nil }
            return number
        }
        guard piece.kind == .text || piece.kind == .name, let expression = try? NSRegularExpression(pattern: mark + Self.pattern) else { return nil }
        let whole = text as NSString
        var result = "", end = 0
        for match in expression.matches(in: text, range: NSRange(location: 0, length: whole.length)) {
            guard let content = contents[whole.substring(with: match.range)], !content.contains(where: { "'\"`]\\$/\n".contains($0) }) else { return nil }
            result += whole.substring(with: NSRange(location: end, length: match.range.location - end)) + content
            end = match.range.upperBound
        }
        return end == 0 ? nil : result + whole.substring(from: end)
    }
}

// MARK: - Misspelt words

/// Finds the words another one can be a misspelling of. Two letters that
/// changed places are one edit, as in `usres`.
private struct Spellings: Sendable {
    /// Of `letters`, so that most words are passed over without comparing.
    private struct Word { let text: String, letters: [Unicode.Scalar], bits: UInt32 }
    private var byLength: [Int: [Word]] = [:]

    init(names: Set<String>, words: Set<String>) {
        let named = Set(names.map { $0.lowercased() })
        for text in names.union(words.filter { !named.contains($0.lowercased()) }) {
            let word = Self.word(text)
            byLength[word.letters.count, default: []].append(word)
        }
    }

    private static func word(_ text: String) -> Word {
        let letters = Array(text.lowercased().unicodeScalars)
        return Word(text: text, letters: letters, bits: letters.reduce(0) { $0 | 1 << ($1.value & 31) })
    }

    /// The three nearest, at most two edits away and one from a word of up to
    /// five letters. Shorter ones than three are close to anything.
    func near(_ text: String) -> [String] {
        let word = Self.word(text), count = word.letters.count, limit = count <= 5 ? 1 : 2
        guard count >= 3, count <= 128, word.letters.allSatisfy({ $0 == "_" || $0.properties.isAlphabetic }) else { return [] }
        var found: [(rank: Int, text: String)] = []
        for length in max(2, count - limit)...count + limit {
            for other in byLength[length] ?? [] where (word.bits ^ other.bits).nonzeroBitCount <= 2 * limit {
                let distance = Self.distance(word.letters, other.letters)
                // Another case of the word would give the word itself.
                if distance > 0, distance <= limit { found.append((3 * distance + abs(length - count), other.text)) }
            }
        }
        return found.sorted { ($0.rank, $0.text) < ($1.rank, $1.text) }.prefix(3).map(\.text)
    }

    static func distance(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) }
        var last: [Int] = [], row = Array(0...b.count)
        for i in 1...a.count {
            var next = [i]
            for j in 1...b.count {
                var best = min(next[j - 1] + 1, row[j] + 1, row[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { best = min(best, last[j - 2] + 1) }
                next.append(best)
            }
            (last, row) = (row, next)
        }
        return row[b.count]
    }
}

extension ValueMask {
    /// Those of `names` that `word` can mean, the nearest first: at most half
    /// of it is different, or one has the other in it.
    package static func nearest(_ names: [String], to word: String, limit: Int) -> [String] {
        let word = String(word.lowercased().prefix(64)), letters = Array(word.unicodeScalars)
        guard letters.count > 1 else { return [] }
        let ranked = names.compactMap { name -> (rank: Int, name: String)? in
            let other = String(name.lowercased().prefix(64))
            let distance = Spellings.distance(letters, Array(other.unicodeScalars))
            return 2 * distance <= letters.count || other.contains(word) || word.contains(other) ? (distance, name) : nil
        }
        return ranked.sorted { ($0.rank, $0.name) < ($1.rank, $1.name) }.prefix(limit).map(\.name)
    }
}

// MARK: - Reading a statement

/// A token of a statement. What is between two is blank or a comment.
private struct Piece {
    enum Kind { case word, name, text, number, mark }

    let kind: Kind
    let range: Range<String.Index>
    /// Without quotes.
    let inner: Range<String.Index>
    var quotes = (open: "", close: "")

    static func isDigit(_ scalar: Unicode.Scalar) -> Bool { ("0"..."9").contains(scalar) }
    /// A sign of its own, which cannot be a part of a value.
    static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return scalar.value > 32 && scalar.value < 127 && scalar != "_" && !scalar.properties.isAlphabetic && !isDigit(scalar) }
        return scalar.properties.generalCategory == .initialPunctuation || scalar.properties.generalCategory == .finalPunctuation
    }
    static func isWord(_ scalar: Unicode.Scalar) -> Bool { !scalar.properties.isWhitespace && !isMark(scalar) }
}

extension ValueMask {
    /// Nil when it cannot be read.
    private static func pieces(of text: String, in language: Language) -> [Piece]? {
        switch language {
        case .sql(let driver): sqlPieces(of: text, driver: driver)
        case .script: scriptPieces(of: text)
        }
    }

    private static func sqlPieces(of text: String, driver: DriverID?) -> [Piece]? {
        let source = text.unicodeScalars, read = SQLLexer.lex(text, driver: driver)
        guard !read.hazards.contains(.unterminated) else { return nil }
        var pieces: [Piece] = []
        for token in read.statements.flatMap(\.tokens) {
            let range = token.range
            switch token.kind {
            case .word: pieces.append(Piece(kind: .word, range: range, inner: range))
            case .number: pieces.append(Piece(kind: .number, range: range, inner: range))
            case .string, .quotedIdentifier:
                let open = source[range].firstIndex { "'\"`[".unicodeScalars.contains($0) } ?? range.lowerBound
                let inner = source.index(after: open)..<source.index(before: range.upperBound)
                let quotes = (String(source[range.lowerBound..<inner.lowerBound]), String(source[inner.upperBound..<range.upperBound]))
                pieces.append(Piece(kind: token.kind == .string ? .text : .name, range: range, inner: inner, quotes: quotes))
            case .dollarBody(let tag):
                // The tag is a word of the user as well.
                let length = tag.unicodeScalars.count + 2
                let inner = source.index(range.lowerBound, offsetBy: length)..<source.index(range.upperBound, offsetBy: -length)
                pieces.append(Piece(kind: .text, range: range, inner: inner, quotes: ("$$", "$$")))
            case .executableComment: return nil
            case .punctuation(let mark): pieces.append(Piece(kind: Piece.isMark(mark) ? .mark : .word, range: range, inner: range))
            }
        }
        return pieces
    }

    private static func scriptPieces(of text: String) -> [Piece]? {
        let source = text.unicodeScalars
        var pieces: [Piece] = [], index = source.startIndex
        func isWord(_ scalar: Unicode.Scalar) -> Bool { Piece.isWord(scalar) || scalar == "$" }
        func end(of closer: Unicode.Scalar, from start: String.Index) -> String.Index? {
            var position = start
            while position < source.endIndex, source[position] != closer {
                if source[position] == "\\" { position = source.index(after: position) }
                if position < source.endIndex { position = source.index(after: position) }
            }
            return position < source.endIndex ? position : nil
        }
        /// A pattern stands where a value begins. Elsewhere it is a division.
        func canBePattern() -> Bool {
            guard let last = pieces.last, last.kind == .mark else { return pieces.isEmpty }
            return "(,:[".unicodeScalars.contains(source[last.range.lowerBound])
        }
        while index < source.endIndex {
            let scalar = source[index], start = source.index(after: index), next = start < source.endIndex ? source[start] : nil
            var stop = start
            if scalar.properties.isWhitespace {
            } else if scalar == "/", next == "/" {
                stop = source[start...].firstIndex { $0 == "\n" } ?? source.endIndex
            } else if scalar == "/", next == "*" {
                stop = source.index(after: start)
                var previous: Unicode.Scalar = " "
                while stop < source.endIndex, previous != "*" || source[stop] != "/" { (previous, stop) = (source[stop], source.index(after: stop)) }
                guard stop < source.endIndex else { return nil }
                stop = source.index(after: stop)
            } else if "\"'`".unicodeScalars.contains(scalar) || scalar == "/" && canBePattern() {
                guard let close = end(of: scalar, from: start) else { return nil }
                stop = source.index(after: close)
                if scalar == "/" {
                    // Anything but flags, written in the order JavaScript
                    // prints them in, is a word of the user.
                    let end = source[stop...].firstIndex { !isWord($0) } ?? source.endIndex, flags = source[stop..<end]
                    let known = "gimsux".unicodeScalars.filter(flags.contains)
                    if flags.count <= 3, known.elementsEqual(flags) { stop = end }
                }
                let quotes = (String(Character(scalar)), String(source[close..<stop]))
                pieces.append(Piece(kind: .text, range: index..<stop, inner: start..<close, quotes: quotes))
            } else if isWord(scalar) {
                let isNumber = Piece.isDigit(scalar)
                stop = source[start...].firstIndex { !isWord($0) && !(isNumber && $0 == ".") } ?? source.endIndex
                if isNumber, stop < source.endIndex, source[stop] == "-" || source[stop] == "+", let last = source[index..<stop].last, last == "e" || last == "E" {
                    stop = source[source.index(after: stop)...].firstIndex { !isWord($0) } ?? source.endIndex
                }
                pieces.append(Piece(kind: isNumber ? .number : .word, range: index..<stop, inner: index..<stop))
            } else {
                pieces.append(Piece(kind: .mark, range: index..<start, inner: index..<start))
            }
            index = stop
        }
        return pieces
    }
}

// MARK: - Secrets

extension ValueMask {
    /// Besides `SecretNames`: they are about accounts, rights and files, and
    /// name no value.
    private static let accountWords: Set<String> = [
        "addlogin", "addrolemember", "addsrvrolemember", "adduser", "attach", "attached", "authid", "authn", "authorization", "deny", "detach",
        "droplogin", "dropuser", "grant", "grants", "identified", "oauth", "reassign", "rekey", "revoke", "salt", "shadow",
    ]
    private static let accountParts = ["crypt", "authent"]
    /// Before "tokens" that are counted.
    private static let counts: Set<String> = ["completion", "input", "max", "output", "prompt", "total", "used"]
    private static let accounts: Set<String> = ["login", "logins", "principal", "role", "roles", "user", "users"]
    private static let accountVerbs: Set<String> = ["alter", "create", "drop", "for", "rename", "set", "show"]
    /// Between the verb and the account.
    private static let fillers: Set<String> = [
        "all", "application", "current", "default", "exists", "global", "if", "local", "not", "or", "replace", "server", "session",
    ]

    /// Whether `text` is about accounts, passwords, keys, tokens or attached
    /// files. A guess on the side of yes: nothing is sent then. In a
    /// `message` of a server, a token alone is one of its parser.
    package static func isAboutSecrets(_ text: String, isMessage: Bool = false) -> Bool {
        // The rest of a message is not sent.
        let text = isMessage ? String(text.unicodeScalars.prefix(messageLimit)) : text
        // A comment can stand between the words, or be no comment in there.
        let parts = text.components(separatedBy: "/*")
        let bare = parts.dropFirst().reduce(into: parts[0]) { bare, part in
            bare += " " + (part.range(of: "*/").map { String(part[$0.upperBound...]) } ?? "")
        }
        return hasSecret(text, isMessage) || parts.count > 1 && hasSecret(bare, isMessage)
    }

    /// At the end of the name of a column, these say that it holds a fact about
    /// a password, a key or a token and not the thing itself.
    private static let facts: Set<String> = [
        "algorithm", "attempts", "count", "days", "hours", "kind", "length", "method", "minutes", "mode", "order", "provider", "seconds",
        "status", "type", "version",
    ]

    /// Whether the column `name` can hold a password, a key or a token.
    /// `token_type` and `failed_password_attempts` only speak of one, which is
    /// enough for `isAboutSecrets`. Any other word at the end, as in
    /// `api_key_prod`, says nothing about that.
    package static func namesSecret(_ name: String) -> Bool {
        isAboutSecrets(name) && !facts.contains(SecretNames.parts(of: name[...].unicodeScalars).last ?? "")
    }

    /// In SQL the passwords are found and covered. Nothing finds them in a
    /// script of another store, so one that could have some is not given.
    package static func withoutSecrets(_ text: String, _ language: Language) -> String {
        switch language {
        case .sql(let driver): SQLSecretRedactor.redact(text, driver: driver)
        case .script: isAboutSecrets(text) ? withheld : text
        }
    }

    package static let withheld = "(not given: it is about accounts, passwords, keys or tokens)"

    private static func hasSecret(_ text: String, _ isMessage: Bool) -> Bool {
        if hasAccountInAddress(text) || isMessage && text.localizedCaseInsensitiveContains("unable to open database") { return true }
        let source = Array(text.folding(options: .diacriticInsensitive, locale: nil).unicodeScalars)
        var last = "", lastButFillers = "", start = 0, index = 0
        func isLetter(_ index: Int) -> Bool { source.indices.contains(index) && (source[index].properties.isAlphabetic || Piece.isDigit(source[index])) }
        /// The blanks, quotes or other signs from `index` on, a few of them.
        func signs(from index: Int) -> String { string(source[min(index, source.count)..<min(index + 4, source.count)].prefix { !Piece.isWord($0) || $0 == "_" }) }
        while index < source.count {
            guard isLetter(index) else {
                index += 1
                continue
            }
            let gap = string(source[max(start, index - 4)..<index]), begin = index
            index += 1
            // Up to the next word of `accessToken` and of `APIKey`.
            while isLetter(index), !SecretNames.startsWord(source, at: index) { index += 1 }
            start = index
            let word = string(source[begin..<index]).lowercased(), after = signs(from: index)
            let isJoined = !last.isEmpty && ["", "_", "-"].contains(gap), isJoinedNext = isLetter(index) || after == "_" || after == "-"
            if SecretNames.contains(word) || accountWords.contains(word) || accountParts.contains(where: word.contains) { return true }
            // `auth.users` is a table like any other.
            if word == "auth", !after.hasPrefix(".") { return true }
            if word == "tokens", isJoined, counts.contains(last) { continue }
            if word.hasSuffix("token") || word.hasSuffix("tokens"), !isMessage || isJoined || isJoinedNext || SecretNames.keyKinds.contains(last) || !word.hasPrefix("token") {
                return true
            }
            if word == "key" || word == "keys", SecretNames.keyKinds.contains(last), isJoined || gap == " " { return true }
            if [SecretNames.vietnamese, "owner to", "users info"].contains("\(last) \(word)") { return true }
            if accounts.contains(word) {
                let isSet = lastButFillers == "set" && after.drop { " \"'`]".contains($0) }.hasPrefix("=")
                if accountVerbs.contains(lastButFillers), !isJoinedNext || isJoined, !isSet { return true }
                if isJoined, ["add", "get", "update"].contains(last) { return true }
                if isMessage, !isJoinedNext, [" '", " \"", ": ", " `"].contains(where: after.hasPrefix) { return true }
            }
            if !fillers.contains(word) { lastButFillers = last == "execute" && word == "as" ? "for" : word }
            last = word
        }
        return false
    }

    /// As in `postgresql://ann:secret@host`.
    private static func hasAccountInAddress(_ text: String) -> Bool {
        var slashes = 0, isAddress = false, previous: Unicode.Scalar = " "
        for scalar in text.unicodeScalars {
            if scalar == "/" {
                slashes = previous == ":" ? 1 : slashes == 1 ? 2 : 0
                if slashes == 2 { isAddress = true }
            } else {
                slashes = 0
                if scalar.properties.isWhitespace || "'\"`".unicodeScalars.contains(scalar) { isAddress = false }
                if scalar == "@", isAddress { return true }
            }
            previous = scalar
        }
        return false
    }
}
