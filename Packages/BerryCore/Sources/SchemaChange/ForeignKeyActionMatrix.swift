import BerryDriverKit

/// The foreign key actions the designers offer on each engine: those the
/// server carries out, which are not always those it accepts.
public enum ForeignKeyActionMatrix {
    public static func actions(for driver: DriverID) -> [ForeignKeyAction] {
        switch driver {
        case .sqlserver:
            // T-SQL has no RESTRICT
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-table-transact-sql);
            // SQL Server 2022 answers it with a syntax error.
            [.noAction, .cascade, .setNull, .setDefault]
        case .mysql:
            // InnoDB takes SET DEFAULT and does not set the default. MySQL
            // 8.4, 9.7 and 26.10 store it and refuse to delete the referenced
            // row, as with NO ACTION; MariaDB 11.8 and 13.1 store RESTRICT.
            [.noAction, .cascade, .setNull, .restrict]
        case .postgres, .sqlite, .libsql:
            [.noAction, .cascade, .setNull, .restrict, .setDefault]
        case .dynamodb, .redis, .mongodb, .qdrant, .elasticsearch:
            []
        }
    }

    /// What a picker lists for a key that has `current` now. An action the
    /// engine is not offered stays listed while a key has it, and so does
    /// one that is not known.
    public static func choices(for driver: DriverID, current: ForeignKeyAction?) -> [ForeignKeyAction?] {
        let offered: [ForeignKeyAction?] = actions(for: driver)
        if offered.contains(current) { return offered }
        guard let current else { return [nil] + offered }
        return offered + [current]
    }
}
