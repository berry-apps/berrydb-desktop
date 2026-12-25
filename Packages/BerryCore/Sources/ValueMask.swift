import BerryDriverKit
import Foundation

/// Takes out of a failed statement and its error what a reader outside this
/// Mac need not know, and puts it back into what that reader writes.
///
/// A word stays only when it belongs to the language, is a name of the
/// schema, or is a misspelling of one of these. The place of a word says
/// nothing: in a broken statement a value can stand anywhere. Every literal
/// becomes a word such as `VALUE_1` and every other word one such as
/// `NAME_1`, the same for the same, so the text still shows where something
/// is repeated. Comments are dropped.
package struct ValueMask: Sendable {
    package enum Language: Sendable, Equatable {
        case sql(DriverID?)
        /// The MongoDB shell and JSON.
        case script
    }

    /// An error past this many characters is cut before it is read.
    static let messageLimit = 4_000

    private let language: Language
    /// The user sends everything along.
    private let keepsValues: Bool
    /// In front of `VALUE_1` and `NAME_1` when the schema has such a name.
    private let mark: String
    /// Of the language and of the schema, in lower case.
    private let words: Set<String>, names: Set<String>
    private let spellings: Spellings
    private var checked: [String: Bool] = [:]
    /// What stands for a value or a word, and what it stands for.
    private var placeholders: [String: String] = [:], contents: [String: String] = [:]
    private var valueCount = 0, nameCount = 0
    /// The literal or name as it was written, by what was sent for it.
    private var written: [String: String] = [:]

    package init(names: [String], language: Language, keepsValues: Bool = false) {
        self.language = language
        self.keepsValues = keepsValues
        self.names = Set(names.map { $0.lowercased() })
        words = ValueMaskWords.words(of: language)
        spellings = Spellings(words.union(self.names))
        let all = names.joined(separator: " ")
        var mark = ""
        while all.range(of: mark + Self.pattern, options: [.regularExpression, .caseInsensitive]) != nil { mark += "X" }
        self.mark = mark
    }

    private static let pattern = "(VALUE|NAME)_[0-9]+"
    /// What the first value and the first other word are called.
    package var examples: (value: String, name: String) { (mark + "VALUE_1", mark + "NAME_1") }

    // MARK: Statement

    /// Nil when a quote or a comment never closes, or the server decides by
    /// its version what is a comment: nothing then tells what is inside.
    package mutating func mask(statement text: String) -> String? {
        guard !keepsValues else { return text }
        guard let pieces = Self.pieces(of: text, in: language) else { return nil }
        let source = text.unicodeScalars
        var result = "", end = source.startIndex, index = 0
        while index < pieces.count {
            let piece = pieces[index]
            result += Self.gap(source[end..<piece.range.lowerBound])
            let last = piece.kind == .number ? Self.lastOfNumbers(at: index, in: pieces, of: source) : index
            let range = piece.range.lowerBound..<pieces[last].range.upperBound
            result += sent(piece, String(source[range]), inner: String(source[piece.inner]))
            (end, index) = (range.upperBound, last + 1)
        }
        return result
    }

    private mutating func sent(_ piece: Piece, _ text: String, inner: String) -> String {
        let new: String
        switch piece.kind {
        case .mark: return text
        case .number: new = placeholder(value: text)
        case .text:
            // The words of JSON and of the shell stand in quotes too.
            let isWord = language == .script && words.contains(inner.lowercased().drop { $0 == "$" }.description)
            guard !inner.isEmpty, !isWord else { return text }
            new = piece.quotes.open + placeholder(value: inner) + piece.quotes.close
        case .name:
            guard !names.contains(inner.lowercased()) else { return text }
            new = piece.quotes.open + placeholder(name: inner) + piece.quotes.close
        case .word:
            let sign = String(text.prefix { "@$:#?".contains($0) }), word = String(text.dropFirst(sign.count))
            guard !isKnown(word) else { return text }
            new = sign + placeholder(name: word)
        }
        written[new] = written[new] ?? text
        return new
    }

    /// Without quotes around it.
    private mutating func isKnown(_ word: String) -> Bool {
        let word = word.lowercased()
        if word.isEmpty || words.contains(word) || names.contains(word) { return true }
        // Each look goes through every name of the schema.
        guard checked.count < 200 || checked[word] != nil else { return false }
        let isNear = checked[word] ?? spellings.contains(near: word)
        checked[word] = isNear
        return isNear
    }

    /// Without the comments in it.
    private static func gap(_ text: Substring.UnicodeScalarView) -> String {
        if text.allSatisfy(\.properties.isWhitespace) { return String(text) }
        return text.contains("\n") ? "\n" : " "
    }

    /// The last piece of the number at `index`, with what stands right behind
    /// it, or of a list that begins there. A vector is one value.
    private static func lastOfNumbers(at index: Int, in pieces: [Piece], of source: String.UnicodeScalarView) -> Int {
        func isMark(_ mark: Unicode.Scalar, _ index: Int) -> Bool {
            index < pieces.count && pieces[index].kind == .mark && source[pieces[index].range.lowerBound] == mark
        }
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

    /// Call after `mask(statement:)`, so that the same thing gets the same
    /// word. What the server says in its own words stays outside of quotes and
    /// brackets only, where it puts what it speaks of.
    package mutating func mask(message text: String) -> String {
        guard !keepsValues else { return text }
        let scalars = Array(text.unicodeScalars.prefix(Self.messageLimit))
        func isWord(_ index: Int) -> Bool { scalars.indices.contains(index) && Piece.isWord(scalars[index]) }
        /// Not the one of "doesn't" and "O'Brien".
        func isQuote(_ index: Int) -> Bool {
            "'\"`".unicodeScalars.contains(scalars[index]) && !(scalars[index] == "'" && isWord(index - 1) && isWord(index + 1))
        }
        // One quote too many, and nothing tells what is inside of the others.
        let isUneven = "'\"`".unicodeScalars.contains { quote in
            scalars.indices.count { scalars[$0] == quote && isQuote($0) } % 2 == 1
        }
        var result = "", closers: [Unicode.Scalar] = [], index = 0, wasQuoted = false
        while index < scalars.count {
            let scalar = scalars[index]
            if isWord(index) {
                let isNumber = Piece.isDigit(scalar)
                var end = index
                while isWord(end) || isNumber && end < scalars.count && ".,".unicodeScalars.contains(scalars[end]) && isWord(end + 1) { end += 1 }
                let word = Self.string(scalars[index..<end])
                result += sent(word, isNumber: isNumber, isOwn: closers.isEmpty && !(isUneven && wasQuoted))
                index = end
                continue
            }
            result.unicodeScalars.append(scalar)
            index += 1
            if scalar == closers.last, scalar != "'" || isQuote(index - 1) {
                closers.removeLast()
            } else if let closer = Self.closers[scalar], scalar != "'" || isQuote(index - 1) {
                closers.append(closer)
                wasQuoted = true
                if let (known, end) = known(in: scalars, from: index, to: closer) {
                    result += known
                    index = end
                }
            }
        }
        return result + (text.unicodeScalars.count > scalars.count ? "…" : "")
    }

    private static let closers: [Unicode.Scalar: Unicode.Scalar] = ["'": "'", "\"": "\"", "`": "`", "(": ")", "[": "]", "{": "}"]
    private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String { String(String.UnicodeScalarView(scalars)) }

    private mutating func sent(_ word: String, isNumber: Bool, isOwn: Bool) -> String {
        let lower = word.lowercased()
        if !isNumber, words.contains(lower) || names.contains(lower) || checked[lower] == true { return word }
        if isOwn, ValueMaskWords.messages.contains(lower) { return word }
        if let known = placeholders["V" + word] ?? placeholders[nameKey(word)] { return known }
        return isNumber ? placeholder(value: word) : placeholder(name: word)
    }

    /// What was sent for all that stands between two quotes or brackets, when
    /// the statement or the schema has just that.
    private func known(in scalars: [Unicode.Scalar], from start: Int, to closer: Unicode.Scalar) -> (String, Int)? {
        for end in start..<min(start + 256, scalars.count) where scalars[end] == closer {
            let inner = Self.string(scalars[start..<end])
            if names.contains(inner.lowercased()) { return (inner, end) }
            if let known = placeholders["V" + inner] ?? placeholders[nameKey(inner)] { return (known, end) }
        }
        return nil
    }

    // MARK: Placeholders

    private func nameKey(_ word: String) -> String { "N" + (language == .script ? word : word.lowercased()) }

    private mutating func placeholder(name: String) -> String {
        let key = nameKey(name)
        if let known = placeholders[key] { return known }
        nameCount += 1
        return add("\(mark)NAME_\(nameCount)", for: key, name)
    }

    private mutating func placeholder(value: String) -> String {
        if let known = placeholders["V" + value] { return known }
        valueCount += 1
        // An error has the value without the second of two quotes.
        let plain = "V" + value.replacingOccurrences(of: "''", with: "'")
        let new = add("\(mark)VALUE_\(valueCount)", for: "V" + value, value)
        if placeholders[plain] == nil { placeholders[plain] = new }
        return new
    }

    private mutating func add(_ placeholder: String, for key: String, _ content: String) -> String {
        placeholders[key] = placeholder
        contents[placeholder] = content
        return placeholder
    }

    // MARK: Answer

    /// `text` with what was left out in its place. Nil when that cannot be
    /// done: it has a word that stands for nothing, or a value where it would
    /// be read as something else.
    package func restore(_ text: String) -> String? {
        guard !keepsValues else { return text }
        guard let pieces = Self.pieces(of: text, in: language) else { return nil }
        let source = text.unicodeScalars
        func isPlaceholder(_ text: String) -> Bool { text.range(of: Self.pattern, options: [.regularExpression, .caseInsensitive]) != nil }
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

/// Finds the word another one is a misspelling of. Two letters that changed
/// places are one edit, as in `usres`.
private struct Spellings: Sendable {
    /// Of `letters`, so that most words are passed over without comparing.
    private struct Word { let letters: [Unicode.Scalar], bits: UInt32 }
    private var byLength: [Int: [Word]] = [:]

    init(_ words: Set<String>) {
        for word in words {
            let word = Self.word(word)
            byLength[word.letters.count, default: []].append(word)
        }
    }

    private static func word(_ text: String) -> Word {
        let letters = Array(text.unicodeScalars)
        return Word(letters: letters, bits: letters.reduce(0) { $0 | 1 << ($1.value & 31) })
    }

    /// Two edits, or one in a word of up to five letters, and there none that
    /// puts one letter for another: too many names are that close to a word,
    /// such as "Lisa" to `list`. Words of three letters or with a digit are
    /// close to anything.
    func contains(near text: String) -> Bool {
        let word = Self.word(text), count = word.letters.count
        guard count >= 4, count <= 128, word.letters.allSatisfy({ $0 == "_" || $0.properties.isAlphabetic }) else { return false }
        let isShort = count <= 5, limit = isShort ? 1 : 2
        return (max(4, count - limit)...count + limit).contains { length in
            byLength[length]?.contains { other in
                (word.bits ^ other.bits).nonzeroBitCount <= 2 * limit
                    && Self.distance(word.letters, other.letters, replacing: isShort ? 2 : 1) <= limit
            } ?? false
        }
    }

    private static func distance(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar], replacing: Int) -> Int {
        var last: [Int] = [], row = Array(0...b.count)
        for i in 1...a.count {
            var next = [i]
            for j in 1...b.count {
                var best = min(next[j - 1] + 1, row[j] + 1, row[j - 1] + (a[i - 1] == b[j - 1] ? 0 : replacing))
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { best = min(best, last[j - 2] + 1) }
                next.append(best)
            }
            (last, row) = (row, next)
        }
        return row[b.count]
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
                if scalar == "/" { stop = source[stop...].firstIndex { !"gimsuxy".unicodeScalars.contains($0) } ?? source.endIndex }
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
        "addlogin", "addrolemember", "addsrvrolemember", "adduser", "apikey", "apikeys", "attach", "attached", "auth", "authid", "authn",
        "authorization", "bearer", "cvc", "cvv", "deny", "detach", "droplogin", "dropuser", "grant", "grants", "hexkey", "identified", "jwt", "matkhau",
        "oauth", "otp", "pass", "passe", "pin", "privatekey", "psw", "pwd", "reassign", "rekey", "revoke", "salt", "secretkey", "senha", "shadow",
        "sshkey", "textkey",
    ]
    private static let secretParts = ["passw", "passphrase", "passcode", "kennwort", "contrase", "secret", "credential", "crypt", "authent"]
    /// Before "key".
    private static let keyKinds: Set<String> = [
        "access", "api", "asymmetric", "auth", "encryption", "gpg", "host", "license", "master", "pgp", "pragma", "private", "public", "rsa",
        "session", "shared", "signing", "ssh", "symmetric",
    ]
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
