import BerryDriverKit

/// What a plan leaves out about the tables and views of its statement.
public struct PlanSchema: Sendable {
    public struct Table: Sendable {
        /// In lower case.
        public var columns: Set<String>
        /// The columns that an index or the primary key begins with, in lower
        /// case.
        public var indexedFirst: Set<String>
        /// The columns that a plain index cannot be made on, in lower case.
        public var notIndexable: Set<String> = []
        /// The columns whose index does not find a number, in lower case.
        public var texts: Set<String> = []
        public var indexes: [IndexInfo] = []
        /// As the server last counted or estimated them.
        public var rows: Double?

        public init(columns: Set<String>, indexedFirst: Set<String> = []) {
            self.columns = columns
            self.indexedFirst = indexedFirst
        }

        init(_ detail: TableDetail, driver: DriverID) {
            columns = Set(detail.columns.map { $0.name.lowercased() })
            indexes = detail.indexes
            indexedFirst = Set(detail.indexes.compactMap { $0.columns.first?.lowercased() })
            // `INTEGER PRIMARY KEY` is the table itself and has no index.
            let key = detail.columns.filter(\.isPrimaryKey)
            if key.count == 1 { indexedFirst.insert(key[0].name.lowercased()) }
            // MySQL takes an index on such a column only with a length
            // (https://dev.mysql.com/doc/refman/8.4/en/column-indexes.html)
            // and none on a JSON column. It compares a text with a number as
            // two numbers, for which the index of the text is of no use
            // (https://dev.mysql.com/doc/refman/8.4/en/type-conversion.html).
            if driver == .mysql {
                func columns(of types: String...) -> Set<String> {
                    Set(detail.columns.filter { column in
                        types.contains { column.declaredType.uppercased().contains($0) }
                    }.map { $0.name.lowercased() })
                }
                notIndexable = columns(of: "TEXT", "BLOB", "JSON")
                texts = columns(of: "CHAR", "BINARY")
            } else if driver == .postgres {
                // Types without an order
                // (https://www.postgresql.org/docs/current/indexes-types.html).
                let unordered: Set<String> = ["json", "xml", "point", "line", "lseg", "box", "path", "polygon", "circle"]
                notIndexable = Set(detail.columns.filter { unordered.contains($0.declaredType.lowercased()) }.map {
                    $0.name.lowercased()
                })
            }
        }
    }

