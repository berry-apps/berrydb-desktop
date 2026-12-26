import BerryDriverKit

/// What the emitters and the diff have to know about a type that is written
/// as text.
package enum ColumnTypeRules {
    /// The first word, in lower case: `varchar` for `VARCHAR(50)`.
    static func base(_ type: String) -> String {
        CatalogToken.all(in: type).first.map { $0.name.lowercased() } ?? ""
    }

    package static func isCharacterType(_ type: String) -> Bool {
        [
            "char", "nchar", "varchar", "nvarchar", "character", "national", "bpchar", "text", "ntext", "tinytext", "mediumtext",
            "longtext", "enum", "set", "sysname", "name", "citext",
        ].contains(base(type))
    }

    /// The type names a collation or a character set of its own.
    static func namesCollation(_ type: String) -> Bool {
        // `character varying` begins with a word of CHARACTER SET.
        let words = CatalogToken.all(in: type).dropFirst()
        return words.contains { $0.isWord("COLLATE") || $0.isWord("CHARACTER") || $0.isWord("CHARSET") }
    }

    /// Whether PostgreSQL keeps every value of `old` as it is in `new`. The
    /// names are those of
    /// https://www.postgresql.org/docs/current/datatype.html.
    static func isWidening(from old: String, to new: String) -> Bool {
        let old = PostgresType(old), new = PostgresType(new)
        let integers = ["smallint", "integer", "bigint"]
        if let before = integers.firstIndex(of: old.name), let after = integers.firstIndex(of: new.name) {
            return before <= after && old.isPlain && new.isPlain
        }
        guard old.name == "varchar", old.isPlain, new.isPlain else { return old.isPlain && old == new }
        if new.name == "text" { return new.length == nil }
        guard new.name == "varchar" else { return false }
        guard let longest = new.length else { return true }
        guard let length = old.length else { return false }
        return length <= longest
    }

    /// PostgreSQL then writes the whole table again, which it does not for a
    /// longer `varchar` (https://www.postgresql.org/docs/current/sql-altertable.html).
    static func isWiderInteger(_ new: String, than old: String) -> Bool {
        let name = PostgresType(old).name
        return ["smallint", "integer"].contains(name) && PostgresType(new).name != name && isWidening(from: old, to: new)
    }

    /// PostgreSQL numbers the rows of a column of these types.
    static func isSerial(_ type: String) -> Bool {
        ["smallserial", "serial", "bigserial", "serial2", "serial4", "serial8"].contains(base(type))
    }

    /// Whether the type is one of PostgreSQL's own. Another one can be a
    /// domain, which may have a check.
    package static func isBuiltIn(_ type: String) -> Bool {
        let others: Set<String> = [
            "smallint", "integer", "bigint", "int", "int2", "int4", "int8", "real", "double", "float", "float4", "float8", "numeric",
            "decimal", "money", "boolean", "bool", "date", "time", "timetz", "timestamp", "timestamptz", "interval", "uuid", "json",
            "jsonb", "xml", "bytea", "bit", "varbit", "inet", "cidr", "macaddr", "text", "varchar", "character", "char", "bpchar",
            "macaddr8", "tsvector", "tsquery", "point", "line", "lseg", "box", "path", "polygon", "circle", "oid", "name", "jsonpath",
            "int4range", "int8range", "numrange", "tsrange", "tstzrange", "daterange", "pg_lsn",
        ]
        return others.contains(base(type)) || isSerial(type)
    }

    /// Whether InnoDB makes a column longer without writing its rows again:
    /// a longer VARCHAR whose length still takes as many bytes, one for up to
    /// 255 bytes and two above
    /// (https://dev.mysql.com/doc/refman/8.4/en/innodb-online-ddl-operations.html).
    /// A character has up to four bytes. Nil when that is not enough to tell,
    /// and for a list of values, which may only have got longer.
    static func isLongerInPlace(from old: String, to new: String) -> Bool? {
        let bases = [base(old), base(new)]
        if bases == ["enum", "enum"] || bases == ["set", "set"] { return nil }
        guard bases == ["varchar", "varchar"] else { return false }
        guard let before = PostgresType(old).length, let after = PostgresType(new).length else { return nil }
        if after < before { return false }
        return after * 4 <= 255 || before > 255 ? true : nil
    }

    private struct PostgresType: Equatable {
        let name: String
        let length: Int?
        /// Nothing follows the length, such as `[]`.
        let isPlain: Bool

        init(_ type: String) {
            var words = CatalogToken.all(in: type.lowercased()).map(\.text)
            if words.starts(with: ["character", "varying"]) { words.replaceSubrange(0..<2, with: ["varchar"]) }
            let first = words.first ?? ""
            name = ["int2": "smallint", "int": "integer", "int4": "integer", "int8": "bigint"][first] ?? first
            if words.count == 4, words[1] == "(", words[3] == ")" {
                length = Int(words[2])
                isPlain = length != nil
            } else {
                length = nil
                isPlain = words.count == 1
            }
        }
    }
}
