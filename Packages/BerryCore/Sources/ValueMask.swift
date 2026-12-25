import BerryDriverKit
import Foundation

/// Takes the values out of a failed statement and its error, for a reader
/// outside this Mac, and puts them back into what that reader writes. Each
/// value becomes a word such as `VALUE_1`, the same value the same word, so
/// the text still shows where a value is repeated.
///
/// Nothing is recognised as a value. What stays is what is known to be none:
/// the words of `ValueMaskWords`, names of the schema, and a word in a place
/// where only a name can stand. All else goes, and so does the rest of a
/// statement once a quote in it does not close cleanly, because nothing then
/// tells what is inside quotes.
package struct ValueMask: Sendable {
    package enum Language: Sendable, Equatable {
        case sql(DriverID?)
        /// The MongoDB shell and JSON.
        case script
    }

    /// An error past this many characters is cut before it is read.
    static let messageLimit = 4_000

    private let prefix: String
    /// The user sends the values along.
    private let keepsValues: Bool
    /// Words of names, in lower case.
    private var names: Set<String>
    /// The words that stayed in the statement, which its error can repeat.
    private var stayed: Set<String> = []
    private var language = Language.sql(nil)
    /// `VALUE_1` stands for the first.
    private var values: [String] = []
    private var numbers: [String: Int] = [:]
    /// The word for the rest of a statement whose quotes do not close.
    package private(set) var rest: String?

    /// `texts` are the ones the words must not already be in.
    package init(names: [String], avoiding texts: [String], keepsValues: Bool = false) {
        var prefix = "VALUE_"
        while texts.contains(where: { $0.contains(prefix) }) { prefix = "X" + prefix }
        self.prefix = prefix
        self.keepsValues = keepsValues
        self.names = []
        for name in names { learn(name) }
    }

    /// A number in a name, such as the length in `varchar(10)`, is none.
    private mutating func learn(_ name: String) {
        names.formUnion(Self.words(of: name).filter { !$0.allSatisfy(\.isNumber) })
    }

    /// Whether `text` is about an account, a password or a key. No reader
    /// gets the values of such a statement, whatever the user chose.
    package static func isAboutSecrets(_ text: String) -> Bool { text.contains(secret) }

    // The default boundaries see one word in `db.auth`.
    nonisolated(unsafe) private static let secret = try! Regex(
        #"(?i)pass(?:word|wd|phrase|code)|pwd|secret|token|credential|identified|(?:api|private|access|master|account)[_ ]*key"#
            + #"|crypt|\bauth(?!or)|\bsalt\b|://[^\s/]*@|pragma\s+(?:hex)?(?:re)?key|saslstart|\bkey\s+'"#
            + #"|(?:create|update|drop|grant|revoke)\w*(?:user|role)|users?info"#
            + #"|\b(?:create|alter|drop|rename|grant|revoke|reassign)\b[\s\S]*?\b(?:user|role|login|subscription|server|authorization)\b"#
    ).wordBoundaryKind(.simple)

    // MARK: Statement

    package mutating func mask(statement: String, in language: Language) -> String {
        guard !keepsValues else { return statement }
        self.language = language
        return mask(statement, in: language, isExcerpt: false)
    }

    /// `isExcerpt`: a part of a statement, which can begin inside a value.
    /// No place in it says that a word is a name.
    private mutating func mask(_ statement: String, in language: Language, isExcerpt: Bool) -> String {
        let source = statement.unicodeScalars
        let (all, isOpen) = Self.pieces(of: statement, in: language)
        let cut = Self.doubt(in: all, of: statement, language: language, isOpen: isOpen)
        let pieces = cut.map { cut in all.filter { $0.range.upperBound <= cut } } ?? all
        let stays: [Bool]
        switch language {
        case .sql(let driver): stays = sqlNames(pieces, in: statement, driver: driver, isExcerpt: isExcerpt)
        case .script: stays = scriptNames(pieces, in: statement)
        }
        var result = "", end = source.startIndex, index = 0
        while index < pieces.count {
            let piece = pieces[index]
            if stays[index] || piece.inner.isEmpty {
                result += String(source[end..<piece.range.upperBound])
                if piece.kind == .word || piece.kind == .name { stayed.formUnion(Self.words(of: String(source[piece.inner]))) }
                end = piece.range.upperBound
            } else {
                let last = Self.runEnd(in: pieces, from: index, stays: stays)
                let value = piece.inner.lowerBound..<pieces[last].inner.upperBound
                result += String(source[end..<value.lowerBound]) + word(for: String(source[value]))
                (end, index) = (value.upperBound, last)
            }
            index += 1
        }
        guard let cut else { return result + String(source[end...]) }
        let rest = word(for: String(source[cut...]))
        if !isExcerpt { self.rest = rest }
        return result + String(source[end..<cut]) + rest
    }

    /// The last piece of the value that begins at `start`: a number and what
    /// touches it, as in `0xFF`, `1e10` or a date, a word such as
    /// `ann@example.com`, and a long list of numbers, such as a vector.
    private static func runEnd(in pieces: [Piece], from start: Int, stays: [Bool]) -> Int {
        guard pieces[start].isLoose else { return start }
        func goes(_ index: Int, touching: Bool = true) -> Bool {
            pieces.indices.contains(index) && pieces[index].isLoose && !stays[index]
                && (!touching || pieces[index - 1].range.upperBound == pieces[index].range.lowerBound)
        }
        func touching(from start: Int) -> Int {
            var last = start
            while true {
                if goes(last + 1) {
                    last += 1
                } else if goes(last + 2), pieces[last + 1].isJoiner, pieces[last].range.upperBound == pieces[last + 1].range.lowerBound {
                    last += 2
                } else {
                    return last
                }
            }
        }
        let end = touching(from: start)
        guard pieces[start].kind == .number else { return end }
        var last = end, count = 1
        while last + 2 < pieces.count, pieces[last + 1].kind == .mark(",") {
            let item = last + (pieces[last + 2].kind == .mark("-") ? 3 : 2)
            guard goes(item, touching: false), pieces[item].kind == .number else { break }
            (last, count) = (touching(from: item), count + 1)
        }
        return count > listLimit ? last : end
    }

    /// Where the rest of the statement cannot be read: at its first string,
    /// when any quote of it stands where none can open or close. That is
    /// what a value with a quote of its own looks like, as in `'O'Brien'`,
    /// and with two of them no quote is left open.
    private static func doubt(in pieces: [Piece], of text: String, language: Language, isOpen: Bool) -> String.Index? {
        let code = pieces.filter { $0.kind != .comment }
        let source = text.unicodeScalars
        /// Whether a string may stand beside this one.
        func isClean(_ neighbor: Piece?, touches: Bool, isBefore: Bool, beside piece: Piece) -> Bool {
            guard let neighbor else { return true }
            switch neighbor.kind {
            case .mark(let mark):
                if language == .script { return (isBefore ? "([{,:+=" : ")]},:+.;").unicodeScalars.contains(mark) }
                return !isBefore || piece.kind == .name || mark != ")"
            case .comment, .pattern: return true
            case .number: return piece.kind == .name && !touches
            case .string, .name: return language != .script && !touches
            case .word:
                guard language != .script else { return false }
                let word = String(source[neighbor.inner]).lowercased()
                if touches { return isBefore && (["n", "b", "x", "u"].contains(word) || word.hasPrefix("_")) }
                return piece.kind == .name || ValueMaskWords.keywords.contains(word) || isBefore && word.hasPrefix("_")
            }
        }
        let quoted = code.indices.filter { code[$0].isQuoted }
        var unclear = quoted.filter { index in
            let piece = code[index], before = index > 0 ? code[index - 1] : nil, after = index + 1 < code.count ? code[index + 1] : nil
            let opens = isClean(before, touches: before?.range.upperBound == piece.range.lowerBound, isBefore: true, beside: piece)
            let closes = isClean(after, touches: after?.range.lowerBound == piece.range.upperBound, isBefore: false, beside: piece)
            return !opens || !closes
        }
        if isOpen, let last = quoted.last { unclear.append(last) }
        func mark(_ index: Int) -> Unicode.Scalar? { source[code[index].range].first { "'\"`[$".unicodeScalars.contains($0) } }
        // The first of the same quotes. A key is no value, unless it is what
        // cannot be read.
        let firsts = unclear.map { index in
            let first = quoted.first { mark($0) == mark(index) && (language != .script || code[$0].kind == .string) } ?? index
            return code[min(first, index)].range.lowerBound
        }
        // Some servers run what is in it, others skip it.
        let executable = code.first { $0.kind == .mark("!") && source[$0.range].count > 1 }?.range.lowerBound
        return (firsts + [executable].compactMap(\.self)).min()
    }

    // MARK: Names of a statement

    /// What the next item of a list is.
    private enum Items { case none, results, sources, columns, assignments, values }

    /// Which pieces stay. Read twice, since an alias can be used before the
    /// place that declares it.
    private mutating func sqlNames(_ pieces: [Piece], in text: String, driver: DriverID?, isExcerpt: Bool) -> [Bool] {
        _ = sqlNamesOnce(pieces, in: text, driver: driver, isExcerpt: isExcerpt)
        return sqlNamesOnce(pieces, in: text, driver: driver, isExcerpt: isExcerpt)
    }

    private mutating func sqlNamesOnce(_ pieces: [Piece], in text: String, driver: DriverID?, isExcerpt: Bool) -> [Bool] {
        let source = text.unicodeScalars, builtins = ValueMaskWords.functions(for: driver)
        let code = pieces.indices.filter { pieces[$0].kind != .comment }
        let spelled = code.map { pieces[$0].kind == .word ? String(source[pieces[$0].inner]).lowercased() : "" }
        let first = spelled.first ?? "", verb = isExcerpt ? first : Self.intendedVerb(first), isInsert = ["insert", "replace", "merge"].contains(verb)
        var stays = [Bool](repeating: false, count: pieces.count)
        var lists = [Items.none]
        // What the next piece can be: only a name, the alias of a table, a
        // bracket with columns, a value.
        var isName = false, isAlias = false, opensColumns = false, isOperand = false
        for (n, index) in code.enumerated() {
            let piece = pieces[index], word = n == 0 ? verb : spelled[n], previous = n > 0 ? spelled[n - 1] : ""
            let next = n + 1 < code.count ? pieces[code[n + 1]].kind : nil
            let items = lists[lists.count - 1]
            let was = (isName: isName, isAlias: isAlias, opensColumns: opensColumns, isOperand: isOperand)
            (isName, isAlias, opensColumns, isOperand) = (false, false, false, false)
            switch piece.kind {
            case .mark(let mark):
                stays[index] = true
                switch mark {
                case "(":
                    let isList = previous == "values" || previous == "in" || items == .values
                    lists.append(was.opensColumns ? .columns : isList ? .values : .none)
                    (isName, isOperand) = (was.opensColumns, isList)
                case ")":
                    if lists.count > 1 { lists.removeLast() }
                    isAlias = lists.last == .sources
                case ",":
                    isName = items != .none && items != .values && !(items == .results && isInsert)
                    isOperand = items == .values
                case ".":
                    isName = n > 0 && stays[code[n - 1]] && pieces[code[n - 1]].isNamed && !ValueMaskWords.reserved.contains(previous)
                    opensColumns = was.opensColumns
                case "=", "<", ">", "!", "~", "|": isOperand = true
                default: break
                }
            case .string, .comment, .pattern: break
            case .number: isName = previous == "top" && items == .results
            case .name, .word:
                let isBare = piece.kind == .word, inner = String(source[piece.inner])
                let isReserved = isBare && ValueMaskWords.reserved.contains(word)
                // `xFF` of `0xFF`, and the end of a word that was broken.
                if n > 0, pieces[code[n - 1]].isLoose, pieces[code[n - 1]].range.upperBound == piece.range.lowerBound { break }
                let isAfterDot = n > 0 && pieces[code[n - 1]].kind == .mark(".")
                let isKeyword = isBare && ValueMaskWords.keywords.contains(word) && !was.isOperand
                    && (!was.isName || ValueMaskWords.beforeNames.contains(word))
                if n == 0, word != first { learn(first) }
                if isReserved || isKeyword, !isAfterDot {
                    stays[index] = true
                } else {
                    var isPlace = was.isName || was.isAlias && !ValueMaskWords.keywords.contains(word)
                    if items == .assignments, next != .mark("="), next != .mark(".") { isPlace = isAfterDot && isPlace }
                    // SQLite takes one for a string, and others are sent one
                    // that was meant as such.
                    if items == .results, source[piece.range].first == "\"", previous != "as", !isAfterDot { isPlace = false }
                    if isPlace, !isExcerpt { learn(inner) }
                    stays[index] = isKnownName(inner) || isBare && next == .mark("(") && builtins.contains(word)
                    isAlias = items == .sources && was.isName
                    opensColumns = was.opensColumns
                    break
                }
                switch word {
                case "select": (lists[lists.count - 1], isName) = (.results, !isInsert)
                case "distinct", "all", "recursive", "only", "lateral", "top", "concurrently": isName = was.isName
                case "from":
                    let isClause = items == .results && previous != "distinct" || previous == "delete"
                    if isClause { lists[lists.count - 1] = .sources }
                    (isName, isOperand) = (isClause, !isClause)
                case "join", "with": (lists[lists.count - 1], isName) = (.sources, true)
                case "update":
                    lists[lists.count - 1] = previous == "key" ? .assignments : .sources
                    isName = true
                case "set": (lists[lists.count - 1], isName) = (.assignments, true)
                case "into", "table", "view", "references": (isName, opensColumns) = (true, true)
                case "exists" where previous == "if" || previous == "not" && n > 1 && spelled[n - 2] == "if":
                    (isName, opensColumns) = (true, true)
                case "index", "column", "truncate", "describe", "constraint", "schema", "database": isName = true
                case "add" where verb == "alter": isName = true
                case "on" where verb == "create" && spelled[..<n].contains("index"): (isName, opensColumns) = (true, true)
                case "key", "using", "unique": opensColumns = true
                case "by" where ["order", "group", "partition"].contains(previous): (lists[lists.count - 1], isName) = (.results, true)
                case "returning": (lists[lists.count - 1], isName) = (.results, true)
                case "as": isName = true
                case "values": (lists[lists.count - 1], isOperand) = (.values, true)
                case "where", "on", "having", "limit", "offset", "union": lists[lists.count - 1] = .none
                case "like", "ilike", "between", "glob", "rlike", "regexp", "then", "else", "default": isOperand = true
                default: break
                }
            }
        }
        return stays
    }

    private func isKnownName(_ text: String) -> Bool {
        let words = Self.words(of: text)
        return !words.isEmpty && words.allSatisfy(names.contains)
    }

    /// The word a statement begins with, also when `word` is it with a letter
    /// too many, too few or out of place.
    private static func intendedVerb(_ word: String) -> String {
        ["select", "insert", "update", "delete", "create", "truncate"].first {
            $0.first == word.first && word.difference(from: $0).count <= 2
        } ?? word
    }

    private mutating func scriptNames(_ pieces: [Piece], in text: String) -> [Bool] {
        let source = text.unicodeScalars
        let code = pieces.indices.filter { pieces[$0].kind != .comment }
        func kind(_ n: Int) -> Piece.Kind? { code.indices.contains(n) ? pieces[code[n]].kind : nil }
        func inner(_ n: Int) -> String { code.indices.contains(n) ? String(source[pieces[code[n]].inner]) : "" }
        func isKey(_ n: Int) -> Bool {
            guard kind(n) == .name || kind(n) == .word && kind(n + 1) == .mark(":") else { return false }
            guard kind(n - 1) == .mark("{") || kind(n - 1) == .mark(",") else { return false }
            return inner(n).wholeMatch(of: Self.plainKey) != nil
        }
        for n in code.indices where isKey(n) { learn(inner(n)) }
        var stays = [Bool](repeating: false, count: pieces.count)
        // `isPath`: in `db.users.find`. `depth`: brackets that are open.
        var isPath = false, depth = 0
        for n in code.indices {
            let index = code[n], text = inner(n)
            let wasPath = isPath
            isPath = false
            switch pieces[index].kind {
            case .mark(let mark):
                stays[index] = true
                isPath = wasPath && mark == "."
                if "([{".unicodeScalars.contains(mark) { depth += 1 } else if ")]}".unicodeScalars.contains(mark) { depth -= 1 }
            case .word:
                let isMethod = kind(n - 1) == .mark(".") && kind(n - 2) == .mark(")") && kind(n + 1) == .mark("(")
                isPath = kind(n - 1) == .mark(".") ? wasPath : text == "db"
                let isFlags = kind(n - 1) == .pattern && text.allSatisfy("dgimsuvxy".contains)
                let isFixed = ValueMaskWords.script.contains(text.lowercased())
                stays[index] = isKey(n) || isPath || isMethod || isFlags || isFixed
                if isPath { learn(text) }
            case .name: stays[index] = isKey(n)
            case .string:
                let key = kind(n - 1) == .mark(":") ? inner(n - 2) : ""
                let isTarget = depth == 1 && kind(0) == .mark("{") && ["op", "index", "collection"].contains(key)
                let isArgument = kind(n - 1) == .mark("(") && inner(n - 2) == "getCollection"
                let isPathOfField = text.hasPrefix("$") && isKnownName(text) && !Self.isAboutSecrets(key)
                stays[index] = (isTarget || isArgument || isPathOfField) && text.wholeMatch(of: Self.plainKey) != nil
            case .number, .comment, .pattern: break
            }
        }
        return stays
    }

    // MARK: Error

    /// What stays of an error is what servers write around names and values,
    /// and names. Its codes are fields of their own.
    package mutating func mask(message: String) -> String {
        let text = message.count > Self.messageLimit ? message.prefix(Self.messageLimit) + "…" : message
        guard !keepsValues else { return text }
        let source = text as NSString
        var result = "", end = 0, value: NSRange?
        func take(_ location: Int) -> String {
            defer { end = max(end, location) }
            return end < location ? source.substring(with: NSRange(location: end, length: location - end)) : ""
        }
        func close(_ mask: inout ValueMask) {
            guard let range = value else { return }
            result += take(range.location) + mask.word(for: source.substring(with: range))
            (end, value) = (NSMaxRange(range), nil)
        }
        func isBlank(from start: Int, to end: Int) -> Bool {
            source.substring(with: NSRange(location: start, length: end - start)).allSatisfy(\.isWhitespace)
        }
        for match in Self.message.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            func group(_ name: String) -> NSRange? {
                let range = match.range(withName: name)
                return range.location == NSNotFound ? nil : range
            }
            let whole = match.range
            if let excerpt = group("excerpt") {
                close(&self)
                result += take(excerpt.location) + mask(source.substring(with: excerpt), in: language, isExcerpt: true)
                end = NSMaxRange(excerpt)
            } else if group("fixed") != nil {
                close(&self)
            } else if let run = group("run") {
                for (range, stays) in self.parts(of: run, in: source) {
                    if stays {
                        close(&self)
                    } else if let open = value, isBlank(from: NSMaxRange(open), to: range.location) {
                        value = NSUnionRange(open, range)
                    } else {
                        close(&self)
                        value = range
                    }
                }
            } else {
                close(&self)
                let inner = group("row") ?? NSRange(location: whole.location + 1, length: max(0, whole.length - 2))
                let content = source.substring(with: inner)
                if !isKnown(quoted: content) { value = inner }
                close(&self)
            }
        }
        close(&self)
        return result + take(source.length)
    }

    /// The parts of a word of the error, between blanks and brackets, that
    /// stay or go.
    private func parts(of run: NSRange, in source: NSString) -> [(NSRange, Bool)] {
        var text = source.substring(with: run)
        while let last = text.last, ".:!?…".contains(last) { text.removeLast() }
        let whole = NSRange(location: run.location, length: (text as NSString).length)
        func isKnown(_ word: String) -> Bool {
            names.contains(word) || stayed.contains(word) || ValueMaskWords.messages.contains(word)
                || ValueMaskWords.keywords.contains(word) || ValueMaskWords.queries.contains(word) || word.hasSuffix("_exception")
        }
        let words = Self.words(of: text)
        if words.isEmpty { return [(whole, text.allSatisfy(\.isASCII))] }
        if words.allSatisfy(isKnown), text.unicodeScalars.allSatisfy({ $0.isASCII || $0.properties.isAlphabetic }) { return [(whole, true)] }
        guard text.wholeMatch(of: Self.path) != nil else { return [(whole, false)] }
        var parts: [(NSRange, Bool)] = [], start = whole.location
        for part in text.components(separatedBy: ".") {
            let length = (part as NSString).length
            parts.append((NSRange(location: start, length: length), isKnown(part.lowercased())))
            start += length + 1
        }
        return parts
    }

    /// Whether what stands in quotes is made of names. A word that only the
    /// server uses is none there: a value can be "not available".
    private func isKnown(quoted text: String) -> Bool {
        let words = Self.words(of: text)
        if words.isEmpty { return text.count <= 3 && text.allSatisfy(\.isASCII) }
        guard !["field list", "where clause", "on clause", "having clause", "order clause", "group statement"].contains(text) else { return true }
        return words.allSatisfy {
            names.contains($0) || stayed.contains($0) || ValueMaskWords.reserved.contains($0) || ValueMaskWords.types.contains($0)
                || ValueMaskWords.queries.contains($0) || ["primary", "key"].contains($0)
        }
    }

    /// In the order they are looked for: the piece of a statement that MySQL
    /// quotes with its quotes, a length, a count or a place, the values of a
    /// row, anything in quotes, a word.
    private static let message: NSRegularExpression = {
        let types: String = ValueMaskWords.types.sorted().joined(separator: "|")
        let alternatives: [String] = [
            #"near '(?<excerpt>[\s\S]*)' at line \d+"#,
            #"(?<fixed>\b(?:"# + types + #")\s?\(\d+(?:, ?\d+)?\)|\bquotation mark"#,
            #"\b(?:line|position|offset|character|row|column|error|code|state|level|msg|http) \d{1,6}(?![\w.-]*\w)"#,
            #"(?<![\w.,-])\d{1,6} (?:columns?|values?|arguments?|parameters?|expressions?|rows?|bytes?)\b)"#,
            #"(?:=\(|contains \(|value is \()(?<row>[\s\S]*(?=\))|[\s\S]+$)"#,
            #"(?<![\p{L}\p{N}_])'[^']*'|"[^"]*"|`[^`]*`|“[^”]*”|„[^“]*“|‘[^’]*’|«[^»]*»"#,
            #"(?<run>[^\s'"`“”„‘’«»()\[\]{},;]+)"#,
        ]
        return try! NSRegularExpression(pattern: alternatives.joined(separator: "|"), options: .caseInsensitive)
    }()

    // MARK: Answer

    /// `text` with the values in their places. Nil when that cannot be done:
    /// it has a word that stands for nothing, the statement had a password, or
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
        // The password was taken out before: whatever stands in its place is
        // another one.
        guard isKnown, !(values + [restored]).contains(where: { $0.contains(SQLSecretRedactor.mask) }) else { return nil }
        var expected: [Piece.Kind] = []
        for piece in Self.pieces(of: text, in: language).pieces {
            let written = String(text.unicodeScalars[piece.range])
            guard let value = self.value(of: written) else {
                expected.append(piece.kind)
                continue
            }
            let parts = Self.pieces(of: value, in: language).pieces
            // A number, a list of them, or a word such as an unquoted date.
            let hasBlanks = value.contains(where: \.isWhitespace)
            let isPlain = parts.allSatisfy { $0.kind == .number || $0.isJoiner || $0.kind == .mark(",") || $0.kind == .word && !hasBlanks }
            guard parts.count == 1 || isPlain else { return nil }
            expected += parts.map(\.kind)
        }
        return Self.pieces(of: restored, in: language).pieces.map(\.kind) == expected ? restored : nil
    }

    private func value(of word: String) -> String? {
        guard word.hasPrefix(prefix), let number = Int(word.dropFirst(prefix.count)), values.indices.contains(number - 1)
        else { return nil }
        return values[number - 1]
    }

    // MARK: Words

    private mutating func word(for value: String) -> String {
        let index = numbers[value] ?? numbers[value.replacingOccurrences(of: "'", with: "''")] ?? values.count
        if index == values.count {
            values.append(value)
            numbers[value] = index
        }
        return "\(prefix)\(index + 1)"
    }

    private static func words(of text: String) -> [String] {
        text.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init)
    }

    nonisolated(unsafe) private static let path = /[\p{L}_][\p{L}\p{N}_$]*(?:\.[\p{L}_][\p{L}\p{N}_$]*)+/
    nonisolated(unsafe) private static let plainKey = /[\p{L}_$][\p{L}\p{N}_.$\-]*/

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

    var isLoose: Bool { kind == .word || kind == .number }
    var isNamed: Bool { kind == .word || kind == .name }
    var isQuoted: Bool { kind == .string || kind == .name }
    /// Can stand inside a value that has no quotes.
    var isJoiner: Bool {
        guard case .mark(let mark) = kind else { return false }
        return "-.:@+/".unicodeScalars.contains(mark)
    }
}

