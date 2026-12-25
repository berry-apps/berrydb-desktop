import BerryDriverKit
import Foundation

/// Takes the values out of a failed statement and its error, for a reader
/// outside this Mac, and puts them back into what that reader writes. Each
/// value becomes a word such as `VALUE_1`, the same value the same word, so
/// the text still shows where a value is repeated.
///
/// The statement is read by its own rules. An error is free text, so what is
/// quoted or bracketed there stays only when it is a known name: a value that
/// was not in the statement, such as one of a row, has to go too.
package struct ValueMask: Sendable {
    package enum Language: Sendable, Equatable {
        case sql(DriverID?)
        /// The MongoDB shell and JSON.
        case script
    }

    /// An error past this many characters is cut before it is read.
    static let messageLimit = 4_000

    private let prefix: String
    /// The user sends the values along. Passwords stay out all the same.
    private let keepsValues: Bool
    /// Words of names, in lower case.
    private var names: Set<String>
    /// `VALUE_1` stands for the first.
    private var values: [String] = []

    /// `texts` are the ones the words must not already be in.
    package init(names: [String], avoiding texts: [String], keepsValues: Bool = false) {
        var prefix = "VALUE_"
        while texts.contains(where: { $0.contains(prefix) }) { prefix = "X" + prefix }
        self.prefix = prefix
        self.keepsValues = keepsValues
        self.names = Set(names.flatMap(Self.words))
    }

    // MARK: Statement

    package mutating func mask(statement: String, in language: Language) -> String {
        guard !keepsValues else { return Self.withoutPasswords(statement, in: language) }
        let pieces = Self.pieces(of: statement, in: language)
        let source = statement.unicodeScalars
        var result = String.UnicodeScalarView(), end = source.startIndex, index = 0
        while index < pieces.count {
            let run = Self.numberRun(in: pieces, from: index)
            let range = run.map { pieces[index].inner.lowerBound..<pieces[$0].inner.upperBound } ?? pieces[index].inner
            if run != nil || isValue(at: index, of: pieces, in: statement, language: language) {
                let value = String(source[range])
                result += source[end..<range.lowerBound]
                if case .sql = language, pieces[index].isCode {
                    result += mask(statement: value, in: language).unicodeScalars
                } else {
                    result += word(for: value).unicodeScalars
                }
                end = range.upperBound
            }
            index = (run ?? index) + 1
        }
        result += source[end...]
        // An address that lost its quotes reads as names.
        let masked = replacing(Self.address, in: String(result))
        names.formUnion(Self.words(of: masked).filter { !Self.isNumber($0) })
        return masked
    }

    private func isValue(at index: Int, of pieces: [Piece], in text: String, language: Language) -> Bool {
        let piece = pieces[index], scalars = text.unicodeScalars
        guard !piece.inner.isEmpty else { return false }
        let inner = String(scalars[piece.inner])
        switch piece.kind {
        case .number: return true
        case .comment, .pattern: return true
        case .word, .mark: return false
        case .name:
            if case .script = language { return inner.wholeMatch(of: Self.plainKey) == nil }
            guard !isName(inner) else { return false }
            return piece.isOperand || inner.wholeMatch(of: Self.plainName) == nil
        case .string:
            guard language == .script, inner.wholeMatch(of: Self.plainKey) != nil else { return true }
            guard !inner.hasPrefix("$"), index >= 2 else { return !inner.hasPrefix("$") }
            // What the statement runs on, such as "collection": "users".
            return !["op", "index", "collection", "getCollection"].contains(String(scalars[pieces[index - 2].inner]))
        }
    }

    /// SQL comes without its passwords; a script does not.
    private static func withoutPasswords(_ statement: String, in language: Language) -> String {
        guard case .script = language else { return statement }
        let source = statement.unicodeScalars, pieces = Self.pieces(of: statement, in: language)
        var result = String.UnicodeScalarView(), end = source.startIndex
        for index in pieces.indices.dropFirst(2) where pieces[index].kind == .string && pieces[index - 1].kind == .mark(":") {
            guard String(source[pieces[index - 2].inner]).contains(passwordKey) else { continue }
            result += source[end..<pieces[index].inner.lowerBound]
            result += SQLSecretRedactor.mask.unicodeScalars
            end = pieces[index].inner.upperBound
        }
        return String(result + source[end...])
    }

    // MARK: Error

    package mutating func mask(message: String) -> String {
        var text = message.count > Self.messageLimit ? message.prefix(Self.messageLimit) + "…" : message
        guard !keepsValues else { return text }
        for value in values.sorted(by: { $0.utf8.count > $1.utf8.count }) where !isName(value) {
            let written = value.replacingOccurrences(of: "''", with: "'")
            // A number is found below, where it is told from a line number.
            for form in Set([value, written]) where text.contains(form) && form.contains(where: \.isLetter) {
                text = replacing(#"(?<![\p{L}\p{N}_])"# + NSRegularExpression.escapedPattern(for: form) + #"(?![\p{L}\p{N}_])"#, in: text) {
                    _ in value
                }
            }
        }
        return enclosures(in: Array(text), isEnclosed: false)
    }

    private static let closers: [Character: Character] = [
        "'": "'", "\"": "\"", "`": "`", "“": "”", "„": "“", "‘": "’", "«": "»", "(": ")", "[": "]", "{": "}",
    ]

    private mutating func enclosures(in text: [Character], isEnclosed: Bool) -> String {
        var result = "", plain = "", index = 0
        while index < text.count {
            let open = text[index]
            let isApostrophe = open == "'" && index > 0 && Self.isWord(text[index - 1])
            guard let closer = Self.closers[open], !isApostrophe else {
                plain.append(open)
                index += 1
                continue
            }
            let before = plain
            result += prose(plain, isEnclosed: isEnclosed) + String(open)
            plain = ""
            // The value of a key or a row can hold a bracket itself.
            let isRow = open == "(" && (before.hasSuffix("=") || before.hasSuffix("contains "))
            // MySQL quotes the rest of the statement, quotes included.
            let excerptEnd = open == "'" && before.hasSuffix("near ") ? Self.excerptEnd(in: text, after: index) : nil
            let end = excerptEnd ?? Self.end(of: open, closer: closer, at: index, in: text, isRow: isRow)
            let inner = Array(text[(index + 1)..<end])
            if isRow || excerptEnd == nil && !"([{".contains(open) {
                let content = String(inner)
                result += isName(content) ? content : word(for: content)
            } else if open == "(", Self.isLength(inner), Self.types.contains(Self.words(of: before).last ?? "") {
                result += String(inner)
            } else {
                result += enclosures(in: inner, isEnclosed: true)
            }
            if end < text.count { result.append(closer) }
            index = end + 1
        }
        return result + prose(plain, isEnclosed: isEnclosed)
    }

    private static func excerptEnd(in text: [Character], after start: Int) -> Int? {
        let ending = Array("' at line ")
        return text.indices.last { $0 > start && text[$0...].starts(with: ending) }
    }

    /// Where the closer stands, or the end of a text that was cut.
    private static func end(of open: Character, closer: Character, at start: Int, in text: [Character], isRow: Bool) -> Int {
        let rest = (start + 1)..<text.count
        if isRow { return rest.last { text[$0] == closer } ?? text.count }
        if open == "\"" {
            // An odd one stands inside a value, and nothing says which.
            let marks = text.indices.filter { text[$0] == open }
            if !marks.count.isMultiple(of: 2), let last = marks.last, last > start { return last }
        }
        guard open != closer else {
            return rest.first { text[$0] == closer && ($0 + 1 == text.count || !isWord(text[$0 + 1])) } ?? text.count
        }
        var depth = 1
        for index in rest {
            if text[index] == closer { depth -= 1 } else if text[index] == open { depth += 1 }
            if depth == 0 { return index }
        }
        return text.count
    }

    /// Text outside quotes. In brackets every unknown word goes; elsewhere
    /// the server speaks, and only numbers and addresses can be values.
    private mutating func prose(_ text: String, isEnclosed: Bool) -> String {
        guard isEnclosed else { return replacing(Self.looseValue, in: text) }
        let source = text as NSString
        var result = "", end = 0, unknown: NSRange?
        func matches() -> [NSRange] {
            Self.wordPattern.matches(in: text, range: NSRange(location: 0, length: source.length)).map(\.range)
        }
        for range in matches() + [NSRange(location: source.length, length: 0)] {
            if range.length > 0, !isName(source.substring(with: range)) {
                unknown = unknown.map { NSUnionRange($0, range) } ?? range
            } else if let value = unknown {
                result += source.substring(with: NSRange(location: end, length: value.location - end))
                result += word(for: source.substring(with: value))
                (end, unknown) = (NSMaxRange(value), nil)
            }
        }
        return result + source.substring(from: end)
    }

    // MARK: Answer

    /// `text` with the values in their places. Nil when that cannot be done:
    /// it has a word that stands for nothing, a value that is a password, or
    /// a value where it would be read as something else, such as one with a
    /// quote in quotes of another kind.
    package func restore(_ text: String, in language: Language) -> String? {
        var isKnown = true
        let restored = Self.replacing("\(prefix)[0-9]+", in: text) { word in
            guard let value = self.value(of: word) else {
                isKnown = false
                return word
            }
            return value
        }
        guard isKnown, !restored.contains(SQLSecretRedactor.mask) else { return nil }
        var expected: [Piece.Kind] = []
        for piece in Self.pieces(of: text, in: language) {
            let written = String(text.unicodeScalars[piece.range])
            guard let value = self.value(of: written) else {
                expected.append(piece.kind)
                continue
            }
            let kinds = Self.pieces(of: value, in: language).map(\.kind)
            let isList = kinds.count(where: { $0 == .number }) > Self.listLimit
                && kinds.allSatisfy { $0 == .number || $0 == .mark("-") || $0 == .mark(",") }
            guard kinds.count == 1 || isList else { return nil }
            expected += kinds
        }
        return Self.pieces(of: restored, in: language).map(\.kind) == expected ? restored : nil
    }

    private func value(of word: String) -> String? {
        guard word.hasPrefix(prefix), let number = Int(word.dropFirst(prefix.count)), values.indices.contains(number - 1)
        else { return nil }
        return values[number - 1]
    }

    // MARK: Words

    private mutating func word(for value: String) -> String {
        if self.value(of: value) != nil { return value }
        let index = values.firstIndex(of: value) ?? values.count
        if index == values.count { values.append(value) }
        return "\(prefix)\(index + 1)"
    }

    private func isName(_ text: String) -> Bool {
        Self.words(of: text).allSatisfy { word in
            names.contains(word) || Self.vocabulary.contains(word) || Self.types.contains(word)
                || word.hasSuffix("exception") || value(of: word.uppercased()) != nil
        }
    }

    private static func isWord(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    private static func isNumber(_ word: String) -> Bool { word.allSatisfy(\.isNumber) }

    private static func isLength(_ text: [Character]) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isNumber || $0 == "," || $0 == " " }
    }

    private static func words(of text: String) -> [String] {
        text.lowercased().split { !isWord($0) }.map(String.init)
    }

    private static let types: Set<String> = [
        "int", "integer", "bigint", "smallint", "tinyint", "serial", "numeric", "decimal", "real", "double", "precision", "float",
        "money", "bool", "boolean", "bit", "char", "character", "varying", "varchar", "nchar", "nvarchar", "text", "string", "keyword",
        "long", "date", "time", "timestamp", "timestamptz", "datetime", "datetime2", "interval", "with", "without", "zone", "uuid",
        "json", "jsonb", "xml", "blob", "bytea", "binary", "varbinary", "enum", "array", "object", "record", "unknown", "any",
    ]
    /// What servers quote that is neither a name nor a value.
    private static let vocabulary: Set<String> = [
        "field", "list", "where", "on", "order", "group", "having", "from", "by", "clause", "statement", "select", "insert", "update",
        "delete", "key", "primary", "foreign", "unique", "check", "constraint", "references", "cascade", "null", "not", "default",
        "end", "of", "input",
    ]
    private static let address = #"[\w.+%-]+@[\w-]+(?:\.[\w-]+)+"#
    private static let looseValue = address
        + #"|(?<![\w.-])[0-9a-f]{8}-[0-9a-f-]{27}(?![\w-])"#
        + #"|(?<![\w$.])(?<!\b(?:line|column|col|row|position|offset|character|byte|error|code|state|level|msg|http|version)[ :])"#
        + #"[0-9]++(?:[.:/,-][0-9]++)*+(?!\w)(?! (?:columns?|values?|arguments?|parameters?|expressions?|rows?|bytes?)\b)"#
    private static let wordPattern = try! NSRegularExpression(pattern: #"[\p{L}\p{N}_]+"#)
    nonisolated(unsafe) private static let passwordKey = /(?i)pass(?:word|wd|phrase)|pwd|secret|token|api_?key/
    nonisolated(unsafe) private static let plainName = /[\p{L}_][\p{L}\p{N}_$\-]*/
    nonisolated(unsafe) private static let plainKey = /[\p{L}_$][\p{L}\p{N}_.$\-]*/

    private mutating func replacing(_ pattern: String, in text: String, value: ((String) -> String)? = nil) -> String {
        var copy = self
        let result = Self.replacing(pattern, in: text) { copy.word(for: value?($0) ?? $0) }
        self = copy
        return result
    }

    private static func replacing(_ pattern: String, in text: String, with new: (String) -> String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return text }
        let source = text as NSString
        var result = "", end = 0
        for match in expression.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: end, length: match.range.location - end))
            result += new(source.substring(with: match.range))
            end = NSMaxRange(match.range)
        }
        return result + source.substring(from: end)
    }
}

