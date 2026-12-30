import BerryDriverKit

/// The tables that a statement reads or writes, as the list of the
/// connection has them.
public struct StatementTables: Sendable, Equatable {
    /// Each once, in the order of the statement.
    public private(set) var tables: [TableRef] = []
    /// What stands where a table could and is none of the list, as it is
    /// written: a view, a temporary table, a table of another database, or a
    /// name that several schemas have. Without the results that the statement
    /// names itself.
    public private(set) var unknown: [String] = []

    public init(in sql: String, among catalog: TableNames, driver: DriverID) {
        for statement in SQLLexer.lex(sql, driver: driver).statements {
            var parser = SourceParser(tokens: statement.tokens, source: sql)
            parser.parse()
            for source in parser.sources {
                guard case .object = source.kind else { continue }
                if let table = catalog.table(source.path) {
                    if !tables.contains(table) { tables.append(table) }
                } else {
                    let written = source.path.joined(separator: ".")
                    if !unknown.contains(written) { unknown.append(written) }
                }
            }
        }
    }
}

/// The tables of a connection by the names that a statement can call them.
public struct TableNames: Sendable {
    private let tables: [String: [SchemaObject]]
    let defaultSchema: String?
    /// The database of the connection where a name can begin with one. Nil
    /// also when it is not known.
    let database: String?
    /// Those of the tables, in lower case.
    let schemas: Set<String>
    /// PostgreSQL never takes `orders` for `Orders`. On the other engines that
    /// depends on the server, its file system or a collation.
    private let isExact: Bool

    /// - Parameter defaultSchema: the one that a name without a schema means
    ///   when several have it.
    public init(_ objects: [SchemaObject], defaultSchema: String?) {
        self.init(objects, kinds: [.table], defaultSchema: defaultSchema, database: nil, isExact: false)
    }

    /// With the schema that a name without one usually means on the engine.
    /// - Parameter database: the one the connection uses, which is the schema
    ///   on MySQL and MariaDB.
    public init(_ objects: [SchemaObject], driver: DriverID, database: String?) {
        self.init(objects, kinds: [.table], driver: driver, database: database)
    }

    /// Views too, for a text that can name either.
    public init(_ objects: [SchemaObject], kinds: Set<SchemaObjectKind>, driver: DriverID, database: String?) {
        let usual: String? = switch driver {
        case .postgres: "public"
        case .sqlserver: "dbo"
        case .mysql: database
        default: nil
        }
        self.init(
            objects, kinds: kinds, defaultSchema: usual, database: driver == .mysql ? nil : database, isExact: driver == .postgres
        )
    }

    private init(
        _ objects: [SchemaObject], kinds: Set<SchemaObjectKind>, defaultSchema: String?, database: String?, isExact: Bool
    ) {
        let objects = objects.filter { kinds.contains($0.kind) }
        tables = Dictionary(grouping: objects) { $0.name.lowercased() }
        schemas = Set(objects.compactMap { $0.database?.lowercased() })
        self.defaultSchema = defaultSchema
        self.database = database
        self.isExact = isExact
    }

    /// - Parameter path: the parts of a name, the one of the table last.
    func table(_ path: [String]) -> TableRef? {
        var found = named(path)
        // The exact spelling tells `Orders` from `orders`.
        for isWanted in [{ $0.name == path.last }, { $0.database == defaultSchema }] as [(SchemaObject) -> Bool] where found.count > 1 {
            let narrowed = found.filter(isWanted)
            if !narrowed.isEmpty { found = narrowed }
        }
        return found.count == 1 ? found[0].ref : nil
    }

    /// Every table that the name can mean. Unlike `table(_:)` it prefers no
    /// schema: which one counts can depend on who runs the statement.
    /// - Parameter path: as for `table(_:)`. On PostgreSQL a part without
    ///   quotes is in lower case already, as the server reads it.
    func candidates(_ path: [String]) -> [TableRef] {
        let found = named(path)
        let exact = found.filter { $0.name == path.last }
        if isExact { return exact.map(\.ref) }
        // Within one schema the exact spelling tells `Orders` from `orders`.
        let decided = Set(exact.map(\.database))
        return found.filter { $0.name == path.last || !decided.contains($0.database) }.map(\.ref)
    }

    private func named(_ path: [String]) -> [SchemaObject] {
        guard let name = path.last else { return [] }
        func isSame(_ one: String?, _ other: String) -> Bool { one?.lowercased() == other.lowercased() }
        var found = tables[name.lowercased()] ?? []
        if path.count > 1 {
            let schema = path[path.count - 2]
            // The one database of a SQLite file is called `main`.
            found = found.filter { isSame($0.database, schema) || $0.database == nil && isSame("main", schema) }
        }
        if path.count > 2 { found = found.filter { $0.catalog == nil || isSame($0.catalog, path[path.count - 3]) } }
        return found
    }
}
