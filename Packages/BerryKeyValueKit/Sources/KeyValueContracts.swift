import BerryDriverKit
import Foundation

/// Third driver-contract family, alongside
/// `DatabaseDriver` (BerryDriverKit, SQL-shaped) and `DataSourceDriver`
/// (BerryDataSourceKit, document/vector-shaped). Neither existing contract
/// fits a schemaless key-value store: `DatabaseDriver.execute` takes raw SQL
/// text and `Introspector` is table/column-shaped; `DataSourceQuery`/
/// `DataSourceChangeSet` are closed enums with Mongo/Qdrant-named cases with
/// no natural "collection" mapping for numbered Redis databases. Splitting by
/// actual query shape mirrors the exact reasoning
/// already used to keep Mongo/Qdrant out of `DatabaseDriver`.
///
/// Deliberately has NO dependency on any concrete Redis/Valkey client
/// library, so the connection picker can safely query
/// `KeyValueRegistry.registered` unconditionally. Only the concrete
/// `BerryDriverRedis` package imports a client library.
public protocol KeyValueDriver: Sendable {
    static var id: DriverID { get }
    static var displayName: String { get }
    static var capabilities: KeyValueCapabilities { get }
    init()
    func connect(_ config: ConnectionConfig) async throws -> any KeyValueConnection
}

public protocol KeyValueConnection: Actor {
    nonisolated var id: UUID { get }
    /// Switches the numbered database in use (Redis/Valkey: 0–15) — nil for
    /// drivers where `capabilities.numberedDatabases == false`.
    func selectDatabase(_ index: Int) async throws
    /// Cursor-paginated key listing via `SCAN` — never `KEYS`, which blocks
    /// the server. `cursor: nil` starts a new scan; a `nil` `nextCursor` in
    /// the result means the scan is complete.
    func scan(pattern: String, cursor: String?) async throws -> KeyValueScanPage
    /// The part of the value that `next` of an earlier part asks for; nil
    /// asks for the first.
    func page(_ key: KeyValueBytes, after next: String?) async throws -> KeyValuePage
    /// `nil` means no TTL is set (the key doesn't expire).
    func ttl(_ key: KeyValueBytes) async throws -> TimeInterval?
    /// The bytes that each key and its value take in the server's memory, by
    /// its own estimate; nil for a key that is gone.
    func memoryUsage(of keys: [KeyValueBytes]) async throws -> [Int?]
    /// Nothing is confirmed here: the caller holds an approval of the write
    /// gate that covers `change`, as for `DataSourceConnection.write`.
    func write(_ change: KeyValueChangeSet) async throws
    nonisolated func cancelCurrentQuery()
    /// A connection of its own on the numbered database, signed in as this one
    /// is. A command that takes longer than `timeLimit` is given up with
    /// `KeyValueConnectionError.noAnswer`; nil waits for as long as it takes.
    func openChannel(database: Int, timeLimit: Duration?) async throws -> any KeyValueChannel
    func ping() async -> Bool
    func close() async
}

extension KeyValueConnection {
    /// The first part of the value.
    public func get(_ key: KeyValueBytes) async throws -> KeyValueValue {
        try await page(key, after: nil).value
    }
}
