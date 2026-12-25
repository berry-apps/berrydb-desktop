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
    /// What was sent for a literal, for a name by its exact spelling, and for
    /// a word without quotes by its `key`.
    private var values: [String: String] = [:], exact: [String: String] = [:], bare: [String: String] = [:]
    private var valueCount = 0, nameCount = 0
    /// What a placeholder stands for, and what was written for a text with one.
    private var contents: [String: String] = [:], written: [String: String] = [:]
    /// The statement and what was sent for each piece of it.
    private var statement = "", sentPieces: [(range: Range<String.Index>, text: String)] = []

    /// Lines such as `NAME_1 resembles: FROM`, for the words that can be
    /// misspelt ones.
    package private(set) var resemblances: [String] = []
    /// Whether the statement had comments, which its sent form has not.
    package private(set) var droppedComments = false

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

    /// Nil when a quote or a comment never closes, or the server decides by
    /// its version what is a comment: nothing then tells what is inside.
    package mutating func mask(statement text: String) -> String? {
        guard !keepsValues else { return text }
        guard let pieces = Self.pieces(of: text, in: language) else { return nil }
        let source = text.unicodeScalars, rowValues = Self.rowValues(in: pieces, of: source)
        var sent: [(range: Range<String.Index>, text: String)] = [], index = 0
        while index < pieces.count {
            let piece = pieces[index]
            let last = piece.kind == .number ? Self.lastOfNumbers(at: index, in: pieces, of: source) : index
            let range = piece.range.lowerBound..<pieces[last].range.upperBound
            let place: Place = rowValues.contains(index) ? .rowValue : language == .script && Self.isKey(index, in: pieces, of: source) ? .key : .other
            sent.append((range, self.sent(piece, String(source[range]), inner: String(source[piece.inner]), place)))
            index = last + 1
        }
        (statement, sentPieces) = (text, sent)
        let gaps = zip([source.startIndex] + sent.map(\.range.upperBound), sent.map(\.range.lowerBound) + [source.endIndex])
        droppedComments = gaps.contains { !source[$0..<$1].allSatisfy(\.properties.isWhitespace) }
        return sentText(sent[...], from: source.startIndex)
    }

    private enum Place { case rowValue, key, other }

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
            guard !names.contains(inner) else { return text }
            new = piece.quotes.open + placeholder(name: inner) + piece.quotes.close
        case .word:
            let sign = String(text.prefix { "@$:#?".contains($0) }), word = String(text.dropFirst(sign.count))
            guard !word.isEmpty, place == .rowValue || !isKnown(word) else { return text }
            new = sign + placeholder(bare: word, isRowValue: place == .rowValue)
        }
        written[new] = written[new] ?? text
        return new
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

    private static func isKey(_ index: Int, in pieces: [Piece], of source: String.UnicodeScalarView) -> Bool {
        isMark("{,", at: index - 1, in: pieces, of: source) && isMark(":", at: index + 1, in: pieces, of: source)
    }

    /// The words in `VALUES (Max, Long)`, which are values that lack their
    /// quotes also when the language has such words.
    private static func rowValues(in pieces: [Piece], of source: String.UnicodeScalarView) -> Set<Int> {
        var found: Set<Int> = [], item: [Int] = [], isInRows = false, isPlain = true, depth = 0
        for (index, piece) in pieces.enumerated() {
            let word = piece.kind == .word ? String(source[piece.range]).lowercased() : nil
            if isMark("(", at: index, in: pieces, of: source) {
                // What stands in front of a bracket is a function.
                depth += 1
                (item, isPlain) = ([], depth == 1)
            } else if isMark(",)", at: index, in: pieces, of: source) {
                if isInRows, depth == 1, isPlain { found.formUnion(item) }
                let isEnd = isMark(")", at: index, in: pieces, of: source)
                if isEnd { depth -= 1 }
                (item, isPlain) = ([], depth == 1 && !isEnd)
            } else if let word {
                if depth == 0 { isInRows = word == "values" || word == "value" }
                if !constants.contains(word) { item.append(index) }
            } else if !isMark("-", at: index, in: pieces, of: source) {
                isPlain = false
            }
        }
        return isInRows && depth == 1 && isPlain ? found.union(item) : found
    }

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

    /// What a message says of the word at a place in it.
    private enum Speaker {
        /// The server, in its own words.
        case server
        /// It names a thing of the schema, as in `column "name"`.
        case name
        /// The types behind a function.
        case signature
        /// It repeats what somebody wrote or stored.
        case value
    }

    /// The words in front of a name in quotes or brackets.
    private static let naming: Set<String> = [
        "collection", "column", "columns", "constraint", "database", "field", "function", "index", "key", "name", "object", "procedure",
        "relation", "schema", "sequence", "table", "view",
    ]
    private static let closers: [Unicode.Scalar: Unicode.Scalar] = ["'": "'", "\"": "\"", "`": "`", "(": ")", "[": "]", "{": "}"]
    private static let quotes = "'\"`".unicodeScalars
    private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String { String(String.UnicodeScalarView(scalars)) }

    /// Call after `mask(statement:)`, so that the same thing gets the same
    /// word. In quotes and brackets a server puts what it speaks of, so a word
    /// of the language is a value there.
    package mutating func mask(message text: String) -> String {
        let scalars = Array(text.unicodeScalars.prefix(Self.messageLimit))
        let cut = text.unicodeScalars.count > scalars.count ? "… (cut)" : ""
        guard !keepsValues else { return Self.string(scalars[...]) + cut }
        var result = "", index = 0, closers: [(scalar: Unicode.Scalar, speaker: Speaker)] = []
        // The last word, and what stands between it and `index`.
        var last = "", gap = ""
        var isPlain = Self.isPlain(scalars[...]), wasQuoted = false
        while index < scalars.count {
            let scalar = scalars[index]
            if Piece.isWord(scalar) {
                let isNumber = Piece.isDigit(scalar)
                var end = index + 1
                while end < scalars.count, Piece.isWord(scalars[end]) || isNumber && ".,".unicodeScalars.contains(scalars[end])
                    && end + 1 < scalars.count && Piece.isWord(scalars[end + 1]) { end += 1 }
                let word = Self.string(scalars[index..<end])
                let speaker: Speaker = closers.last?.speaker ?? (isPlain || !wasQuoted ? .server : .value)
                result += sent(word, isNumber: isNumber, speaker, isNamed: last == "named" || gap.hasSuffix(": "))
                (index, last, gap) = (end, word.lowercased(), "")
                continue
            }
            result.unicodeScalars.append(scalar)
            index += 1
            let isQuote = !Self.quotes.contains(scalar) || Self.isQuote(index - 1, in: scalars[...])
            if scalar == closers.last?.scalar, isQuote {
                closers.removeLast()
            } else if let closer = Self.closers[scalar], isQuote {
                var speaker = Speaker.value
                if isPlain, closers.last?.speaker == .name || closers.isEmpty && gap.allSatisfy({ $0 == " " }) && Self.naming.contains(last) {
                    speaker = .name
                } else if isPlain, closers.isEmpty, scalar == "(", gap.isEmpty, !last.isEmpty {
                    speaker = .signature
                }
                wasQuoted = true
                if let (known, end) = known(in: scalars, from: index, to: closer, speaker) ?? quoted(in: scalars, from: index, to: closer, after: last) {
                    result += known
                    result.unicodeScalars.append(closer)
                    index = end + 1
                    // What came before tells nothing of the quotes behind it.
                    if closers.isEmpty { (isPlain, wasQuoted) = (Self.isPlain(scalars[index...]), false) }
                } else {
                    closers.append((closer, speaker))
                }
            }
            gap.unicodeScalars.append(scalar)
        }
        return result + cut
    }

    /// Not the one of "doesn't" and "O'Brien".
    private static func isQuote(_ index: Int, in scalars: ArraySlice<Unicode.Scalar>) -> Bool {
        func isWord(_ index: Int) -> Bool { scalars.indices.contains(index) && Piece.isWord(scalars[index]) }
        return quotes.contains(scalars[index]) && !(scalars[index] == "'" && isWord(index - 1) && isWord(index + 1))
    }

    /// Whether every quote and bracket has the other one where a server puts
    /// it. If not, a value has some of its own, and nothing tells where it ends.
    private static func isPlain(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
        var open: Unicode.Scalar?, depths: [Unicode.Scalar: Int] = [:]
        for index in scalars.indices {
            let scalar = scalars[index]
            let before = index > scalars.startIndex ? scalars[index - 1] : " ", after = index + 1 < scalars.endIndex ? scalars[index + 1] : " "
            if isQuote(index, in: scalars) {
                if open == scalar {
                    guard after.properties.isWhitespace || ".,;:)]}".unicodeScalars.contains(after) else { return false }
                    open = nil
                } else if open == nil {
                    guard before.properties.isWhitespace || "([{:=.".unicodeScalars.contains(before), !after.properties.isWhitespace else { return false }
                    open = scalar
                } else {
                    return false
                }
            } else if let closer = closers[scalar], !quotes.contains(scalar) {
                depths[closer, default: 0] += 1
            } else if ")]}".unicodeScalars.contains(scalar) {
                depths[scalar, default: 0] -= 1
                if depths[scalar] == -1 { return false }
            }
        }
        return open == nil && depths.values.allSatisfy { $0 == 0 }
    }

    private mutating func sent(_ word: String, isNumber: Bool, _ speaker: Speaker, isNamed: Bool) -> String {
        // The words of a server are not left out because a value is one of
        // them too. Which one it is would be plain to see.
        if speaker == .server, !isNamed, ValueMaskWords.messages.contains(word) { return word }
        if let known = known(word) { return known }
        if isNumber { return placeholder(value: word) }
        let stays = switch speaker {
        case .server: ValueMaskWords.messages.contains(word.lowercased()) || isKnown(word)
        case .name: names.contains(word)
        case .signature: isKnown(word)
        case .value: word == "null"
        }
        return stays ? word : placeholder(name: word)
    }

    private func known(_ text: String) -> String? { values[text] ?? exact[text] ?? bare[Self.key(text, language)] }

    /// What was sent for all that stands between two quotes or brackets, when
    /// the statement or the schema has just that.
    private func known(in scalars: [Unicode.Scalar], from start: Int, to closer: Unicode.Scalar, _ speaker: Speaker) -> (String, Int)? {
        for end in start..<min(start + 256, scalars.count) where scalars[end] == closer {
            let inner = Self.string(scalars[start..<end])
            if let known = known(inner) ?? (speaker == .name && names.contains(inner) ? inner : nil) { return (known, end) }
        }
        return nil
    }

    /// What was sent for the part of the statement that a server repeats
    /// behind "near". The quotes in it are those of the statement, so the
    /// longest text that stands there is meant. MySQL cuts it after 80.
    private func quoted(in scalars: [Unicode.Scalar], from start: Int, to closer: Unicode.Scalar, after word: String) -> (String, Int)? {
        guard word == "near" || word == "keyword" else { return nil }
        let source = statement.unicodeScalars
        for end in (start..<min(start + 256, scalars.count)).reversed() where scalars[end] == closer && end > start {
            let text = scalars[start..<end]
            guard let first = sentPieces.firstIndex(where: { source[$0.range.lowerBound...].starts(with: text) }) else { continue }
            let from = sentPieces[first].range.lowerBound, stop = source.index(from, offsetBy: text.count)
            let whole = sentPieces[first...].prefix { $0.range.upperBound <= stop }
            let isCut = first + whole.count < sentPieces.count && sentPieces[first + whole.count].range.lowerBound < stop
            return (sentText(whole, from: from) + (isCut ? "…" : ""), end)
        }
        return nil
    }

    // MARK: Placeholders

    /// In quotes, where another spelling is another name or another value.
    private mutating func placeholder(name: String) -> String {
        if let known = exact[name] { return known }
        nameCount += 1
        let new = "\(mark)NAME_\(nameCount)"
        (exact[name], contents[new]) = (new, name)
        return new
    }

    private mutating func placeholder(bare word: String, isRowValue: Bool) -> String {
        let key = Self.key(word, language)
        if let known = bare[key] { return known }
        let count = nameCount, new = placeholder(name: word)
        bare[key] = new
        // Each look goes through every name of the schema.
        if nameCount > count, nameCount <= 200, !isRowValue {
            let near = spellings.near(word)
            if !near.isEmpty { resemblances.append("\(new) resembles: \(near.joined(separator: ", "))") }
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
                if distance <= limit { found.append((3 * distance + abs(length - count), other.text)) }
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
                    // Anything but flags is a word of the user.
                    let end = source[stop...].firstIndex { !isWord($0) } ?? source.endIndex, flags = source[stop..<end]
                    if flags.count <= 3, Set(flags).count == flags.count, flags.allSatisfy("gimsux".unicodeScalars.contains) { stop = end }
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
    private static let secretWords: Set<String> = [
        "addlogin", "addrolemember", "addsrvrolemember", "adduser", "apikey", "apikeys", "attach", "attached", "authid", "authn",
        "authorization", "bearer", "cvc", "cvv", "deny", "detach", "droplogin", "dropuser", "grant", "grants", "hexkey", "identified", "jwt", "matkhau",
        "oauth", "otp", "pass", "passe", "pin", "privatekey", "psw", "pswd", "pw", "pwd", "reassign", "rekey", "revoke", "salt", "secretkey", "senha", "shadow",
        "sshkey", "textkey",
    ]
    private static let secretParts = ["passw", "pasw", "passphrase", "passcode", "kennwort", "contrase", "secret", "credential", "crypt", "authent"]
    /// Before "key".
    private static let keyKinds: Set<String> = [
        "access", "api", "asymmetric", "auth", "encryption", "gpg", "host", "license", "master", "pgp", "pragma", "private", "public", "rsa",
        "session", "shared", "signing", "ssh", "symmetric",
    ]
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

    private static func hasSecret(_ text: String, _ isMessage: Bool) -> Bool {
        if hasAccountInAddress(text) || isMessage && text.localizedCaseInsensitiveContains("unable to open database") { return true }
        let source = Array(text.folding(options: .diacriticInsensitive, locale: nil).unicodeScalars)
        var last = "", lastButFillers = "", start = 0, index = 0
        func isLetter(_ index: Int) -> Bool { source.indices.contains(index) && (source[index].properties.isAlphabetic || Piece.isDigit(source[index])) }
        func isUpper(_ index: Int) -> Bool { source.indices.contains(index) && source[index].properties.isUppercase }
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
            while isLetter(index), !isUpper(index) || isUpper(index - 1) && !(isUpper(index + 1) == false && isLetter(index + 1)) { index += 1 }
            start = index
            let word = string(source[begin..<index]).lowercased(), after = signs(from: index)
            let isJoined = !last.isEmpty && ["", "_", "-"].contains(gap), isJoinedNext = isLetter(index) || after == "_" || after == "-"
            if secretWords.contains(word) || secretParts.contains(where: word.contains) { return true }
            // `auth.users` is a table like any other.
            if word == "auth", !after.hasPrefix(".") { return true }
            if word == "tokens", isJoined, counts.contains(last) { continue }
            if word.hasSuffix("token") || word.hasSuffix("tokens"), !isMessage || isJoined || isJoinedNext || keyKinds.contains(last) || !word.hasPrefix("token") {
                return true
            }
            if word == "key" || word == "keys", keyKinds.contains(last), isJoined || gap == " " { return true }
            if ["mat khau", "owner to", "users info"].contains("\(last) \(word)") { return true }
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
