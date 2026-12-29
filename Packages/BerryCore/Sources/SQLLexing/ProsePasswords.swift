import Foundation

/// Finds passwords in plain words, such as the comment of a column: what
/// stands behind the name of a password, a key or a token and `=` or `:`, as in
/// `Filled by a job with password=…`. In a statement `password = x` compares
/// two columns, so this is for texts that are none.
///
/// What is no password for certain stays: no value, a word that says there is
/// none, and the place for one, as `<password>`, `$1` or `****`. Behind `:` a
/// sentence can follow, so there the types of a column and the words that open
/// such a sentence stay as well. Anything else is taken for a password, up to
/// the next blank or the closing quote.
enum ProsePasswords {
    private typealias Scalars = Substring.UnicodeScalarView

    static func ranges(in text: String) -> [Range<String.Index>] {
        guard text.unicodeScalars.contains(where: isSign) else { return [] }
        let all = text.unicodeScalars[...]
        var found: [Range<String.Index>] = []
        var index = all.startIndex
        // Those in a row, the latest last.
        var words: [Scalars] = []
        while index < all.endIndex {
            guard isWord(all[index]) else {
                if !isBlank(all[index]), all[index] != "-" { words = [] }
                index = all.index(after: index)
                continue
            }
            let end = all[index...].firstIndex { !isWord($0) } ?? all.endIndex
            words = words.suffix(mostWordsOfAName - 1) + [all[index..<end]]
            index = end
            if let (sign, start) = sign(in: all[end...]), namesSecret(words),
               let value = value(in: all[start...], behind: sign) {
                found.append(value)
                index = value.upperBound
            }
        }
        return found
    }

    /// What of `rest`, which starts with the sign behind a name in quotes, is
    /// the password, and where the entry ends. A value in quotes ends with
    /// them. Of any other all is taken but the signs around it. The value is nil
    /// when it says that there is none, and all is nil without a sign.
    static func entry(in rest: Substring.UnicodeScalarView) -> (value: Range<String.Index>?, end: String.Index)? {
        guard let (sign, start) = sign(in: rest) else { return nil }
        func isSeparator(_ scalar: Unicode.Scalar) -> Bool { isBlank(scalar) || isLineEnd(scalar) || ",;.()[]{}".unicodeScalars.contains(scalar) }
        let value = rest[start...].drop { isBlank($0) || isLineEnd($0) }
        if let quoted = quoted(value) {
            let behind = value[quoted.endIndex...].dropFirst()
            // Another literal, joined to this one, is a part of the password.
            let next = behind.first { !isBlank($0) && !isLineEnd($0) }
            if next.map({ !"|+'\"`".unicodeScalars.contains($0) }) ?? true {
                return (isNoValue(quoted) ? nil : quoted.startIndex..<quoted.endIndex, behind.startIndex)
            }
        }
        if let end = endOfNoPassword(value, behind: sign), value[end...].allSatisfy(isSeparator) { return (nil, rest.endIndex) }
        var written = value.drop { isBlank($0) || "[{".unicodeScalars.contains($0) }
        while let last = written.last, isSeparator(last) { written.removeLast() }
        guard !isNoValue(written), !none.contains(folded(written)) else { return (nil, rest.endIndex) }
        return (written.startIndex..<written.endIndex, rest.endIndex)
    }

    // MARK: The word and its sign

    private enum Sign { case equals, colon }

    /// Those of `mat khau dang nhap`, a login password in Vietnamese.
    private static let mostWordsOfAName = 4

    /// `word` is folded. Only these names are taken for one of a parameter, as
    /// in `$DB_PASSWORD`: `$uperSecret1` can be a password.
    private static func namesPassword(_ word: String) -> Bool {
        SecretWords.namesPassword(word.uppercased()) || word.hasSuffix("matkhau") || word.hasSuffix("mat_khau")
    }

