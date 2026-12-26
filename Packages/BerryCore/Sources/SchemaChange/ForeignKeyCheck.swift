import BerryDriverKit

/// Why a server would refuse a foreign key, as far as the designs of the two
/// tables tell before anything is sent.
public enum ForeignKeyProblem: Sendable, Hashable {
    /// A column is not chosen yet.
    case incomplete
    /// The table with the key has no such column.
    case columnMissing(String)
    /// The referenced table has none.
    case referencedColumnMissing(String)
    case typesDiffer(column: String, type: String, referencedColumn: String, referencedType: String)
    /// No primary key and no unique index is on exactly these columns.
    case targetNotUnique([String])
    /// One of the rules empties a column that cannot be NULL.
    case emptiesRequiredColumn(String)
}

extension ForeignKeyDesign {
    /// What keeps this key of `table` from referring to `parent`. Empty where
    /// the designs do not tell: the server has the last word then.
    public func problems(in table: TableDesign, referencing parent: TableDesign, driver: DriverID) -> [ForeignKeyProblem] {
        guard !pairs.isEmpty, pairs.allSatisfy({ !$0.column.isBlank && !$0.referencedColumn.isBlank }) else { return [.incomplete] }
        var problems: [ForeignKeyProblem] = []
        for pair in pairs {
            let own = table.columns.first { $0.name == pair.column }
            let other = parent.columns.first { $0.name == pair.referencedColumn }
            if own == nil { problems.append(.columnMissing(pair.column)) }
            if other == nil { problems.append(.referencedColumnMissing(pair.referencedColumn)) }
            guard let own, let other else { continue }
            if ColumnTypeRules.canJoin(own.type, other.type, driver: driver) == false {
                problems.append(.typesDiffer(
                    column: own.name, type: own.type, referencedColumn: other.name, referencedType: other.type
                ))
            }
            if emptiesColumns, driver == .mysql || driver == .sqlserver, own.isPrimaryKey || !own.isNullable {
                problems.append(.emptiesRequiredColumn(own.name))
            }
        }
        let columns = pairs.map(\.referencedColumn)
        if !problems.contains(where: { if case .referencedColumnMissing = $0 { true } else { false } }),
           parent.isUnique(columns, driver: driver) == false {
            problems.append(.targetNotUnique(columns))
        }
        return problems
    }

    /// MySQL and SQL Server refuse such a key when it is made
    /// (https://dev.mysql.com/doc/refman/8.4/en/create-table-foreign-keys.html,
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/create-table-transact-sql).
    /// PostgreSQL makes it and refuses the change that would empty the column.
    private var emptiesColumns: Bool { onDelete == .setNull || onUpdate == .setNull }
}

extension TableDesign {
    /// Whether a foreign key can refer to these columns: every engine wants a
    /// primary key or a unique index on them. Nil where that is not known.
    func isUnique(_ columns: [String], driver: DriverID) -> Bool? {
        let wanted = Set(columns)
        let primary = Set(self.columns.filter(\.isPrimaryKey).map(\.name))
        if !primary.isEmpty, primary == wanted { return true }
        let same = indexes.filter { Set($0.columns) == wanted }
        if same.contains(where: { $0.isUnique && $0.extras?.isEmpty == true }) { return true }
        // The server did not say all about it.
        if same.contains(where: { $0.isUnique && $0.extras == nil }) { return nil }
        // InnoDB takes any index that begins with the columns, unless
        // `restrict_fk_on_non_standard_key` is on
        // (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_restrict_fk_on_non_standard_key).
        if driver == .mysql, indexes.contains(where: { Array($0.columns.prefix(columns.count)) == columns }) { return nil }
        return false
    }
}

extension ColumnTypeRules {
    /// Whether a foreign key can join columns of these two types. Nil for a
    /// type that is not known here, such as one that somebody defined.
    static func canJoin(_ type: String, _ other: String, driver: DriverID) -> Bool? {
        let (one, two) = (words(type), words(other))
        if one == two { return true }
        guard !one.contains("["), !two.contains("[") else { return nil }
        switch driver {
        case .postgres:
            // Types that have an equality operator in common
            // (https://www.postgresql.org/docs/current/sql-createtable.html).
            guard let family = postgresFamily(one), let otherFamily = postgresFamily(two) else { return nil }
            return family == otherFamily
        case .mysql:
            // The size and the sign of integers have to be the same, and the
            // length of a text need not be
            // (https://dev.mysql.com/doc/refman/8.4/en/create-table-foreign-keys.html).
            guard let family = mysqlFamily(one), let otherFamily = mysqlFamily(two) else { return nil }
            return family == otherFamily
        case .sqlserver:
            // The type, and for a text its length
            // (https://learn.microsoft.com/en-us/sql/relational-databases/tables/create-foreign-key-relationships).
            guard let base = one.first, let otherBase = two.first else { return nil }
            guard sqlServerTypes.contains(base), sqlServerTypes.contains(otherBase) else { return nil }
            // Two names for one type.
            if Set([base, otherBase]) == ["decimal", "numeric"] { return nil }
            return false
        case .sqlite, .libsql, .dynamodb, .redis, .mongodb, .qdrant, .elasticsearch:
            return nil
        }
    }

    /// In lower case, and with one name for types that have several.
    private static func words(_ type: String) -> [String] {
        var words = CatalogToken.all(in: type.lowercased()).map(\.text)
        guard let first = words.first else { return [] }
        words[0] = ["integer": "int", "int4": "int", "dec": "decimal", "bool": "boolean"][first] ?? first
        return words
    }

    private static func postgresFamily(_ words: [String]) -> String? {
        switch words.first ?? "" {
        case "smallint", "int", "bigint", "int2", "int8", "serial", "bigserial", "smallserial", "numeric", "decimal", "real", "double",
             "float4", "float8", "float": "number"
        case "text", "varchar", "char", "character", "bpchar": "text"
        case "date", "timestamp", "timestamptz": "date"
        case "uuid": "uuid"
        case "boolean": "boolean"
        case "bytea": "bytea"
        case "time", "timetz": "time"
        case "interval": "interval"
        case "money": "money"
        case "inet", "cidr": "inet"
        default: nil
        }
    }

    private static func mysqlFamily(_ words: [String]) -> String? {
        let base = words.first ?? ""
        let sign = words.contains("unsigned") ? " unsigned" : ""
        switch base {
        // The number in parentheses is a display width.
        case "tinyint", "smallint", "mediumint", "int", "bigint": return base + sign
        case "boolean": return "tinyint"
        case "char", "varchar": return "text"
        case "binary", "varbinary": return "binary"
        case "date", "datetime", "timestamp", "time", "year": return base
        default: return nil
        }
    }

    private static let sqlServerTypes: Set<String> = [
        "bit", "tinyint", "smallint", "int", "bigint", "decimal", "numeric", "money", "smallmoney", "float", "real", "date", "datetime",
        "datetime2", "smalldatetime", "datetimeoffset", "time", "char", "varchar", "nchar", "nvarchar", "binary", "varbinary",
        "uniqueidentifier",
    ]
}
