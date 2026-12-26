import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Synchronization

@testable import BerryCore

/// A PostgreSQL catalog from a script, for the Users screen, and a pool
/// that opens connections to it instead of to a server.
enum UserAccessCatalog {
    private static let grantColumns = ["level", "db", "schema", "name", "col", "holder", "owned", "grantable", "privileges"]

    static let postgres: [RecordedConnection.Reply] = [
        .rows("AS reader", columns: ["reader", "database", "version"], rows: [[.text("postgres"), .text("shop"), .text("170000")]]),
        .rows("rolsuper", columns: ["name", "superuser", "can_login", "is_system"], rows: [
            [.text("app"), .bool(false), .bool(true), .bool(false)], [.text("pg_monitor"), .bool(false), .bool(false), .bool(true)],
            [.text("postgres"), .bool(true), .bool(true), .bool(false)], [.text("staff"), .bool(false), .bool(false), .bool(false)],
        ]),
        .rows("pg_auth_members", columns: ["member", "role", "active"], rows: [[.text("app"), .text("staff"), .bool(true)]]),
        .rows("aclexplode", columns: grantColumns, rows: [
            grant("database", holder: nil, "CONNECT,TEMPORARY"), grant("schema", "sales", holder: "staff", "USAGE"),
            grant("table", "sales", "orders", holder: "staff", "SELECT"),
            grant("table", "sales", "orders", holder: "app", "INSERT,UPDATE", isGrantable: true),
            grant("column", "sales", "customers", "email", holder: "app", "SELECT"),
            grant("table", "finance", "a_table_with_a_rather_long_name_for_a_narrow_pane", holder: "app", "SELECT"),
        ]),
    ]

    private static func grant(
        _ level: String, _ schema: String? = nil, _ name: String? = nil, _ column: String? = nil, holder: String?, _ privileges: String,
        isGrantable: Bool = false
    ) -> [BerryValue] {
        func value(_ text: String?) -> BerryValue { text.map { .text($0) } ?? .null }
        return [
            .text(level), .text("shop"), value(schema), value(name), value(column), value(holder), .bool(false), .bool(isGrantable),
            .text(privileges),
        ]
    }

    /// A pool that opens `connection` for sessions whose configuration has
    /// the name `name`.
    static func connections(to connection: RecordedConnection, named name: String) -> MetadataConnections {
        ScriptedCatalogDriver.byName.withLock { $0[name] = connection }
        return MetadataConnections(purpose: .monitor, driverType: { _ in ScriptedCatalogDriver.self })
    }

    /// A name of its own for each test, so that suites that run at the same
    /// time do not get each other's connection.
    static func config(database: String = "shop") -> ConnectionConfig {
        ConnectionConfig(driver: .postgres, name: "Shop \(UUID().uuidString)", database: database)
    }
}

/// A driver is a type, so the connections it answers with are in a variable of
/// the process.
struct ScriptedCatalogDriver: DatabaseDriver {
    static let byName = Mutex<[String: RecordedConnection]>([:])
    static let id = DriverID.postgres
    static let displayName = "Scripted"
    static let capabilities = Capabilities()
    static let dialect: any SQLDialect = PostgresDialect()

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let connection = Self.byName.withLock({ $0[config.name] }) else { throw DriverError.notConnected }
        return connection
    }
}