    /// Whether the last of `words` names a password, a key or a token, as in
    /// `password`, `DB_PASS`, `clientSecret`, `API key` or `mat khau`. What
    /// `password_hash` names is none.
    private static func namesSecret(_ words: [Scalars]) -> Bool {
        var words = words
        if words.count > 2, words.suffix(2).map(folded) == ["dang", "nhap"] { words.removeLast(2) }
        guard let name = words.last else { return false }
        if namesPassword(folded(name)) { return true }
        var parts = parts(of: name)
        // The number of `DB_PASS_2` and of `pass2`.
        while parts.count > 1, let number = parts.last, number.allSatisfy({ $0.isNumber }) { parts.removeLast() }
        guard var last = parts.last else { return false }
        while last.last?.isNumber == true { last.removeLast() }
        // A secretary is a person.
        if SecretNames.contains(last), !last.hasPrefix("secretar") { return true }
        if last.hasSuffix("token") { return true }
        guard last == "key" || last == "khau" else { return false }
        let before = parts.dropLast().last ?? words.dropLast().last.flatMap { Self.parts(of: $0).last } ?? ""
        return last == "key" ? before != "public" && SecretNames.keyKinds.contains(before) : "\(before) \(last)" == SecretNames.vietnamese
    }

    /// The words of `name` in lower case. Accents go first, since a mark of
    /// its own would end a word.
    private static func parts(of name: Scalars) -> [String] {
        var plain = String(name.suffix(longestName))
        if !isASCII(plain) { plain = plain.folding(options: .diacriticInsensitive, locale: nil) }
        return plain.unicodeScalars.split(separator: "_").flatMap { piece in
            let scalars = Array(piece)
            let starts = [0] + scalars.indices.dropFirst().filter { SecretNames.startsWord(scalars, at: $0) }
            return zip(starts, starts.dropFirst() + [scalars.count]).map { start, end in
                String(String.UnicodeScalarView(scalars[start..<end])).lowercased()
            }
        }
    }

    private static let longestName = 64

    /// Also the wide forms of a Chinese or Japanese keyboard.
    private static func isSign(_ scalar: Unicode.Scalar) -> Bool { "=:\u{FF1D}\u{FF1A}".unicodeScalars.contains(scalar) }

    /// The sign at the start of `rest` and what follows it. The word before
    /// can stand in quotes, as in JSON, or in the marks of a link or bold text.
    private static func sign(in rest: Scalars) -> (Sign, String.Index)? {
        let rest = rest.drop { "\"'`*]\\\u{201D}\u{2019}".unicodeScalars.contains($0) }.drop(while: isBlank)
        guard let first = rest.first, isSign(first) else { return nil }
        let behind = rest.dropFirst()
        switch (first, behind.first) {
        // A cast of PostgreSQL.
        case (":", ":"): return nil
        case (":", "="), ("=", "="), ("=", ">"): return (.equals, behind.dropFirst().startIndex)
        case (":", _), ("\u{FF1A}", _): return (.colon, behind.startIndex)
        default: return (.equals, behind.startIndex)
        }
    }

    // MARK: The value

    /// The password at the start of `rest`, nil when there is none.
    private static func value(in rest: Scalars, behind sign: Sign) -> Range<String.Index>? {
        var value = rest
        if sign == .colon {
            // The end of bold text, as in `**password:** …`.
            let unmarked = value.drop { $0 == "*" }
            if let next = unmarked.first, isBlank(next) { value = unmarked }
        }
        value = value.drop(while: isBlank)
        if let first = value.first, isLineEnd(first) {
            value = value.drop(while: isLineEnd).drop(while: isBlank)
            // The next line can be the next entry of a list instead.
            let name = value.drop(while: isWord)
            if name.startIndex > value.startIndex, let mark = name.first, mark == ":" || mark == "=" { return nil }
        }
        guard let first = value.first, !isLineEnd(first) else { return nil }
        if let end = endOfNoPassword(value, behind: sign), endsWord(value[end...]) { return nil }
        if sign == .colon, opensSentence(value) { return nil }
        if let all = inBrackets(value) {
            return isNoValue(all) || none.contains(folded(all)) ? nil : all.startIndex..<all.endIndex
        }
        if let quoted = quoted(value) {
            return isNoValue(quoted) ? nil : quoted.startIndex..<quoted.endIndex
        }
        let token = value.prefix { !isBlank($0) && !isLineEnd($0) }
        let written = withoutClosingSigns(token)
        guard !isNoValue(written) else { return nil }
        let word = folded(written.drop { "([".unicodeScalars.contains($0) })
        if none.contains(word) { return nil }
        if ["bearer", "basic"].contains(word), written.endIndex == token.endIndex {
            // `Bearer` only says what kind of token follows.
            let next = value[token.endIndex...].drop(while: isBlank)
            let credential = quoted(next) ?? withoutClosingSigns(next.prefix { !isBlank($0) && !isLineEnd($0) })
            if endOfPlaceholder(next) != nil { return nil }
            if !credential.isEmpty { return isNoValue(credential) ? nil : written.startIndex..<credential.endIndex }
        }
        return written.startIndex..<written.endIndex
    }