// MARK: - Reading a statement

/// A token or a comment.
private struct Piece {
    enum Kind: Equatable { case word, name, string, number, comment, pattern, mark(Unicode.Scalar) }

    let kind: Kind
    let range: Range<String.Index>
    /// Without quotes or comment marks.
    let inner: Range<String.Index>
    /// The body of a function, whose text is a statement itself.
    var isCode = false
    /// A quoted name where a value belongs, as after `=`: often a value in
    /// the wrong quotes.
    var isOperand = false
}

extension ValueMask {
    private static func pieces(of text: String, in language: Language) -> [Piece] {
        switch language {
        case .sql(let driver): sqlPieces(of: text, driver: driver)
        case .script: scriptPieces(of: text)
        }
    }

    private static let listLimit = 8

    /// The last piece of a list of many numbers, such as a vector, which
    /// becomes one word.
    private static func numberRun(in pieces: [Piece], from start: Int) -> Int? {
        guard pieces[start].kind == .number else { return nil }
        var last = start, count = 1, index = start + 1
        while index + 1 < pieces.count, pieces[index].kind == .mark(",") {
            index += pieces[index + 1].kind == .mark("-") ? 2 : 1
            guard index < pieces.count, pieces[index].kind == .number else { break }
            (last, count, index) = (index, count + 1, index + 1)
        }
        return count > listLimit ? last : nil
    }

