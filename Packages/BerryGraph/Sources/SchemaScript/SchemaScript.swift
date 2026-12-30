import BerryCore
import BerryDriverKit

/// The statements that bring the chosen differences to the target, and those
/// that lead back. Nothing here is run.
public struct SchemaScript: Sendable, Equatable {
    public struct Statement: Sendable, Equatable, Identifiable {
        /// What should be known beside the risks of `planned`.
        public enum Note: Sendable, Hashable {
            /// The view is removed and made again, and the rights to it, the
            /// comments of its columns and its triggers go with it.
            case viewMadeAgain(String)
            /// The column comes back without what was in it, or the values
            /// stay as the server converted them.
            case withoutData
            /// The table comes back empty, and without what is not compared.
            case tableWithoutData
            /// Who runs CREATE OR REPLACE VIEW becomes the definer, with whose
            /// rights MySQL and MariaDB read the view
            /// (https://dev.mysql.com/doc/refman/8.4/en/create-view.html).
            case definerChanges
            /// A type that no column of the target has yet. Types are not
            /// compared.
            case needsType(String)
            /// PostgreSQL turns a text into no other type without USING
            /// (https://www.postgresql.org/docs/current/sql-altertable.html).
            case needsCast(String)
            /// MySQL and MariaDB give the rows a value of their own for a new
            /// required column without a default
            /// (https://dev.mysql.com/doc/refman/8.4/en/data-type-defaults.html).
            case implicitValue(String)
        }

        public let id: Int
        public let planned: PlannedStatement
        /// The differences it is for. Empty for a setting.
        public let items: [SchemaScriptItem.ID]
        public var notes: [Note] = []

        public var sql: String { planned.sql }
    }

    public let engine: SchemaSnapshot.Engine
    public let statements: [Statement]
    public let wayBack: [Statement]
    /// Chosen differences without a statement, and why.
    public let left: [SchemaScriptItem.ID: SchemaScriptObstacle]
    /// Changes for which no statement leads back.
    public let isWayBackPartial: Bool
    /// Whether PostgreSQL refuses a statement of the way back as it is
    /// written.
    public var needsCastOnWayBack: Bool {
        wayBack.flatMap(\.notes).contains { if case .needsCast = $0 { true } else { false } }
    }
    /// New columns that the target has at the end, and the source elsewhere.
    public let columnsAtEnd: [SchemaScriptItem.ID]
    /// Whether the engine has a form that gets less in the way of others.
    public let hasGentlerForm: Bool
    /// The columns whose default can hold a password and stands in a statement
    /// as the target has it.
    package var defaultsOfTarget: [String] = []

    public var isEmpty: Bool { statements.isEmpty }

    /// Why the statements cannot run in the transaction that a migration tool
    /// opens for each file.
    public enum MigrationObstacle: Sendable, Hashable {
        /// SQLite deletes the rows of a table before it drops it, and with
        /// that those that refer to them ON DELETE CASCADE. Only switching
        /// the keys off prevents it, which does nothing in a transaction;
        /// `defer_foreign_keys` puts off errors and no action
        /// (https://www.sqlite.org/foreignkeys.html#fk_schemacommands,
        /// https://www.sqlite.org/pragma.html#pragma_foreign_keys).
        case copiesTables
        /// CREATE INDEX CONCURRENTLY is refused in a transaction
        /// (https://www.postgresql.org/docs/current/sql-createindex.html).
        case standsAlone
    }

    /// Both files are for the same tool, so the way back counts too.
    public var migrationObstacle: MigrationObstacle? {
        let all = statements + wayBack
        if all.contains(where: { $0.sql.hasPrefix("PRAGMA foreign_keys") }) { return .copiesTables }
        return all.contains { $0.planned.online?.standsAlone == true } ? .standsAlone : nil
    }
}

/// A statement on its way into a script.
struct SchemaScriptStep {
    var planned: PlannedStatement
    var items: Set<SchemaScriptItem.ID>
    var notes: [SchemaScript.Statement.Note] = []

    init(_ sql: String, _ items: Set<SchemaScriptItem.ID>, risks: Set<ChangeRisk> = [], notes: [SchemaScript.Statement.Note] = []) {
        self.init(PlannedStatement(sql: sql, risks: risks), items, notes)
    }

    init(_ planned: PlannedStatement, _ items: Set<SchemaScriptItem.ID>, _ notes: [SchemaScript.Statement.Note] = []) {
        self.planned = planned
        self.items = items
        self.notes = notes
    }

    /// Whether a text that is kept back is in the statement.
    func hasKeptBack(on engine: SchemaSnapshot.Engine) -> Bool { TableRules.hasKeptBack(in: planned.sql, on: engine) }
}
