import BerryDriverKit
import Foundation

extension SchemaScript {
    /// One text of `statements` that a client of the engine can run.
    /// - Parameter header: lines that stand above it as comments.
    /// - Parameter isMigration: for a tool that runs each file in a
    ///   transaction of its own, so that none is opened here. Empty when
    ///   there is a `migrationObstacle`.
    /// - Parameter comments: the lines above a statement.
    public func text(
        of statements: [Statement], header: [String] = [], isMigration: Bool = false, comments: (Statement) -> [String] = { _ in [] }
    ) -> String {
        guard !statements.isEmpty, !isMigration || migrationObstacle == nil else { return "" }
        let frame = Frame(engine, statements, isMigration: isMigration, changesMode: changesSessionMode(in: statements))
        var parts = header.isEmpty ? [] : [Self.commented(header)]
        if !frame.first.isEmpty { parts.append(frame.first.joined(separator: "\n")) }
        for statement in statements where !frame.moved.contains(statement.id) {
            let above = Self.commented(comments(statement))
            parts.append((above.isEmpty ? "" : above + "\n") + ended(statement.sql))
        }
        if !frame.last.isEmpty { parts.append(frame.last.joined(separator: "\n")) }
        return parts.joined(separator: "\n\n") + "\n"
    }

    /// Whether a text of `statements` changes the `sql_mode` of its session,
    /// and gives it back at its end.
    ///
    /// No quoted text with a backslash means the same with and without
    /// NO_BACKSLASH_ESCAPES, and COMMENT takes nothing else
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_no_backslash_escapes).
    public func changesSessionMode(in statements: [Statement]) -> Bool {
        engine.readsBackslashes && statements.contains { $0.sql.contains("\\") }
    }

    /// Every line of a text is a comment of its own, whatever breaks a name
    /// has.
    private static func commented(_ lines: [String]) -> String {
        let single = lines.flatMap { $0.split(whereSeparator: \.isNewline) }
        return single.map { "-- \($0)" }.joined(separator: "\n")
    }

    /// A semicolon behind a comment would belong to it.
    private func ended(_ sql: String) -> String {
        let last = CatalogToken.all(in: sql, readsBackslashes: engine.readsBackslashes).last
        return sql + (last?.kind == .comment ? "\n;" : ";")
    }

    /// What stands around the statements.
    private struct Frame {
        var first: [String] = []
        var last: [String] = []
        /// The statements that are in `first`.
        var moved: Set<Int> = []

        init(_ engine: SchemaSnapshot.Engine, _ statements: [Statement], isMigration: Bool, changesMode: Bool) {
            if changesMode {
                // A run that stopped in between leaves the changed mode behind
                // and the variable with the one from before, which the next run
                // in the session has to keep.
                first = [
                    "SET @berrydb_sql_mode = COALESCE(@berrydb_sql_mode, @@SESSION.sql_mode);",
                    "SET SESSION sql_mode = REPLACE(@@SESSION.sql_mode, 'NO_BACKSLASH_ESCAPES', '');",
                ]
                last = ["SET SESSION sql_mode = @berrydb_sql_mode;", "SET @berrydb_sql_mode = NULL;"]
            }
            guard !isMigration else { return }
            switch engine {
            case .postgres:
                // One of them asks to be saved before the next one runs.
                guard !statements.contains(where: { $0.planned.online?.standsAlone == true }) else { return }
                (first, last) = (["BEGIN;"], ["COMMIT;"])
            case .sqlserver:
                // The first five are what an index on an expression or with a
                // filter needs
                // (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-index-transact-sql).
                first = [
                    "SET QUOTED_IDENTIFIER, ANSI_NULLS, ANSI_PADDING, ANSI_WARNINGS, ARITHABORT, CONCAT_NULL_YIELDS_NULL, XACT_ABORT ON;",
                    "SET NUMERIC_ROUNDABORT OFF;", "BEGIN TRANSACTION;",
                ]
                last = ["COMMIT TRANSACTION;"]
            case .sqlite:
                // In a transaction this setting does nothing
                // (https://www.sqlite.org/pragma.html#pragma_foreign_keys).
                let settings = statements.filter { $0.sql.hasPrefix("PRAGMA foreign_keys") }
                moved = Set(settings.map(\.id))
                let begin = [TransactionDialect.sqlite.beginWriting].compactMap(\.self)
                first = (settings.prefix(1).map(\.sql) + begin).map { $0 + ";" }
                last = ["COMMIT;"]
                if statements.contains(where: { $0.sql.hasPrefix("PRAGMA legacy_alter_table") }) { last.append("PRAGMA legacy_alter_table = OFF;") }
                if !settings.isEmpty { last.append("PRAGMA foreign_keys = ON;") }
            case .mysql, .mariadb: break
            }
        }
    }
}

/// The names of the two files of a versioned migration, as Flyway reads them
/// (https://documentation.red-gate.com/flyway/flyway-concepts/migrations/versioned-migrations).
/// Other tools take the number in front for the order as well.
public struct SchemaMigrationName: Sendable, Equatable {
    public let forward: String
    public let back: String

    public init(at time: Date, title: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMddHHmmss"
        let version = formatter.string(from: time)
        let words = title.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        let name = String(words.joined(separator: "_").prefix(60))
        let file = "\(version)__\(name.isEmpty ? "schema" : name).sql"
        forward = "V" + file
        back = "U" + file
    }
}
