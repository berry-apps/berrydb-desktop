import BerryDriverKit

/// The database a statement ran in, as far as the app knows without asking
/// the server.
public enum StatementDatabase: Sendable, Equatable {
    case named(String)
    /// The engine has no databases to move between, or none is selected.
    case none
    /// Not certain, so it is shown as no name and compared with nothing.
    case unknown

    public var name: String? {
        if case .named(let name) = self { return name }
        return nil
    }

    /// The database `session` is in now.
    static func current(of session: Session) -> StatementDatabase {
        if let connection = session.connection as? any CurrentDatabaseAnnouncing {
            if let name = connection.announcedDatabase { return .named(name) }
            return connection.hasNoDatabase ? .none : .unknown
        }
        return ofConnection(session.config)
    }

    /// The database that the saved connection opens, as far as it says.
    private static func ofConnection(_ config: ConnectionConfig) -> StatementDatabase {
        if let name = config.database, !name.isEmpty { return .named(name) }
        // The server takes the user's name for the database when the startup
        // message names none
        // (https://www.postgresql.org/docs/current/protocol-message-formats.html).
        return config.driver == .postgres ? .named(config.username ?? "postgres") : .none
    }

    /// Where a statement ran that found `before` and left `after`. `reported`
    /// is what the driver says of its result, which it knows better than what
    /// was announced before: MySQL may have been in doubt until then. A text
    /// that changed the database can hold statements that ran in either.
    static func ofStatement(before: Self, after: Self, reported: String?) -> Self {
        if let reported { return .named(reported) }
        return after == before || after == .unknown ? before : .unknown
    }
}

// MARK: - Before a statement

extension StatementDatabase {
    /// The engines on which a statement can move the connection to another
    /// database.
    public static func canChange(on driver: DriverID?) -> Bool { driver == .mysql || driver == .sqlserver }

    /// The database that the next statement of `session` starts in. Where the
    /// connection can have moved, the one it was opened on is no answer for
    /// one that is not known now.
    public static func next(on session: Session) -> Self {
        if let required = session.requiredDatabase { return .named(required) }
        let current = Self.current(of: session)
        guard current == .unknown, !canChange(on: session.config.driver) else { return current }
        return ofConnection(session.config)
    }

    /// The one database that the writes among `statements` run in, when
    /// `session` runs them in this order and stops at the first that fails.
    /// Unknown when they run in more than one, or when a `USE` stands in one
    /// text with other statements: whether those run after it failed is up to
    /// the server.
    static func ofWrites(in statements: [String], on session: Session) -> Self {
        let start = next(on: session)
        let driver = session.config.driver
        guard canChange(on: driver), statements.contains(where: { changesDatabase($0, driver: driver) }) else { return start }
        // Each statement of such a session is sent to its own database.
        guard session.requiredDatabase == nil else { return .unknown }
        var current = start
        var reached: Self?
        for sql in statements {
            if changesDatabase(sql, driver: driver) {
                guard let name = target(ofUse: sql, driver: driver) else { return .unknown }
                current = .named(name)
            } else if reached != current, ReadOnlyMode.refusal(of: sql, driver: driver) != nil {
                guard reached == nil else { return .unknown }
                reached = current
            }
        }
        return reached ?? start
    }

    /// Whether `sql` holds a `USE`, or is the psql command that connects to
    /// another database
    /// (https://www.postgresql.org/docs/current/app-psql.html#APP-PSQL-META-COMMAND-C-LC).
    static func changesDatabase(_ sql: String, driver: DriverID?) -> Bool {
        switch driver {
        case .postgres:
            guard sql.hasPrefix("\\c") else { return false }
            return ["\\c", "\\connect"].contains(String(sql.prefix { !$0.isWhitespace }))
        case .sqlserver:
            return mentionsUse(sql) && TransactSQLSessionReader(sql).effects.contains(.changesDatabase)
        case .mysql:
            guard mentionsUse(sql) else { return false }
            // The mysql program takes a USE without a `;` after it, so
            // another statement can follow in the same text.
            return SQLLexer.readings(sql, driver: driver).readings.contains { reading in
                reading.statements.contains { statement in
                    let first = statement.tokens.first { token in
                        if case .executableComment = token.kind { return false }
                        return true
                    }
                    return first.map { $0.kind == .word && $0.text(in: sql).uppercased() == "USE" } ?? false
                }
            }
        default:
            return false
        }
    }

    /// The name in a text that is a `USE` and nothing else.
    private static func target(ofUse sql: String, driver: DriverID?) -> String? {
        let tokens = SQLLexer.lex(sql, driver: driver).statements.flatMap(\.tokens).filter { $0.kind != .punctuation(";") }
        guard tokens.count == 2 else { return nil }
        let name = tokens[1].text(in: sql)
        return switch tokens[1].kind {
        case .word: name
        case .quotedIdentifier: SQLStatementClassifier.unquoted(name)
        default: nil
        }
    }

    /// Whether the letters stand in the text at all, so that most texts are
    /// not cut into words for this.
    private static func mentionsUse(_ sql: String) -> Bool {
        let word = Array("use".utf8)
        var matched = 0
        for byte in sql.utf8 {
            // Only an ASCII letter changes with this bit set.
            let letter = byte | 0x20
            matched = letter == word[matched] ? matched + 1 : (letter == word[0] ? 1 : 0)
            if matched == word.count { return true }
        }
        return false
    }
}
