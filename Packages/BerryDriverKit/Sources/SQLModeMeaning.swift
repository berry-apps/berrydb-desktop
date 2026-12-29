/// What an `sql_mode` makes of a definition that MySQL or MariaDB showed in
/// another one. The server that shows a definition writes the names of types
/// and functions for the mode it is in then.
package enum SQLModeMeaning {
    /// The functions that MariaDB replaces in ORACLE: `func_array_oracle_overrides` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/item_create.cc and the
    /// `make_item_func_` functions of `Schema_oracle` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_schema.cc.
    private static let functionsOfOracle: Set<String> = [
        "CONCAT", "DECODE", "LENGTH", "LPAD", "LTRIM", "REGEXP_REPLACE", "REPLACE", "RPAD", "RTRIM", "SUBSTR", "SUBSTRING", "TRIM",
    ]

    /// `mode` is `@@sql_mode`.
    package static func modes(in mode: String) -> Set<String> {
        Set(mode.uppercased().split(separator: ",").map(String.init))
    }

    /// The mode among `modes` in which a statement with these parts makes
    /// something else of them. Nil for none.
    ///
    /// - Parameters:
    ///   - type: of a column, as the server shows it.
    ///   - expressions: defaults, conditions and the like, as SQL.
    package static func changing(type: String? = nil, _ expressions: [String], in modes: Set<String>) -> String? {
        if let type, let found = mode(replacing: type, in: modes) { return found }
        let isOracle = modes.contains("ORACLE"), hasNoEmptyString = modes.contains("EMPTY_STRING_IS_NULL")
        guard isOracle || hasNoEmptyString else { return nil }
        for expression in expressions {
            let tokens = CatalogToken.all(in: expression, readsBackslashes: true)
            // https://mariadb.com/kb/en/sql-mode/
            if hasNoEmptyString, tokens.contains(where: { $0.kind == .string && $0.text == "''" }) { return "EMPTY_STRING_IS_NULL" }
            if isOracle, tokens.indices.contains(where: { callsFunctionOfOracle(tokens, at: $0) }) { return "ORACLE" }
        }
        return nil
    }

    /// A `date` is a `datetime` and a `blob` a `longblob` in ORACLE, and a
    /// `timestamp` is a `datetime` in MAXDB (`map_data_type` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_schema.cc and
    /// `BLOB_ORACLE_SYM` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_yacc.yy).
    private static func mode(replacing type: String, in modes: Set<String>) -> String? {
        switch type.prefix(while: \.isLetter).lowercased() {
        case "date", "blob": modes.contains("ORACLE") ? "ORACLE" : nil
        case "timestamp": modes.contains("MAXDB") && !modes.contains("ORACLE") ? "MAXDB" : nil
        default: nil
        }
    }

    /// With a schema in front, as in `mariadb_schema.concat(`, the function is
    /// the same in every mode (`print_sql_mode_qualified_name` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/item_func.h).
    private static func callsFunctionOfOracle(_ tokens: [CatalogToken], at index: Int) -> Bool {
        let token = tokens[index]
        guard token.kind == .word, functionsOfOracle.contains(token.text.uppercased()) else { return false }
        return tokens.dropFirst(index + 1).first?.text == "(" && (index == 0 || tokens[index - 1].text != ".")
    }
}
