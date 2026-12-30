import BerryDriverKit

/// Where a CREATE FUNCTION, a CREATE PROCEDURE or a DO of PostgreSQL says its
/// language and keeps its body
/// (https://www.postgresql.org/docs/current/sql-createfunction.html,
/// https://www.postgresql.org/docs/current/sql-do.html).
struct PostgresRoutineText {
    enum Body: Equatable {
        /// `AS $$ … $$`. The place of the text among the tokens.
        case text(Int)
        /// `BEGIN ATOMIC … END` or `RETURN …`, which are tokens of the statement
        /// itself. The place of the first word. A BEGIN alone opens the block of
        /// PL/pgSQL around the statement.
        case statements(Int)
    }

    /// How deep texts in texts are read. Each level reads what stands in the
    /// quotes of the level above it once more.
    static let mostNested = 4

    /// As it is written, without quotes. Nil when the text does not say it.
    private(set) var language: String?
    /// Nil when none was found.
    private(set) var body: Body?

    /// - Parameter tokens: those of the statement, from its first word on.
    init(_ tokens: some RandomAccessCollection<SQLToken>, in source: String) {
        func token(_ place: Int) -> SQLToken? {
            place < tokens.count ? tokens[tokens.index(tokens.startIndex, offsetBy: place)] : nil
        }
        func word(_ place: Int) -> String? {
            token(place).flatMap { $0.kind == .word ? $0.text(in: source).uppercased() : nil }
        }
        func isText(_ place: Int) -> Bool {
            switch token(place)?.kind {
            case .string?, .dollarBody?: true
            default: false
            }
        }
        /// Whether BEGIN or RETURN stands at `place` as the name of a function
        /// or a type, since PostgreSQL reserves neither
        /// (https://www.postgresql.org/docs/current/sql-keywords-appendix.html).
        func isName(_ place: Int) -> Bool {
            place > 0 && (token(place - 1)?.kind == .punctuation(".")
                || ["FUNCTION", "PROCEDURE", "RETURNS", "SETOF"].contains(word(place - 1)))
        }
        /// The name behind the LANGUAGE at `place`.
        func language(at place: Int) -> String? {
            guard let name = token(place + 1) else { return nil }
            switch name.kind {
            case .word, .string, .quotedIdentifier: return SQLStatementClassifier.unquoted(name.text(in: source))
            default: return nil
            }
        }

        if word(0) == "DO" {
            // Only the next words are looked at, since a block can stand among
            // many statements.
            let isLanguageFirst = word(1) == "LANGUAGE"
            let place = isLanguageFirst ? 3 : 1
            body = isText(place) ? .text(place) : nil
            var end = isLanguageFirst ? 1 : 2
            // `'a'` and `'b'` on two lines are one text.
            while !isLanguageFirst, isText(end) { end += 1 }
            if word(end) == "LANGUAGE" { self.language = language(at: end) }
            return
        }
        var text: Int?
        for place in 0..<tokens.count where token(place)?.depth == 0 {
            let first = word(place)
            if first == "RETURN" || first == "BEGIN" && word(place + 1) == "ATOMIC", !isName(place) {
                if text == nil { body = .statements(place) }
                break
            }
            if self.language == nil, first == "LANGUAGE" { self.language = language(at: place) }
            if text == nil, first == "AS", isText(place + 1) { text = place + 1 }
            if text != nil, self.language != nil { break }
        }
        // `SELECT 1 AS 'total'` of another engine names a column.
        if let text, self.language != nil || token(text)?.kind != .string { body = .text(text) }
    }
}
