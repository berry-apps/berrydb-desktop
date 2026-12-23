import BerryDriverKit

/// What a plan leaves out about the tables and views of its statement.
public struct PlanSchema: Sendable {
    public struct Table: Sendable {
        /// In lower case.
        public var columns: Set<String>
        /// The columns that an index or the primary key begins with, in lower
        /// case.
        public var indexedFirst: Set<String>

        public init(columns: Set<String>, indexedFirst: Set<String> = []) {
            self.columns = columns
            self.indexedFirst = indexedFirst
        }

        init(_ detail: TableDetail) {
            columns = Set(detail.columns.map { $0.name.lowercased() })
            indexedFirst = Set(detail.indexes.compactMap { $0.columns.first?.lowercased() })
            // `INTEGER PRIMARY KEY` is the table itself and has no index.
            let key = detail.columns.filter(\.isPrimaryKey)
            if key.count == 1 { indexedFirst.insert(key[0].name.lowercased()) }
        }
    }

    /// The CREATE VIEW statements, by name in lower case.
    public var viewDefinitions: [String: String]
    /// By name in lower case. A table that is missing is one nothing is known
    /// about, and then less is said of it.
    public var tables: [String: Table]

    public init(viewDefinitions: [String: String] = [:], tables: [String: Table] = [:]) {
        self.viewDefinitions = viewDefinitions
        self.tables = tables
    }
}

/// Reads the plan a server sent into a `PlanGraph`.
public enum PlanReader {
    /// A plan with more steps is shown as the server sent it.
    static let stepLimit = 20_000

    /// Nil for a format without a reader. `objects` are the tables and views
    /// of the database. With the statement and `schema` they tell which table
    /// a name in the plan stands for, and whether it is read whole.
    public static func read(
        _ plan: RawPlan, statement: String, objects: [SchemaObject], schema: PlanSchema = PlanSchema(),
        driver: DriverID
    ) -> PlanReading? {
        switch plan.format {
        case .sqliteQueryPlan:
            SQLitePlanReader.read(plan, statement: statement, objects: objects, schema: schema, driver: driver)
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

    /// The views that `statement` reads, also through other views, and the
    /// columns of the tables it names. What cannot be had is left out: the
    /// plan then says which names it could not match.
    public static func schema(
        for statement: String, objects: [SchemaObject], on session: Session
    ) async -> PlanSchema {
        let driver = session.config.driver
        guard readsPlans(of: driver) else { return PlanSchema() }
        let known = Dictionary(objects.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let catalog = SchemaCatalog(session: session)
        var schema = PlanSchema(), failed: Set<String> = []
        var names = PlanNames(statement: statement, objects: objects, driver: driver)
        while !Task.isCancelled {
            let missing = names.viewsRead.subtracting(schema.viewDefinitions.keys).subtracting(failed)
            if missing.isEmpty { break }
            for name in missing {
                if let view = known[name], let definition = try? await catalog.ddl(of: view) {
                    schema.viewDefinitions[name] = definition
                } else {
                    failed.insert(name)
                }
            }
            names = PlanNames(statement: statement, objects: objects, schema: schema, driver: driver)
        }
        // Columns only matter where conditions can be read.
        guard names.viewsRead.isEmpty,
              PlainSelect(statement, driver: driver) != nil
                || !PlainSelect.columnsForAnIndex(of: statement, driver: driver).isEmpty else { return schema }
        for name in names.tablesNamed {
            guard !Task.isCancelled, let table = known[name.lowercased()] else { continue }
            let ref = TableRef(database: table.database, name: table.name, catalog: table.catalog)
            guard let detail = try? await catalog.tableDetail(ref, quietly: true) else { continue }
            schema.tables[name.lowercased()] = PlanSchema.Table(detail)
        }
        return schema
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
