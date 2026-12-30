import AppKit
import BerryDriverKit
import BerryDriverTestKit
import Testing

@testable import BerryCore
@testable import BerryDiagram
@testable import BerryUI

/// A server in memory for tests of diagrams. It holds tables with their keys
/// in one or more databases, records every call on every connection, and can
/// leave a call without an answer, also after the caller asked to cancel it.
final class DiagramServer: @unchecked Sendable {
    enum Call: Sendable, Equatable {
        case connect
        case setDatabase(String)
        case names(SchemaScope, database: String)
        case keys(ForeignKeyReach, database: String)
        case details([TableRef], database: String)
        case execute(String)
        case cancel
        case close
    }

    struct Entry: Sendable, Equatable {
        let connection: Int
        let call: Call
    }

    enum Step: Sendable, Hashable { case connect, names, touching, from, inScope, details }

    struct Content: Sendable {
        var tables: [TableDetail] = []
        var keys: [ForeignKeyConstraint] = []
        /// What PostgreSQL lists for a partition in place of the key that was
        /// declared for the whole table.
        var copies: [ForeignKeyConstraint] = []
    }

    /// The connection the person works on. The others count from 1.
    static let own = 0

    /// Fails where it was called instead of hanging: a wait longer than CI
    /// lets a run be silent would end the whole run without naming the test.
    @MainActor
    static func wait(_ location: SourceLocation = #_sourceLocation, until isTrue: () -> Bool) async throws {
        let deadline = ContinuousClock.now + hangLimit
        while !isTrue(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(isTrue(), sourceLocation: location)
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var silent: Set<Step> = []
    private var failures: [Step: any Error] = [:]
    private var held: [CheckedContinuation<Void, Never>] = []
    private var connections = 0
    private var contents: [String: Content]
    /// Whether a table's reference says which database it is in.
    let namesCarryDatabase: Bool
    let home: String
    /// Databases that the server does not let a connection change to.
    let closedDatabases: Set<String>
    private let name = UUID().uuidString

    init(_ contents: [String: Content], home: String, namesCarryDatabase: Bool = true, closedDatabases: Set<String> = []) {
        self.contents = contents
        self.home = home
        self.namesCarryDatabase = namesCarryDatabase
        self.closedDatabases = closedDatabases
        Self.servers.withLock { $0[name] = Reference(server: self) }
    }

    convenience init(tables: [TableDetail], keys: [ForeignKeyConstraint]) {
        self.init(["shop": Content(tables: tables, keys: keys)], home: "shop")
    }

    var calls: [Entry] { lock.withLock { entries } }

    /// The calls of all connections but the person's own.
    var reads: [Call] { calls.filter { $0.connection != Self.own }.map(\.call) }

    /// Gives no answer to these steps from now on.
    func ignore(_ steps: Set<Step>) { lock.withLock { silent = steps } }

    func fail(_ step: Step, with error: (any Error)?) { lock.withLock { failures[step] = error } }

    /// Answers every call that is waiting, and those that come.
    func answer() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            silent = []
            defer { held = [] }
            return held
        }
        for call in waiting { call.resume() }
    }

    /// Answers the calls that are waiting, and not those that come.
    func answerWaiting() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { held = [] }
            return held
        }
        for call in waiting { call.resume() }
    }

    /// Returns once a call got no answer.
    func waitUntilIgnoring() async {
        while lock.withLock({ held.isEmpty }) { try? await Task.sleep(for: .milliseconds(1)) }
    }

    func waitUntil(_ condition: @Sendable ([Entry]) -> Bool) async {
        while !condition(calls) { try? await Task.sleep(for: .milliseconds(1)) }
    }

    fileprivate func record(_ call: Call, on connection: Int) {
        lock.withLock { entries.append(Entry(connection: connection, call: call)) }
    }

    fileprivate func pass(_ step: Step) async throws {
        await withCheckedContinuation { continuation in
            let isHeld = lock.withLock {
                if silent.contains(step) { held.append(continuation) }
                return silent.contains(step)
            }
            if !isHeld { continuation.resume() }
        }
        if let failure = lock.withLock({ failures[step] }) { throw failure }
    }

    fileprivate func connect() async throws -> DiagramServerConnection {
        let number = lock.withLock {
            connections += 1
            return connections
        }
        record(.connect, on: number)
        try await pass(.connect)
        return DiagramServerConnection(server: self, number: number)
    }

    fileprivate func content(of database: String) -> Content { lock.withLock { contents[database] ?? Content() } }

    /// Adds a table and its keys to the database the server starts in.
    func add(_ table: TableDetail, keys: [ForeignKeyConstraint]) {
        lock.withLock {
            contents[home, default: Content()].tables.append(table)
            contents[home, default: Content()].keys += keys
        }
    }

    // MARK: Sessions

    /// A session whose own connection records its calls here too.
    func session(driver: DriverID = .postgres, isProduction: Bool = false) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: isProduction,
            config: ConnectionConfig(driver: driver, name: name, database: home),
            connection: DiagramServerConnection(server: self, number: Self.own), capabilities: Capabilities(),
            dialect: TestSQLDialect(), driverDisplayName: "Test", tunnel: nil, recordHistory: false
        )
    }

    static func connections() -> MetadataConnections {
        MetadataConnections(purpose: .diagram, driverType: { _ in DiagramServerDriver.self })
    }

    /// A driver has no arguments, so it finds its server by the name of the
    /// configuration.
    private struct Reference { weak var server: DiagramServer? }
    private static let servers = Locked<[String: Reference]>([:])

    fileprivate static func named(_ name: String) -> DiagramServer? { servers.withLock { $0[name]?.server } }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}

