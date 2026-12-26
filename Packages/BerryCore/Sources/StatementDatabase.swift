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
        if let name = session.config.database, !name.isEmpty { return .named(name) }
        // The server takes the user's name for the database when the startup
        // message names none
        // (https://www.postgresql.org/docs/current/protocol-message-formats.html).
        return session.config.driver == .postgres ? .named(session.config.username ?? "postgres") : .none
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
