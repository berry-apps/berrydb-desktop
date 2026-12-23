import BerryDriverKit
import Foundation

/// Lays SQL out again: major clauses on their own lines, lists and
/// parenthesised groups indented, keywords in upper case.
///
/// A statement has to do the same after formatting as before, so the text is
/// never put together from tokens. `SQLLexer` reads it the way the connected
/// engine does, and only two things are edited in place: white space between
/// two tokens, and the letter case of a keyword. Strings, names, comments
/// and numbers are not touched. The result is then read again, and one whose
/// tokens or comments differ is thrown away.
public enum SQLFormatter {
    public enum Outcome: Equatable, Sendable {
        /// What to put in place of the text, or of the selected part of it.
        case formatted(String)
        case unchanged(Refusal)
    }

    /// Why a text is left as it was.
    public enum Refusal: Equatable, Sendable {
        /// A string, a quoted name or a comment has no end, so where the code
        /// stops is a guess.
        case unterminated
        /// A backslash stands outside a literal. It starts a psql command or
        /// ends the rows of a COPY, where line breaks and tabs matter.
        case backslash
        /// The layout would be read as something else by the server or, when
        /// no engine is known, by one of the engines.
        case meaningWouldChange
    }

    /// Formats `sql`, or the part of it in `selection`, for the engine of
    /// `driver`. The whole text is read either way: where a selection starts
    /// inside a string or a comment, the part alone reads as something else.
    public static func format(_ sql: String, driver: DriverID?, selection: NSRange? = nil) -> Outcome {
        var part = sql.startIndex..<sql.endIndex
        if let selection {
            guard let selected = Range(selection, in: sql) else { return .unchanged(.meaningWouldChange) }
            part = selected
        }
        let source = SQLFormatterText(sql, driver: driver)
        if let refusal = source.refusal {
            // What one engine takes for an open string, another may not.
            let isShared = engines(for: driver).allSatisfy { SQLFormatterText(sql, driver: $0).refusal == refusal }
            return .unchanged(isShared ? refusal : .meaningWouldChange)
        }

        let edits = SQLFormatterLayout(source, driver: driver).edits(within: part)
        let whole = apply(edits, to: sql, within: sql.startIndex..<sql.endIndex)
        guard readsTheSame(sql, whole, driver: driver) else { return .unchanged(.meaningWouldChange) }
        return .formatted(selection == nil ? whole : apply(edits, to: sql, within: part))
    }

    private static func apply(_ edits: [SQLFormatterEdit], to sql: String, within part: Range<String.Index>) -> String {
        var output = ""
        var position = part.lowerBound
        // Appended as substrings: `UnicodeScalarView.append(contentsOf:)`
        // copies the output each time, which took 6 s for 1 MB of SQL.
        for edit in edits {
            output += Substring(sql.unicodeScalars[position..<edit.range.lowerBound])
            output += edit.text
            position = edit.range.upperBound
        }
        output += Substring(sql.unicodeScalars[position..<part.upperBound])
        return output
    }

    /// The engines to read a text as. A disconnected editor can hold SQL for
    /// any of them.
    private static func engines(for driver: DriverID?) -> [DriverID?] {
        if let driver { return [driver] }
        return [nil, .postgres, .mysql, .sqlserver, .sqlite]
    }

    /// Whether every server `driver` may stand for reads `after` as it reads
    /// `before`.
    static func readsTheSame(_ before: String, _ after: String, driver: DriverID?) -> Bool {
        engines(for: driver).allSatisfy { engine in
            guard readsTheSame(before, after, engine: engine, noBackslashEscapes: false) else { return false }
            guard engine == .mysql, isWholeWithoutBackslashEscapes(before) else { return true }
            return readsTheSame(before, after, engine: engine, noBackslashEscapes: true)
        }
    }

    private static func readsTheSame(_ before: String, _ after: String, engine: DriverID?, noBackslashEscapes: Bool) -> Bool {
        let old = SQLFormatterText.readings(before, driver: engine, noBackslashEscapes: noBackslashEscapes)
        let new = SQLFormatterText.readings(after, driver: engine, noBackslashEscapes: noBackslashEscapes)
        guard let old, let new, old.count == new.count else { return false }
        // The first reading takes every executable comment as code, the
        // others are of servers that skip some, whatever these hold.
        return zip(old, new).allSatisfy { $0.readsTheSame(as: $1, driver: engine) }
            && zip(old[0].gaps, new[0].gaps).allSatisfy { $0.core.elementsEqual($1.core) }
    }

