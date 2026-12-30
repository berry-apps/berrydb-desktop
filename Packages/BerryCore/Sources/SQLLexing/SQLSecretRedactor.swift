import BerryDriverKit
import Foundation

/// Masks the passwords SQL text sets, for every place that keeps or shows a
/// statement: query history, a saved replay, a write prompt and the user
/// designer's preview. The server still gets the statement as written.
///
/// A password is the literal that directly follows one of the words that
/// introduce one: `PASSWORD`, with or without `=` or `(`, `IDENTIFIED [WITH
/// plugin] BY` and its `AS` and `USING` forms, MySQL's `REPLACE 'current'`
/// and `SET PASSWORD FOR user =`. After `PASSWORD =` it is also the first
/// argument of a function, as in `password = crypt('…', gen_salt('bf'))`.
/// `SECRET` introduces one in a credential, and so does a parameter such as
/// `@rmtpassword`. A connection string holds one behind `password=` or `Pwd=`
/// or in its address, and one of a SPIDER table behind `password "`. OPENROWSET
/// takes one as its fourth literal. A literal joined to one of these with `||`,
/// `+` or CONCAT is a part of the password. Comments are read like SQL. Every
/// other literal stays as it is, since history is searched, analysed and run
/// again.
///
/// The text of a function, procedure or trigger keeps passwords in its code, so
/// `RoutineSecrets` reads it as well.
///
/// Only the characters between the quotes are replaced, so the statement
/// keeps its form.
public enum SQLSecretRedactor {
    /// Stands in for a password. `QueryService` refuses a statement that
    /// still holds it where a password belongs.
    public static let mask = "••••••"

    public static func redact(_ text: String, driver: DriverID?) -> String {
        replacing(secrets(in: text, driver: driver).ranges, in: text, over: text.startIndex..<text.endIndex)
    }

    /// For the text of a function, procedure or trigger, the whole statement, a
    /// part such as its parameters, or its body alone, which nothing else tells
    /// from another statement. Nil when nothing tells where a quote or a
    /// comment ends, so that the text is neither kept nor given.
    public static func redact(routine text: String, driver: DriverID) -> String? {
        guard RoutineSecrets.closesEveryQuote(text, driver: driver) else { return nil }
        return masking(text) { secrets(in: $0, driver: driver, isRoutine: true).ranges }
    }

    /// Whether a statement of `text` creates a function, a procedure or a
    /// trigger, or runs a block.
    package static func holdsRoutine(_ text: String, driver: DriverID?) -> Bool {
        guard mentions(RoutineSecrets.hints, in: text) else { return false }
        let readings = RoutineSecrets.readings(of: text, driver: driver, beside: SQLLexer.readings(text, driver: driver).readings)
        return readings.contains { !RoutineSecrets.routines(in: $0, driver: driver).isEmpty }
    }

    /// One of these stands in each text that holds a routine, in any case.
    package static var wordsOfRoutines: [String] { RoutineSecrets.hints.map(\.description) }
    /// And one of these begins the routine.
    package static var headsOfRoutines: [String] { RoutineSecrets.heads }
    /// One of these stands in each other statement that `redact` changes, in
    /// any case.
    package static var wordsOfPasswords: [String] { hints.map(\.description) }

    /// Whether `redact` would change `text`, without a copy of it: an editor
    /// asks after each pause in typing.
    package static func holdsPassword(_ text: String, driver: DriverID?) -> Bool {
        secrets(in: text, driver: driver).ranges.contains { !isMask(text.unicodeScalars[$0]) }
    }

    /// The comment of a column or another text that is no statement, read like
    /// what stands inside a literal, and as plain words.
    ///
    /// A mask can change where the quotes around it seem to open, so the text
    /// is read again until it stays the same: what was masked once is stored,
    /// masked again and compared.
    public static func redact(prose text: String) -> String { masking(text, proseRanges) }

    /// What one reading of `text` as plain words finds.
    static func proseRanges(in text: String) -> [Range<String.Index>] {
        let connecting = mentionsPassword(text) ? secretsOfProse(in: text.startIndex..<text.endIndex, source: text) : []
        return UnlexedSecretScanner.union(connecting, ProsePasswords.ranges(in: text))
    }

    /// What a statement finds in `text` that sets a password by its own words.
    static func statementRanges(in text: String) -> [Range<String.Index>] {
        guard mentionsPassword(text) else { return [] }
        return secrets(in: text.startIndex..<text.endIndex, source: text, as: .statement).ranges
    }

    /// `ranges` in order, those that touch as one.
    static func merged<Bound>(_ ranges: [Range<Bound>]) -> [Range<Bound>] { UnlexedSecretScanner.union(ranges, []) }

    /// `text` with the mask where `find` finds a password, read again until it
    /// stays the same.
    private static func masking(_ text: String, _ find: (String) -> [Range<String.Index>]) -> String {
        var masked = text
        for _ in 0..<mostReadings {
            let ranges = find(masked)
            guard ranges.contains(where: { !isMask(masked.unicodeScalars[$0]) }) else { break }
            masked = replacing(ranges, in: masked, over: masked.startIndex..<masked.endIndex)
        }
        return masked
    }

    /// Two are enough for a text that a person would write.
    private static let mostReadings = 16

    /// What `body` holds read as SQL. There `"password": …` has a literal
    /// behind the word, from the quote that ends the name to the next one or to
    /// the end of the text. Its sign says that it is none, and what follows
    /// the sign is the password. What stands behind that is read by itself, a
    /// limited number of times, and then all of the literal is taken.
    private static func secretsOfProse(in body: Range<String.Index>, source: String) -> [Range<String.Index>] {
        let scalars = source.unicodeScalars
        var found: [Range<String.Index>] = [], unread = [body]
        for reading in 1...mostEntries {
            var rest: [Range<String.Index>] = []
            for part in unread {
                for range in secrets(in: part, source: source, as: .prose).ranges {
                    guard reading < mostEntries,
                          let sign = scalars[range].first(where: { !$0.properties.isWhitespace }), sign == ":" || sign == "=",
                          let quote = scalars.index(range.lowerBound, offsetBy: -1, limitedBy: part.lowerBound), quote > part.lowerBound,
                          "'\"".unicodeScalars.contains(scalars[quote]), continuesWord(scalars[scalars.index(before: quote)]),
                          let entry = ProsePasswords.entry(in: scalars[range].drop { $0.properties.isWhitespace })
                    else {
                        found.append(range)
                        continue
                    }
                    if let value = entry.value { found.append(value) }
                    if entry.end < range.upperBound { rest.append(entry.end..<range.upperBound) }
                }
            }
            if rest.isEmpty { break }
            unread = rest
        }
        return found
    }

    private static let mostEntries = 8

    /// `message`, an error the server gave for `statements`, without their
    /// passwords. A server quotes the piece of the statement it stopped at,
    /// and that piece can hold a password without the word before it, as in
    /// MySQL's `near ''secret'' at line 1`, so the passwords are looked up
    /// in the statements and not recognised in the message.
    public static func redact(message: String, of statements: [String], driver: DriverID?) -> String {
        var message = message
        for statement in statements {
            let found = secrets(in: statement, driver: driver)
            var quoted = QuotedStarts(message)
            // A routine can have one value many times.
            var seen: Set<String> = []
            func hide(_ value: String) {
                let secret = Array(value.unicodeScalars)
                guard quoted.canHave(secret) else { return }
                let masked = masking(secret, in: message)
                guard masked != message else { return }
                message = masked
                quoted = QuotedStarts(message)
            }
            for range in found.ranges + found.words {
                let written = String(statement.unicodeScalars[range])
                guard seen.insert(written).inserted else { continue }
                hide(written)
                let value = written.replacingOccurrences(of: "''", with: "'")
                if value != written { hide(value) }
            }
            if found.endIsUncertain { message = cuttingExcerpt(in: message) }
        }
        return message
    }

    /// The first scalars of what `masking(_:in:)` can find a value at, so that
    /// a statement with many values does not read the message once for each.
    private struct QuotedStarts {
        private static let length = 8
        /// Of eight scalars, or of a whole word that is shorter.
        private var starts: Set<[Unicode.Scalar]> = []
        /// Shorter ones that the server cut off, by their length.
        private var cut: [Int: Set<[Unicode.Scalar]>] = [:]

        init(_ message: String) {
            let text = Array(message.unicodeScalars)
            for index in text.indices where opensValue(text[index]) {
                let rest = text[(index + 1)...]
                for count in 1..<Self.length where count <= rest.count {
                    let start = Array(rest.prefix(count)), behind = rest.dropFirst(count)
                    if !(behind.first.map(continuesWord) ?? false) { starts.insert(start) }
                    if isCut(behind, isInAddress: isInAddress(text[index])) { cut[count, default: []].insert(start) }
                }
                if rest.count >= Self.length { starts.insert(Array(rest.prefix(Self.length))) }
            }
        }

        func canHave(_ secret: [Unicode.Scalar]) -> Bool {
            starts.contains(Array(secret.prefix(Self.length))) || cut.contains { count, values in
                count <= secret.count && values.contains(Array(secret.prefix(count)))
            }
        }
    }

    /// Whether `range` of `text` can show a password, or a part of one.
    package static func showsPassword(in range: NSRange, of text: String, driver: DriverID?) -> Bool {
        let found = secrets(in: text, driver: driver)
        guard !found.endIsUncertain, let range = Range(range, in: text) else { return true }
        return found.ranges.contains { $0.overlaps(range) }
    }

    /// Whether `sql` sets a password to the mask, as a statement copied from
    /// history does.
    static func setsMask(_ sql: String, driver: DriverID?) -> Bool {
        guard sql.utf8.contains(mask.utf8.first!) else { return false }
        return secrets(in: sql, driver: driver).ranges.contains { isMask(sql.unicodeScalars[$0]) }
    }

    private static func isMask(_ written: Substring.UnicodeScalarView) -> Bool { written.elementsEqual(mask.unicodeScalars) }

    /// A text whose passwords are found once, for a prompt that shows it in
    /// pieces: each piece hides what the whole text hides.
    struct MaskedText {
        let source: String
        /// In order, and none overlaps another.
        private let ranges: [Range<String.Index>]

        init(_ source: String, driver: DriverID?) {
            self.init(source, ranges: secrets(in: source, driver: driver).ranges)
        }

        private init(_ source: String, ranges: [Range<String.Index>]) {
            self.source = source
            self.ranges = ranges
        }

        var whole: String { text(source.startIndex..<source.endIndex) }

        func text(_ piece: Range<String.Index>) -> String { replacing(hidden(in: piece), in: source, over: piece) }

        /// The text of the literal `token`, as the server that runs it reads it.
        func body(of token: SQLStatementClassifier.Token) -> MaskedText? {
            guard let (inside, quote) = contents(of: token, in: source) else { return nil }
            let part = RoutineSecrets.Part(inside, of: source, quote: quote, hidesMask: false)
            return MaskedText(part.text, ranges: part.inPart(hidden(in: inside), source))
        }

        private func hidden(in piece: Range<String.Index>) -> [Range<String.Index>] {
            var first = ranges.startIndex, end = ranges.endIndex
            while first < end {
                let middle = first + (end - first) / 2
                if ranges[middle].upperBound <= piece.lowerBound { first = middle + 1 } else { end = middle }
            }
            return ranges[first...].prefix { $0.lowerBound < piece.upperBound }.map { $0.clamped(to: piece) }
        }
    }

    // MARK: Finding passwords

