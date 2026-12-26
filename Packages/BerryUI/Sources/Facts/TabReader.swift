import BerryAI
import BerryCore
import BerryDriverKit
import Foundation

/// How much of a tab somebody may see who is not at this Mac.
struct TabAccess {
    /// Whether rows are given, as many as the assistant gets of a query.
    var givesRows = false
    /// Whether what the user wrote is given as it stands: the filter of a
    /// table, a saved query. Without it, it is masked like all else.
    var keepsOwnText = false
    /// Names that a masked text keeps, beside those the sidebar lists.
    var names: [String] = []
    /// About how many characters of a tab are given at a time.
    var limit = TabFacts.limit
}

/// Names of the schema and what the app itself says are always given.
/// Everything else in a tab goes through here.
@MainActor
final class TabReader {
    let access: TabAccess
    var givesRows: Bool { access.givesRows }
    var keepsOwnText: Bool { access.keepsOwnText }
    let language: ValueMask.Language
    private let names: Set<String>
    private var masks: [[String]: ValueMask] = [:]
    /// Whether a text was given that has placeholders in it.
    private var hasMasked = false

    init(names: [String], language: ValueMask.Language, access: TabAccess = TabAccess()) {
        self.names = Set(names + access.names)
        self.language = language
        self.access = access
    }

    /// The text of a part with what its reader has to know to understand it.
    func finished(_ part: TabFacts.Part) -> String {
        guard hasMasked else { return part.text }
        return part.text + "\n\nWords such as VALUE_1 and NAME_1 stand for values and names that were left out. Their numbers are for one text alone."
    }

    /// Every row that is given of one list.
    static let rowLimit = QueryToolExecutor.sampleLimit

    static let withoutRows = "Values of rows are kept back: the assistant may not read sample rows of this connection. Only columns and counts are given."

    /// Making one goes through every name, so it is kept.
    private func newMask(knowing others: [String]) -> ValueMask {
        if let known = masks[others] { return known }
        let made = ValueMask(names: Array(names.union(others)), language: language)
        masks[others] = made
        return made
    }

    /// A statement with its values left out, or why it is not given.
    /// - Parameter others: Names that are not those of tables, such as the
    ///   columns of the tables the statement reads.
    func statement(_ text: String, knowing others: [String] = []) -> String { statements(knowing: others).masked(text) }

    func statements(knowing others: [String]) -> Statements { Statements(newMask(knowing: others), self) }

    /// Texts that belong together, such as a statement and the conditions of
    /// its plan: what is left out of two of them is the same word in both.
    @MainActor
    final class Statements {
        private var mask: ValueMask
        private let reader: TabReader

        init(_ mask: ValueMask, _ reader: TabReader) {
            self.mask = mask
            self.reader = reader
        }

        func masked(_ text: String) -> String {
            guard text.utf8.count <= FailedQuery.statementLimit else { return "(not given: it has \(text.count) characters)" }
            guard !ValueMask.isAboutSecrets(text) else { return TabReader.secret }
            guard let sent = mask.mask(statement: text) else { return "(not given: nothing tells where a quote or comment in it ends)" }
            if sent != text { reader.hasMasked = true }
            return sent.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// A part of a statement that a plan gives in brackets of its own. Read
        /// as a whole statement, it would be taken for a row of data, which
        /// loses the names in it too, so it is read behind the word it follows.
        func masked(condition text: String) -> String {
            // A script has no rows of data.
            guard reader.language != .script else { return masked(text) }
            let sent = masked("WHERE " + text)
            // Why it is not given is said in brackets. In a masked text the
            // word in front can have become a placeholder.
            return sent.hasPrefix("(") ? sent : String(sent.drop { $0 != " " }.dropFirst())
        }
    }

