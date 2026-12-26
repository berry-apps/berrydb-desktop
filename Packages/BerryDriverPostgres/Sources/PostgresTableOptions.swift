extension PostgresIntrospector {
    /// The options of a view, which its query does not show, and what a table
    /// is declared with. The others of a table and those of a materialized
    /// view say how it is stored.
    ///
    /// The server keeps a flag as it was typed, and reads every beginning of
    /// `false`, `no` and `off` as one that is not set
    /// (https://www.postgresql.org/docs/current/datatype-boolean.html).
    static func options(of relation: PostgresCatalog.Relation) -> [String] {
        guard relation.kind == "v" else {
            // It is listed as a view and is made by another statement.
            guard relation.isTable else { return relation.kind == "m" ? ["MATERIALIZED"] : [] }
            return [
                relation.isUnlogged ? "UNLOGGED" : nil, relation.hasRowSecurity ? "ROW LEVEL SECURITY" : nil,
                relation.forcesRowSecurity ? "FORCE ROW LEVEL SECURITY" : nil, relation.partitionKey.map { "PARTITION BY \($0)" },
            ].compactMap { $0 }
        }
        let off: Set<String> = ["0", "f", "fa", "fal", "fals", "false", "n", "no", "of", "off"]
        return relation.options.compactMap { option -> String? in
            let parts = option.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return option }
            let value = parts[1].lowercased()
            guard parts[0] == "security_barrier" || parts[0] == "security_invoker" else { return "\(parts[0])=\(value)" }
            return off.contains(value) ? nil : "\(parts[0])=true"
        }.sorted()
    }
}