    private struct Secrets {
        /// Between the quotes of each password, in order, none empty.
        var ranges: [Range<String.Index>] = []
        /// True when the server may have ended a password somewhere else
        /// than the range does, so that its excerpt can start inside it.
        var endIsUncertain = false
        /// What a server can quote by itself from inside one of `ranges`, in no
        /// order.
        var words: [Range<String.Index>] = []

        /// A value that stands without quotes, or whose quotes the server ends
        /// somewhere else.
        mutating func append(bare range: Range<String.Index>, in source: String) {
            ranges.append(range)
            words += SQLSecretRedactor.words(in: range, of: source)
        }

        mutating func append(_ other: Secrets) {
            ranges += other.ranges
            words += other.words
            endIsUncertain = endIsUncertain || other.endIsUncertain
        }
    }

    /// - Parameter isRoutine: Whether `text` belongs to a routine without
    ///   saying so.
    private static func secrets(in text: String, driver: DriverID?, isRoutine: Bool = false) -> Secrets {
        let mentions = mentionsPassword(text)
        guard mentions || isRoutine || Self.mentions(RoutineSecrets.hints, in: text) else { return Secrets() }
        let (readings, areProven) = SQLLexer.readings(text, driver: driver)
        let routines = readings.map { RoutineSecrets.routines(in: $0, driver: driver, isRoutine: isRoutine) }
        guard mentions || isRoutine || routines.contains(where: { !$0.isEmpty }) else { return Secrets() }
        var steps = 0
        if !areProven || readings.contains(where: { SQLStatementClassifier.isAmbiguous($0, driver: driver, steps: &steps) }) {
            var found = secrets(in: text.startIndex..<text.endIndex, source: text, as: .statement)
            let added = RoutineSecrets.readings(of: text, driver: driver, beside: readings).flatMap { lexed -> [Range<String.Index>] in
                let routines = RoutineSecrets.routines(in: lexed, driver: driver, isRoutine: isRoutine)
                var ranges = RoutineSecrets.ranges(in: lexed, of: routines, isRoutine: isRoutine)
                // The scanner of bytes knows few procedures by their arguments.
                for (index, statement) in lexed.statements.enumerated() where routines.isEmpty || routines[index] == nil {
                    let tokens = RoutineSecrets.code(statement.tokens, in: text)
                    guard tokens.contains(where: { RoutineSecrets.isProcedure($0, in: text) }) else { continue }
                    ranges += RoutineSecrets.arguments(of: tokens, in: text)
                }
                return ranges
            }
            if !added.isEmpty {
                found.ranges = UnlexedSecretScanner.union(found.ranges, added)
                found.words += added
                found.endIsUncertain = true
            }
            return found
        }
        var found = Secrets()
        for (reading, routines) in zip(readings, routines) {
            for (index, statement) in reading.statements.enumerated() {
                // The opener of an executable comment stands between the
                // word that introduces a password and the password.
                let tokens = RoutineSecrets.code(statement.tokens, in: text)
                found.append(secrets(in: text, tokens: tokens, routine: routines.isEmpty ? nil : routines[index]))
            }
            let tokens = reading.statements.flatMap(\.tokens).map(\.range)
            found.ranges += commented(between: tokens, in: text, over: text.startIndex..<text.endIndex)
            found.ranges += RoutineSecrets.comments(in: reading, of: routines, isRoutine: isRoutine)
        }
        found.ranges = UnlexedSecretScanner.union(found.ranges, [])
        if readings.count > 1 {
            // Two readings can see one password, or end it differently.
            found.endIsUncertain = !found.ranges.isEmpty
        }
        return found
    }

    /// A cheap test made before any lexing, since every recorded statement
    /// passes through here and few of them set a password.
    private static func mentionsPassword(_ text: String) -> Bool { mentions(hints, in: text) }

    /// Whether `byte` is `letter`, in any case. An underscore has none.
    private static func isLetter(_ letter: UInt8, _ byte: UInt8) -> Bool { byte == letter || byte | 0x20 == letter }

    /// Whether one of `words`, in lower case, stands in `text`.
    static func mentions(_ words: [StaticString], in text: String) -> Bool {
        var text = text
        // One bit for each first letter, since most bytes begin no word.
        let firsts = words.reduce(into: UInt64(0)) { $0 |= 1 << UInt64($1.utf8Start[0] & 63) }
        return text.withUTF8 { bytes in
            for (index, byte) in bytes.enumerated() {
                let first = byte | 0x20
                guard firsts >> UInt64(first & 63) & 1 == 1 else { continue }
                for word in words where word.utf8Start[0] == first && index + word.utf8CodeUnitCount <= bytes.count {
                    var offset = 1
                    while offset < word.utf8CodeUnitCount, isLetter(word.utf8Start[offset], bytes[index + offset]) { offset += 1 }
                    if offset == word.utf8CodeUnitCount { return true }
                }
            }
            return false
        }
    }

    /// With the words in front of a key, and those in the names of procedures
    /// that take a password by its place.
    private static let hints: [StaticString] = [
        "password", "passwd", "pwd", "identified", "secret", "openrowset", "://", "symmetric", "pragma", "executesql", "attach", "addlogin",
        "approle", "srvlogin", "users_login",
    ]

    /// The passwords in comments, which are the text between the tokens.
    private static func commented(
        between tokens: [Range<String.Index>], in source: String, over whole: Range<String.Index>
    ) -> [Range<String.Index>] {
        gaps(between: tokens, in: source, over: whole).flatMap { gap in
            mentionsPassword(String(source.unicodeScalars[gap])) ? secrets(in: gap, source: source, as: .comment).ranges : []
        }
    }

    /// What stands between the tokens and is long enough for a comment.
    static func gaps(
        between tokens: [Range<String.Index>], in source: String, over whole: Range<String.Index>
    ) -> [Range<String.Index>] {
        let starts = [whole.lowerBound] + tokens.map(\.upperBound), ends = tokens.map(\.lowerBound) + [whole.upperBound]
        return zip(starts, ends).compactMap { start, end in
            start < end && source.utf8.distance(from: start, to: end) > 3 ? start..<end : nil
        }
    }