extension ValueMask {
    /// `isOpen`: a quote or a comment never closes.
    private static func pieces(of text: String, in language: Language) -> (pieces: [Piece], isOpen: Bool) {
        switch language {
        case .sql(let driver): sqlPieces(of: text, driver: driver)
        case .script: scriptPieces(of: text)
        }
    }

    private static let listLimit = 8

    private static func sqlPieces(of text: String, driver: DriverID?) -> (pieces: [Piece], isOpen: Bool) {
        let source = text.unicodeScalars, read = SQLLexer.lex(text, driver: driver)
        var pieces: [Piece] = [], end = source.startIndex
        for token in read.statements.flatMap(\.tokens) {
            pieces += comments(in: text, end..<token.range.lowerBound)
            end = token.range.upperBound
            switch token.kind {
            case .word: pieces.append(Piece(kind: .word, range: token.range, inner: token.range))
            case .number: pieces.append(Piece(kind: .number, range: token.range, inner: token.range))
            case .string: pieces.append(Piece(kind: .string, range: token.range, inner: inner(of: token.range, in: text)))
            case .quotedIdentifier: pieces.append(Piece(kind: .name, range: token.range, inner: inner(of: token.range, in: text)))
            case .dollarBody(let tag):
                let body = source[token.range], length = tag.unicodeScalars.count + 2
                let start = body.index(body.startIndex, offsetBy: length, limitedBy: body.endIndex) ?? body.endIndex
                let isClosed = body.count >= 2 * length && body.suffix(length).elementsEqual(body.prefix(length))
                let stop = isClosed ? body.index(body.endIndex, offsetBy: -length) : body.endIndex
                pieces.append(Piece(kind: .string, range: token.range, inner: start..<stop))
            case .executableComment: pieces.append(Piece(kind: .mark("!"), range: token.range, inner: token.range))
            case .punctuation(let mark):
                pieces.append(Piece(kind: mark.isASCII ? .mark(mark) : .word, range: token.range, inner: token.range))
            }
        }
        return (pieces + comments(in: text, end..<source.endIndex), read.hazards.contains(.unterminated))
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

    private static func scriptPieces(of text: String) -> (pieces: [Piece], isOpen: Bool) {
        let source = text.unicodeScalars
        var pieces: [Piece] = [], index = source.startIndex, isOpen = false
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
            isOpen = true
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
                pieces.append(Piece(kind: scalar.isASCII ? .mark(scalar) : .word, range: index..<start, inner: index..<start))
            }
            index = stop
        }
        return (pieces, isOpen)
    }
}