    /// Whether a MySQL session under `NO_BACKSLASH_ESCAPES`, where `'C:\'` is
    /// a whole string, may take `sql`
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_no_backslash_escapes).
    /// The mode of the session is not known here. A string left open or a
    /// backslash outside one says the text was not written for that mode:
    /// `'it\'s'` is not.
    private static func isWholeWithoutBackslashEscapes(_ sql: String) -> Bool {
        guard sql.utf8.contains(UInt8(ascii: "\\")) else { return false }
        return SQLFormatterText(SQLLexer.readings(sql, driver: .mysql, noBackslashEscapes: true).readings[0]).refusal == nil
    }
}

/// A piece of the text to replace.
struct SQLFormatterEdit {
    let range: Range<String.Index>
    let text: String
}

// MARK: - The text as one server reads it

/// The tokens of a text and the gaps between them. Between them they hold
/// every character, so an edit that names neither cannot happen.
struct SQLFormatterText {
    struct Piece {
        let kind: SQLToken.Kind
        let text: String
        /// A word with its ASCII letters in upper case, else nil.
        let word: String?
        let range: Range<String.Index>
        let depth: Int

        func isPunctuation(_ scalar: Unicode.Scalar) -> Bool { kind == .punctuation(scalar) }
    }

    /// What stands between two tokens. White space at both ends may change;
    /// `core`, from the first other character to the last, may not. It holds
    /// the comments, and the `*/` that ends an executable comment.
    struct Gap {
        let leading: Substring.UnicodeScalarView
        let core: Substring.UnicodeScalarView
        let trailing: Substring.UnicodeScalarView
        let range: Range<String.Index>

        init(_ text: Substring.UnicodeScalarView) {
            range = text.startIndex..<text.endIndex
            let start = text.firstIndex { !Self.isSpace($0) } ?? text.endIndex
            let end = text.lastIndex { !Self.isSpace($0) }.map(text.index(after:)) ?? text.endIndex
            leading = text[..<start]
            core = text[start..<end]
            trailing = text[end...]
        }

        var isEmpty: Bool { range.isEmpty }
        var startsLine: Bool { (core.isEmpty ? leading : trailing).contains(where: Self.isLineBreak) }
        var endsLine: Bool { leading.contains(where: Self.isLineBreak) || core.contains("\n") || startsLine }

        static func isLineBreak(_ scalar: Unicode.Scalar) -> Bool { scalar == "\n" || scalar == "\r" }

        /// The characters every engine skips and the lexer skips with them.
        /// Any other one that looks like a space stays where it is: SQLite
        /// reads a no-break space as part of a name.
        private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
            scalar == " " || scalar == "\t" || isLineBreak(scalar)
        }
    }

    let pieces: [Piece]
    /// `gaps[i]` stands before `pieces[i]`; the last one ends the text.
    let gaps: [Gap]
    /// What rules out any layout of the text.
    let refusal: SQLFormatter.Refusal?

    init(_ sql: String, driver: DriverID?) {
        self.init(SQLLexer.lex(sql, driver: driver))
    }

    /// `sql` as each kind of server of an engine reads it; nil when one of
    /// them may read it in a way that is not known.
    static func readings(_ sql: String, driver: DriverID?, noBackslashEscapes: Bool) -> [SQLFormatterText]? {
        let (readings, areProven) = SQLLexer.readings(sql, driver: driver, noBackslashEscapes: noBackslashEscapes)
        return areProven ? readings.map(SQLFormatterText.init) : nil
    }

    init(_ lexed: SQLLexResult) {
        let scalars = lexed.text.unicodeScalars
        var pieces: [Piece] = []
        var gaps: [Gap] = []
        var position = scalars.startIndex
        for token in lexed.statements.flatMap(\.tokens) {
            let text = token.text(in: lexed.text)
            gaps.append(Gap(scalars[position..<token.range.lowerBound]))
            pieces.append(Piece(
                kind: token.kind, text: text, word: token.kind == .word ? Self.word(text) : nil,
                range: token.range, depth: token.depth
            ))
            position = token.range.upperBound
        }
        gaps.append(Gap(scalars[position...]))
        self.pieces = pieces
        self.gaps = gaps
        if lexed.hazards.contains(.unterminated) {
            refusal = .unterminated
        } else if pieces.contains(where: { $0.kind == .punctuation("\\") }) {
            refusal = .backslash
        } else {
            refusal = nil
        }
    }

    /// Only ASCII letters are compared without case: `uppercased()` also makes
    /// `SET` of `\u{17F}et`, which every engine reads as a name.
    private static func word(_ text: String) -> String {
        text.utf8.allSatisfy { $0 < 0x80 } ? text.uppercased() : text
    }

    func piece(_ index: Int) -> Piece? { pieces.indices.contains(index) ? pieces[index] : nil }

    /// Compares the tokens. The lexer hands out operators one character at a
    /// time, so whether two tokens touch is compared too: `> =` is not `>=`,
    /// `N 'a'` is not `N'a'`, and on MySQL `count (` is not `count(`
    /// (https://dev.mysql.com/doc/refman/8.4/en/function-resolution.html).
    func readsTheSame(as other: SQLFormatterText, driver: DriverID?) -> Bool {
        guard pieces.count == other.pieces.count,
              clientCommands(for: driver) == other.clientCommands(for: driver) else { return false }
        for (index, (piece, twin)) in zip(pieces, other.pieces).enumerated() {
            guard piece.kind == twin.kind else { return false }
            if piece.text != twin.text {
                guard let word = piece.word, twin.text == word, SQLFormatterWords.keywords.contains(word) else { return false }
            }
            let gap = gaps[index], twinGap = other.gaps[index]
            guard gap.isEmpty == twinGap.isEmpty || mayTouchOrNot(before: index) else { return false }
            if joinsStrings(before: index) {
                guard gap.startsLine == twinGap.startsLine else { return false }
            }
        }
        return true
    }

    /// PostgreSQL joins two strings only over a line break
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-STRINGS),
    /// so the white space between them says what they are.
    func joinsStrings(before index: Int) -> Bool {
        guard let left = piece(index - 1), let right = piece(index) else { return false }
        return left.kind == .string && right.kind == .string
    }
}

