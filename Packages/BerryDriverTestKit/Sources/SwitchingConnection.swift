import BerryDriverKit
import Foundation

/// A connection for unit tests with two or more databases, each holding a
/// table `t` and whatever other tables a test gives it. `USE <name>` moves
/// it, as an editor statement does. It records every statement it ran with
/// the database it ran in, so a test can assert that none reached another
/// database, and answers `SELECT` with one row that names that database.
public actor SwitchingConnection: DatabaseSwitching, TransactionStateReporting {
    public struct Statement: Sendable, Equatable {
        public let database: String
        public let sql: String

        public init(_ database: String, _ sql: String) {
            self.database = database
            self.sql = sql
        }
    }

    public nonisolated let id = UUID()
    public nonisolated let objectNamesCarryDatabase: Bool
    public private(set) var sent: [Statement] = []
    private var current: String
    private var tables: [String: [String]]
    private let databases: @Sendable () throws -> [DatabaseInfo]
    private var isInTransaction = false
    private var answers: [(part: String, columns: [String], rows: [[BerryValue]])] = []
    /// Databases to move to, one after each half of a list.
    private var movesDuringLists: [String] = []

    /// `tables` holds the names of each database's tables; `current` is the
    /// database the connection starts in. `databases` is what the server
    /// answers when it is asked for its databases.
    public init(
        _ tables: [String: [String]], current: String, objectNamesCarryDatabase: Bool = false,
        databases: @escaping @Sendable () throws -> [DatabaseInfo] = { [] }
    ) {
        self.tables = tables
        self.current = current
        self.objectNamesCarryDatabase = objectNamesCarryDatabase
        self.databases = databases
    }

    /// Takes the tables of a database away, as a drop on another connection
    /// does.
    public func drop(_ database: String) { tables[database] = nil }

    fileprivate func listDatabases() throws -> [DatabaseInfo] { try databases() }

    /// Moves the connection halfway through each of the next lists, as a
    /// `USE` between two of its queries does.
    public func moveDuringLists(to databases: [String]) {
        movesDuringLists = databases
    }

    /// Answers each statement that contains `part` with these rows, in every
    /// database.
    public func answer(_ part: String, columns: [String], rows: [[BerryValue]]) { answers.append((part, columns, rows)) }

    public func use(_ database: String) { current = database }

    public nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        stream(sql, in: nil)
    }

    public nonisolated func execute(_ sql: String, in database: String) -> AsyncThrowingStream<ResultEvent, Error> {
        stream(sql, in: database)
    }

    private nonisolated func stream(_ sql: String, in database: String?) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    for event in try await self.run(sql, in: database) { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    private func run(_ sql: String, in database: String?) throws -> [ResultEvent] {
        try require(database)
        sent.append(Statement(current, sql))
        let startedIn = current
        if sql.hasPrefix("USE ") { current = String(sql.dropFirst(4)) }
        if sql.hasPrefix("BEGIN") { isInTransaction = true }
        if sql.hasPrefix("COMMIT") || sql.hasPrefix("ROLLBACK") { isInTransaction = false }
        let stats = ResultEvent.complete(QueryStats(
            rowsAffected: RowCountStub.rowsAffected(by: sql), duration: .zero, database: startedIn == current ? current : nil
        ))
        if let answer = answers.first(where: { sql.contains($0.part) }) {
            return [.columns(answer.columns.map { ColumnMeta(name: $0, declaredType: "text") }), .rows(answer.rows), stats]
        }
        guard sql.hasPrefix("SELECT") else { return [stats] }
        return [
            .columns([ColumnMeta(name: "id", declaredType: "int"), ColumnMeta(name: "name", declaredType: "text")]),
            .rows([[.int(1), .text(current)]]), stats,
        ]
    }

    fileprivate func require(_ database: String?) throws {
        guard let database, database != current else { return }
        throw DriverError.databaseChanged(expected: database, current: current)
    }

    fileprivate func list(half: Int, in database: String?) throws -> [String] {
        try require(database)
        let names = tables[current] ?? []
        defer { if half == 0, !movesDuringLists.isEmpty { current = movesDuringLists.removeFirst() } }
        return names.enumerated().filter { $0.offset % 2 == half }.map(\.element)
    }

    public func currentDatabase() -> String? { current }
    public nonisolated func introspector(in database: String) -> any Introspector {
        SwitchingIntrospector(connection: self, database: database)
    }
    public func isSameDatabase(_ name: String, _ other: String) -> Bool { name == other }
    public func serverTransactionState() -> ServerTransactionState { isInTransaction ? .open : .none }
    public nonisolated func cancelCurrentQuery() {}
    public func setDatabase(_ name: String) { current = name }
    public nonisolated var introspector: any Introspector { SwitchingIntrospector(connection: self, database: nil) }
    public func ping() -> Bool { true }
    public func close() {}
}

private struct SwitchingIntrospector: Introspector {
    let connection: SwitchingConnection
    let database: String?

    func databases() async throws -> [DatabaseInfo] { try await connection.listDatabases() }

    func objects(in _: String?) async throws -> [SchemaObject] {
        let names = try await connection.list(half: 0, in: database) + connection.list(half: 1, in: database)
        let owner = connection.objectNamesCarryDatabase ? await connection.currentDatabase() : "dbo"
        return names.map { SchemaObject(kind: .table, name: $0, database: owner) }
    }

    func tableDetail(_ ref: TableRef) async throws -> TableDetail {
        try await connection.require(database)
        return TableDetail(
            ref: ref,
            columns: [
                ColumnInfo(name: "id", declaredType: "int", isNullable: false, defaultValue: nil, isPrimaryKey: true),
                ColumnInfo(name: "name", declaredType: "text", isNullable: true, defaultValue: nil, isPrimaryKey: false),
            ],
            indexes: [], foreignKeys: []
        )
    }

    func tableStats(_: TableRef) async throws -> TableStats {
        try await connection.require(database)
        return TableStats(estimatedRowCount: 1, sizeBytes: nil, engine: nil, comment: nil)
    }

    func ddl(of object: SchemaObject) async throws -> String {
        try await connection.require(database)
        return "CREATE TABLE \(object.name) (id int)"
    }
}
