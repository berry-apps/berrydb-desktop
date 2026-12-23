import BerryDriverKit
import Foundation

/// The statements of a backup as the engine's own client reads them, so that
/// a `;` inside a body does not end the statement around it.
struct BackupStatementText {
    let driver: DriverID
    /// What the file starts with. It can change how a string is read, as the
    /// sql_mode of MySQL does.
    let opening: [String]

    /// The headings under which MySQL and MariaDB keep a body. mysqldump
    /// writes these between two DELIMITER commands, too
    /// (https://dev.mysql.com/doc/refman/8.4/en/stored-programs-defining.html).
    private static let bodies: Set<String> = ["FUNCTION", "PROCEDURE", "TRIGGER"]
    /// Where several statements can come as one text. PostgreSQL gives some
    /// objects that way.
    private static let definitions: Set<String> = ["FUNCTION", "PROCEDURE", "TRIGGER", "VIEW", "MATERIALIZED VIEW"]

    /// Each of `statements` ending as this engine's client expects it.
    func text(of statements: [String]) -> String {
        statements.map(terminated).joined()
    }

    /// The entry with its heading, or nil when reading it back does not give
    /// the statements it was made of. A restore would then run a part of
    /// one, so the object is left out and named instead.
    func text(of entry: SchemaDump.Entry) -> String? {
        let statements = entry.statements.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let body = driver == .mysql && Self.bodies.contains(entry.kind) ? delimited(statements) : text(of: statements)
        guard readsBack(body, as: statements, kind: entry.kind) else { return nil }
        return "\n-- \(entry.kind)\(entry.name.isEmpty ? "" : ": \(BackupService.commentText(entry.name))")\n" + body
    }

    /// What ends the batch the rows of a table are in.
    var afterRows: String { driver == .sqlserver ? "GO\n" : "" }

    /// The statement ending in exactly one `;`, which goes on a line of its
    /// own where the last line may end in a comment. For SQL Server it is a
    /// batch: a module takes in all text up to the end of its batch, so
    /// nothing is added to it.
    private func terminated(_ statement: String) -> String {
        let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if driver == .sqlserver { return trimmed + "\nGO\n" }
        let last = trimmed.split(whereSeparator: \.isNewline).last ?? ""
        if last.contains("--") || last.contains("#") { return trimmed + "\n;\n" }
        return trimmed.hasSuffix(";") ? trimmed + "\n" : trimmed + ";\n"
    }

    private func delimited(_ statements: [String]) -> String {
        guard !statements.isEmpty else { return "" }
        // The client ends a statement at the first delimiter outside a
        // string, so it takes one that no statement holds.
        var delimiter = ";;"
        var number = 0
        while statements.contains(where: { $0.contains(delimiter) }) {
            number += 1
            delimiter = "$$\(number)$$"
        }
        return "DELIMITER \(delimiter)\n" + statements.map { "\($0)\n\(delimiter)\n" }.joined() + "DELIMITER ;\n"
    }

    private func readsBack(_ body: String, as statements: [String], kind: String) -> Bool {
        var splitter = SQLScriptSplitter(syntax: .init(driver: driver))
        var before: [SQLStreamStatement] = [], read: [SQLStreamStatement] = []
        do {
            try splitter.feed(Data(text(of: opening).utf8), into: &before)
            try splitter.feed(Data(body.utf8), into: &read)
            try splitter.finish(into: &read)
        } catch {
            return false
        }
        if driver == .postgres, !Self.definitions.contains(kind) { return true }
        guard read.count == statements.count else { return false }
        for (found, written) in zip(read, statements) where found.sql != written {
            guard found.sql + ";" == written else { return false }
        }
        return true
    }
}
