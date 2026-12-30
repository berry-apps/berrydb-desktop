import BerryDriverKit
import MySQLNIO

/// The server prepares the text of the view, answers with a definition for
/// each result column, and is told to forget the statement again. It is never
/// told to run it (COM_STMT_PREPARE without COM_STMT_EXECUTE,
/// https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_com_stmt_prepare.html).
/// A function in the view that writes to a table did not write then, on MySQL
/// 8.4 and MariaDB 10.6 and 11.8.
///
/// `SELECT * FROM` the view would name the view itself as the source. The text
/// is prepared with the rights of this account, and not with those of the
/// definer that the view runs with, so an account that may read only the view
/// is refused.
extension MySQLIntrospector: ViewColumnReading {
    public func columns(ofView view: TableRef) async throws -> ViewColumns {
        do {
            guard let view = try await resolvedPairs([view]).first?.table else { return ViewColumns(gap: .notGiven) }
            return try await describe(view)
        } catch {
            guard let gap = ViewColumns.gap(for: error, driver: .mysql) else { throw error }
            return ViewColumns(gap: gap)
        }
    }

    private func describe(_ view: TableRef) async throws -> ViewColumns {
        guard let row = try await connection.queryAll(Self.viewTextSQL(view)).requiring(columns: 2).first else {
            return ViewColumns(gap: .notGiven)
        }
        // Empty for an account without the right, see `viewSources`.
        guard let text = row.text(0), !text.isEmpty else { return ViewColumns(gap: .missingRight("SHOW VIEW")) }
        guard !Self.readsAnother(text, in: row.text(1) ?? "") else { return ViewColumns(gap: .notSupported) }
        let columns = try await connection.describe(text)
        let tables = MySQLViewText.outermostTables(of: text)
        let origins = columns.map { Self.origin($0, among: tables) }

        let sources = Set(origins.compactMap { if case .column(let step) = $0 { step.table } else { nil } })
        let listed = try await connection.queryAll(Self.columnsSQL(of: [view] + sources.sorted { ($0.database ?? "", $0.name) < ($1.database ?? "", $1.name) }))
            .requiring(columns: 3)
        var names: [String] = []
        var known: Set<ViewColumnStep> = []
        for row in listed {
            guard let schema = row.text(0), let name = row.text(1), let column = row.text(2) else { throw DriverError.incompleteCatalogAnswer }
            let table = TableRef(database: schema, name: name)
            if table == view { names.append(column) }
            known.insert(ViewColumnStep(table: table, column: column))
        }
        guard !names.isEmpty, names.count == origins.count else { return ViewColumns(gap: .notGiven) }
        return ViewColumns(placed: zip(names, origins).map { name, origin in
            if case .column(let step) = origin, !known.contains(step) { return (name, .notKnown(.columnsNotResolved)) }
            return (name, origin)
        })
    }

    static func viewTextSQL(_ view: TableRef) -> String {
        """
        SELECT VIEW_DEFINITION, @@SESSION.sql_mode FROM information_schema.VIEWS
        WHERE \(condition([view], "TABLE_SCHEMA", "TABLE_NAME"))
        """
    }

    static func columnsSQL(of tables: [TableRef]) -> String {
        """
        SELECT TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME FROM information_schema.COLUMNS
        WHERE \(condition(tables, "TABLE_SCHEMA", "TABLE_NAME"))
        ORDER BY TABLE_SCHEMA, TABLE_NAME, ORDINAL_POSITION
        """
    }

    /// Whether the session takes the text for another statement than the
    /// server wrote. Without backslash escapes a string in it can end early
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_no_backslash_escapes).
    static func readsAnother(_ text: String, in mode: String) -> Bool {
        let modes = SQLModeMeaning.modes(in: mode)
        return (modes.contains("NO_BACKSLASH_ESCAPES") && text.utf8.contains(UInt8(ascii: "\\"))) || SQLModeMeaning.changing([text], in: modes) != nil
    }

    /// A definition names a source that is not always one: for a column of a
    /// derived table MySQL 8.4.13 answers with the table behind it and the
    /// name that the derived table gives the column, which can be a column of
    /// that table too. MariaDB 11.8.10 and 10.6.28 name the derived table. So
    /// the name of the table in the query has to stand for that very table in
    /// the outermost FROM.
    ///
    /// For a column of a view in that FROM, MySQL 8.4.13 names the view, and
    /// MariaDB 11.8.10 repeats the name that the query gives it. A table is
    /// named by both. That name stands for one table or view there, so the
    /// column is one of its own.
    /// - Parameter tables: those of `MySQLViewText.outermostTables(of:)`.
    static func origin(_ column: MySQLProtocol.ColumnDefinition41, among tables: [String: TableRef]?) -> ViewColumns.Origin {
        // An expression has no table at all. MariaDB names the column of a
        // UNION, and no table for it.
        if column.orgTable.isEmpty, column.table.isEmpty || tables == nil { return .noSingleColumn }
        guard let table = tables?[column.table.lowercased()], [table.name, column.table].contains(column.orgTable), !column.orgName.isEmpty else {
            return .notKnown(.columnsNotResolved)
        }
        return .column(ViewColumnStep(table: table, column: column.orgName))
    }
}
