import BerryDriverKit

/// Reads the plan a server sent into a `PlanGraph`.
public enum PlanReader {
    /// A plan with more steps is shown as the server sent it.
    static let stepLimit = 20_000

    /// Nil for a format without a reader. `statement` and `objects`, the
    /// tables and views of the database, only serve to find the table behind
    /// a name in the plan, and so do `viewDefinitions`.
    public static func read(
        _ plan: RawPlan, statement: String, objects: [SchemaObject], viewDefinitions: [String: String] = [:],
        driver: DriverID
    ) -> PlanReading? {
        switch plan.format {
        case .sqliteQueryPlan:
            SQLitePlanReader.read(plan, names: PlanNames(
                statement: statement, objects: objects, definitions: viewDefinitions, driver: driver
            ))
        case .postgresJSON:
            PostgresPlanReader.read(plan)
        case .postgresText, .mysqlTable, .mysqlTree, .sqlServerShowplanXML:
            nil
        }
    }

    /// The form in which Explain on `driver` gives a plan that `read` can
    /// read; nil on other engines. Known before the server answers, so that a
    /// plan that is waited for or that failed is shown as a plan as well.
    public static func format(of driver: DriverID) -> PlanFormat? {
        if driver == .postgres { return .postgresJSON }
        return isSQLite(driver) ? .sqliteQueryPlan : nil
    }

    private static func isSQLite(_ driver: DriverID) -> Bool { driver == .sqlite || driver == .libsql }

    /// The CREATE VIEW statements of the views that `statement` reads, also
    /// through other views, by name in lower case. A view whose definition
    /// cannot be had is left out, and the plan then says which names it could
    /// not match.
    public static func viewDefinitions(
        for statement: String, objects: [SchemaObject], on session: Session
    ) async -> [String: String] {
        let driver = session.config.driver
        // Only the plans of SQLite call a table by its alias alone.
        guard isSQLite(driver) else { return [:] }
        let views = Dictionary(
            objects.filter { $0.kind == .view }.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first }
        )
        let catalog = SchemaCatalog(session: session)
        var definitions: [String: String] = [:], failed: Set<String> = []
        while true {
            let names = PlanNames(statement: statement, objects: objects, definitions: definitions, driver: driver)
            let missing = names.viewsRead.subtracting(definitions.keys).subtracting(failed)
            if missing.isEmpty { return definitions }
            for name in missing {
                if let view = views[name], let definition = try? await catalog.ddl(of: view) {
                    definitions[name] = definition
                } else {
                    failed.insert(name)
                }
            }
        }
    }

    /// Whether `columns` and `rows` answer an EXPLAIN that was typed and run,
    /// in the form `read` reads. SQLite answers a plain `EXPLAIN` with
    /// instructions, and PostgreSQL with text unless JSON is asked for.
    public static func isPlan(
        _ columns: [ColumnMeta], _ rows: [[BerryValue]], of statement: String, driver: DriverID
    ) -> Bool {
        switch format(of: driver) {
        case .sqliteQueryPlan:
            guard columns.map({ $0.name.lowercased() }) == ["id", "parent", "notused", "detail"] else { return false }
        case .postgresJSON:
            guard columns.map(\.name) == ["QUERY PLAN"], case .json? = rows.first?.first else { return false }
        default: return false
        }
        return isExplain(statement, driver: driver)
    }

    public static func isExplain(_ statement: String, driver: DriverID) -> Bool {
        guard let first = SQLLexer.lex(statement, driver: driver).statements.first?.tokens.first else { return false }
        return first.text(in: statement).uppercased() == "EXPLAIN"
    }

    /// The first `$1` or the like in a statement for PostgreSQL. A statement
    /// from a log or from the code of an app can have them, and without their
    /// values there is no plan.
    public static func parameter(in statement: String) -> String? {
        let tokens = SQLLexer.lex(statement, driver: .postgres).statements.flatMap(\.tokens)
        for (sign, number) in zip(tokens, tokens.dropFirst())
        where sign.kind == .punctuation("$") && number.kind == .number && sign.range.upperBound == number.range.lowerBound {
            return "$" + number.text(in: statement)
        }
        return nil
    }
}