    /// - Parameter routine: The one whose text the tokens belong to.
    private static func secrets(
        in source: String, tokens: [SQLStatementClassifier.Token], routine: RoutineSecrets.Routine?
    ) -> Secrets {
        var found = Secrets()
        var words = SecretWords(isRoutine: routine != nil)
        let commas = concatenatingCommas(tokens)
        // What follows a value without quotes is read as well, and another one
        // that starts in it ends with it.
        var endOfBare = source.startIndex
        // Around the text of a statement that is joined to others behind it.
        var depthOfText: Int?
        lazy var sqlBody: Int? = routine == nil ? nil : RoutineSecrets.sqlBody(tokens, in: source)
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            if token.kind == .punctuation(","), let depth = depthOfText, token.depth <= depth, !commas.contains(index - 1) { depthOfText = nil }
            if let (inside, quote) = contents(of: token, in: source) {
                let isBody = sqlBody == index - 1
                // `RoutineSecrets` reads the texts of a routine.
                let isText = !isBody && !words.runsText, isAboutSecret = isText && holdsStatement(source.utf8[inside])
                if routine == nil, quote != nil, isAboutSecret { depthOfText = token.depth }
                let isStatement = words.runsText || depthOfText != nil || isAboutSecret || (isText && opensStatement(source.utf8[inside]))
                if isBody || quote == nil {
                    // The body of a DO block or a function is SQL of its own.
                    var read = secrets(in: inside, source: source, as: isBody ? .body : words.runsText ? .statement : .comment)
                    if !read.ranges.isEmpty, isBody {
                        let (values, named) = RoutineSecrets.values(among: read.ranges, inBody: inside, quote: quote, of: source)
                        read.ranges = values
                        read.words += named
                    }
                    found.append(read)
                }
                if quote != nil {
                    // A variable can keep a statement that is run later.
                    if isStatement { found.append(secrets(in: inside, source: source, as: words.runsText ? .statement : .comment)) }
                    if !words.runsText {
                        let kind: UnlexedSecretScanner.Kind = isText && opensStatement(source.utf8[inside]) ? .valueWithStatement : .value
                        found.append(secrets(in: inside, source: source, as: kind))
                    }
                }
                var behind = index
                if isBody || isStatement, UndoubledQuotes.isValue(behind: token, in: source),
                   endsBeforePassword(source, inside, isBody ? routine : nil) {
                    let value = UndoubledQuotes.value(behind: token, in: source)
                    found.append(bare: value, in: source)
                    while behind < tokens.count, tokens[behind].range.lowerBound < value.upperBound { behind += 1 }
                }
                if quote != nil, let next = joined(tokens, at: index, commas: commas),
                   literal(tokens, at: next, source: source, acceptsQuotedName: false) != nil,
                   UnlexedSecretScanner.endsInPassword(Array(source.utf8[inside]))
                       || (routine == nil && isStatement && opensPassword(source, inside)) {
                    index = appendJoined(tokens, at: index, commas: commas, source: source, to: &found)
                }
                index = max(index, behind)
                continue
            }
            let expected: SecretWords.Expected
            if let word = token.word ?? quotedName(token, isSetting: words.isSetting, in: source) {
                // With no engine named, the `@` of a parameter stands alone.
                let isParameter = index > 1 && tokens[index - 2].kind == .punctuation("@")
                expected = words.read(isParameter ? "@" + word : word)
            } else if token.kind == .punctuation("=") {
                expected = words.readEquals()
            } else {
                continue
            }
            guard expected != .nothing else { continue }
            if expected == .rowsetArguments {
                if let password = rowsetPassword(tokens, at: index, source: source), !password.isEmpty {
                    found.ranges.append(password)
                }
                continue
            }
            if expected == .oldAndNew {
                readOldAndNew(tokens, at: index, source: source, takesBareWords: words.takesBareWord, to: &found)
                continue
            }
            var next = index, takesBareWord = words.takesBareWord, takesVariables = words.takesVariables
            if expected == .literalOrOperator || expected == .namedValue, next < tokens.count {
                // Two signs are `:=` or `=>`.
                if let behind = behindSign(tokens, at: next, takesTo: words.setsValue),
                   expected != .namedValue || words.isSetting || behind == next + 2 {
                    if tokens[next].word != nil || words.takesBareWordBehindSign { takesBareWord = true }
                    // Of the engines only PostgreSQL has `SET a TO x`, and no `@a`
                    // (https://www.postgresql.org/docs/current/sql-set.html).
                    if tokens[next].word != nil { takesVariables = false }
                    next = behind
                    // A setting takes no call, so what one is handed is no value.
                    while expected == .literalOrOperator || !words.isSetting, next + 1 < tokens.count, tokens[next].word != nil,
                          tokens[next + 1].kind == .punctuation("(") { next += 2 }
                } else if expected == .namedValue {
                    continue
                } else if tokens[next].kind == .punctuation("(") {
                    next += 1
                }
            }
            // MySQL and PostgreSQL join literals that follow each other into
            // one value
            // (https://dev.mysql.com/doc/refman/8.4/en/string-literals.html,
            // https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-CONSTANTS).
            while let (range, after) = literal(tokens, at: next, source: source, acceptsQuotedName: words.takesQuotedName) {
                takesBareWord = false
                if let end = UndoubledQuotes.end(of: tokens[after - 1], in: source) {
                    found.append(bare: range.lowerBound..<end, in: source)
                    index = after
                    while index < tokens.count, tokens[index].range.lowerBound < end { index += 1 }
                    break
                }
                if !range.isEmpty { found.ranges.append(range) }
                next = after
                index = appendJoined(tokens, at: after, commas: commas, source: source, to: &found)
                if index > after { break }
            }
            if takesBareWord, next < tokens.count, tokens[next].range.lowerBound >= endOfBare,
               !takesVariables || source.utf8[tokens[next].range.lowerBound] != UInt8(ascii: "@"),
               let value = SecretWords.bareValue(in: source.utf8[tokens[next].range.lowerBound...], endsAtVariable: takesVariables) {
                found.append(bare: value, in: source)
                endOfBare = value.upperBound
            }
        }
        if routine == nil, tokens.contains(where: { RoutineSecrets.isProcedure($0, in: source) }) {
            let arguments = RoutineSecrets.arguments(of: tokens, in: source)
            found.ranges += arguments
            found.words += arguments
        }
        if let routine {
            let added = RoutineSecrets.ranges(tokens, in: source, of: routine)
            found.ranges = UnlexedSecretScanner.union(found.ranges, added)
            found.words += added
        }
        return found
    }

    /// Whether `text` begins as a statement that can hold a password. The texts
    /// behind it are parts of the same statement only if `holdsStatement` says so.
    private static func opensStatement(_ text: Substring.UTF8View) -> Bool {
        let word = text.drop { $0 <= 0x20 }.prefix(longestOpening + 1).prefix(while: SecretWords.isWordByte)
        return openings.contains(String(decoding: word, as: UTF8.self).uppercased())
    }

    private static let openings: Set<String> = ["ALTER", "CREATE", "EXEC", "EXECUTE", "GRANT", "SET"]
    private static let longestOpening = 7

    /// Whether a statement that sets a password, or a part of one, stands in
    /// `text`: it names an account behind CREATE or ALTER, or gives a password its
    /// value. `'Use the password ''x'''` is a sentence, and `'IDENTIFIED BY ''x'''`
    /// with nothing in front of it is no part of a statement.
    private static func holdsStatement(_ text: Substring.UTF8View) -> Bool {
        guard mentions(wordsOfStatements, in: String(Substring(text))) else { return false }
        var words = SecretWords(isRoutine: false), rest = text
        // A blank at the start goes on behind another text.
        var before = text.first.map { $0 <= 0x20 } == true ? "WITH" : ""
        while let start = rest.firstIndex(where: { SecretWords.isWordByte($0) || $0 == UInt8(ascii: "@") }) {
            let end = text[text.index(after: start)...].firstIndex { !SecretWords.isWordByte($0) } ?? text.endIndex
            let word = String(decoding: text[start..<end], as: UTF8.self).uppercased()
            if before.isEmpty, word == "IDENTIFIED" { return false }
            let expected = words.read(word), sign = rest[..<start].last { $0 > 0x20 }
            rest = text[end...]
            if words.changesAccount { return true }
            let next = rest.drop { $0 <= 0x20 }
            switch expected {
            case .nothing: break
            case .rowsetArguments, .oldAndNew: return true
            case .literal, .literalOrOperator, .namedValue:
                if next.first == UInt8(ascii: "=") || next.starts(with: ":=".utf8) { return true }
                let isValue = next.first.map { "'\"\\".utf8.contains($0) } == true
                let isListed = sign == UInt8(ascii: "(") || sign == UInt8(ascii: ",")
                if isValue, isListed || ["WITH", "ENCRYPTED", "UNENCRYPTED"].contains(before) { return true }
                let behind = next.prefix(while: SecretWords.isWordByte)
                if words.setsValue, String(decoding: behind, as: UTF8.self).uppercased() == "TO" { return true }
            }
            before = word
        }
        // `'ALTER ' || 'USER …'`.
        return before == "ALTER" || before == "CREATE"
    }

    /// One of these stands in each such text.
    private static let wordsOfStatements = hints + ["alter", "create"]

    /// Whether the text at `range` ends behind the quotes that open a password,
    /// as in `'… PASSWORD = x'`.
    private static func opensPassword(_ source: String, _ range: Range<String.Index>) -> Bool {
        let text = source.utf8[range]
        guard text.suffix(2).elementsEqual("''".utf8) else { return false }
        return endsBeforePassword(source, range.lowerBound..<text.index(text.endIndex, offsetBy: -2), nil)
    }

    /// Whether a value stands where the text at `range` ends, as in
    /// `'… PASSWORD '`.
    /// - Parameter routine: The one whose body the text is.
    private static func endsBeforePassword(
        _ source: String, _ range: Range<String.Index>, _ routine: RoutineSecrets.Routine?
    ) -> Bool {
        let text = String(source.unicodeScalars[range])
        if let routine { return RoutineSecrets.endsBeforeSecret(text, of: routine) }
        let whole = text + "'x'"
        return statementRanges(in: whole).contains { $0.upperBound > whole.utf8.index(whole.startIndex, offsetBy: text.utf8.count) }
    }

    /// Behind the sign at `index` that gives a value, `=`, `:=` or `=>`, and
    /// with `takesTo` behind the word TO.
    private static func behindSign(_ tokens: [SQLStatementClassifier.Token], at index: Int, takesTo: Bool) -> Int? {
        func isSign(_ index: Int, _ sign: Unicode.Scalar) -> Bool { index < tokens.count && tokens[index].kind == .punctuation(sign) }
        if isSign(index, "=") { return isSign(index + 1, ">") ? index + 2 : index + 1 }
        if isSign(index, ":"), isSign(index + 1, "=") { return index + 2 }
        return takesTo && index < tokens.count && tokens[index].word == "TO" ? index + 1 : nil
    }

    /// The values of `'old', 'new'` at `start`, where the first can be NULL.
    private static func readOldAndNew(
        _ tokens: [SQLStatementClassifier.Token], at start: Int, source: String, takesBareWords: Bool, to found: inout Secrets
    ) {
        var index = start
        for _ in 0..<2 where index < tokens.count {
            let first = tokens[index].range.lowerBound
            if let (range, after) = literal(tokens, at: index, source: source, acceptsQuotedName: true) {
                if !range.isEmpty { found.ranges.append(range) }
                index = after
            } else if takesBareWords, source.utf8[first] != UInt8(ascii: "@"), let value = SecretWords.bareValue(in: source.utf8[first...]) {
                found.append(bare: value, in: source)
                while index < tokens.count, tokens[index].range.lowerBound < value.upperBound { index += 1 }
            } else if tokens[index].word != nil {
                index += 1
            }
            guard index < tokens.count, tokens[index].kind == .punctuation(",") else { break }
            index += 1
        }
    }

    /// The words of `range`, which a server names one by one where it reads the
    /// range as code. A number is one with the word that touches it, and up to
    /// version 14 PostgreSQL reads the word by itself (`integer` in
    /// https://github.com/postgres/postgres/blob/REL_14_STABLE/src/backend/parser/scan.l).
    static func words(in range: Range<String.Index>, of source: String) -> [Range<String.Index>] {
        source.utf8[range].split { !SecretWords.isWordByte($0) }.flatMap { word -> [Range<String.Index>] in
            let name = word.drop { (0x30...0x39).contains($0) }
            let whole = word.startIndex..<word.endIndex
            return name.isEmpty || name.startIndex == word.startIndex ? [whole] : [whole, name.startIndex..<name.endIndex]
        }
    }

    /// Adds the literals joined to the one before `index`, and returns the
    /// index behind the last of them.
    private static func appendJoined(
        _ tokens: [SQLStatementClassifier.Token], at index: Int, commas: Set<Int>, source: String, to found: inout Secrets
    ) -> Int {
        var index = index
        while let start = joined(tokens, at: index, commas: commas),
              let (range, after) = literal(tokens, at: start, source: source, acceptsQuotedName: false) {
            if !range.isEmpty { found.ranges.append(range) }
            index = after
        }
        return index
    }

    /// Where the value goes on that is joined to the literal before `index`:
    /// behind an operator, a comma of CONCAT, or at once. PostgreSQL shows an
    /// expression with a cast at each literal and with parentheses around each
    /// operator, as in `(('a'::text || 'b'::text) || 'c'::text)`.
    static func joined(_ tokens: [SQLStatementClassifier.Token], at index: Int, commas: Set<Int>) -> Int? {
        let next = passed(tokens, from: index, closing: true, takesAnyType: true)
        guard let start = commas.contains(next) ? next + 1 : behindJoin(tokens, at: next) else {
            return next > index || next >= tokens.count ? nil : next
        }
        return (start..<min(start + SecretWords.mostParentheses, tokens.count)).first { tokens[$0].kind != .punctuation("(") }
    }

    /// Behind `||` or `+` at `index`.
    static func behindJoin(_ tokens: [SQLStatementClassifier.Token], at index: Int) -> Int? {
        guard index < tokens.count else { return nil }
        if tokens[index].kind == .punctuation("+") { return index + 1 }
        let isPipe = tokens[index].kind == .punctuation("|") && index + 1 < tokens.count && tokens[index + 1].kind == .punctuation("|")
        return isPipe ? index + 2 : nil
    }

    /// The index behind the casts and collations at `start`, and with `closing`
    /// behind the closing parentheses as in `lower((p_token)::text) = 'x'`.
    /// - Parameter takesAnyType: Whether any words are taken for a type, which
    ///   is right where only an operator is looked for behind them.
    static func passed(
        _ tokens: [SQLStatementClassifier.Token], from start: Int, closing: Bool, takesAnyType: Bool = false
    ) -> Int {
        func isPunctuation(_ index: Int, _ scalar: Unicode.Scalar) -> Bool {
            index < tokens.count && tokens[index].kind == .punctuation(scalar)
        }
        func word(_ index: Int) -> String? { index < tokens.count ? tokens[index].word : nil }
        /// Behind the qualifiers of the name at `index`.
        func lastPart(_ index: Int) -> Int {
            var index = index
            while word(index) != nil, isPunctuation(index + 1, ".") { index += 2 }
            return index
        }
        var index = start
        for _ in 0..<SecretWords.mostParentheses {
            if closing, isPunctuation(index, ")") {
                index += 1
            } else if isPunctuation(index, ":"), isPunctuation(index + 1, ":") {
                index = lastPart(index + 2)
                let type = index
                if index < tokens.count, tokens[index].kind == .quotedIdentifier { index += 1 }
                while index < type + SecretWords.wordsOfAType, let next = word(index), next != "COLLATE",
                      index == type || takesAnyType || next == "VARYING" || next == "PRECISION" { index += 1 }
                // A length, as in `varchar(20)` or `numeric(10, 2)`.
                if isPunctuation(index, "("), let end = (index..<min(index + 5, tokens.count)).first(where: { isPunctuation($0, ")") }) {
                    index = end + 1
                }
            } else if word(index) == "COLLATE" {
                index = lastPart(index + 1) + 1
            } else {
                break
            }
        }
        return min(index, tokens.count)
    }

    /// The commas between the arguments of CONCAT and CONCAT_WS.
    static func concatenatingCommas(_ tokens: [SQLStatementClassifier.Token]) -> Set<Int> {
        var commas: Set<Int> = []
        var concatenates: [Bool] = []
        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .punctuation("("):
                concatenates.append(index > 0 && tokens[index - 1].word.map(SecretWords.concatenates) == true)
            case .punctuation(")"):
                _ = concatenates.popLast()
            case .punctuation(",") where concatenates.last == true:
                commas.insert(index)
            default:
                break
            }
        }
        return commas
    }

    /// The option of a SPIDER table that holds a password, or such a setting:
    /// `SET app."password" = 'x'`. MariaDB writes the options of a table in the
    /// quotes of a name, as `` `REMOTE_PASSWORD`='…' `` (`append_create_options`
    /// in `sql/sql_show.cc`).
    private static func quotedName(_ token: SQLStatementClassifier.Token, isSetting: Bool, in source: String) -> String? {
        guard token.kind == .quotedIdentifier else { return nil }
        let name = SQLStatementClassifier.unquoted(token.text(in: source)).uppercased()
        return name == SecretWords.tableOption || (isSetting && SecretWords.namesPassword(name)) ? name : nil
    }

    /// The password among the arguments of OPENROWSET that open at `start`:
    /// `('provider', 'server';'user';'password', …)`
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/openrowset-transact-sql).
    private static func rowsetPassword(
        _ tokens: [SQLStatementClassifier.Token], at start: Int, source: String
    ) -> Range<String.Index>? {
        guard start < tokens.count, tokens[start].kind == .punctuation("(") else { return nil }
        var index = start + 1
        for separator in SecretWords.rowsetSeparators {
            guard let (_, after) = literal(tokens, at: index, source: source, acceptsQuotedName: true),
                  after < tokens.count, tokens[after].kind == .punctuation(Unicode.Scalar(separator))
            else { return nil }
            index = after + 1
        }
        return literal(tokens, at: index, source: source, acceptsQuotedName: true)?.0
    }

    /// The literal at `index`, behind a prefix such as `N`, `U&` or
    /// `_utf8mb4`, and the index after it.
    static func literal(
        _ tokens: [SQLStatementClassifier.Token], at index: Int, source: String, acceptsQuotedName: Bool
    ) -> (Range<String.Index>, Int)? {
        var index = index
        if index + 1 < tokens.count, let prefix = tokens[index].word, SecretWords.isLiteralPrefix(prefix) {
            index += 1
            if prefix == "U", tokens[index].kind == .punctuation("&") { index += 1 }
        }
        guard index < tokens.count else { return nil }
        let token = tokens[index]
        let scalars = source.unicodeScalars
        switch token.kind {
        case .string:
            break
        case .quotedIdentifier where acceptsQuotedName && scalars[token.range.lowerBound] == "\"":
            break
        case .dollarBody(let tag):
            return (body(of: token, tag: tag, in: source), index + 1)
        case .number:
            // `0x…` lexes as a number and the word that touches it.
            guard index + 1 < tokens.count, tokens[index].text(in: source) == "0",
                  tokens[index + 1].range.lowerBound == token.range.upperBound,
                  tokens[index + 1].word?.hasPrefix("X") == true
            else { return nil }
            return (token.range.lowerBound..<tokens[index + 1].range.upperBound, index + 2)
        default:
            return nil
        }
        return quoted(token, in: source).map { ($0, index + 1) }
    }

    /// What stands between the quotes or the tags of a literal, and the quote,
    /// which is nil for a tag.
    static func contents(of token: SQLStatementClassifier.Token, in source: String) -> (Range<String.Index>, quote: UInt8?)? {
        if case .dollarBody(let tag) = token.kind { return (body(of: token, tag: tag, in: source), nil) }
        guard token.kind == .string, let inside = quoted(token, in: source) else { return nil }
        return (inside, source.utf8[source.utf8.index(before: inside.lowerBound)])
    }

    /// What stands between the quotes of `token`. One that never closes runs
    /// to the end of the token: a write prompt masks each statement before it
    /// knows whether the text is complete.
    private static func quoted(_ token: SQLStatementClassifier.Token, in source: String) -> Range<String.Index>? {
        let scalars = source.unicodeScalars
        // An `E'…'` token starts with its prefix.
        guard let open = scalars[token.range].firstIndex(where: { $0 == "'" || $0 == "\"" }) else { return nil }
        let start = scalars.index(after: open)
        let last = scalars.index(before: token.range.upperBound)
        return start..<(last >= start && scalars[last] == scalars[open] ? last : token.range.upperBound)
    }

    /// What stands between the tags of a dollar-quoted string, or after the
    /// first tag when the string never closes.
    private static func body(of token: SQLStatementClassifier.Token, tag: String, in source: String) -> Range<String.Index> {
        let scalars = source.unicodeScalars
        let delimiter = "$\(tag)$".unicodeScalars
        let start = scalars.index(token.range.lowerBound, offsetBy: delimiter.count)
        guard let end = scalars.index(token.range.upperBound, offsetBy: -delimiter.count, limitedBy: start),
              scalars[end..<token.range.upperBound].elementsEqual(delimiter)
        else { return start..<token.range.upperBound }
        return start..<end
    }

    private static func secrets(in body: Range<String.Index>, source: String, as kind: UnlexedSecretScanner.Kind) -> Secrets {
        let start = source.utf8.distance(from: source.startIndex, to: body.lowerBound)
        let found = UnlexedSecretScanner.secrets(in: Array(source.utf8[body]), as: kind)
        func place(_ range: Range<Int>) -> Range<String.Index> { indices(start + range.lowerBound..<start + range.upperBound, in: source) }
        return Secrets(
            ranges: found.ranges.map(place), endIsUncertain: found.endIsUncertain,
            words: found.bare.flatMap { words(in: place($0), of: source) }
        )
    }

    // MARK: Replacing

    private static func indices(_ range: Range<Int>, in text: String) -> Range<String.Index> {
        let utf8 = text.utf8
        return utf8.index(utf8.startIndex, offsetBy: range.lowerBound)..<utf8.index(utf8.startIndex, offsetBy: range.upperBound)
    }

    private static func replacing(
        _ ranges: [Range<String.Index>], in text: String, over whole: Range<String.Index>
    ) -> String {
        let scalars = text.unicodeScalars
        // A `UnicodeScalarView` is copied as a whole each time it grows.
        var result = ""
        var cursor = whole.lowerBound
        for range in ranges {
            result += String(scalars[cursor..<range.lowerBound])
            result += mask
            cursor = range.upperBound
        }
        result += String(scalars[cursor..<whole.upperBound])
        return result
    }

    /// Masks `secret` where `message` quotes it, or has it in an address or a
    /// connection string, behind `:` or `=`. Any other match is left alone: a
    /// password such as `user` is also a word of the message. A
    /// server cuts a long excerpt short, so the start of a password counts
    /// too when it is long, or when the excerpt ends with it, as MySQL's
    /// does before `' at line`.
    private static func masking(_ secret: [Unicode.Scalar], in message: String) -> String {
        let text = Array(message.unicodeScalars)
        guard !secret.isEmpty, secret != Array(mask.unicodeScalars) else { return message }
        var result = String.UnicodeScalarView()
        var index = 0
        while index < text.count {
            result.append(text[index])
            index += 1
            let opener = text[index - 1]
            guard opensValue(opener) else { continue }
            var matched = 0
            while matched < secret.count, index + matched < text.count, text[index + matched] == secret[matched] { matched += 1 }
            let rest = text[(index + matched)...]
            let whole = matched == secret.count && !(rest.first.map(continuesWord) ?? false)
            guard matched > 0, whole || matched >= 8 || isCut(rest, isInAddress: isInAddress(opener)) else { continue }
            result.append(contentsOf: mask.unicodeScalars)
            index += matched
        }
        return String(result)
    }

    /// `$` closes the tag of a dollar-quoted string.
    private static func opensValue(_ scalar: Unicode.Scalar) -> Bool { "'\"`$:=".unicodeScalars.contains(scalar) }

    private static func isInAddress(_ opener: Unicode.Scalar) -> Bool { opener == ":" || opener == "=" }

    /// Whether the server cut its excerpt in front of `rest`. MySQL cuts a
    /// connection string it quotes after 64 characters.
    private static func isCut(_ rest: ArraySlice<Unicode.Scalar>, isInAddress: Bool) -> Bool {
        rest.starts(with: "' at line ".unicodeScalars) || (isInAddress && rest.first == "'")
    }

    static func continuesWord(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }

    /// Drops what follows `near` in `message`. Used when the server may end
    /// a password elsewhere, so the excerpt can start anywhere inside it.
    private static func cuttingExcerpt(in message: String) -> String {
        guard let near = message.range(of: " near ", options: .caseInsensitive) else { return message }
        return message[..<near.upperBound] + "'\(mask)'"
    }
}

