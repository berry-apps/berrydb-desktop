import BerryDriverKit

/// The server describes what a query of the view would return and does not run
/// it. It looks through the views and synonyms between, down to the table
/// (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-exec-describe-first-result-set-transact-sql).
/// It asks for the rights of this account.
extension SQLServerIntrospector: ViewColumnReading {
    public func columns(ofView view: TableRef) async throws -> ViewColumns {
        do {
            return try Self.viewColumns(from: await read(Self.viewColumnsSQL(of: view), LockWaits()).requiring(columns: 8), of: view)
        } catch {
            guard let gap = ViewColumns.gap(for: error, driver: .sqlserver) else { throw error }
            return ViewColumns(gap: gap)
        }
    }

    /// With the last argument, the server adds the key columns it would need
    /// to find a row again, and marks them as hidden. The words of an error
    /// are not asked for, as they can quote a value.
    static func viewColumnsSQL(of view: TableRef) -> String {
        let dialect = SQLServerDialect()
        let name = dialect.quoteIdentifier(view.database ?? "dbo") + "." + dialect.quoteIdentifier(view.name)
        return """
            SELECT name, source_server, source_database, source_schema, source_table, source_column, error_number, DB_NAME()
            FROM sys.dm_exec_describe_first_result_set(\(SQLQuoting.unicode("SELECT * FROM " + name)), NULL, 1)
            WHERE ISNULL(is_hidden, 0) = 0
            ORDER BY column_ordinal
            """
    }

    /// From the rows of `viewColumnsSQL(of:)`. An error is a row of its own.
    static func viewColumns(from rows: [[BerryValue]], of view: TableRef) throws -> ViewColumns {
        if let number = rows.lazy.compactMap({ $0.integer(6) }).first {
            var fields = ServerErrorFields()
            fields.isRefusal = sqlServerRefusals.contains(Int32(clamping: number))
            return ViewColumns(gap: RoutineGap.reason(number: Int32(clamping: number), fields: fields, driver: .sqlserver))
        }
        guard !rows.isEmpty else { return ViewColumns(gap: .notGiven) }
        return ViewColumns(placed: try rows.map { row in
            guard let name = row.text(0) else { throw DriverError.incompleteCatalogAnswer }
            return (name, origin(row, of: view))
        })
    }

    private static func origin(_ row: [BerryValue], of view: TableRef) -> ViewColumns.Origin {
        guard let name = row.text(4), let column = row.text(5) else {
            return row.text(4) == nil && row.text(5) == nil ? .noSingleColumn : .notKnown(.columnsNotResolved)
        }
        // A table of a linked server cannot be named here.
        guard row.text(1) == nil, let schema = row.text(3) else { return .notKnown(.columnsNotResolved) }
        let isHere = row.text(2) == nil || row.text(2) == row.text(7)
        // For a view that is a UNION the server names the column of the view
        // itself. For a UNION in a derived table or in WITH it names nothing,
        // so no branch ever stands for all of them (SQL Server 2019).
        if isHere, name == view.name, schema == view.database ?? "dbo" { return .noSingleColumn }
        return .column(ViewColumnStep(table: TableRef(database: schema, name: name, catalog: isHere ? nil : row.text(2)), column: column))
    }
}
