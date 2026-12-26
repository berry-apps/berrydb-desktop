import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer

extension DriverID {
    /// The dialect of the engine, for statements that are only compared.
    var testDialect: any SQLDialect {
        switch self {
        case .postgres: PostgresDialect()
        case .mysql: MySQLDialect()
        case .sqlserver: SQLServerDialect()
        default: SQLiteDialect()
        }
    }
}