/// A value whose quotes are not doubled inside another text, or doubled where
/// nothing is around it. The text ends in front of the value there, so the value
/// stands among the words of the statement.
enum UndoubledQuotes {
    /// Whether a value can begin where the text `token` ends, as `x` in
    /// `'… PASSWORD 'x' LOGIN'`.
    static func isValue(behind token: SQLStatementClassifier.Token, in source: String) -> Bool {
        goesOn(at: token.range.upperBound, in: source, comparisons: true)
    }

    /// That value, which goes on to where the next text begins.
    static func value(behind token: SQLStatementClassifier.Token, in source: String) -> Range<String.Index> {
        let start = token.range.upperBound, rest = source.utf8[start...]
        // What a mask took the place of ends with it.
        if rest.starts(with: SQLSecretRedactor.mask.utf8) {
            let behind = rest.dropFirst(SQLSecretRedactor.mask.utf8.count)
            if behind.first.map({ $0 <= 0x20 || "'\",;)|".utf8.contains($0) || SecretWords.isWordByte($0) }) ?? true { return start..<behind.startIndex }
        }
        let next: String.Index? = if case .dollarBody(let tag) = token.kind {
            // A text can have a new tag at each step, and then none is found.
            place(of: Array("$\(tag)$".utf8), in: rest.prefix(longestValue))
        } else {
            source.utf8[token.range].last.flatMap { rest.firstIndex(of: $0) }
        }
        return start..<(next ?? rest.firstIndex { $0 <= 0x20 || $0 == UInt8(ascii: ";") } ?? rest.endIndex)
    }

    /// Between dollar tags. More than a private key has.
    private static let longestValue = 16_384

    /// Where the value ends that starts in the literal `token`, as in
    /// `'it's'` with one more quote. Nil when it ends with the literal.
    static func end(of token: SQLStatementClassifier.Token, in source: String) -> String.Index? {
        guard token.kind == .string || token.kind == .quotedIdentifier, let quote = source.utf8[token.range].last else { return nil }
        var behind = token.range.upperBound, end: String.Index?
        // Each piece is read again by the statement it belongs to.
        for _ in 0..<SecretWords.mostParentheses {
            guard goesOn(at: behind, in: source, comparisons: false) else { break }
            let rest = source.utf8[behind...]
            guard let open = rest.firstIndex(of: quote) else {
                return rest.firstIndex { $0 <= 0x20 || ",;)".utf8.contains($0) } ?? rest.endIndex
            }
            guard let close = rest[open...].dropFirst().firstIndex(of: quote) else { return source.endIndex }
            end = close
            behind = source.utf8.index(after: close)
        }
        return end
    }

    /// Whether a value goes on at `index`, where a text ends, and no sign or
    /// comment of the statement stands there.
    /// - Parameter comparisons: Whether `=`, `<` and `>` are a part of it too.
    private static func goesOn(at index: String.Index, in source: String, comparisons: Bool) -> Bool {
        let rest = source.utf8[index...]
        guard let first = rest.first, first > 0x20, !",);|:]+}'\"".utf8.contains(first) else { return false }
        if !comparisons, "=<>".utf8.contains(first) || rest.starts(with: "!=".utf8) || rest.starts(with: SQLSecretRedactor.mask.utf8) {
            return false
        }
        return !rest.starts(with: "--".utf8) && !rest.starts(with: "/*".utf8)
    }