    private static func withoutClosingSigns(_ token: Scalars) -> Scalars {
        var written = token
        while let last = written.last, isClosingSign(last) || isClosingQuote(last) { written.removeLast() }
        return written
    }

    /// `see the vault`, `[ask the owner]`.
    private static func opensSentence(_ value: Scalars) -> Bool {
        let value = value.drop { isBlank($0) || "([".unicodeScalars.contains($0) }
        let word = value.prefix(longestOpening + 1).prefix { !isBlank($0) && !isLineEnd($0) }
        guard openings.contains(folded(word)) else { return false }
        return value[word.endIndex...].drop(while: isBlank).first?.properties.isAlphabetic == true
    }

    /// Between the brackets that `value` starts with, as in JSON, when they
    /// close soon on the same line and the value ends there. A password can
    /// start like that too.
    private static func inBrackets(_ value: Scalars) -> Scalars? {
        guard let open = value.first, let close: Unicode.Scalar = ["{": "}", "[": "]"][open] else { return nil }
        let rest = value.dropFirst().prefix(mostInBrackets)
        guard let end = rest.firstIndex(where: { $0 == close || isLineEnd($0) }), rest[end] == close,
              endsValue(value[end...].dropFirst())
        else { return nil }
        var body = rest[..<end].drop(while: isBlank)
        while let last = body.last, isBlank(last) { body.removeLast() }
        return body
    }

    /// Each password word can ask, so the search has a limit.
    private static let mostInBrackets = 200

    /// Between the quotes of the literal that `value` starts with, also as the
    /// first argument of a function. It ends with its line at the latest.
    private static func quoted(_ value: Scalars) -> Scalars? {
        let word = value.prefix(while: isWord)
        var literal = value[word.endIndex...]
        if literal.first == "(", !word.isEmpty {
            literal = literal.dropFirst().drop(while: isBlank)
        } else if literal.first == "&", folded(word) == "u" {
            literal = literal.dropFirst()
        } else if !word.isEmpty, !["n", "e", "x", "b"].contains(folded(word)) {
            literal = value
        }
        if let tag = dollarTag(literal) { return dollarBody(literal, tag: tag) }
        guard let open = literal.first, let close = closing[open] else { return nil }
        let body = literal.dropFirst()
        var index = body.startIndex
        while index < body.endIndex, !isLineEnd(body[index]) {
            let after = body.index(after: index)
            if body[index] == "\\", after < body.endIndex {
                index = body.index(after: after)
            } else if body[index] != close {
                index = after
            } else if after < body.endIndex, body[after] == close, index > body.startIndex {
                // Two stand for one.
                index = body.index(after: after)
            } else if after < body.endIndex, isWord(body[after]) {
                // An apostrophe in it.
                index = after
            } else {
                return body[..<index]
            }
        }
        return body[..<index]
    }

    private static let closing: [Unicode.Scalar: Unicode.Scalar] = [
        "'": "'", "\"": "\"", "`": "`", "\u{201C}": "\u{201D}", "\u{2018}": "\u{2019}",
    ]

    /// `$tag$` at the start of `value`.
    private static func dollarTag(_ value: Scalars) -> Scalars? {
        guard value.first == "$" else { return nil }
        let name = value.dropFirst().prefix(while: isWord)
        guard name.endIndex < value.endIndex, value[name.endIndex] == "$" else { return nil }
        return value[...name.endIndex]
    }