// MARK: - Where white space is free

extension SQLFormatterText {
    /// Operators that mean the same with and without spaces around them.
    /// Every other one keeps what it has: PostgreSQL reads any run of these
    /// characters as one operator
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-OPERATORS),
    /// and a minus sign can belong to a number.
    private static let spacedOperators: Set<String> = ["=", "<", ">", "<=", ">=", "<>", "!=", "||"]
    private static let operatorCharacters = Set("+-*/<>=~!@#%^&|?:".unicodeScalars)

    private func isOperator(_ index: Int) -> Bool {
        guard case .punctuation(let scalar)? = piece(index)?.kind else { return false }
        return Self.operatorCharacters.contains(scalar)
    }

    /// Whether the touching operator characters around `index` spell one of
    /// `spacedOperators`. None is longer than two characters.
    func isSpacedOperator(at index: Int) -> Bool {
        guard isOperator(index) else { return false }
        func touches(_ left: Int) -> Bool { isOperator(left) && isOperator(left + 1) && gaps[left + 1].isEmpty }
        let first = touches(index - 1) ? index - 1 : index
        let last = touches(first) ? first + 1 : first
        guard index <= last, !touches(first - 1), !touches(last) else { return false }
        return Self.spacedOperators.contains((first...last).map { pieces[$0].text }.joined())
    }

    /// Whether tokens `index - 1` and `index` stay two tokens, with the same
    /// meaning, whether or not white space stands between them.
    func mayTouchOrNot(before index: Int) -> Bool {
        guard let left = piece(index - 1), let right = piece(index) else { return true }
        if left.isPunctuation("(") || left.isPunctuation(",") || left.isPunctuation(";") { return true }
        if right.isPunctuation(")") || right.isPunctuation(",") || right.isPunctuation(";") { return true }
        if left.isPunctuation(")"), right.word != nil { return true }
        if right.isPunctuation("(") {
            return left.word.map { SQLFormatterWords.keywords.contains($0) } ?? isSpacedOperator(at: index - 1)
        }
        if isOperator(index - 1), isOperator(index) { return false }
        return isSpacedOperator(at: index - 1) || isSpacedOperator(at: index)
    }
}

// MARK: - Client commands

