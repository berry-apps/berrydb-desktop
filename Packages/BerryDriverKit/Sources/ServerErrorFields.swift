/// What a server sends about a failed statement besides its message. An error
/// that carries these, even empty, came from the server; the app's and the
/// libraries' own errors have none.
public struct ServerErrorFields: Sendable, Equatable {
    /// A code in letters, or one that is no number: "23505",
    /// "SQLITE_CONSTRAINT_UNIQUE".
    public var code: String?
    public var place: ErrorPlace?
    /// The detail and the hint can hold values of rows, such as the address
    /// that is there twice.
    public var detail: String?
    public var hint: String?
    /// The functions and statements the error came through.
    public var context: String?
    /// A statement the server made itself, for example in a function.
    public var internalQuery: String?
    public var schema: String?
    public var table: String?
    public var column: String?
    public var constraint: String?
    public var dataType: String?
    public var sqlState: String?
    /// How SQL Server grades an error, and the procedure or trigger it is
    /// from with the line there.
    public var severity: Int?
    public var state: Int?
    public var procedure: String?
    public var procedureLine: Int?
    /// The server stopped the statement, for a time limit of its own, also
    /// for the wait for a lock, or for somebody else, and found nothing wrong
    /// with it.
    public var isStop = false
    /// The account lacks a privilege for what it asked.
    public var isRefusal = false
    /// The server can write a type in the statement's result only as text,
    /// and the driver asks for another form.
    public var needsTextCast = false

    public init() {}

    /// Another connection, or another statement of this one, holds a lock the
    /// statement needs, by SQLite's name of the error
    /// (https://www.sqlite.org/rescode.html#busy). The drivers of SQLite and
    /// libSQL report one as `isStop`.
    public var isSQLiteLock: Bool {
        code?.hasPrefix("SQLITE_BUSY") == true || code?.hasPrefix("SQLITE_LOCKED") == true
    }
}

/// Where a server stopped in the text a driver was given.
public enum ErrorPlace: Sendable, Equatable {
    /// A Unicode scalar, counted from 1.
    case scalar(Int)
    /// A byte of the text in UTF-8, counted from 0.
    case utf8(Int)
    /// A name in the text, from a server that says no more than that, or
    /// the line as well, counted from 1.
    case name(String, line: Int? = nil)
    /// A token in a line, or an empty text when only the line is known.
    case word(String, line: Int)
    /// The text from there on, cut when it is long.
    case rest(String, line: Int)

    /// SQLite's errors for a name that does not exist and that have no place.
    /// "no such column" is left out: SQLite knows the place of a column the
    /// text reads, so without one the column is mostly missing in a view.
    public init?(sqliteMessage message: String) {
        for phrase in ["no such table: ", " has no column named "] {
            guard let end = message.range(of: phrase)?.upperBound else { continue }
            // A name with a dot can be one in a trigger, which SQLite
            // qualifies itself.
            guard !message[end...].contains(".") else { return nil }
            self = .name(String(message[end...]))
            return
        }
        return nil
    }
}
