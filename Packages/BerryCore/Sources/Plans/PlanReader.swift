import BerryDriverKit

/// Reads the plan a server sent into a `PlanGraph`.
public enum PlanReader {
    /// A plan with more steps is shown as the server sent it.
    static let stepLimit = 20_000

    /// Nil for a format without a reader. `statement` and `objects`, the
    /// tables and views of the database, only serve to find the table behind
    /// a name in the plan.
    public static func read(
        _ plan: RawPlan, statement: String, objects: [SchemaObject], driver: DriverID
    ) -> PlanReading? {
        switch plan.format {
        case .sqliteQueryPlan:
            SQLitePlanReader.read(plan, names: PlanNames(statement: statement, objects: objects, driver: driver))
        case .postgresText, .postgresJSON, .mysqlTable, .mysqlTree, .sqlServerShowplanXML:
            nil
        }
    }

    /// Whether Explain on `driver` gives a plan that `read` can read. Known
    /// before the server answers, so that a plan that is waited for or that
    /// failed is shown as a plan as well.
    public static func readsPlans(of driver: DriverID) -> Bool {
        driver == .sqlite || driver == .libsql
    }

    /// Whether `columns` answer an EXPLAIN that was typed and run, in the
    /// form `read` reads. SQLite answers a plain `EXPLAIN` with instructions
    /// instead.
    public static func isPlan(_ columns: [ColumnMeta], of statement: String, driver: DriverID) -> Bool {
        guard readsPlans(of: driver), columns.map({ $0.name.lowercased() }) == ["id", "parent", "notused", "detail"],
              let first = SQLLexer.lex(statement, driver: driver).statements.first?.tokens.first
        else { return false }
        return first.text(in: statement).uppercased() == "EXPLAIN"
    }
}
