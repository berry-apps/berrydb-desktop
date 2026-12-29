import Foundation

/// A check of a statement's text right before a driver hands it on.
public enum StatementText {
    /// Refuses a statement with the character U+0000. DB-Library and SQLite
    /// take a statement as a C string, which ends there
    /// (https://www.sqlite.org/c3ref/prepare.html), and so does a string of
    /// PostgreSQL's protocol
    /// (https://www.postgresql.org/docs/current/protocol-message-types.html).
    /// Only the part before the character would run, for example without its
    /// WHERE. Bound values are not looked at: they are sent with their
    /// length.
    public static func requireWhole(_ sql: String) throws {
        guard let end = sql.utf8.firstIndex(of: 0) else { return }
        let before = sql[..<end]
        let line = before.utf8.lazy.filter { $0 == UInt8(ascii: "\n") }.count + 1
        let lineStart = before.utf8.lastIndex(of: UInt8(ascii: "\n")).map { before.utf8.index(after: $0) }
        let column = before[(lineStart ?? before.startIndex)...].count + 1
        var fields = ServerErrorFields()
        fields.place = .utf8(before.utf8.count)
        throw DriverError.queryFailed(message: String(
            localized: "This statement holds a null character (U+0000) in line \(String(line)) at character \(String(column)). Only the part before it would run, so nothing was sent. Remove the character and run the statement again.",
            bundle: driverKitModuleBundle
        ), code: nil, fields: fields)
    }

    /// Gets every statement a driver hands on in this task, its own ones
    /// around a read included. A test sets it to see all that a read of the
    /// catalog sends, which a connection put in front of the driver's cannot:
    /// an introspector works on the driver's own. Not told: what the MySQL
    /// driver asks for its own state, and libSQL's statements.
    @TaskLocal package static var listener: (@Sendable (_ sql: String) -> Void)?

    /// `requireWhole` right before the statement goes out.
    package static func handOver(_ sql: String) throws {
        try requireWhole(sql)
        listener?(sql)
    }
}
