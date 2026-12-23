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

    /// The CREATE VIEW statements of the views that `statement` reads, also
    /// through other views, by name in lower case. A view whose definition
    /// cannot be had is left out, and the plan then says which names it could
    /// not match.
    public static func viewDefinitions(
        for statement: String, objects: [SchemaObject], on session: Session
    ) async -> [String: String] {
        let driver = session.config.driver
        guard readsPlans(of: driver) else { return [:] }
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
