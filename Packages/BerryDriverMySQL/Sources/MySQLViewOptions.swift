extension MySQLIntrospector {
    /// The query of a view is given without WITH CHECK OPTION
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-views-table.html).
    /// Both columns are filled for every account that sees the view
    /// (`sql/dd/impl/system_views/views.cc` of MySQL 8.4 and
    /// `get_schema_views_record` in `sql/sql_show.cc` of MariaDB 11.8).
    static func viewOptions(check: String?, security: String?) -> [String] {
        var options: [String] = []
        if security?.uppercased() == "INVOKER" { options.append("SQL SECURITY INVOKER") }
        if let check = check?.uppercased(), !check.isEmpty, check != "NONE" { options.append("WITH \(check) CHECK OPTION") }
        return options
    }
}