    private static func place(of tag: [UInt8], in text: Substring.UTF8View) -> String.Index? {
        text.indices.first { text[$0] == tag[0] && text[$0...].starts(with: tag) }
    }
}

/// The words that introduce a password, read one at a time.
struct SecretWords {
    enum Expected {
        case nothing
        /// The next token is the password when it is a literal.
        case literal
        /// The same, after one `=` or `(` when there is one.
        case literalOrOperator
        /// The arguments of OPENROWSET follow.
        case rowsetArguments
        /// The same, but only behind a sign that gives a value.
        case namedValue
        /// Two literals with a comma between them follow.
        case oldAndNew
    }

    /// https://mariadb.com/kb/en/spider-table-parameters/
    static let tableOption = "REMOTE_PASSWORD"
    /// What stands behind each literal before the password of OPENROWSET.
    static let rowsetSeparators = [UInt8(ascii: ","), UInt8(ascii: ";"), UInt8(ascii: ";")]

    /// Set once the statement creates or alters an account, where a password
    /// in double quotes is a password and not a column name.
    private(set) var changesAccount = false
    /// Set once the statement runs SQL held in a string, as `EXEC('…')`,
    /// `EXEC sp_executesql N'…'` and `PREPARE name FROM '…'` do.
    private(set) var runsText = false
    /// Set once the statement creates or alters a credential of SQL Server.
    private var changesCredential = false
    /// Whether a value without quotes at the place that was read last is a
    /// password as well: in a statement about an account a column or a variable
    /// cannot stand there.
    private(set) var takesBareWord = false
    /// Whether it is one behind a sign that gives the value.
    private(set) var takesBareWordBehindSign = false
    /// Whether the arguments of EXEC follow. A word in them without quotes is a
    /// text, and one with `@` a variable
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/execute-transact-sql).
    private(set) var isCall = false
    /// Whether the word that was read last is the key of an encrypted SQLite
    /// file.
    private(set) var isFileKey = false
    /// Whether TO gives a value, as in `SET app.password TO 'x'`.
    private(set) var setsValue = false
    /// Whether SET gives settings their values, and no columns.
    private(set) var isSetting = false
    /// In a routine `SET a = b` can set a variable, and `RoutineSecrets` reads
    /// what gets a value.
    private let isRoutine: Bool
    private var isWrite = false
    /// Behind CREATE or ALTER.
    private var isDefinition = false
    private var attachesFile = false
    /// Behind BACKUP or RESTORE at the start.
    private var isBackup = false
    private var isGrant = false
    /// Unlike `changesAccount` this ends with the statement.
    private var isOfAccount = false
    private var changesLogin = false
    private var identified = false
    private var awaitsEquals = false
    private var previous = ""
    private var beforePrevious = ""

    init(isRoutine: Bool) { self.isRoutine = isRoutine }

    mutating func read(_ word: String) -> Expected {
        defer {
            beforePrevious = previous
            previous = word
        }
        takesBareWord = false
        takesBareWordBehindSign = false
        isFileKey = false
        switch word {
        case "PASSWORD":
            if previous == "SET" {
                changesAccount = true
                // `UPDATE t SET password = other` names a column.
                if !isWrite { isOfAccount = true }
            }
            // `BY RANDOM PASSWORD` and `RETAIN CURRENT PASSWORD` have none
            // (https://dev.mysql.com/doc/refman/8.4/en/alter-user.html).
            takesBareWord = isOfAccount && !["CURRENT", "OLD", "RANDOM"].contains(previous)
            // `ENCRYPTION BY PASSWORD = 'x'` of a key or a certificate
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-certificate-transact-sql).
            takesBareWordBehindSign = isSetting || isBackup || (previous == "BY" && ["ENCRYPTION", "DECRYPTION"].contains(beforePrevious))
            return .literalOrOperator
        // https://learn.microsoft.com/en-us/sql/t-sql/statements/backup-transact-sql
        case "BACKUP", "RESTORE":
            isBackup = isBackup || previous.isEmpty
            return .nothing
        case "MEDIAPASSWORD":
            takesBareWordBehindSign = isBackup
            return .literalOrOperator
        // SQL Server's ALTER LOGIN, and the replication statements of MySQL
        // and MariaDB
        // (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-login-transact-sql,
        // https://dev.mysql.com/doc/refman/8.4/en/change-replication-source-to.html).
        case "OLD_PASSWORD", "SOURCE_PASSWORD", "MASTER_PASSWORD", Self.tableOption:
            takesBareWord = isOfAccount
            takesBareWordBehindSign = isDefinition && word == Self.tableOption
            return .literalOrOperator
        case "MASTER", "REPLICATION":
            if previous == "CHANGE" { isOfAccount = true }
            return .nothing
        // The phrase that a symmetric key is made from
        // (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-symmetric-key-transact-sql).
        case "KEY_SOURCE":
            takesBareWordBehindSign = isDefinition
            return .literalOrOperator
        // `PRAGMA key = 'x'`, `PRAGMA main.rekey = 'x'` and
        // `ATTACH DATABASE 'a.db' AS a KEY 'x'`
        // (https://www.zetetic.net/sqlcipher/sqlcipher-api/,
        // https://www.sqlite.org/see/doc/release/www/readme.wiki).
        case "KEY", "REKEY", "HEXKEY", "HEXREKEY", "TEXTKEY", "TEXTREKEY":
            guard previous == "PRAGMA" || beforePrevious == "PRAGMA" || (attachesFile && word == "KEY") else { return .nothing }
            isFileKey = true
            takesBareWord = true
            return .literalOrOperator
        // `sp_password 'old', 'new'`, also `@old = 'x', @new = 'y'`
        // (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-password-transact-sql).
        case "SP_PASSWORD":
            changesLogin = true
            // The first statement of a batch needs no EXEC.
            takesBareWord = isCall || previous.isEmpty
            return .oldAndNew
        // An option of a user mapping
        // (https://www.postgresql.org/docs/current/postgres-fdw.html).
        case "SSLPASSWORD":
            takesBareWordBehindSign = isSetting
            return .literalOrOperator
        case "OPENROWSET":
            return .rowsetArguments
        // https://learn.microsoft.com/en-us/sql/t-sql/statements/create-credential-transact-sql
        case "CREDENTIAL":
            if ["CREATE", "ALTER", "SCOPED"].contains(previous) { changesCredential = true }
            return .nothing
        case "SECRET":
            takesBareWordBehindSign = changesCredential
            return changesCredential ? .literalOrOperator : .nothing
        case "IDENTIFIED":
            return .literal
        case "BY", "WITH", "VIA":
            if previous == "IDENTIFIED" {
                identified = true
                changesAccount = true
                if isGrant { isOfAccount = true }
            }
            guard identified, word == "BY" else { return .nothing }
            takesBareWord = isOfAccount
            return .literal
        case "SET":
            setsValue = true
            isSetting = !isWrite && !isRoutine
            return .nothing
        // Without a `;` in front, another statement of SQL Server.
        case "SELECT", "INSERT", "UPDATE", "DELETE":
            // One in parentheses is a part of the statement around it.
            let isPrivilege = isGrant, isPart = isWrite && word == "SELECT"
            endStatement()
            isGrant = isPrivilege
            isWrite = isPart || word == "INSERT" || word == "UPDATE"
            return .nothing
        case "CREATE", "ALTER":
            isDefinition = true
            return .nothing
        // `GRANT SELECT ON a TO b IDENTIFIED BY 'x'` makes an account too
        // (https://mariadb.com/kb/en/grant/).
        case "GRANT":
            isGrant = true
            return .nothing
        case "ATTACH":
            attachesFile = true
            return .nothing
        // `LOAD DATA … SET a = @b` gives columns their values, and
        // `ALTER TABLE t ALTER a SET DEFAULT 1, …` changes them.
        case "LOAD", "TABLE":
            if word == "LOAD" || previous == "ALTER" { isWrite = true }
            return .nothing
        case "AS", "USING":
            takesBareWord = identified && isOfAccount
            return identified ? .literal : .nothing
        case "REPLACE":
            // `REPLACE 'current'` names the password being replaced
            // (https://dev.mysql.com/doc/refman/8.4/en/alter-user.html).
            takesBareWord = isOfAccount || isSetting
            // `REPLACE INTO t SET a = 'x'`.
            if !changesAccount, previous != "OR" { isWrite = true }
            return changesAccount ? .literal : .nothing
        case "FOR":
            // `SET PASSWORD FOR user = 'new'`
            // (https://dev.mysql.com/doc/refman/8.4/en/set-password.html).
            if previous == "PASSWORD", beforePrevious == "SET" { awaitsEquals = true }
            return .nothing
        case "EXEC", "EXECUTE", "PREPARE":
            runsText = true
            isCall = word != "PREPARE"
            return .nothing
        case "USER", "ROLE", "LOGIN", "GROUP":
            if ["CREATE", "ALTER", "REPLACE", "APPLICATION"].contains(previous) {
                changesAccount = true
                isOfAccount = true
            }
            return .nothing
        default:
            // A parameter of a procedure or a function, or a setting.
            guard Self.namesPassword(word) || (changesLogin && (word == "@OLD" || word == "@NEW")) else { return .nothing }
            guard word.hasPrefix("@") else {
                takesBareWordBehindSign = isSetting
                return isRoutine ? .nothing : .namedValue
            }
            takesBareWordBehindSign = isCall
            return .literalOrOperator
        }
    }

    /// For a text that is read across its statements.
    mutating func endStatement() {
        isOfAccount = false
        setsValue = false
        isSetting = false
        isWrite = false
        isDefinition = false
        isCall = false
        attachesFile = false
        isBackup = false
        isGrant = false
        takesBareWord = false
        takesBareWordBehindSign = false
        previous = ""
        beforePrevious = ""
    }

    /// Whether the value can stand in the quotes of a name.
    var takesQuotedName: Bool { changesAccount || isFileKey || (isSetting && takesBareWordBehindSign) }
    /// Whether `@` in front of a word makes it a variable, and no value.
    var takesVariables: Bool { (isCall || isSetting || isBackup) && !isOfAccount }

    /// The value without quotes that `text` starts with. It goes on to the next
    /// blank, quote or `;`, without the signs that close a list. Nil for a call,
    /// a parameter, and a word that says something else about the password.
    /// - Parameter endsAtVariable: Whether `,@` begins the next argument, as in
    ///   `EXEC p @a=x,@b=y`.
    static func bareValue<Text: BidirectionalCollection<UInt8>>(in text: Text, endsAtVariable: Bool = false) -> Range<Text.Index>? {
        guard let first = text.first, !"(),;'\"".utf8.contains(first) else { return nil }
        if first == UInt8(ascii: "`") {
            let name = text.dropFirst().prefix { $0 != first }
            return name.isEmpty ? nil : name.startIndex..<name.endIndex
        }
        let word = text.prefix(while: isWordByte)
        if !word.isEmpty, isCall(word, before: text[word.endIndex...]) { return nil }
        // `$1`, and below `%L` and `%1$s`, stand for a value.
        if first == UInt8(ascii: "$"), word.dropFirst().allSatisfy({ (0x30...0x39).contains($0) }) { return nil }
        var value = text.prefix { $0 > 0x20 && !"'\"`;".utf8.contains($0) }
        if endsAtVariable, let next = zip(value.indices, value.dropFirst()).first(where: { value[$0] == UInt8(ascii: ",") && $1 == UInt8(ascii: "@") }) {
            value = value[..<next.0]
        }
        // More are closed than the value opens.
        var closing = 0
        for byte in value {
            if byte == UInt8(ascii: ")") { closing += 1 }
            if byte == UInt8(ascii: "(") { closing -= 1 }
        }
        while let last = value.last {
            if last == UInt8(ascii: ")"), closing > 0 {
                closing -= 1
            } else if last != UInt8(ascii: ","), last != UInt8(ascii: "\\") {
                // A backslash can belong to the quote behind it.
                break
            }
            value.removeLast()
        }
        guard value.count > longestSign || value.contains(where: isWordByte), first != UInt8(ascii: "%") || value.count > 5 else { return nil }
        if value.endIndex <= word.endIndex, wordsBehindPassword.contains(String(decoding: value, as: UTF8.self).uppercased()) { return nil }
        return value.startIndex..<value.endIndex
    }

    /// Whether `word` calls a function: one of `functions`, or any with a text or
    /// nothing in its parentheses, as `now()`. A password can have a parenthesis
    /// in it as well.
    private static func isCall<Part: BidirectionalCollection<UInt8>>(_ word: Part, before rest: Part) -> Bool {
        let open = rest.drop { $0 <= 0x20 }
        guard open.first == UInt8(ascii: "(") else { return false }
        if functions.contains(String(decoding: word, as: UTF8.self).uppercased()) { return true }
        let inside = open.dropFirst()
        guard open.startIndex == rest.startIndex, let next = inside.first else { return false }
        guard next == UInt8(ascii: ")") else { return next == UInt8(ascii: "'") || next == UInt8(ascii: "\"") }
        return inside.dropFirst().first.map { $0 <= 0x20 || ",;)'\"".utf8.contains($0) } ?? true
    }

    /// Of an operator, as `<=>`. More signs are a value.
    private static let longestSign = 3
    /// Functions that a password is handed to.
    private static let functions: Set<String> = [
        "AES_ENCRYPT", "CAST", "COALESCE", "CONCAT", "CONCAT_WS", "CONVERT", "CRYPT", "CURRENT_SETTING", "DECODE", "DIGEST", "ENCODE", "ENCRYPT",
        "FORMAT", "HASHBYTES", "HEX", "IFNULL", "ISNULL", "LOWER", "MD5", "NULLIF", "OLD_PASSWORD", "PASSWORD", "QUOTENAME", "QUOTE_LITERAL",
        "QUOTE_NULLABLE", "REPLACE", "SHA", "SHA1", "SHA2", "SUBSTR", "SUBSTRING", "TO_BASE64", "TRIM", "UNHEX", "UPPER",
    ]

    /// No value of a setting or a password.
    static let noValues: Set<String> = ["DEFAULT", "FALSE", "NULL", "OFF", "ON", "TRUE"]
    /// What can follow PASSWORD or IDENTIFIED BY in place of a value
    /// (https://dev.mysql.com/doc/refman/8.4/en/alter-user.html).
    private static let wordsBehindPassword = noValues.union([
        "AND", "AS", "BY", "EXPIRE", "FOR", "FROM", "HISTORY", "IN", "INTO", "IS", "LIKE", "NOT", "OR", "PASSWORD", "RANDOM", "REQUIRE", "REUSE",
        "THEN", "TO", "USING", "WHERE", "WITH",
    ])

    static func isWordByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F, 0x24, 0x80...0xFF: true
        default: false
        }
    }

    /// `rmtpassword`, `sslpassword`, `passwd` or `Pwd`.
    static func namesPassword(_ word: String) -> Bool {
        word.hasSuffix("PASSWORD") || word.hasSuffix("PASSWD") || word.hasSuffix("PWD")
    }

    mutating func readEquals() -> Expected {
        guard awaitsEquals else { return .nothing }
        awaitsEquals = false
        takesBareWord = isOfAccount || isSetting
        return .literal
    }

    /// The most words in the name of a type for text, `character varying`.
    static let wordsOfAType = 2
    /// How many parentheses and casts are passed on the way from one literal
    /// to the next, so that a text full of them is not read over and over.
    static let mostParentheses = 16

    /// Whether `word` is a function that joins its arguments into one text.
    static func concatenates(_ word: String) -> Bool { word == "CONCAT" || word == "CONCAT_WS" }

    /// National, escape, Unicode, hexadecimal and bit prefixes, and MySQL's
    /// character set introducers.
    static func isLiteralPrefix(_ word: String) -> Bool {
        ["N", "E", "U", "X", "B"].contains(word) || word.hasPrefix("_")
    }
}

