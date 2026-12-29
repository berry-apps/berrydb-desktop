import BerryDriverKit

/// What the `sql_mode` of a session keeps out of SHOW CREATE, without a word
/// from the server (`show_create_table_ex`, `store_key_options`,
/// `append_directory` and `show_create_view` in
/// https://github.com/MariaDB/server/blob/11.8/sql/sql_show.cc, and the same
/// file of MySQL 5.7 and 8.4). Each list has the modes that do it, all of
/// them, since the part stays away until the last is gone.
struct HidingModes: Equatable {
    /// AUTO_INCREMENT, ON UPDATE or INVISIBLE of a column.
    let ofColumns: [String]
    /// USING, KEY_BLOCK_SIZE, the comment and INVISIBLE of an index.
    let ofKeys: [String]
    /// These and the options of a table, such as its engine.
    let ofTables: [String]
    /// The definer and what else stands in front of the name of a view.
    let ofViews: [String]
    let quotesNamesAsANSI: Bool

    /// Each of these brings the NO_ modes along, so it is the first to name.
    private static let others = ["ORACLE", "MSSQL", "POSTGRESQL", "DB2", "MAXDB"]
    private static let ofFields = others + ["NO_FIELD_OPTIONS", "MYSQL323", "MYSQL40"]
    private static let all = ofFields + ["ANSI", "NO_KEY_OPTIONS", "NO_TABLE_OPTIONS", "NO_DIR_IN_CREATE"]

    /// `mode` is `@@sql_mode`, which lists the modes that a mode such as
    /// ORACLE stands for beside it. MariaDB leaves AUTO_INCREMENT and
    /// INVISIBLE of a column out in ANSI since 11.7.1. MySQL, and MariaDB
    /// before that, write them there.
    init(_ mode: String, hidesColumnsInANSI: Bool) {
        let modes = SQLModeMeaning.modes(in: mode)
        ofColumns = (Self.ofFields + (hidesColumnsInANSI ? ["ANSI"] : [])).filter(modes.contains)
        ofKeys = (Self.ofFields + ["ANSI", "NO_KEY_OPTIONS"]).filter(modes.contains)
        ofTables = Self.all.filter(modes.contains)
        ofViews = (Self.others + ["ANSI"]).filter(modes.contains)
        quotesNamesAsANSI = modes.contains("ANSI_QUOTES")
    }

    /// Those that keep something out of the definition of such an object. A
    /// routine and a trigger are shown whole in every mode.
    func of(_ kind: SchemaObjectKind) -> [String] {
        switch kind {
        case .table: ofTables
        case .view: ofViews
        case .function, .procedure, .trigger, .index: []
        }
    }

    /// The word that a part can be missing in `sql`, in front of it, or `sql`
    /// alone where it is whole.
    func marking(_ sql: String, _ kind: SchemaObjectKind) -> String {
        let modes = of(kind)
        return modes.isEmpty ? sql : "-- \(DriverError.partsLeftOut(by: modes, such: example(kind)))\n" + sql
    }

    /// A file without the parts would make other objects than these, so there
    /// is none. Nil where nothing is hidden.
    func refusal(_ kind: SchemaObjectKind) -> DriverError? {
        let modes = of(kind)
        return modes.isEmpty ? nil : .definitionsNotWhole(by: modes, such: example(kind))
    }

    /// Something that one of the modes really hides.
    private func example(_ kind: SchemaObjectKind) -> HiddenPart {
        if kind == .view { return .definer }
        func has(_ modes: [String]) -> Bool { ofTables.contains(where: modes.contains) }
        if has(Self.others + ["ANSI", "NO_TABLE_OPTIONS"]) { return .engine }
        if has(["NO_FIELD_OPTIONS"]) { return .autoIncrement }
        if has(["MYSQL323", "MYSQL40"]) { return .onUpdate }
        return has(["NO_KEY_OPTIONS"]) ? .keyBlockSize : .dataDirectory
    }

    /// `mode` without the modes that hide something. ANSI and the modes of
    /// other servers go with what they set for names, operators and types
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sql-mode-combo,
    /// https://mariadb.com/kb/en/sql-mode/), so names are in backticks then.
    /// ANSI_QUOTES alone hides nothing and stays.
    static func takenOut(of mode: String) -> String {
        let modes = mode.uppercased().split(separator: ",").map(String.init)
        var unwanted = Set(all)
        if !Set(others + ["ANSI"]).isDisjoint(with: modes) {
            unwanted.formUnion(["REAL_AS_FLOAT", "PIPES_AS_CONCAT", "ANSI_QUOTES", "IGNORE_SPACE"])
        }
        return modes.filter { !unwanted.contains($0) }.joined(separator: ",")
    }
}