    private static func sqlPieces(of text: String, driver: DriverID?) -> [Piece] {
        let source = text.unicodeScalars
        var pieces: [Piece] = [], end = source.startIndex
        var previous = "", list: Int?
        for token in SQLLexer.lex(text, driver: driver).statements.flatMap(\.tokens) {
            pieces += comments(in: text, end..<token.range.lowerBound)
            end = token.range.upperBound
            let written = token.text(in: text).uppercased()
            switch token.kind {
            case .word: pieces.append(Piece(kind: .word, range: token.range, inner: token.range))
            case .number: pieces.append(Piece(kind: .number, range: token.range, inner: token.range))
            case .string: pieces.append(Piece(kind: .string, range: token.range, inner: inner(of: token.range, in: text)))
            case .quotedIdentifier:
                let isOperand = list != nil || ["=", "<", ">", "LIKE", "ILIKE"].contains(previous)
                pieces.append(Piece(kind: .name, range: token.range, inner: inner(of: token.range, in: text), isOperand: isOperand))
            case .dollarBody(let tag):
                let body = source[token.range], length = tag.unicodeScalars.count + 2
                let start = body.index(body.startIndex, offsetBy: length, limitedBy: body.endIndex) ?? body.endIndex
                let isClosed = body.count >= 2 * length && body.suffix(length).elementsEqual(body.prefix(length))
                let stop = isClosed ? body.index(body.endIndex, offsetBy: -length) : body.endIndex
                pieces.append(Piece(
                    kind: .string, range: token.range, inner: start..<stop, isCode: previous == "AS" || previous == "DO"
                ))
            case .executableComment: pieces.append(Piece(kind: .mark("!"), range: token.range, inner: token.range))
            case .punctuation(let mark):
                pieces.append(Piece(kind: .mark(mark), range: token.range, inner: token.range))
                if mark == "(", list == nil, previous == "IN" || previous == "VALUES" { list = token.depth }
                if mark == ")", token.depth == list { list = nil }
            }
            previous = written
        }
        return pieces + comments(in: text, end..<source.endIndex)
    }