    private static func dollarBody(_ value: Scalars, tag: Scalars) -> Scalars {
        let body = value[tag.endIndex...]
        var index = body.startIndex
        while let next = body[index...].firstIndex(of: "$") {
            if body[next...].starts(with: tag) { return body[..<next] }
            index = body.index(after: next)
        }
        return body
    }

    // MARK: What is no password

    /// Nothing, the mask, or signs that stand for a password.
    private static func isNoValue(_ value: Scalars) -> Bool {
        value.allSatisfy { isBlank($0) || "*\u{2022}-\u{2013}\u{2014}._?xX/#".unicodeScalars.contains($0) }
    }

    /// Where the place for a password or the type of one ends that `value`
    /// starts with. Nil when it starts with neither.
    private static func endOfNoPassword(_ value: Scalars, behind sign: Sign) -> String.Index? {
        endOfPlaceholder(value) ?? (sign == .colon ? endOfDescription(value) ?? endOfLength(value) : nil)
    }

    /// `<your password>`, `{password}`, `${DB_PASSWORD}`, `$1`, `%s`, `:password`.
    private static func endOfPlaceholder(_ value: Scalars) -> String.Index? {
        let bare = value.first == "$" ? value.dropFirst() : value
        if let open = bare.first, let close: Unicode.Scalar = ["<": ">", "{": "}"][open] {
            let name = bare.drop { $0 == open }.prefix { $0.properties.isAlphabetic || " _-.".unicodeScalars.contains($0) }
            guard !name.isEmpty, name.endIndex < bare.endIndex, bare[name.endIndex] == close else { return nil }
            return bare[name.endIndex...].drop { $0 == close }.startIndex
        }
        guard let first = value.first else { return nil }
        let name = value.dropFirst().prefix(while: isWord)
        let rest = value[name.endIndex...]
        // `$1,$2` has no blank.
        guard !name.isEmpty, rest.first.map({ ".,;)".unicodeScalars.contains($0) }) == true || endsValue(rest) else { return nil }
        let isPlace = switch first {
        case "$" where name.allSatisfy { ("0"..."9").contains($0) }: true
        case "%": name.elementsEqual("s".unicodeScalars)
        case "$", ":", "@": namesPassword(folded(name))
        default: false
        }
        return isPlace ? name.endIndex : nil
    }

    /// `text`, `varchar(64)`, `(hashed)`. No more is read than such a word can
    /// have, since each password word of a text without blanks can ask.
    private static func endOfDescription(_ value: Scalars) -> String.Index? {
        let value = value.drop { "([".unicodeScalars.contains($0) }
        let name = value.prefix(longestDescription + 1).prefix { isWord($0) || $0 == "-" }
        guard descriptions.contains(folded(name)) else { return nil }
        var rest = value[name.endIndex...]
        if rest.first == "(" {
            let length = rest.dropFirst().prefix(longestDescription).prefix { ("0"..."9").contains($0) || ", maxMAX".unicodeScalars.contains($0) }
            guard !length.isEmpty, length.endIndex < rest.endIndex, rest[length.endIndex] == ")" else { return nil }
            rest = rest[length.endIndex...].dropFirst()
        }
        return endsValue(rest) ? rest.startIndex : nil
    }

    /// `min 8 characters`, `8-20 characters`, `toi thieu 8 ky tu`.
    private static func endOfLength(_ value: Scalars) -> String.Index? {
        var words = value.prefix(longestLength).split(maxSplits: 4, whereSeparator: isBlank)[...]
        words = words.drop { bounds.contains(folded($0)) }
        guard words.count > 1, let number = words.popFirst(), number.count < 10, let unit = words.first?.prefix(while: isWord),
              number.allSatisfy({ ("0"..."9").contains($0) || $0 == "-" || $0 == "\u{2013}" }), units.contains(folded(unit))
        else { return nil }
        return unit.endIndex
    }