/// Finds passwords in text the lexer cannot read one way: a backslash before
/// a quote, which ends the literal or not by a server setting, a quote that
/// never closes, or a MySQL comment that a server may end elsewhere. It
/// looks for the words that introduce a password everywhere, inside quotes
/// and comments too, since what looks quoted may not be.
private struct UnlexedSecretScanner {
    /// What a text is, which says what in it can be a password.
    enum Kind {
        /// SQL that is run. A password in a statement about an account can lack
        /// its quotes.
        case statement
        /// The body of a routine, the same. `RoutineSecrets` reads it as well.
        case body
        /// SQL that is not run as it stands. There a sentence can go on where a
        /// password would lack its quotes.
        case comment
        /// Plain words, or a text in a routine.
        case prose
        /// In a value only a connection string is looked for.
        case value
        /// The same, where the value begins as a statement. A password in the
        /// options of a server ends with its literal there.
        case valueWithStatement
    }

    private let text: [UInt8]
    /// Whether a backslash escapes the character after it.
    private let backslashEscapes: Bool
    private let kind: Kind
    private var isSQL: Bool { kind != .value && kind != .valueWithStatement }
    private var takesBareWords: Bool { kind == .statement || kind == .body }
    private var bare: [Range<Int>] = []
    private var position = 0
    private let passed = Passed()
    /// Whether the string behind a quote starts with a name and `=`, kept
    /// since every word of the string can ask.
    private var pair: (quote: Int?, first: Int, isPair: Bool)?

    /// UTF-8 offsets between the quotes of each password, and in `bare` those
    /// that have none.
    struct Found {
        var ranges: [Range<Int>] = []
        var endIsUncertain = false
        var bare: [Range<Int>] = []
    }

    static func secrets(in text: [UInt8], as kind: Kind) -> Found {
        let escaped = UnlexedSecretScanner(text: text, backslashEscapes: true, kind: kind)
        let plain = UnlexedSecretScanner(text: text, backslashEscapes: false, kind: kind)
        switch (escaped.closesEveryQuote(), plain.closesEveryQuote()) {
        // One reading closes every quote, but a server that reads the other
        // way refuses the text at a point inside the password.
        case (true, false), (false, true):
            var found = (escaped.closesEveryQuote() ? escaped : plain).scan()
            found.endIsUncertain = !found.ranges.isEmpty
            return found
        // Both readings are possible, so what either calls a password is one.
        case (true, true):
            let (first, second) = (escaped.scan(), plain.scan())
            return Found(
                ranges: union(first.ranges, second.ranges), endIsUncertain: first.ranges != second.ranges, bare: first.bare + second.bare
            )
        case (false, false):
            // No reading says where a password ends.
            let starts = (escaped.scan().ranges + plain.scan().ranges).map(\.lowerBound)
            guard let first = starts.min(), first < text.count else { return Found() }
            return Found(ranges: [first..<text.count], endIsUncertain: true)
        }
    }

    /// Whether the value `text` ends inside the password of a connection
    /// string, or right before it, as `host=db password=` does.
    static func endsInPassword(_ text: [UInt8]) -> Bool {
        var scanner = UnlexedSecretScanner(text: text, backslashEscapes: false, kind: .value)
        while scanner.position < text.count {
            guard isWordByte(text[scanner.position]) else {
                scanner.position += 1
                continue
            }
            let start = scanner.position
            let word = scanner.readWord()
            if scanner.connectionPassword(word, at: start, after: nil) != nil { return true }
        }
        return false
    }

    private init(text: [UInt8], backslashEscapes: Bool, kind: Kind) {
        self.text = text
        self.backslashEscapes = backslashEscapes
        self.kind = kind
    }