extension SQLFormatterText {
    /// The tokens of lines a client reads instead of the server, as the range
    /// of each line. `GO` ends a batch only on a line of its own
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/sql-server-utilities-statements-go),
    /// and `DELIMITER` takes what follows it on its line
    /// (https://dev.mysql.com/doc/refman/8.4/en/mysql-commands.html).
    func clientCommands(for driver: DriverID?) -> [ClosedRange<Int>] {
        pieces.indices.compactMap { index in
            guard index == 0 || gaps[index].startsLine else { return nil }
            switch pieces[index].word {
            case "GO" where driver == nil || driver == .sqlserver:
                if endsLine(index) { return index...index }
                guard let count = piece(index + 1), count.kind == .number, endsLine(index + 1) else { return nil }
                return index...(index + 1)
            case "DELIMITER" where driver == nil || driver == .mysql:
                guard !isInsideList(index) else { return nil }
                return index...(pieces.indices[index...].first(where: endsLine) ?? index)
            default:
                return nil
            }
        }
    }

    private func endsLine(_ index: Int) -> Bool { index == pieces.count - 1 || gaps[index + 1].endsLine }

    /// A column can be named `delimiter` and stand on a line of its own.
    private func isInsideList(_ index: Int) -> Bool {
        guard let left = piece(index - 1) else { return false }
        return pieces[index].depth > 0 || left.isPunctuation(",")
    }
}

// MARK: - Layout

/// Chooses the white space for each gap and the case of each word.
private struct SQLFormatterLayout {
    private let source: SQLFormatterText
    private let words: SQLFormatterWords
    /// Gaps on either side of a client command, which has its line to itself.
    private var aroundCommands: Set<Int> = []
    private var insideCommands: Set<Int> = []

    init(_ source: SQLFormatterText, driver: DriverID?) {
        self.source = source
        words = SQLFormatterWords(source, driver: driver)
        for command in source.clientCommands(for: driver) {
            aroundCommands.formUnion([command.lowerBound, command.upperBound + 1])
            insideCommands.formUnion(command.dropFirst())
        }
    }

    /// The edits, in order, that lie within `part`. A gap or a word that
    /// reaches beyond it stays as it is.
    func edits(within part: Range<String.Index>) -> [SQLFormatterEdit] {
        func isInside(_ range: Range<String.Index>) -> Bool {
            part.lowerBound <= range.lowerBound && range.upperBound <= part.upperBound
        }
        func isAtEdge(_ gap: SQLFormatterText.Gap) -> Bool {
            gap.isEmpty && (gap.range.lowerBound == part.lowerBound || gap.range.upperBound == part.upperBound)
        }
        var edits: [SQLFormatterEdit] = []
        for (index, gap) in source.gaps.enumerated() {
            if isInside(gap.range), !isAtEdge(gap), !insideCommands.contains(index), !source.joinsStrings(before: index) {
                edits += self.edits(of: gap, before: index)
            }
            guard let piece = source.piece(index), let word = piece.word, word != piece.text else { continue }
            if isInside(piece.range), words.isKeyword(index) {
                edits.append(SQLFormatterEdit(range: piece.range, text: word))
            }
        }
        return edits
    }

    private func edits(of gap: SQLFormatterText.Gap, before index: Int) -> [SQLFormatterEdit] {
        let spaces: [(Substring.UnicodeScalarView, String)] = gap.core.isEmpty
            ? [(gap.leading, plainSpace(gap, before: index))]
            : [(gap.leading, spaceBeforeComment(gap, before: index)), (gap.trailing, spaceAfterComment(gap, before: index))]
        return spaces.compactMap { old, new in
            old.elementsEqual(new.unicodeScalars) ? nil : SQLFormatterEdit(range: old.startIndex..<old.endIndex, text: new)
        }
    }

    private func newLine(before index: Int) -> String {
        guard let piece = source.piece(index) else { return "\n" }
        // The items of a list outside parentheses stand one step under their
        // clause, those inside at the indent of the parentheses.
        let isListItem = piece.depth == 0 && source.piece(index - 1)?.isPunctuation(",") == true
        return "\n" + String(repeating: "    ", count: isListItem ? 1 : piece.depth)
    }

    /// A comment stays at the end of its line, or on a line of its own.
    private func spaceBeforeComment(_ gap: SQLFormatterText.Gap, before index: Int) -> String {
        if index == 0 || gap.leading.isEmpty { return "" }
        return gap.leading.contains(where: SQLFormatterText.Gap.isLineBreak) ? newLine(before: index) : " "
    }

    /// A line break after a comment stays: without it a `--` comment takes in
    /// the code that follows.
    private func spaceAfterComment(_ gap: SQLFormatterText.Gap, before index: Int) -> String {
        if index == source.pieces.count || gap.trailing.isEmpty { return "" }
        let breaks = gap.startsLine || aroundCommands.contains(index) || words.startsClause(index)
        return breaks ? newLine(before: index) : " "
    }