    private static let longestLength = 48
    private static let bounds: Set<String> = [
        "at", "exactly", "least", "max", "maximum", "min", "minimum", "most", "da", "it", "nhat", "thieu", "toi",
    ]
    private static let units: Set<String> = ["bit", "bits", "byte", "bytes", "char", "characters", "chars", "digit", "digits", "ky"]

    private static func endsWord(_ rest: Scalars) -> Bool {
        rest.first.map { isBlank($0) || isLineEnd($0) || isClosingSign($0) || isClosingQuote($0) } ?? true
    }

    /// Whether nothing but closing signs stands in front of the next blank or
    /// quote. `text.x9` goes on behind the sign.
    private static func endsValue(_ rest: Scalars) -> Bool {
        let behind = rest.drop(while: isClosingSign)
        guard let next = behind.first, !isBlank(next), !isLineEnd(next) else { return true }
        guard isClosingQuote(next) else { return false }
        // `],"user"` has the quote of the next entry.
        if rest[..<behind.startIndex].last == "," { return true }
        return behind.dropFirst().first.map { isBlank($0) || isLineEnd($0) || isClosingSign($0) } ?? true
    }

    private static func isClosingSign(_ scalar: Unicode.Scalar) -> Bool { ".,;)]}>\u{2026}".unicodeScalars.contains(scalar) }

    private static func isClosingQuote(_ scalar: Unicode.Scalar) -> Bool { "\"'`\u{201D}\u{2019}".unicodeScalars.contains(scalar) }

    private static let none: Set<String> = ["false", "n/a", "nil", "no", "none", "null", "true", "yes"]

    /// Behind `:`, the type of the column or how its values are kept.
    private static let descriptions: Set<String> = [
        "aes", "aes-256", "argon2", "argon2id", "base64", "bcrypt", "bigint", "binary", "bit", "blob", "bool", "boolean", "bytea", "char",
        "deprecated", "empty", "encrypted", "guid", "hash", "hashed", "hex", "hmac", "int", "integer", "json", "jsonb", "jwt", "mandatory",
        "md5", "nchar", "ntext", "nullable", "numeric", "nvarchar", "optional", "pbkdf2", "plaintext", "required", "salted", "scrypt", "sha-1",
        "sha-256", "sha-512", "sha1", "sha256", "sha512", "string", "text", "timestamp", "unused", "uuid", "varbinary", "varchar",
    ]

    private static let longestDescription = descriptions.map(\.unicodeScalars.count).max() ?? 0

    /// Behind `:` and in front of another word, the first word of a sentence.
    /// The second half is Vietnamese without its accents.
    private static let openings: Set<String> = [
        "a", "always", "an", "as", "ask", "at", "by", "changed", "character", "contact", "expires", "for", "from", "if", "in", "is", "issued",
        "it", "kept", "may", "must", "never", "not", "only", "opaque", "plain", "random", "read", "same", "see", "set", "should", "stored",
        "stores", "taken", "the", "this", "to", "unique", "use", "used", "user's", "when", "whether", "will", "your",
        "bam", "bat", "can", "chi", "chuoi", "cua", "da", "dat", "do", "doc", "duoc", "hoi", "khong", "la", "lay", "lien", "luu", "ma", "neu",
        "nguoi", "nhu", "phai", "se", "theo", "trong", "tu", "xem",
    ]

    private static let longestOpening = openings.map(\.unicodeScalars.count).max() ?? 0

    // MARK: Characters

    /// In lower case and without accents.
    private static func folded(_ word: Scalars) -> String {
        let word = String(word)
        // Much faster, and a long text can have many names.
        guard !isASCII(word) else { return word.lowercased() }
        return word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).replacingOccurrences(of: "\u{111}", with: "d")
    }

    private static func isASCII(_ word: String) -> Bool { word.utf8.allSatisfy { $0 < 0x80 } }

    private static func isWord(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar.properties.isAlphabetic || scalar.properties.numericType != nil
            || scalar.properties.generalCategory == .nonspacingMark
    }

    private static func isLineEnd(_ scalar: Unicode.Scalar) -> Bool { "\n\r\u{2028}\u{2029}".unicodeScalars.contains(scalar) }

    private static func isBlank(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isWhitespace && !isLineEnd(scalar) }
}
