import BerryDriverKit
import Foundation

/// Lays SQL out again: major clauses on their own lines, lists and
/// nested queries indented, keywords in upper case.
///
/// A statement has to do the same after formatting as before, so the text is
/// never put together from tokens. `SQLLexer` reads it the way the connected
/// engine does, and only two things are edited in place: white space between
/// two tokens, and the letter case of a keyword. Strings, names, comments
/// and numbers are not touched. The result is then read again, and one whose
/// tokens or comments differ is thrown away.
public enum SQLFormatter {
    public enum Outcome: Equatable, Sendable {
        /// What to put in place of the text, or of the selected part of it,
        /// and why some of its statements are left as they were.
        case formatted(String, leaving: Refusal? = nil)
        case unchanged(Refusal)
    }

    /// What a person can choose. The rest of the layout is the same for all.
    public struct Style: Equatable, Sendable {
        /// The spaces of one step.
        public var indent = 4
        public var uppercasesKeywords = true
        /// A list has its commas at the start of its lines.
        public var commasLead = false

        public init() {}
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
        /// A routine or a trigger. Its body has a layout of its own, which
        /// the rules for a query would take apart.
        case routine
        /// It was not done within `longestWait`.
        case timeLimit
    }

    /// The editor stands still while it is formatted.
    private static let longestWait = Duration.seconds(5)

    /// Formats `sql`, or the part of it in `selection`, for the engine of
    /// `driver`. The whole text is read either way: where a selection starts
    /// inside a string or a comment, the part alone reads as something else.
    public static func format(
        _ sql: String, driver: DriverID?, selection: NSRange? = nil, style: Style = Style()
    ) -> Outcome {
        let end = ContinuousClock.now + longestWait
        return format(sql, driver: driver, selection: selection, style: style, isOutOfTime: { ContinuousClock.now >= end })
    }

    /// - Parameter isOutOfTime: asked between steps that each read the text or
    ///   a statement once.
    static func format(
        _ sql: String, driver: DriverID?, selection: NSRange?, style: Style, isOutOfTime: () -> Bool
    ) -> Outcome {
        var part = sql.startIndex..<sql.endIndex
        if let selection {
            guard let selected = Range(selection, in: sql) else { return .unchanged(.meaningWouldChange) }
            part = selected
        }
        let source = SQLFormatterText(sql, driver: driver)
        // What a backslash belongs to is not known, and an engine that is
        // not known can end an open string elsewhere.
        if let refusal = source.refusal, refusal == .backslash || driver == nil {
            let isShared = engines(for: driver).allSatisfy { SQLFormatterText(sql, driver: $0).refusal == refusal }
            return .unchanged(isShared ? refusal : .meaningWouldChange)
        }
        if let refusal = source.refusal, source.pieces.isEmpty { return .unchanged(refusal) }

        if isOutOfTime() { return .unchanged(.timeLimit) }

        let whole = sql.startIndex..<sql.endIndex
        let (ranges, areWhole) = statements(in: source, of: sql, driver: driver)
        let starts = ranges.map(\.lowerBound)
        var left = statementsToLeave(in: source, ranges: ranges, areWhole: areWhole)
        var layout = SQLFormatterLayout(source, driver: driver, style: style, starts: starts, kept: left.map(\.tokens))
        func isSafe() -> Bool { readsTheSame(sql, apply(layout.edits(within: whole), to: sql, within: whole), driver: driver) }
        if isOutOfTime() { return .unchanged(.timeLimit) }
        if !isSafe() {
            // Where a server may read the text itself in a way that is not
            // known, no layout of a part of it can be compared either.
            guard readsTheSame(sql, sql, driver: driver) else { return .unchanged(.meaningWouldChange) }
            // A statement that would read as another one is left as it is.
            var known = left[...]
            left = []
            for tokens in ranges {
                if isOutOfTime() { return .unchanged(.timeLimit) }
                while let first = known.first, first.tokens.upperBound < tokens.lowerBound { known.removeFirst() }
                if let first = known.first, first.tokens.overlaps(tokens) {
                    left.append(first)
                    continue
                }
                let range = source.pieces[tokens.lowerBound].range.lowerBound..<source.pieces[tokens.upperBound].range.upperBound
                let after = apply(layout.edits(within: range, of: tokens), to: sql, within: range)
                if !readsTheSame(String(sql[range]), after, driver: driver) {
                    left.append(Left(tokens: tokens, reason: .meaningWouldChange))
                }
            }
            layout = SQLFormatterLayout(source, driver: driver, style: style, starts: starts, kept: left.map(\.tokens))
            guard isSafe() else { return .unchanged(.meaningWouldChange) }
        }

        let edits = layout.edits(within: part)
        let reason = left.first {
            source.pieces[$0.tokens.lowerBound].range.lowerBound < part.upperBound
                && part.lowerBound < source.pieces[$0.tokens.upperBound].range.upperBound
        }?.reason
        if let reason, edits.isEmpty { return .unchanged(reason) }
        return .formatted(apply(edits, to: sql, within: part), leaving: reason)
    }

    /// A statement that stays as it is written.
    private struct Left {
        let tokens: ClosedRange<Int>
        let reason: Refusal
    }