    /// Between the quotes, for a closed literal, or after the first.
    private static func inner(of range: Range<String.Index>, in text: String) -> Range<String.Index> {
        let scalars = text.unicodeScalars[range]
        guard let open = scalars.firstIndex(where: { "'\"`[".unicodeScalars.contains($0) }) else { return range }
        let start = scalars.index(after: open), closer: Unicode.Scalar = scalars[open] == "[" ? "]" : scalars[open]
        guard start < range.upperBound else { return start..<start }
        let last = scalars.index(before: range.upperBound)
        return start..<(scalars[last] == closer ? last : range.upperBound)
    }

    /// The comments between two tokens. Block comments beside each other
    /// count as one, which also holds for one inside another.
    private static func comments(in text: String, _ gap: Range<String.Index>) -> [Piece] {
        let source = text.unicodeScalars
        var pieces: [Piece] = [], index = gap.lowerBound
        while index < gap.upperBound {
            let rest = source[index..<gap.upperBound]
            let isBlock = rest.starts(with: "/*".unicodeScalars)
            let isDashes = rest.starts(with: "--".unicodeScalars)
            guard isBlock || isDashes || rest.first == "#" else {
                index = source.index(after: index)
                continue
            }
            let start = source.index(index, offsetBy: rest.first == "#" ? 1 : 2)
            var stop = gap.upperBound, next = gap.upperBound
            if isBlock {
                var close = gap.upperBound
                while close > start, !source[start..<close].suffix(2).elementsEqual("*/".unicodeScalars) {
                    close = source.index(before: close)
                }
                if close > start { (stop, next) = (source.index(close, offsetBy: -2), close) }
            } else if let line = rest.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
                (stop, next) = (line, line)
            }
            var inner = source[start..<max(start, stop)]
            while inner.first?.properties.isWhitespace == true { inner.removeFirst() }
            while inner.last?.properties.isWhitespace == true { inner.removeLast() }
            pieces.append(Piece(kind: .comment, range: index..<next, inner: inner.startIndex..<inner.endIndex))
            index = next
        }
        return pieces
    }

    private static func scriptPieces(of text: String) -> [Piece] {
        let source = text.unicodeScalars
        var pieces: [Piece] = [], index = source.startIndex
        func isWord(_ scalar: Unicode.Scalar) -> Bool {
            scalar.properties.isAlphabetic || scalar.properties.numericType != nil || scalar == "_" || scalar == "$"
        }
        /// After the closing mark, and where that stands.
        func end(of mark: Unicode.Scalar, from start: String.Index) -> (inner: String.Index, whole: String.Index) {
            var position = start
            while position < source.endIndex {
                if source[position] == mark { return (position, source.index(after: position)) }
                if source[position] == "\\" { position = source.index(after: position) }
                if position < source.endIndex { position = source.index(after: position) }
            }
            return (source.endIndex, source.endIndex)
        }
        while index < source.endIndex {
            let scalar = source[index], start = source.index(after: index)
            let next = start < source.endIndex ? source[start] : nil
            var stop = start
            if scalar.properties.isWhitespace {
                index = start
            } else if scalar == "/", next == "/" || next == "*" {
                let isBlock = next == "*", rest = source[index...]
                let line = rest.firstIndex { $0 == "\n" } ?? source.endIndex
                stop = isBlock ? comments(in: text, index..<source.endIndex).first?.range.upperBound ?? line : line
                let from = source.index(after: start)
                let to = isBlock && stop < source.endIndex ? source.index(stop, offsetBy: -2) : stop
                pieces.append(Piece(kind: .comment, range: index..<stop, inner: from..<max(from, to)))
            } else if scalar == "\"" || scalar == "'" || scalar == "`" {
                let closed = end(of: scalar, from: start)
                stop = closed.whole
                let after = source[stop...].first { !$0.properties.isWhitespace }
                pieces.append(Piece(kind: after == ":" ? .name : .string, range: index..<stop, inner: start..<closed.inner))
            } else if scalar == "/", pieces.last.map({ [.mark("("), .mark(","), .mark(":"), .mark("[")].contains($0.kind) }) ?? false {
                let closed = end(of: "/", from: start)
                stop = closed.whole
                pieces.append(Piece(kind: .pattern, range: index..<stop, inner: start..<closed.inner))
            } else if isWord(scalar) {
                let isNumber = scalar.properties.numericType != nil
                stop = source[start...].firstIndex { !isWord($0) && !(isNumber && $0 == ".") } ?? source.endIndex
                if isNumber, stop < source.endIndex, source[stop] == "-" || source[stop] == "+",
                   let last = source[index..<stop].last, last == "e" || last == "E" {
                    stop = source[source.index(after: stop)...].firstIndex { !isWord($0) } ?? source.endIndex
                }
                pieces.append(Piece(kind: isNumber ? .number : .word, range: index..<stop, inner: index..<stop))
            } else {
                pieces.append(Piece(kind: .mark(scalar), range: index..<start, inner: index..<start))
            }
            index = stop
        }
        return pieces
    }
}
