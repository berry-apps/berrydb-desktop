import BerryCredentials
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryStore
import Foundation
import os

@testable import BerryCore
@testable import BerryUI

/// A MySQL or PostgreSQL server in memory that keeps each schema statement that ran, as the
/// real one does. A test says what its tables are after each of them, and
/// which one fails.
actor SteppedServer: DatabaseSwitching, TransactionStateReporting {
    struct Failure: Sendable {
        /// Counted from 1.
        let statement: Int
        var error: any Error = DriverError.queryFailed(message: "refused by the test", code: nil)
        /// The statement is applied, and the answer did not come.
        var isApplied = false
        /// No table can be read from then on.
        var endsReadings = false
    }

    nonisolated let id = UUID()
    nonisolated let objectNamesCarryDatabase = true
    /// The tables at first, and after each statement.
    private let steps: [[TableDetail]]
    private let keys: [ForeignKeyConstraint]
    /// The checks of its tables by their names, at first and after each
    /// statement. Nil for a server that does not tell them.
    fileprivate nonisolated let checks: [[String: [TableCheck]]]?
    private nonisolated let driver: DriverID
    /// The indexes whose build did not end, by their names.
    fileprivate nonisolated let incompleteIndexes: Set<String>
    private var failure: Failure?
    private(set) var sent: [String] = []
    private var applied = 0
    private var refusesReadings = false
    private var lastReadableStatement: Int?
    private var isHolding = false
    private var isHoldingStatements = false
    private var held: [CheckedContinuation<Void, Never>] = []

    init(
        _ steps: [[TableDetail]], keys: [ForeignKeyConstraint] = [], checks: [[String: [TableCheck]]]? = nil, failure: Failure? = nil,
        driver: DriverID = .mysql, incompleteIndexes: Set<String> = []
    ) {
        self.steps = steps
        self.keys = keys
        self.checks = checks
        self.failure = failure
        self.driver = driver
        self.incompleteIndexes = incompleteIndexes
        let (name, server) = (id.uuidString, self)
        Self.servers.withLock { $0[name] = server }
    }

    /// A driver has no arguments, so it finds its server by the name of the
    /// configuration.
    private static let servers = OSAllocatedUnfairLock<[String: SteppedServer]>(initialState: [:])

    fileprivate static func named(_ name: String) -> SteppedServer? { servers.withLock { $0[name] } }

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    try await self.run(sql)
                    if sql == OnlineSchemaChange.mysql.waitQuery { continuation.yield(.rows([[.int(50)]])) }
                    if sql == OnlineSchemaChange.postgres.waitQuery { continuation.yield(.rows([[.text("0")]])) }
                    let isAsked = sql.contains("indisvalid") && self.incompleteIndexes.contains { sql.contains("'\($0)'") }
                    if isAsked { continuation.yield(.rows([[.bool(false)]])) }
                    continuation.yield(.complete(QueryStats(rowsAffected: 0, duration: .zero)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    nonisolated func execute(_ sql: String, in database: String) -> AsyncThrowingStream<ResultEvent, Error> { execute(sql) }

    private func run(_ sql: String) async throws {
        guard ["ALTER ", "CREATE ", "DROP "].contains(where: sql.hasPrefix) else { return }
        sent.append(sql)
        let number = sent.count
        if isHoldingStatements { await withCheckedContinuation { held.append($0) } }
        if number == lastReadableStatement { refusesReadings = true }
        guard let failure, number == failure.statement else {
            applied += 1
            return
        }
        if failure.isApplied { applied += 1 }
        if failure.endsReadings { refusesReadings = true }
        throw failure.error
    }

    func answerReadings() { refusesReadings = false }

    /// No table can be read once this statement, counted from 1, was sent.
    func endReadings(at statement: Int) { lastReadableStatement = statement }

    /// Gives no answer about a table until `release()`.
    func hold() { isHolding = true }

    /// Gives no answer to a schema statement until `release()`.
    func holdStatements() { isHoldingStatements = true }

    func release() {
        (isHolding, isHoldingStatements) = (false, false)
        for reading in held { reading.resume() }
        held = []
    }

    fileprivate func pass() async {
        guard isHolding else { return }
        await withCheckedContinuation { held.append($0) }
    }

    /// Another person changes the tables: they are those of a later step.
    func moveOn() { applied += 1 }

    fileprivate func tables() throws -> [TableDetail] {
        if refusesReadings { throw DriverError.connectionLost("lost by the test") }
        return steps[min(applied, steps.count - 1)]
    }

    fileprivate func checks(of table: TableRef) throws -> [TableCheck] {
        if refusesReadings { throw DriverError.connectionLost("lost by the test") }
        guard let checks else { return [] }
        return checks[min(applied, checks.count - 1)][table.name] ?? []
    }

    fileprivate func constraints(_ reach: ForeignKeyReach) throws -> [ForeignKeyConstraint] {
        let names = Set(try tables().map(\.ref))
        return keys.filter { key in
            guard names.contains(key.source) else { return false }
            return switch reach {
            case .touching(let tables): tables.contains(key.source) || tables.contains(key.target)
            case .from(let tables): tables.contains(key.source)
            case .inScope: true
            }
        }
    }

    nonisolated var introspector: any Introspector {
        let plain = SteppedIntrospector(server: self)
        return checks == nil && incompleteIndexes.isEmpty ? plain : CheckedIntrospector(plain: plain)
    }
    nonisolated func introspector(in database: String) -> any Introspector { introspector }
    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) {}
    func currentDatabase() -> String? { "shop" }
    func isSameDatabase(_ name: String, _ other: String) -> Bool { name == other }
    func serverTransactionState() -> ServerTransactionState { .none }
    func ping() -> Bool { true }
    func close() {}

    // MARK: Workspaces

    /// A workspace that is connected to this server and has listed it.
    @MainActor
    func workspace() async throws -> WorkspaceViewModel {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.intelligenceEntitled = false
        let dialect: any SQLDialect = driver == .postgres ? PostgresDialect() : MySQLDialect()
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: id.uuidString, database: "shop"),
            connection: self, capabilities: MySQLDriver.capabilities, dialect: dialect, driverDisplayName: "Stepped",
            tunnel: nil, recordHistory: false
        )
        Self.read(for: vm)
        vm.session = session
        vm.catalog = SchemaCatalog(session: session)
        try await vm.refreshObjects()
        return vm
    }

    /// What plans and diagrams read comes from the server in memory too.
    @MainActor
    private static func read(for vm: WorkspaceViewModel) {
        vm.diagramConnections = MetadataConnections(purpose: .diagram, driverType: { _ in SteppedDriver.self })
        vm.diagramReader = DiagramReader(connections: vm.diagramConnections, limit: .seconds(600))
    }

    /// A workspace with a saved connection to this server, for which names can
    /// be kept.
    @MainActor
    func savedWorkspace() async throws -> WorkspaceViewModel {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.intelligenceEntitled = false
        vm.secretReader = { _, _ in nil }
        Self.read(for: vm)
        vm.connectionManager = ConnectionManager(driverType: { _ in SteppedDriver.self })
        vm.metadataConnections = MetadataConnections(driverType: { _ in SteppedDriver.self })
        vm.objectConnections = ObjectConnections(
            reads: MetadataConnections(driverType: { _ in SteppedDriver.self }), counts: MetadataConnections(driverType: { _ in SteppedDriver.self })
        )
        // Nothing listens on port 1, should anything try it.
        let profile = ConnectionProfile(
            driverID: SteppedDriver.id.rawValue, name: id.uuidString, host: "127.0.0.1", port: 1, username: "app", database: "shop"
        )
        vm.save(profile: profile, secrets: ConnectionSecrets())
        await vm.connect(profile: profile)
        guard vm.session != nil else { throw DriverError.notConnected }
        return vm
    }

    static func table(_ name: String, _ columns: [String] = []) -> TableDetail {
        DiagramServer.table(name, schema: "shop", columns: ["id"] + columns)
    }
}