    /// The label of a result column. Without an alias a server takes the text
    /// of the expression for it, with the values: `email = 'a'` on SQLite,
    /// and `a` for `'a'` on MySQL. So only a known name stays as it is, and
    /// an expression that the reader finds in the masked statement.
    /// - Parameters:
    ///   - statements: Those the statement was masked with.
    ///   - own: The statement as it ran.
    ///   - given: What the reader gets of it.
    func label(_ text: String, knowing others: [String], _ statements: Statements, of own: String, given: String) -> String {
        guard !keepsOwnText else { return Self.withoutSecrets(text, language) }
        guard !names.contains(text), !others.contains(text) else { return text }
        let hidden = "(an expression)", sent = statements.masked(text)
        guard given.contains(sent) else { return hidden }
        guard sent == text else { return sent }
        // Made of words of the language alone, it can still be a value: a
        // single word is always in doubt, and so is a text that also stands
        // where the statement has a placeholder now.
        func places(in whole: String) -> Int { whole.components(separatedBy: text).count }
        return text.contains("(") && places(in: own) == places(in: given) ? text : hidden
    }

    /// What the user wrote, without the passwords in it.
    func own(_ text: String, knowing others: [String] = [], limit: Int = 4_000) -> String {
        guard keepsOwnText else { return TabFacts.cut(statement(text, knowing: others), to: limit) }
        return TabFacts.cut(Self.withoutSecrets(text, language), to: limit)
    }

    /// In SQL the passwords are found and covered. Nothing finds them in a
    /// script of another store, so one that could have some is not given.
    static func withoutSecrets(_ text: String, _ language: ValueMask.Language) -> String {
        switch language {
        case .sql(let driver): SQLSecretRedactor.redact(text, driver: driver)
        case .script: ValueMask.isAboutSecrets(text) ? secret : text
        }
    }

    private static let secret = "(not given: it is about accounts, passwords, keys or tokens)"

    /// What a person wrote in plain words: a note, a title. Nothing tells a
    /// value in it from any other word, so it is given whole or not at all.
    func words(_ text: String, limit: Int = 4_000) -> String {
        guard keepsOwnText else { return "(kept back: a text of \(text.count) characters)" }
        guard !ValueMask.isAboutSecrets(text) else { return Self.secret }
        return TabFacts.cut(text, to: limit)
    }

    /// The words of a server or a library about `statement`, without the
    /// values they repeat.
    /// - Parameter values: Those of its parameters, which it does not hold
    ///   itself. They are left out for every reader.
    func error(
        _ message: String, code: String? = nil, of statement: String? = nil, sentWith values: [TypedParameter] = [],
        knowing others: [String] = []
    ) -> String {
        let codes = code.map { " (code \($0))" } ?? ""
        guard !ValueMask.isAboutSecrets(message, isMessage: true), !ValueMask.isAboutSecrets(statement ?? "") else {
            return Self.secret + codes
        }
        var mask = newMask(knowing: others)
        if let statement, statement.utf8.count > FailedQuery.statementLimit || mask.mask(statement: statement) == nil {
            return "(not given: the statement it is about could not be read)" + codes
        }
        let words = mask.mask(message: StatementParameters.masked(message, values: values)) + codes
        if words != message + codes { hasMasked = true }
        return ([words] + mask.resemblances).joined(separator: "\n")
    }

    /// Up to `rowLimit` rows as entries, or none when they are kept back.
    func rows(_ count: Int, _ line: @escaping @MainActor (Int) -> String) -> [TabFacts.Entry] {
        guard givesRows else { return [] }
        return (0..<min(count, Self.rowLimit)).map { index in
            TabFacts.Entry(.row, "row \(index + 1)") { "Row \(index + 1): " + line(index) }
        }
    }

    /// What is said about the rows above them.
    func note(onRows count: Int) -> [String] {
        guard count > 0 else { return [] }
        if !givesRows { return [Self.withoutRows] }
        return count > Self.rowLimit ? ["The first \(Self.rowLimit) of the \(count) loaded rows are given."] : []
    }

    /// The most of one value that is given.
    private static let valueLimit = 500

    static func value(_ value: BerryValue) -> String {
        guard let text = value.displayString else { return "NULL" }
        return shortened(text)
    }

    static func shortened(_ text: String) -> String {
        text.count > valueLimit ? text.prefix(valueLimit) + "… (\(text.count) characters)" : text
    }
}

extension TabFacts.Kind {
    static let row = Self("row")
    static let column = Self("column")
    static let table = Self("table")
    static let result = Self("result")
}