    private func plainSpace(_ gap: SQLFormatterText.Gap, before index: Int) -> String {
        guard let left = source.piece(index - 1), let right = source.piece(index) else { return "" }
        if aroundCommands.contains(index) { return "\n" }
        let asWritten = gap.isEmpty ? "" : " "
        guard source.mayTouchOrNot(before: index) else {
            return !gap.isEmpty && words.startsClause(index) ? newLine(before: index) : asWritten
        }
        if left.isPunctuation(",") { return newLine(before: index) }
        if left.isPunctuation(";") {
            // `;;` can be a delimiter of the mysql client.
            let endsStatement = left.depth == 0 && !(gap.isEmpty && right.word == nil)
            return endsStatement ? newLine(before: index) : asWritten
        }
        if words.startsClause(index) { return newLine(before: index) }
        if left.isPunctuation("(") || right.isPunctuation(")") || right.isPunctuation(",") || right.isPunctuation(";") { return "" }
        if source.isSpacedOperator(at: index - 1) || source.isSpacedOperator(at: index) { return " " }
        if right.isPunctuation("("), words.isKeyword(index - 1) { return " " }
        return asWritten
    }
}

// MARK: - Keywords

/// Tells a keyword from a name spelled like one. A line break before either
/// does no harm, but the case of a name can matter: MySQL looks up tables and
/// aliases by it on some systems
/// (https://dev.mysql.com/doc/refman/8.4/en/identifier-case-sensitivity.html),
/// SQL Server any name under a case-sensitive collation, and SQLite shows a
/// column under the name it was given. Where a word can be either, it is a
/// keyword only in a place where no name can stand.
struct SQLFormatterWords {
    private static let clauses: Set<String> = [
        "SELECT", "FROM", "WHERE", "GROUP", "ORDER", "HAVING", "LIMIT",
        "OFFSET", "UNION", "INSERT", "UPDATE", "DELETE", "SET", "VALUES",
        "JOIN", "INNER", "LEFT", "RIGHT", "FULL", "CROSS", "ON",
        "RETURNING", "WITH",
    ]
    static let keywords: Set<String> = clauses.union([
        "AND", "OR", "NOT", "AS", "IN", "IS", "NULL", "LIKE", "BETWEEN",
        "DISTINCT", "INTO", "CREATE", "ALTER", "DROP", "TABLE", "VIEW",
        "INDEX", "BY", "ASC", "DESC", "OUTER",
    ])
    private static let joinModifiers: Set<String> = ["LEFT", "RIGHT", "INNER", "FULL", "CROSS", "OUTER"]
    private static let afterJoinModifier: Set<String> = ["JOIN", "OUTER"]
    private static let beforeBy: Set<String> = ["GROUP", "ORDER", "PARTITION"]
    /// With a parenthesis right after them, a function or a column type.
    private static let functionNames: Set<String> = ["LEFT", "RIGHT", "INSERT", "SET"]
    /// After `AS`, any other word is an alias.
    private static let afterAs: Set<String> = [
        "SELECT", "WITH", "VALUES", "TABLE", "INSERT", "UPDATE", "DELETE", "SET", "CREATE", "ALTER", "DROP", "NOT",
    ]
    private static let beforeView: Set<String> = [
        "CREATE", "ALTER", "DROP", "REPLACE", "TEMP", "TEMPORARY", "MATERIALIZED",
    ]
    /// What can touch a keyword. Next to anything else, such as `@`, `:` or
    /// a quote, the word is part of a name, a parameter or a literal.
    private static let separators = Set("(),;=<>*+|/".unicodeScalars)

    private let source: SQLFormatterText
    private let driver: DriverID?

    init(_ source: SQLFormatterText, driver: DriverID?) {
        self.source = source
        self.driver = driver
    }

    func startsClause(_ index: Int) -> Bool {
        guard let word = source.piece(index)?.word, Self.clauses.contains(word), standsAlone(index) else { return false }
        guard word == "JOIN", let left = source.piece(index - 1)?.word else { return true }
        return !Self.joinModifiers.contains(left)
    }

    func isKeyword(_ index: Int) -> Bool {
        guard let word = source.piece(index)?.word, Self.keywords.contains(word), standsAlone(index) else { return false }
        // PostgreSQL folds every unquoted name to lower case
        // (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-IDENTIFIERS).
        if driver == .postgres { return true }
        switch driver {
        case .mysql: return isKeywordInMySQL(word, at: index)
        case .sqlserver: return isKeywordInSQLServer(word, at: index)
        default: return isKeywordInSQLite(word, at: index)
        }
    }

