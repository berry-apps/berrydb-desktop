import BerryDriverBootstrap
import BerryDriverKit
import Testing
@testable import BerryAppShell

struct DriverRegistrationTests {
    @Test
    func appCompositionRegistersTheExactDriverFamilies() {
        var sql: [String] = []
        var dataSource: [String] = []
        var keyValue: [String] = []
        let registrar = BerryDriverRegistrar(
            registerSQL: { sql.append($0.id.rawValue) },
            registerDataSource: { dataSource.append($0.id.rawValue) },
            registerKeyValue: { keyValue.append($0.id.rawValue) }
        )

        let registered = BerryDBAppComposition.registerDrivers(using: registrar)

        #expect(sql == ["sqlite", "libsql", "postgres", "mysql", "dynamodb", "sqlserver"])
        #expect(dataSource == ["qdrant", "mongodb", "elasticsearch"])
        #expect(keyValue == ["redis"])
        #expect(registered.sql.map(\.rawValue) == sql)
        #expect(registered.dataSource.map(\.rawValue) == dataSource)
        #expect(registered.keyValue.map(\.rawValue) == keyValue)
    }

    /// A grid edit compares with what was read where the dialect has
    /// transactions, and looks at the changed rows where the session has
    /// them. A driver where the two differ would lose a refused edit.
    @Test
    func driversAndTheirDialectsAgreeOnTransactions() {
        var drivers: [any DatabaseDriver.Type] = []
        let registrar = BerryDriverRegistrar(
            registerSQL: { drivers.append($0) }, registerDataSource: { _ in }, registerKeyValue: { _ in }
        )
        _ = BerryDBAppComposition.registerDrivers(using: registrar)
        for driver in drivers {
            #expect(driver.capabilities.transactions == (driver.dialect.transactions.support == .sql), "\(driver.id)")
        }
    }
}