private struct DiagramServerDriver: DatabaseDriver {
    static let id = DriverID.postgres
    static let displayName = "Test"
    static let capabilities = Capabilities()
    static let dialect: any SQLDialect = TestSQLDialect()

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let server = DiagramServer.named(config.name) else { throw DriverError.notConnected }
        return try await server.connect()
    }
}

actor DiagramServerConnection: DatabaseSwitching {
    nonisolated let id = UUID()
    nonisolated let server: DiagramServer
    nonisolated let number: Int
    private(set) var database: String

    init(server: DiagramServer, number: Int) {
        self.server = server
        self.number = number
        database = server.home
    }

    nonisolated var objectNamesCarryDatabase: Bool { server.namesCarryDatabase }
    nonisolated var introspector: any Introspector { DiagramServerIntrospector(connection: self, database: nil) }
    nonisolated func introspector(in database: String) -> any Introspector {
        DiagramServerIntrospector(connection: self, database: database)
    }

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, any Error> {
        server.record(.execute(sql), on: number)
        return AsyncThrowingStream { $0.finish() }
    }
    nonisolated func execute(_ sql: String, in database: String) -> AsyncThrowingStream<ResultEvent, any Error> { execute(sql) }

    /// Does nothing more, like the drivers that cannot cancel a statement.
    nonisolated func cancelCurrentQuery() { server.record(.cancel, on: number) }

    func setDatabase(_ name: String) async throws {
        server.record(.setDatabase(name), on: number)
        if server.closedDatabases.contains(name) { throw DriverError.queryFailed(message: "USE is not allowed", code: 40508) }
        database = name
    }

    func currentDatabase() -> String? { database }
    func isSameDatabase(_ name: String, _ other: String) -> Bool { name == other }
    func ping() -> Bool { true }
    func close() { server.record(.close, on: number) }
}

private struct DiagramServerIntrospector: Introspector {
    let connection: DiagramServerConnection
    let database: String?
    private var server: DiagramServer { connection.server }

    /// The answer is that of the database the connection is in when the call
    /// is answered.
    private func content() async throws -> DiagramServer.Content {
        let current = await connection.database
        if let database, database != current { throw DriverError.databaseChanged(expected: database, current: current) }
        return server.content(of: current)
    }

    func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
        server.record(.keys(reach, database: await connection.database), on: connection.number)
        switch reach {
        case .touching(let tables):
            try await server.pass(.touching)
            let content = try await content()
            return content.keys.filter { tables.contains($0.source) || tables.contains($0.target) }
                + content.copies.filter { tables.contains($0.target) }
        case .from(let tables):
            try await server.pass(.from)
            return try await content().keys.filter { tables.contains($0.source) }
        case .inScope(let scope):
            try await server.pass(.inScope)
            return try await content().keys.filter { Self.contains($0.source, scope) }
        }
    }

    private static func contains(_ table: TableRef, _ scope: SchemaScope) -> Bool {
        if case .schemas(let names) = scope { table.database.map(names.contains) == true } else { true }
    }

    func tableRefs(in scope: SchemaScope) async throws -> [TableRef] {
        server.record(.names(scope, database: await connection.database), on: connection.number)
        try await server.pass(.names)
        return try await content().tables.map(\.ref).filter { Self.contains($0, scope) }
    }

    func tableDetails(_ refs: [TableRef]) async throws -> [TableDetail] {
        server.record(.details(refs, database: await connection.database), on: connection.number)
        try await server.pass(.details)
        return try await content().tables.filter { refs.contains($0.ref) }
    }

    func databases() async throws -> [DatabaseInfo] { [] }
    func objects(in database: String?) async throws -> [SchemaObject] { throw DriverError.unsupported("not scripted") }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail { throw DriverError.unsupported("not scripted") }
    func tableStats(_ ref: TableRef) async throws -> TableStats { throw DriverError.unsupported("not scripted") }
    func ddl(of object: SchemaObject) async throws -> String { throw DriverError.unsupported("not scripted") }
}

