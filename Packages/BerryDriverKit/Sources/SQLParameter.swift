import Foundation

/// A value bound to a positional placeholder of a read-only statement. Bound
/// by the driver, never spliced into the text, so a value can never change
/// what the statement is. Each driver sends it its own way:
///
/// - PostgreSQL, `$1`, `$2`, …: as text with no type, which the server reads
///   as the type the placeholder's place in the statement gives it
///   (https://www.postgresql.org/docs/current/protocol-message-formats.html#PROTOCOL-MESSAGE-FORMATS-PARSE).
///   A placeholder with nothing around it to give it a type is read as
///   text, and needs a cast where text does not fit (`$1::int8 + $2`); a
///   parameter the statement does not use fails it. Verified against
///   PostgreSQL 16.15.
/// - MySQL and MariaDB, `?`: as a typed binary value of the prepared
///   statement protocol
///   (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_com_stmt_execute.html):
///   text as VAR_STRING, an integer as LONGLONG, a double as DOUBLE and a
///   boolean as an unsigned TINY of 1 or 0 (MySQLNIO 1.9.1, `MySQLData`).
///   The driver counts the placeholders itself, and refuses parameters
///   where it cannot follow how the server reads the text: a text with a
///   NUL character, MariaDB's MSSQL and ORACLE modes, and any client
///   character set other than utf8mb4, utf8mb3, utf8, latin1, ascii and
///   binary.
/// - SQLite, `?` or `?1`, `?2`, …: in its own storage classes, a boolean as
///   the integer 1 or 0, since SQLite has no boolean type
///   (https://www.sqlite.org/datatype3.html#boolean_datatype). A named
///   placeholder is refused, because SQLite numbers it by where it first
///   appears, and so is a `?NNN` numbering that skips a number, which
///   leaves a parameter bound to nothing
///   (https://www.sqlite.org/c3ref/bind_blob.html). A bare `?` takes the
///   number after the largest one before it
///   (https://www.sqlite.org/lang_expr.html#parameters); when no `?NNN`
///   names that number it has no name, like a skipped number
///   (https://www.sqlite.org/c3ref/bind_parameter_name.html), and is
///   refused, while one that shares a `?NNN`'s number binds that value.
public enum SQLParameter: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case text(String)
}

/// What the user says a value is.
public enum ParameterType: String, Sendable, CaseIterable {
    case text, integer, decimal, boolean, date, timestamp
}

/// A value with the type it was given as and the name of its place: as the
/// statement writes it, `:id`, or as the driver is sent it, `$1`.
public struct TypedParameter: Sendable, Hashable {
    public var name: String
    public var type: ParameterType
    public var value: SQLParameter

    public init(name: String, type: ParameterType, value: SQLParameter) {
        self.name = name
        self.type = type
        self.value = value
    }
}

/// A connection that takes the values of a statement apart from its text,
/// also of one that writes. `ReadOnlyExecuting` does so for reads.
public protocol ParameterBinding: DriverConnection {
    /// Runs one statement as `execute(_:)` does. `binding` has a value for
    /// each placeholder of `sql`, written as `SQLParameter` says, or as
    /// `@name` for SQL Server; a statement with another number of
    /// placeholders fails before it runs. `database` is as in
    /// `DatabaseSwitching`, and has no meaning on an engine without it.
    nonisolated func execute(
        _ sql: String, binding: [TypedParameter], in database: String?
    ) -> AsyncThrowingStream<ResultEvent, Error>
}

extension DriverError {
    /// A statement refused before it runs because it was given a different
    /// number of parameters than it has placeholders. A `queryFailed` with
    /// no server code, so a caller handles it as any other failed
    /// statement, worded the same by every driver that counts.
    public static func placeholderCountMismatch(placeholders: Int, parameters: Int) -> DriverError {
        let has = placeholders == 1 ? "1 placeholder" : "\(placeholders) placeholders"
        let given = parameters == 1 ? "1 parameter was given" : "\(parameters) parameters were given"
        return .queryFailed(message: "The statement has \(has) and \(given).", code: nil)
    }
}