    /// The CREATE VIEW statements, by name in lower case.
    public var viewDefinitions: [String: String]
    /// By name in lower case. A table that is missing is one nothing is known
    /// about, and then less is said of it.
    public var tables: [String: Table]
    /// The tables and views of the session only, in lower case. SQLite takes
    /// them before those of the database, and no list of objects has them.
    /// Nil when they are not known, and then any name can be one of them.
    public var temporaryNames: Set<String>? = []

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
        case .postgresJSON:
            PostgresPlanReader.read(plan)
        case .mysqlJSON:
            MySQLPlanReader.read(plan, statement: statement, objects: objects, schema: schema, driver: driver)
        case .sqlServerShowplanXML:
            SQLServerPlanReader.read(plan)
        case .mongoJSON:
            MongoPlanReader.read(plan)
        case .postgresText, .mysqlTable, .mysqlTree:
            nil
        }
    }

    /// The form in which Explain on `driver` gives a plan that `read` can
    /// read; nil on other engines. Known before the server answers, so that a
    /// plan that is waited for or that failed is shown as a plan as well.
    public static func format(of driver: DriverID) -> PlanFormat? {
        switch driver {
        case .postgres: .postgresJSON
        case .mysql: .mysqlJSON
        case .sqlserver: .sqlServerShowplanXML
        case .sqlite, .libsql: .sqliteQueryPlan
        default: nil
        }
    }

    private static func isSQLite(_ driver: DriverID) -> Bool { driver == .sqlite || driver == .libsql }

    /// The views that `statement` reads, also through other views, and the
    /// columns of the tables it names. What cannot be had is left out: the
    /// plan then says which names it could not match.
    public static func schema(
        for statement: String, objects: [SchemaObject], on session: Session
    ) async -> PlanSchema {
        let driver = session.config.driver
        // The plans of these two leave out nothing that this tells.
        guard driver != .postgres, driver != .sqlserver else { return PlanSchema() }
        let known = Dictionary(objects.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let catalog = SchemaCatalog(session: session)
        var schema = PlanSchema(), failed: Set<String> = []
        // MySQL shows the temporary tables of a session in no list.
        if isSQLite(driver) { schema.temporaryNames = await temporaryNames(on: session) }
        var names = PlanNames(statement: statement, objects: objects, schema: schema, driver: driver)
        while !Task.isCancelled {
            let missing = names.viewsRead.subtracting(schema.viewDefinitions.keys).subtracting(failed)
            if missing.isEmpty { break }
            for name in missing {
                if let view = known[name], let definition = try? await catalog.ddl(of: view, quietly: true) {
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
                || !PlainSelect.conditionsForAnIndex(of: statement, driver: driver).isEmpty else { return schema }
        for name in names.tablesNamed {
            guard !Task.isCancelled, let table = known[name.lowercased()] else { continue }
            let ref = TableRef(database: table.database, name: table.name, catalog: table.catalog)
            guard let detail = try? await catalog.tableDetail(ref, quietly: true) else { continue }
            schema.tables[name.lowercased()] = PlanSchema.Table(detail, driver: driver)
        }
        return schema
    }

    /// What `PlanFindings` needs to know about the tables that `graph` reads
    /// whole, by step. What cannot be had is left out, and then less is said.
    public static func tablesReadWhole(in graph: PlanGraph, schema: PlanSchema, on session: Session) async -> [Int: PlanSchema.Table] {
        let catalog = SchemaCatalog(session: session)
        var tables: [Int: PlanSchema.Table] = [:]
        for id in PlanFindings.tablesToKnow(in: graph) {
            guard !Task.isCancelled, let object = graph.steps[id].object else { break }
            if let known = schema.tables[object.name.lowercased()] {
                tables[id] = known
                continue
            }
            let ref = TableRef(database: object.schema, name: object.name)
            guard let detail = try? await catalog.tableDetail(ref, quietly: true) else { continue }
            var table = PlanSchema.Table(detail, driver: session.config.driver)
            // An estimate of PostgreSQL has the rows that are left and not
            // those that were read.
            if session.config.driver == .postgres, graph.kind == .estimated {
                table.rows = (try? await catalog.tableStats(ref, quietly: true))?.estimatedRowCount.map(Double.init)
            }
            tables[id] = table
        }
        return tables
    }

    /// Nil when they cannot be had.
    private static func temporaryNames(on session: Session) async -> Set<String>? {
        let query = "SELECT name FROM sqlite_temp_master WHERE type IN ('table', 'view')"
        var names: Set<String> = []
        do {
            let events = QueryService.execute(query, on: session, autoLimit: nil, recordHistory: false, isBackground: true)
            for try await event in events {
                if case .rows(let rows) = event {
                    names.formUnion(rows.compactMap { $0.first?.displayString?.lowercased() })
                }
            }
        } catch { return nil }
        return names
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
        case .mysqlJSON:
            guard columns.map(\.name) == ["EXPLAIN"], rows.first?.first?.displayString?.first == "{",
                  !MySQLPlanReader.holdsNoPlan(RawPlan(format: .mysqlJSON, columns: columns, rows: rows))
            else { return false }
        case .sqlServerShowplanXML:
            // Any statement is answered so after `SET SHOWPLAN_XML ON`. The
            // column tells it from a plan that a statement reads from a table.
            // A measured one comes behind the rows of the statement and is
            // left as it came.
            guard isShowplan(columns), rows.count == 1,
                  let document = rows[0].first?.displayString else { return false }
            return document.hasPrefix("<ShowPlanXML") && document.range(of: "<RunTimeInformation>", options: .literal) == nil
        default: return false
        }
        return isExplain(statement, driver: driver)
    }

    public static func isExplain(_ statement: String, driver: DriverID) -> Bool {
        guard let first = SQLLexer.lex(statement, driver: driver).statements.first?.tokens.first else { return false }
        return first.text(in: statement).uppercased() == "EXPLAIN"
    }

    /// The one column in which SQL Server sends a plan, whatever its version.
    static func isShowplan(_ columns: [ColumnMeta]) -> Bool {
        columns.map(\.name) == ["Microsoft SQL Server 2005 XML Showplan"]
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