// MARK: - Tables

extension DiagramServer {
    static func table(_ name: String, schema: String? = "public", columns: [String] = ["id", "name"]) -> TableDetail {
        TableDetail(
            ref: TableRef(database: schema, name: name),
            columns: columns.map {
                ColumnInfo(name: $0, declaredType: "integer", isNullable: false, defaultValue: nil, isPrimaryKey: $0 == "id")
            },
            indexes: [], foreignKeys: [], uniqueKeys: [UniqueKey(name: nil, columns: ["id"])]
        )
    }

    /// A key named after its column, from `child.column` to `parent.id`.
    static func key(_ child: String, _ column: String, to parent: String?, schema: String? = "public") -> ForeignKeyConstraint {
        ForeignKeyConstraint(
            source: TableRef(database: schema, name: child),
            target: parent.map { TableRef(database: schema, name: $0) } ?? ForeignKeyConstraint.unknownTarget,
            name: "\(child)_\(column)_fkey", ordinal: 0,
            pairs: [.init(column: column, referencedColumn: parent == nil ? nil : "id")], isEnforced: true, isValidated: true
        )
    }

    /// `customers`, `addresses`, `orders` and `order_items`, where a key
    /// joins two neighbours of `orders`, and `products`, which is next to
    /// `order_items` only.
    static func shop() -> DiagramServer {
        DiagramServer(tables: shopTables, keys: shopKeys)
    }

    static let shopTables = [
        table("customers"), table("addresses", columns: ["id", "customer_id", "street"]),
        table("orders", columns: ["id", "customer_id", "address_id", "status", "total"]),
        table("order_items", columns: ["id", "order_id", "product_id"]), table("products"), table("secrets"),
    ]

    static let shopKeys = [
        key("addresses", "customer_id", to: "customers"), key("orders", "customer_id", to: "customers"),
        key("orders", "address_id", to: "addresses"), key("order_items", "order_id", to: "orders"),
        key("order_items", "product_id", to: "products"),
    ]

    /// `hub` with as many tables that refer to it.
    static func hub(children count: Int) -> DiagramServer {
        let children = (1...count).map { "child_" + String(format: "%03d", $0) }
        return DiagramServer(
            tables: [table("hub")] + children.map { table($0, columns: ["id", "hub_id"]) },
            keys: children.map { key($0, "hub_id", to: "hub") }
        )
    }

    /// A schema of areas with 25 tables each. In an area most tables refer to
    /// the first one, some to another, one to the next area and two to none.
    static func large(tables count: Int) -> DiagramServer {
        let areas = ["billing", "catalog", "customer", "delivery", "event", "finance", "inventory", "marketing"]
        let parts = [
            "account", "item", "status", "note", "batch", "rule", "price", "address", "document", "log", "limit", "review", "task",
            "member", "tag", "plan", "message", "report", "file", "source", "version", "contact", "setting", "import", "archive",
        ]
        func name(_ index: Int) -> String {
            let area = index / parts.count
            return areas[area % areas.count] + (area < areas.count ? "" : "\(area / areas.count + 1)") + "_" + parts[index % parts.count]
        }
        var (tables, keys) = ([TableDetail](), [ForeignKeyConstraint]())
        for index in 0..<count {
            let (part, first) = (index % parts.count, index - index % parts.count)
            var parents: [Int] = part == 0 || part > 22 ? [] : [part % 4 == 3 ? index - 2 : first]
            if part == 5, first + parts.count < count { parents.append(first + parts.count) }
            let columns = parents.map { name($0) + "_id" }
            tables.append(table(name(index), columns: ["id"] + columns + ["name", "created_at", "updated_at"]))
            keys += zip(parents, columns).map { key(name(index), $1, to: name($0)) }
        }
        return DiagramServer(tables: tables, keys: keys)
    }

    /// The history of a connection, for a tab. Nil for one without a log.
    static func joinReader(_ joins: [Set<DiagramJoin>: [Int]]?) -> DiagramJoinReader? {
        guard let joins else { return nil }
        return { joins }
    }

    static func object(_ name: String, schema: String? = "public", catalog: String? = nil) -> SchemaObject {
        SchemaObject(kind: .table, name: name, database: schema, catalog: catalog)
    }
}

extension NSScrollView {
    /// macOS can change the kind of all scrollers while tests run, once it
    /// knows whether there is a trackpad. Those of a mouse take room, so the
    /// visible part would change its size in the middle of a test.
    func takeOffScrollers() {
        hasVerticalScroller = false
        hasHorizontalScroller = false
    }
}