    private func standsAlone(_ index: Int) -> Bool {
        guard let word = source.piece(index)?.word else { return false }
        if let left = source.piece(index - 1) {
            if left.isPunctuation(".") { return false }
            if left.word == "AS", !Self.afterAs.contains(word) { return false }
            if source.gaps[index].isEmpty, !Self.separates(left) { return false }
        }
        if let right = source.piece(index + 1) {
            if right.isPunctuation(".") { return false }
            if source.gaps[index + 1].isEmpty {
                if right.isPunctuation("(") { return !Self.functionNames.contains(word) }
                return Self.separates(right)
            }
        }
        return true
    }

    private static func separates(_ piece: SQLFormatterText.Piece) -> Bool {
        switch piece.kind {
        case .punctuation(let scalar): separators.contains(scalar)
        case .executableComment: true
        default: false
        }
    }

    /// The words that are keywords without being reserved
    /// (https://dev.mysql.com/doc/refman/8.4/en/keywords.html). MySQL has no
    /// `FULL JOIN`: in `FROM a full JOIN b` the word is an alias.
    private func isKeywordInMySQL(_ word: String, at index: Int) -> Bool {
        switch word {
        case "FULL", "RETURNING": false
        case "OFFSET": precedesCount(index)
        case "VIEW": Self.beforeView.contains(source.piece(index - 1)?.word ?? "")
        default: true
        }
    }

    /// Three of the words are missing from
    /// https://learn.microsoft.com/en-us/sql/t-sql/language-elements/reserved-keywords-transact-sql.
    private func isKeywordInSQLServer(_ word: String, at index: Int) -> Bool {
        switch word {
        case "LIMIT", "RETURNING": false
        case "OFFSET": precedesCount(index)
        default: true
        }
    }

    /// SQLite lets most of its keywords stand for a name where only a name
    /// fits (https://www.sqlite.org/lang_keywords.html). The rules also serve
    /// DynamoDB and an editor without a connection.
    private func isKeywordInSQLite(_ word: String, at index: Int) -> Bool {
        let left = source.piece(index - 1)?.word ?? "", right = source.piece(index + 1)?.word ?? ""
        switch word {
        case "LIMIT", "OFFSET":
            return precedesCount(index)
        case "RETURNING":
            return driver != nil && followsOperand(index)
        case "VIEW":
            return Self.beforeView.contains(left)
        case "BY":
            return Self.beforeBy.contains(left)
        case "ASC", "DESC":
            return followsOperand(index) && endsOrderingTerm(index)
        case "LIKE":
            return left == "NOT" || followsOperand(index)
        case "WITH":
            guard let next = source.piece(index + 2) else { return false }
            if right == "RECURSIVE" { return true }
            return next.word == "AS" || next.isPunctuation("(")
        case "FULL":
            return driver != nil && Self.afterJoinModifier.contains(right)
        case "LEFT", "RIGHT", "INNER", "CROSS":
            return Self.afterJoinModifier.contains(right)
        case "OUTER":
            return right == "JOIN"
        default:
            return true
        }
    }

    /// Whether a number or a parameter comes next.
    private func precedesCount(_ index: Int) -> Bool {
        guard let right = source.piece(index + 1) else { return false }
        switch right.kind {
        case .number: return true
        case .punctuation("?"), .punctuation(":"), .punctuation("$"): return true
        case .word:
            guard let first = right.text.unicodeScalars.first else { return false }
            return first == "@" || first == ":" || first == "$"
        default: return false
        }
    }

    /// Whether an expression, and not a comma or a keyword, comes before.
    private func followsOperand(_ index: Int) -> Bool {
        guard let left = source.piece(index - 1) else { return false }
        switch left.kind {
        case .word: return !Self.keywords.contains(left.word ?? "")
        case .punctuation(let scalar): return scalar == ")" || scalar == "]"
        case .executableComment: return false
        case .string, .quotedIdentifier, .dollarBody, .number: return true
        }
    }

    private func endsOrderingTerm(_ index: Int) -> Bool {
        guard let right = source.piece(index + 1) else { return true }
        if let word = right.word { return ["LIMIT", "NULLS"].contains(word) }
        return right.isPunctuation(",") || right.isPunctuation(")") || right.isPunctuation(";")
    }
}
