/// What the scripted connections answer for the rows a statement changed when
/// a test does not say: one for each write, as a write to a row found by its
/// key does on a server, and nothing for any other statement.
enum RowCountStub {
    static func rowsAffected(by sql: String) -> Int64? {
        ["INSERT ", "UPDATE ", "DELETE "].contains { sql.hasPrefix($0) } ? 1 : nil
    }
}