    static func union<Bound>(_ first: [Range<Bound>], _ second: [Range<Bound>]) -> [Range<Bound>] {
        var merged: [Range<Bound>] = []
        for range in (first + second).sorted(by: { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }) {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    private func closesEveryQuote() -> Bool {
        var index = 0
        while index < text.count {
            guard Self.isQuote(text[index]) || text[index] == UInt8(ascii: "`") else {
                index += 1
                continue
            }
            guard let close = closingQuote(from: index) else { return false }
            index = close + 1
        }
        return true
    }

    /// The offset of the quote that closes the one at `open`.
    private func closingQuote(from open: Int) -> Int? {
        let quote = text[open]
        let escapes = backslashEscapes && quote != UInt8(ascii: "`")
        var index = open + 1
        while index < text.count {
            if escapes, text[index] == UInt8(ascii: "\\") {
                index += 2
            } else if text[index] != quote {
                index += 1
            } else if index + 1 < text.count, text[index + 1] == quote {
                index += 2
            } else {
                return index
            }
        }
        return nil
    }

    private func scan() -> Found {
        var scanner = self
        let ranges = scanner.collect()
        return Found(ranges: ranges, bare: scanner.bare)
    }

    private mutating func collect() -> [Range<Int>] {
        var found: [Range<Int>] = []
        var words = SecretWords(isRoutine: kind == .body || kind == .prose)
        // Where the latest quote stands, which opens a string or closes one,
        // or the end of the latest dollar tag.
        var quote: Int?
        // As in the reading of tokens.
        var endOfBare = 0
        while position < text.count {
            let expected: SecretWords.Expected
            if text[position] == UInt8(ascii: "=") {
                position += 1
                expected = words.readEquals()
            } else if Self.isWordByte(text[position]) || text[position] == UInt8(ascii: "@") {
                var start = position
                let word = readWord()
                if isSQL, word.hasPrefix("$"), let tag = text[start + 1..<position].lastIndex(of: UInt8(ascii: "$")) {
                    quote = tag
                    start = tag + 1
                }
                if let secret = connectionPassword(word, at: start, after: quote) {
                    if !secret.isEmpty { found.append(secret) }
                    let end = secret.upperBound
                    if end >= position, end < text.count, appendJoined(after: end + 1, to: &found, quote: &quote) { continue }
                    if !secret.isEmpty {
                        position = end
                        continue
                    }
                }
                if let secret = addressPassword(word, after: quote) ?? parameterPassword(word, at: start) {
                    found.append(secret)
                    position = secret.upperBound
                    continue
                }
                expected = isSQL ? words.read(word) : .nothing
            } else {
                if isSQL, Self.isQuote(text[position]) { quote = position }
                if text[position] == UInt8(ascii: ";") { words.endStatement() }
                position += 1
                continue
            }
            guard expected != .nothing else { continue }
            if expected == .rowsetArguments {
                if let password = rowsetPassword(at: position), !password.isEmpty { found.append(password) }
                continue
            }
            if expected == .oldAndNew {
                readOldAndNew(at: position, takesBareWords: takesBareWords && words.takesBareWord, to: &found)
                continue
            }
            var next = afterBlanks(position), takesBareWord = takesBareWords && words.takesBareWord
            var takesVariables = words.takesVariables
            // The name of a table option or a setting stands in quotes.
            if expected != .literal, next < text.count,
               text[next] == UInt8(ascii: "`") || (words.isSetting && text[next] == UInt8(ascii: "\"")) {
                let sign = afterBlanks(next + 1)
                if behindSign(at: sign, takesTo: words.setsValue) != nil { next = sign }
            }
            if expected == .literalOrOperator || expected == .namedValue, next < text.count {
                if let sign = behindSign(at: next, takesTo: words.setsValue),
                   expected != .namedValue || words.isSetting || text[sign - 1] == UInt8(ascii: ">") || text[next] == UInt8(ascii: ":") {
                    if Self.isWordByte(text[next]) || words.takesBareWordBehindSign { takesBareWord = takesBareWords }
                    if Self.isWordByte(text[next]) { takesVariables = false }
                    next = afterBlanks(sign)
                    while expected == .literalOrOperator || !words.isSetting, let argument = firstArgument(at: next) { next = argument }
                } else if expected == .namedValue {
                    continue
                } else if text[next] == UInt8(ascii: "(") {
                    next = afterBlanks(next + 1)
                }
            }
            if takesVariables, next < text.count, text[next] == UInt8(ascii: "@") { takesBareWord = false }
            var end: Int?
            while let (range, after) = literal(at: next) {
                if !range.isEmpty { found.append(range) }
                position = after
                end = after
                if Self.isQuote(text[after - 1]) { quote = after - 1 }
                next = afterBlanks(after)
                // The end of the executable comment that held the literal.
                // A server that skips the comment reads the one behind it.
                if text[next...].starts(with: Self.commentEnd) { next = afterBlanks(next + Self.commentEnd.count) }
                // A quote that touches the literal is not another literal:
                // it ends the string that holds this one.
                guard next > after else { break }
            }
            if let end {
                _ = appendJoined(after: end, to: &found, quote: &quote)
            } else if takesBareWord, next < text.count, next >= endOfBare,
                      let value = SecretWords.bareValue(in: text[next...], endsAtVariable: takesVariables) {
                found.append(value)
                bare.append(value)
                endOfBare = value.upperBound
            }
        }
        // The password of OPENROWSET is found before what stands in front of it.
        return Self.union(found, [])
    }

    /// Adds the literals joined to the one that ends at `end` and moves behind
    /// them. False when there is none.
    private mutating func appendJoined(after end: Int, to found: inout [Range<Int>], quote: inout Int?) -> Bool {
        var end = end
        var isJoined = false
        while let start = joined(after: end), let (range, after) = literal(at: start) {
            if !range.isEmpty { found.append(range) }
            if Self.isQuote(text[after - 1]) { quote = after - 1 }
            position = after
            end = after
            isJoined = true
        }
        return isJoined
    }

    /// Where the value goes on that is joined to the literal that ends at
    /// `end`: behind an operator, a comma of CONCAT, or after blanks.
    private func joined(after end: Int) -> Int? {
        var next = afterBlanks(end)
        var hasPassed = false
        for _ in 0..<SecretWords.mostParentheses where next < text.count {
            if text[next] == UInt8(ascii: ")") {
                next = afterBlanks(next + 1)
            } else if text[next...].starts(with: "::".utf8) {
                next = afterBlanks(next + 2)
                for _ in 0..<SecretWords.wordsOfAType where next < text.count && Self.isWordByte(text[next]) {
                    next = afterBlanks(text[next...].firstIndex { !Self.isWordByte($0) } ?? text.count)
                }
            } else {
                break
            }
            hasPassed = true
        }
        guard next < text.count else { return nil }
        var start: Int
        switch text[next] {
        case UInt8(ascii: "+"): start = afterBlanks(next + 1)
        case UInt8(ascii: "|") where text[next...].starts(with: "||".utf8): start = afterBlanks(next + 2)
        case UInt8(ascii: ",") where concatenatingCommas().contains(next): start = afterBlanks(next + 1)
        // A quote that touches the literal belongs to the string around it.
        default: return next > end && !hasPassed ? next : nil
        }
        for _ in 0..<SecretWords.mostParentheses where start < text.count && text[start] == UInt8(ascii: "(") {
            start = afterBlanks(start + 1)
        }
        return start
    }

    /// The commas between the arguments of CONCAT and CONCAT_WS. Behind a quote
    /// that never closes nothing tells which commas these are, and none is
    /// taken for one: a person who approves the statement has to see the
    /// values in it that are no password.
    private func concatenatingCommas() -> Set<Int> {
        if let known = passed.commas { return known }
        var commas: Set<Int> = []
        addCommas(in: 0..<text.count, isComment: false, to: &commas)
        passed.commas = commas
        return commas
    }

    /// A comment is read like SQL, with parentheses of its own.
    private func addCommas(in range: Range<Int>, isComment: Bool, to commas: inout Set<Int>) {
        var concatenates: [Bool] = []
        var isBehindName = false
        var index = range.lowerBound
        while index < range.upperBound {
            let byte = text[index]
            let following = index + 1 < range.upperBound ? text[index + 1] : 0
            if Self.blanks.contains(byte) {
                index += 1
                continue
            }
            if Self.isWordByte(byte) {
                let end = text[index..<range.upperBound].firstIndex { !Self.isWordByte($0) } ?? range.upperBound
                isBehindName = SecretWords.concatenates(String(decoding: text[index..<end], as: UTF8.self).uppercased())
                index = end
                continue
            }
            if !isComment, byte == UInt8(ascii: "#") || (byte == UInt8(ascii: "-") && following == byte) {
                let end = lineEnd(from: index)
                addCommas(in: index + 1..<end, isComment: true, to: &commas)
                index = end
                continue
            }
            if !isComment, byte == UInt8(ascii: "/"), following == UInt8(ascii: "*") {
                let end = commentClose(from: index + 2)
                addCommas(in: index + 2..<end, isComment: true, to: &commas)
                index = min(end + Self.commentEnd.count, text.count)
                continue
            }
            if Self.isQuote(byte) || byte == UInt8(ascii: "`") {
                let close = stringEnd(from: index)
                guard close < range.upperBound else { return }
                index = close
            } else if byte == UInt8(ascii: "(") {
                concatenates.append(isBehindName)
            } else if byte == UInt8(ascii: ")") {
                _ = concatenates.popLast()
            } else if byte == UInt8(ascii: ","), concatenates.last == true {
                commas.insert(index)
            }
            isBehindName = false
            index += 1
        }
    }

    /// The password among the arguments of OPENROWSET that open at `start`.
    private func rowsetPassword(at start: Int) -> Range<Int>? {
        let open = afterBlanks(start)
        guard open < text.count, text[open] == UInt8(ascii: "(") else { return nil }
        var index = afterBlanks(open + 1)
        for separator in SecretWords.rowsetSeparators {
            guard let (_, after) = literal(at: index) else { return nil }
            let end = afterBlanks(after)
            guard end < text.count, text[end] == separator else { return nil }
            index = afterBlanks(end + 1)
        }
        return literal(at: index)?.0
    }

    /// The values of `'old', 'new'` behind `start`, where the first can be NULL.
    private mutating func readOldAndNew(at start: Int, takesBareWords: Bool, to found: inout [Range<Int>]) {
        var index = afterBlanks(start)
        for _ in 0..<2 {
            if let (range, after) = literal(at: index) {
                if !range.isEmpty { found.append(range) }
                index = after
            } else if takesBareWords, index < text.count, text[index] != UInt8(ascii: "@"), let value = SecretWords.bareValue(in: text[index...]) {
                found.append(value)
                bare.append(value)
                index = value.upperBound
            } else {
                index = text[index...].firstIndex { !Self.isWordByte($0) } ?? text.count
            }
            index = afterBlanks(index)
            guard index < text.count, text[index] == UInt8(ascii: ",") else { break }
            index = afterBlanks(index + 1)
        }
    }

    /// Behind the sign at `index` that gives a value, `=`, `:=` or `=>`, and
    /// with `takesTo` behind the word TO.
    private func behindSign(at index: Int, takesTo: Bool) -> Int? {
        let rest = text[index...]
        if rest.starts(with: "=>".utf8) || rest.starts(with: ":=".utf8) { return index + 2 }
        if rest.first == UInt8(ascii: "=") { return index + 1 }
        guard takesTo, rest.prefix(2).elementsEqual("to".utf8, by: { $0 | 0x20 == $1 }), !(rest.dropFirst(2).first.map(Self.isWordByte) ?? false)
        else { return nil }
        return index + 2
    }

    /// The value of `word` in a connection string, as in `host=db password=…`,
    /// `Server=db;Pwd=…` or `jdbc:mysql://db/shop?user=ann&password=…`. It can hold blanks and separators, so it goes on
    /// to the end of the string, which begins behind `quote` or with the text.
    /// It is empty when the string ends behind the `=`.
    private mutating func connectionPassword(_ word: String, at start: Int, after quote: Int?) -> Range<Int>? {
        func afterEquals(_ index: Int) -> Int? {
            let index = skip(Self.blanks, from: index)
            return index < text.count && text[index] == UInt8(ascii: "=") ? skip(Self.blanks, from: index + 1) : nil
        }
        guard SecretWords.namesPassword(word), !word.hasPrefix("@"), let value = afterEquals(position) else { return nil }
        if pair == nil || pair?.quote != quote {
            let first = skip(Self.blanks, from: quote.map { $0 + 1 } ?? 0)
            let name = text[first...].firstIndex { !Self.isWordByte($0) } ?? text.count
            pair = (quote, first, name > first && afterEquals(name) != nil)
        }
        guard let (_, first, isPair) = pair else { return nil }
        let isParameter = (quote != nil || !isSQL) && start > first && "?&".utf8.contains(text[start - 1])
        let before = text[first..<start].last { !Self.blanks.contains($0) }
        guard isPair || isParameter || before == UInt8(ascii: ";") else { return nil }
        let close = end(after: quote)
        return min(value, close)..<close
    }

    /// The password of an address such as `postgresql://ann:…@db/shop`, whose
    /// first word has been read.
    ///
    /// MySQL's FEDERATED, MariaDB's CONNECT and libpq end the password at the
    /// first `@` and refuse only a `/` in it, so it can hold `?`, `#` and blanks
    /// (`parse_url` in `storage/federated/ha_federated.cc`).
    private func addressPassword(_ scheme: String, after quote: Int?) -> Range<Int>? {
        guard text[position...].starts(with: "://".utf8) else { return nil }
        let start = position + 3
        let rest = text[start..<max(start, end(after: quote))]
        let address = rest.prefix { !Self.blanks.contains($0) && !"/?#".utf8.contains($0) }
        let at = address.lastIndex(of: UInt8(ascii: "@"))
        if let password = Self.password(in: address, endingAt: at) { return password }
        // Without a password the account can be the token. In a statement the
        // address is more often one that a row keeps, with the name of a person
        // or a company in it.
        if scheme == "HTTPS" || scheme == "HTTP", let at {
            let account = address[..<at].prefix { $0 != UInt8(ascii: ":") }
            return account.isEmpty || (kind != .prose && !Self.isToken(account)) ? nil : account.startIndex..<account.endIndex
        }
        guard Self.databaseSchemes.contains(scheme) else { return nil }
        let account = rest.prefix { $0 != UInt8(ascii: "/") && $0 != 0x0A }
        return Self.password(in: account, endingAt: account.firstIndex(of: UInt8(ascii: "@")))
    }

    /// Whether `account` is long and mixes letters and digits, as no name does,
    /// or is the mask of one that did.
    private static func isToken(_ account: ArraySlice<UInt8>) -> Bool {
        if account.elementsEqual(SQLSecretRedactor.mask.utf8) { return true }
        let isLong = account.count >= 40 || (account.count >= 16 && !account.contains(UInt8(ascii: ".")))
        return isLong && account.contains { digits.contains($0) } && account.contains { (0x61...0x7A).contains($0 | 0x20) }
    }

    private static let databaseSchemes: Set<String> = ["MYSQL", "MARIADB", "POSTGRES", "POSTGRESQL"]

    private static func password(in address: ArraySlice<UInt8>, endingAt at: Int?) -> Range<Int>? {
        guard let at, let colon = address.firstIndex(of: UInt8(ascii: ":")), colon + 1 < at else { return nil }
        return colon + 1..<at
    }

    /// The value of `word` among the parameters of a SPIDER table, which stand
    /// in its comment or its connection string as `user "ann", password "…"`
    /// (https://mariadb.com/kb/en/spider-table-parameters/). It can hold escaped
    /// quotes, so it goes on to the end of the string.
    private func parameterPassword(_ word: String, at start: Int) -> Range<Int>? {
        guard !isSQL, SecretWords.namesPassword(word), !word.hasPrefix("@") else { return nil }
        let before = text[..<start].last { !Self.blanks.contains($0) }
        guard before == nil || before == UInt8(ascii: ",") else { return nil }
        var open = skip(Self.blanks, from: position)
        if open < text.count, text[open] == UInt8(ascii: "\\") { open += 1 }
        guard open < text.count, Self.isQuote(text[open]) else { return nil }
        var value = open + 1
        // In a literal of single quotes, two stand for one.
        if text[open] == UInt8(ascii: "'"), value < text.count, text[value] == text[open] { value += 1 }
        guard value < text.count, text[value] != text[open] else { return nil }
        if kind == .valueWithStatement, let (range, _) = literal(at: skip(Self.blanks, from: position)) { return range }
        return value..<text.count
    }

    /// Where the string behind `quote` ends, or the text.
    private func end(after quote: Int?) -> Int {
        guard let quote, Self.isQuote(text[quote]) else { return text.count }
        return stringEnd(from: quote)
    }

    /// Where the string that opens at `open` ends, or the text. A quote inside
    /// a string that was read, doubled or escaped, has the same end. Only the
    /// first of two has to be read from again.
    private func stringEnd(from open: Int) -> Int {
        let quote = text[open]
        if let known = passed.strings[quote], known.contains(open),
           open == known.lowerBound || open + 1 >= text.count || text[open + 1] != quote {
            return known.upperBound
        }
        let end = closingQuote(from: open) ?? text.count
        passed.strings[quote] = open..<end
        return end
    }

    private func skip(_ bytes: Set<UInt8>, from index: Int) -> Int { text[index...].firstIndex { !bytes.contains($0) } ?? text.count }

    /// The word at the position, with the `@` of a parameter.
    private mutating func readWord() -> String {
        let start = position
        if position < text.count, text[position] == UInt8(ascii: "@") { position += 1 }
        while position < text.count, Self.isWordByte(text[position]) { position += 1 }
        return String(decoding: text[start..<position], as: UTF8.self).uppercased()
    }

    /// Where the first argument of the function call at `start` begins, nil
    /// when there is no call there.
    private func firstArgument(at start: Int) -> Int? {
        guard start < text.count, Self.isWordByte(text[start]) else { return nil }
        let open = afterBlanks(text[start...].firstIndex { !Self.isWordByte($0) } ?? text.count)
        return open < text.count && text[open] == UInt8(ascii: "(") ? afterBlanks(open + 1) : nil
    }

    private static let commentEnd = Array("*/".utf8)

    /// The offset of the literal that the text of an executable comment of
    /// MySQL or MariaDB begins with, nil when the comment at `start` is not
    /// one or begins with anything else.
    private func literalOpening(commentAt start: Int) -> Int? {
        let bang = start + 2 < text.count && text[start + 2] == UInt8(ascii: "M") ? start + 3 : start + 2
        guard bang < text.count, text[bang] == UInt8(ascii: "!") else { return nil }
        let opening = skip(Self.blanks, from: skip(Self.digits, from: bang + 1))
        var scanner = self
        scanner.position = opening
        let word = scanner.readWord()
        if word.hasPrefix("0X") { return opening }
        guard word.isEmpty || SecretWords.isLiteralPrefix(word) else { return nil }
        let quote = skip(Self.blanks, from: scanner.position)
        guard quote < text.count, Self.isQuote(text[quote]) || text[quote] == UInt8(ascii: "\\") else { return nil }
        return opening
    }

    private static let digits = Set("0123456789".utf8)
    private static let blanks: Set<UInt8> = [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20]

    /// The first offset from `start` on that is neither a blank nor inside a
    /// comment, or where the literal starts that an executable comment
    /// begins with.
    private func afterBlanks(_ start: Int) -> Int {
        var index = start
        var opened: [Int] = []
        defer { for comment in opened { passed.following[comment] = index } }
        while index < text.count {
            let following = index + 1 < text.count ? text[index + 1] : 0
            switch text[index] {
            case 0x09...0x0D, 0x20:
                index += 1
            case UInt8(ascii: "-") where following == UInt8(ascii: "-"), UInt8(ascii: "#"):
                if let known = passed.following[index] {
                    index = known
                    return index
                }
                opened.append(index)
                index = lineEnd(from: index)
            case UInt8(ascii: "/") where following == UInt8(ascii: "*"):
                if let known = passed.following[index] {
                    index = known
                    return index
                }
                opened.append(index)
                if let literal = literalOpening(commentAt: index) {
                    index = literal
                    return index
                }
                index = min(commentClose(from: index + 2) + Self.commentEnd.count, text.count)
            default:
                return index
            }
        }
        return index
    }

    /// What was found in the text before. Many words, literals and comments of
    /// it ask for what follows them, and most get the same answer.
    private final class Passed {
        /// What follows the comment that starts at an offset.
        var following: [Int: Int] = [:]
        /// The latest stretches without a line end and without a `*/`.
        var line = 0..<0
        var block = 0..<0
        /// The latest string of each kind of quote.
        var strings: [UInt8: Range<Int>] = [:]
        var commas: Set<Int>?
        /// Where each dollar tag starts, in order.
        var tags: [ArraySlice<UInt8>: [Int]]?
    }

    private func lineEnd(from start: Int) -> Int {
        if !passed.line.contains(start) { passed.line = start..<(text[start...].firstIndex(of: 0x0A) ?? text.count) }
        return passed.line.upperBound
    }

    /// The offset of the next `*/`, or the end of the text.
    private func commentClose(from start: Int) -> Int {
        if !passed.block.contains(start) {
            var end = start
            while end < text.count, !text[end...].starts(with: Self.commentEnd) { end += 1 }
            passed.block = start..<end
        }
        return passed.block.upperBound
    }

    /// The literal at `start`: what stands between its quotes, and the
    /// offset after it. One that never closes runs to the end of the text.
    private func literal(at start: Int) -> (Range<Int>, Int)? {
        var index = start
        var scanner = self
        scanner.position = start
        if index < text.count, Self.isWordByte(text[index]) {
            let word = scanner.readWord()
            if word.hasPrefix("0X") { return (start..<scanner.position, scanner.position) }
            if word.hasPrefix("$") { return dollarLiteral(at: start) }
            guard SecretWords.isLiteralPrefix(word) else { return nil }
            index = scanner.position
            if word == "U", index < text.count, text[index] == UInt8(ascii: "&") { index += 1 }
            index = afterBlanks(index)
        }
        if let nested = nestedLiteral(at: index) { return nested }
        guard index < text.count, Self.isQuote(text[index]) else { return nil }
        guard let close = closingQuote(from: index) else { return (index + 1..<text.count, text.count) }
        return (index + 1..<close, close + 1)
    }

    /// A literal inside a string that holds SQL, as in `EXECUTE 'CREATE ROLE
    /// a PASSWORD ''…'''`: its quotes are doubled or escaped, and a quote in
    /// its value is doubled or escaped once more. An empty literal also opens
    /// with two quotes, but a blank, a separator or the end follows it.
    private func nestedLiteral(at start: Int) -> (Range<Int>, Int)? {
        guard start + 1 < text.count, Self.isQuote(text[start + 1]) else { return nil }
        let quote = text[start + 1]
        if text[start] == UInt8(ascii: "\\") {
            var index = start + 2
            while index + 1 < text.count {
                if text[index] != UInt8(ascii: "\\") {
                    index += 1
                } else if text[index + 1] == quote {
                    return (start + 2..<index, index + 2)
                } else {
                    // `\\\'` is an escaped quote of the value.
                    index += 2
                    if index + 1 < text.count, text[index] == UInt8(ascii: "\\"), text[index + 1] == quote { index += 2 }
                }
            }
            return (start + 2..<text.count, text.count)
        }
        guard text[start] == quote else { return nil }
        let opening = quotes(at: start)
        let following = start + opening < text.count ? text[start + opening] : UInt8(ascii: " ")
        guard opening % 4 == 2, following > 0x20, ![UInt8(ascii: ";"), UInt8(ascii: ","), UInt8(ascii: ")")].contains(following)
        else { return nil }
        var index = start + opening
        while index < text.count {
            let run = text[index] == quote ? quotes(at: index) : 0
            // Four stand for a quote of the value.
            let value = run / 4 * 4
            if run > value { return (start + 2..<index + value, index + value + min(run - value, 2)) }
            index += max(run, 1)
        }
        return (start + 2..<text.count, text.count)
    }

    /// How many times the quote at `start` stands there in a row.
    private func quotes(at start: Int) -> Int {
        text[start...].prefix { $0 == text[start] }.count
    }

    private func dollarLiteral(at start: Int) -> (Range<Int>, Int)? {
        guard let tagEnd = text[(start + 1)...].firstIndex(of: UInt8(ascii: "$")),
              text[(start + 1)..<tagEnd].allSatisfy(Self.isWordByte)
        else { return nil }
        guard let close = dollarTag(text[start...tagEnd], from: tagEnd + 1) else { return (tagEnd + 1..<text.count, text.count) }
        return (tagEnd + 1..<close, close + tagEnd + 1 - start)
    }

    /// Where `tag`, such as `$a$`, stands from `start` on.
    private func dollarTag(_ tag: ArraySlice<UInt8>, from start: Int) -> Int? {
        if passed.tags == nil {
            var tags: [ArraySlice<UInt8>: [Int]] = [:]
            var open: Int?
            for index in text.indices where text[index] == UInt8(ascii: "$") || !Self.isWordByte(text[index]) {
                let isDollar = text[index] == UInt8(ascii: "$")
                if isDollar, let open { tags[text[open...index], default: []].append(open) }
                open = isDollar ? index : nil
            }
            passed.tags = tags
        }
        guard let places = passed.tags?[tag] else { return nil }
        var range = places.startIndex..<places.endIndex
        while !range.isEmpty {
            let middle = range.lowerBound + range.count / 2
            range = places[middle] < start ? middle + 1..<range.upperBound : range.lowerBound..<middle
        }
        return range.lowerBound < places.endIndex ? places[range.lowerBound] : nil
    }

    private static func isQuote(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"")
    }

    private static func isWordByte(_ byte: UInt8) -> Bool { SecretWords.isWordByte(byte) }
}
