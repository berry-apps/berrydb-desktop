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
    private let defaultSchema: String?

    /// - Parameter defaultSchema: the one that a name without a schema means
    ///   when several have it.
    public init(_ objects: [SchemaObject], defaultSchema: String?) {
        tables = Dictionary(grouping: objects.filter { $0.kind == .table }) { $0.name.lowercased() }
        self.defaultSchema = defaultSchema
    }

    /// With the schema that a name without one usually means on the engine.
    /// - Parameter database: the one the connection uses, which is the schema
    ///   on MySQL and MariaDB.
    public init(_ objects: [SchemaObject], driver: DriverID, database: String?) {
        let usual: String? = switch driver {
        case .postgres: "public"
        case .sqlserver: "dbo"
        case .mysql: database
        default: nil
        }
        self.init(objects, defaultSchema: usual)
    }

    /// - Parameter path: the parts of a name, the one of the table last.
    func table(_ path: [String]) -> TableRef? {
        guard let name = path.last else { return nil }
        func isSame(_ one: String?, _ other: String) -> Bool { one?.lowercased() == other.lowercased() }
        var found = tables[name.lowercased()] ?? []
        if path.count > 1 {
            let schema = path[path.count - 2]
            // The one database of a SQLite file is called `main`.
            found = found.filter { isSame($0.database, schema) || $0.database == nil && isSame("main", schema) }
        }
        if path.count > 2 { found = found.filter { $0.catalog == nil || isSame($0.catalog, path[path.count - 3]) } }
        // The exact spelling tells `Orders` from `orders`.
        for isWanted in [{ $0.name == name }, { $0.database == defaultSchema }] as [(SchemaObject) -> Bool] where found.count > 1 {
            let narrowed = found.filter(isWanted)
            if !narrowed.isEmpty { found = narrowed }
        }
        return found.count == 1 ? found[0].ref : nil
    }
}
