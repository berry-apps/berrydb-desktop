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
    /// The server stopped the statement, for a time limit of its own or for
    /// somebody else, and found nothing wrong with it.
    public var isStop = false

    public init() {}
}

/// Where a server stopped in the text a driver was given.
public enum ErrorPlace: Sendable, Equatable {
    /// A Unicode scalar, counted from 1.
    case scalar(Int)
    /// A byte of the text in UTF-8, counted from 0.
    case utf8(Int)
    /// A name in the text, from a server that says no more than that.
    case name(String)
}