    private static func statementsToLeave(in source: SQLFormatterText, ranges: [ClosedRange<Int>], areWhole: Bool) -> [Left] {
        var left: [Left] = []
        for tokens in ranges {
            let words = source.pieces[tokens].lazy.filter { $0.depth == 0 }.compactMap(\.word)
            guard StatementParameters.definesRoutine(words) else { continue }
            // Where its end is not known, the rest can be its body.
            left.append(Left(tokens: areWhole ? tokens : tokens.lowerBound...(source.pieces.count - 1), reason: .routine))
            if !areWhole { break }
        }
        if source.refusal == .unterminated || source.hasStringInsideAWord, let last = ranges.last {
            // Any quote can be the one without a partner, and then what
            // follows it is read inside out: strings as code, code as strings.
            let quote = source.pieces.firstIndex(where: \.isQuoted) ?? last.lowerBound
            let doubtful = ranges.first { $0.upperBound >= quote } ?? last
            // A routine that is left alone up to the end can begin before.
            let routine = left.first { $0.tokens.upperBound >= doubtful.lowerBound }
            let start = min(routine?.tokens.lowerBound ?? doubtful.lowerBound, doubtful.lowerBound)
            left.removeAll { $0.tokens.upperBound >= start }
            left.append(Left(tokens: start...(source.pieces.count - 1), reason: .unterminated))
        }
        return left
    }

    /// The tokens of each statement, as the editor would run them. A text it
    /// would not run is cut at each `;` instead, and `areWhole` is false.
    private static func statements(
        in source: SQLFormatterText, of sql: String, driver: DriverID?
    ) -> (ranges: [ClosedRange<Int>], areWhole: Bool) {
        let pieces = source.pieces
        guard let split = try? StatementSplitter.split(sql, driver: driver, listsRounds: false) else {
            let ends = pieces.indices.filter { pieces[$0].isPunctuation(";") && pieces[$0].depth == 0 }
            let starts = [0] + ends.map { $0 + 1 }
            return (zip(starts, ends + [pieces.count - 1]).filter { $0 <= $1 }.map { $0...$1 }, false)
        }
        var next = 0
        var ranges: [ClosedRange<Int>] = []
        for statement in split {
            guard let range = Range(statement.range, in: sql) else { continue }
            while next < pieces.count, pieces[next].range.lowerBound < range.lowerBound { next += 1 }
            let first = next
            // For MySQL the `$$` of a script is part of the word in `END$$`.
            while next < pieces.count, pieces[next].range.lowerBound < range.upperBound { next += 1 }
            if first < next { ranges.append(first...(next - 1)) }
        }
        return (ranges, true)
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

        var isQuoted: Bool {
            switch kind {
            case .string, .quotedIdentifier, .dollarBody: true
            default: false
            }
        }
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
    /// The pieces that start a statement with no `;` before it, where SQL
    /// Server reads the text.
    let transactSQLStarts: [Int]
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
        var starts: [Int] = []
        var count = 0
        for statement in lexed.statements {
            for boundary in statement.transactSQLBoundaries { starts.append(count + boundary) }
            count += statement.tokens.count
        }
        transactSQLStarts = starts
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

    /// Whether a string touches a word, as in `'It's here'`. Two quotes that
    /// are missing make the number of quotes even again, so nothing is left
    /// open, and what is a string and what is code have changed places. A
    /// prefix such as `N'…'`, the type in `date'…'` and a keyword can touch a
    /// string that is whole.
    var hasStringInsideAWord: Bool {
        for index in pieces.indices.dropFirst() where gaps[index].isEmpty {
            let left = pieces[index - 1], right = pieces[index]
            if left.kind == .string {
                if right.kind == .number { return true }
                if let word = right.word, !SQLFormatterWords.keywords.contains(word) { return true }
            } else if right.kind == .string, let word = left.word {
                // `_utf8mb4'…'` names a character set of MySQL.
                let opensString = Self.beforeStrings.contains(word) || word.hasPrefix("_")
                if !opensString, !SQLFormatterWords.keywords.contains(word) { return true }
            }
        }
        return false
    }

    private static let beforeStrings: Set<String> = [
        "N", "E", "U", "X", "B", "DATE", "TIME", "TIMESTAMP", "TIMESTAMPTZ", "INTERVAL",
    ]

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
        "INDEX", "BY", "ASC", "DESC", "OUTER", "CASE", "WHEN", "THEN", "ELSE",
        "END", "EXISTS", "ALL", "USING", "OVER", "PARTITION",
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
        switch word {
        // The layout knows the one that closes a `CASE`. MySQL and SQLite
        // take any other for a name.
        case "END": return false
        // Not reserved on MariaDB and SQLite.
        case "OVER": return source.piece(index - 1)?.isPunctuation(")") == true && source.piece(index + 1)?.isPunctuation("(") == true
        case "PARTITION": return source.piece(index + 1)?.word == "BY"
        default: break
        }
        switch driver {
        case .mysql: return isKeywordInMySQL(word, at: index)
        case .sqlserver: return isKeywordInSQLServer(word, at: index)
        default: return isKeywordInSQLite(word, at: index)
        }
    }

    func standsAlone(_ index: Int) -> Bool {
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

    /// Four of the words are missing from
    /// https://learn.microsoft.com/en-us/sql/t-sql/language-elements/reserved-keywords-transact-sql.
    private func isKeywordInSQLServer(_ word: String, at index: Int) -> Bool {
        switch word {
        case "LIMIT", "RETURNING", "USING": false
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
        case .word: return left.word == "END" || !Self.keywords.contains(left.word ?? "")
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