private struct SteppedDriver: DatabaseDriver {
    static let id = MySQLDriver.id
    static let displayName = "Stepped"
    static let capabilities = MySQLDriver.capabilities
    static let dialect = MySQLDriver.dialect

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let server = SteppedServer.named(config.name) else { throw DriverError.notConnected }
        return server
    }
}

private struct SteppedIntrospector: Introspector {
    let server: SteppedServer

    func databases() async throws -> [DatabaseInfo] { [] }

    func objects(in database: String?) async throws -> [SchemaObject] {
        try await server.tables().map { SchemaObject(kind: .table, name: $0.ref.name, database: $0.ref.database) }
    }

    /// Without columns for a table that is not there.
    func tableDetail(_ ref: TableRef) async throws -> TableDetail {
        await server.pass()
        let known = try await server.tables().first { $0.ref.name == ref.name && $0.ref.database == ref.database }
        return known ?? TableDetail(ref: ref, columns: [], indexes: [], foreignKeys: [])
    }

    func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] { try await server.constraints(reach) }
    func tableStats(_ ref: TableRef) async throws -> TableStats { throw DriverError.unsupported("not scripted") }
    func ddl(of object: SchemaObject) async throws -> String { throw DriverError.unsupported("not scripted") }
}

/// Also tells the checks, and which indexes are incomplete.
private struct CheckedIntrospector: TableCheckReading {
    let plain: SteppedIntrospector

    var hasUniqueConstraints: Bool { false }

    func rulesWithoutKeys(of refs: [TableRef]) async throws -> [TableRef: TableRules] {
        var found: [TableRef: TableRules] = [:]
        for ref in refs {
            var rules = TableRules()
            rules.indexes = try await plain.tableDetail(ref).indexes.map { index in
                var rule = TableRules.Index(name: index.name, method: nil, isUnique: index.isUnique)
                if plain.server.incompleteIndexes.contains(index.name) { rule.isValid = false }
                return rule
            }
            found[ref] = rules
        }
        return found
    }

    func checks(of table: TableRef, in rules: TableRules) async throws -> [TableCheck]? { try await plain.server.checks(of: table) }

    func databases() async throws -> [DatabaseInfo] { try await plain.databases() }
    func objects(in database: String?) async throws -> [SchemaObject] { try await plain.objects(in: database) }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail { try await plain.tableDetail(ref) }
    func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
        try await plain.foreignKeyConstraints(reach)
    }
    func tableStats(_ ref: TableRef) async throws -> TableStats { try await plain.tableStats(ref) }
    func ddl(of object: SchemaObject) async throws -> String { try await plain.ddl(of: object) }
}
