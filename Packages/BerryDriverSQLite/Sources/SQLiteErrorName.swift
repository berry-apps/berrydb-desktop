import SQLite3

/// The names of SQLite's result codes, which its library does not give
/// (https://www.sqlite.org/rescode.html).
enum SQLiteErrorName {
    private static let primary = [
        "OK", "ERROR", "INTERNAL", "PERM", "ABORT", "BUSY", "LOCKED", "NOMEM", "READONLY", "INTERRUPT", "IOERR", "CORRUPT",
        "NOTFOUND", "FULL", "CANTOPEN", "PROTOCOL", "EMPTY", "SCHEMA", "TOOBIG", "CONSTRAINT", "MISMATCH", "MISUSE", "NOLFS",
        "AUTH", "FORMAT", "RANGE", "NOTADB",
    ]
    private static let constraints = [
        "CHECK", "COMMITHOOK", "FOREIGNKEY", "FUNCTION", "NOTNULL", "PRIMARYKEY", "TRIGGER", "UNIQUE", "VTAB", "ROWID",
        "PINNED", "DATATYPE",
    ]

    /// An extended code holds the primary one in its low byte. Of the others
    /// only the kind of constraint tells the user more.
    static func name(ofExtendedCode code: Int32) -> String? {
        let low = Int(code & 0xFF), high = Int(code >> 8) - 1
        guard primary.indices.contains(low) else { return nil }
        let isKnownConstraint = Int32(low) == SQLITE_CONSTRAINT && constraints.indices.contains(high)
        return "SQLITE_" + primary[low] + (isKnownConstraint ? "_" + constraints[high] : "")
    }
}
