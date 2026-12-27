/// Driver identifier — adding a new DBMS = adding a case + a new driver package,
/// with no changes to core/UI.
///
/// Shared across both driver families: `.dynamodb` goes
/// through `DatabaseDriver`/`DriverRegistry` (PartiQL dialect); `.mongodb`/`.qdrant`
/// go through the sibling `DataSourceDriver`/`DataSourceRegistry` (BerryDataSourceKit)
/// one enum keeps `ConnectionConfig`/ persistence/connection sheet unified
/// instead of duplicating that plumbing per family.
public enum DriverID: String, Sendable, Hashable, CaseIterable {
    case sqlite
    case libsql
    case postgres
    case mysql
    case redis
    case sqlserver
    case dynamodb
    case mongodb
    case qdrant
    case elasticsearch

    /// Whether there is a server with TLS to recognise, which the "Automatic"
    /// setting does. The address of a libSQL database decides about TLS.
    public var recognisesServers: Bool { self != .sqlite && self != .libsql }

    /// The port a server of this kind usually listens on, 0 for a file.
    public var defaultPort: Int {
        switch self {
        case .postgres: 5432
        case .mysql: 3306
        case .redis: 6379
        case .sqlserver: 1433
        case .mongodb: 27017
        case .qdrant: 6333
        case .elasticsearch: 9200
        case .dynamodb, .libsql: 443
        case .sqlite: 0
        }
    }
}

/// Driver capabilities — the UI reads these to show/hide features; never
/// if-else on the DBMS name.
public struct Capabilities: Sendable {
    public let transactions: Bool
    public let cancelQuery: Bool
    public let multipleDatabases: Bool
    public let schemas: Bool
    public let explain: Bool
    public let processList: Bool
    public let serverSideCursor: Bool
    public let keyValueBrowser: Bool
 /// Whether this driver can list/create/edit database users
 /// Gate is two-part, same shape as `processList`:
    /// `capabilities.userManagement && dialect is any AccountReading`.
    public let userManagement: Bool

    public init(
        transactions: Bool = false,
        cancelQuery: Bool = false,
        multipleDatabases: Bool = false,
        schemas: Bool = false,
        explain: Bool = false,
        processList: Bool = false,
        serverSideCursor: Bool = false,
        keyValueBrowser: Bool = false,
        userManagement: Bool = false
    ) {
        self.transactions = transactions
        self.cancelQuery = cancelQuery
        self.multipleDatabases = multipleDatabases
        self.schemas = schemas
        self.explain = explain
        self.processList = processList
        self.serverSideCursor = serverSideCursor
        self.keyValueBrowser = keyValueBrowser
        self.userManagement = userManagement
    }
}
