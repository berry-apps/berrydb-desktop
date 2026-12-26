import BerryDriverKit
import Foundation

/// Sibling contract to `DatabaseDriver` (BerryDriverKit) for data with no SQL
/// shape — document stores and vector stores.
/// DynamoDB does NOT implement this: it has PartiQL, so it implements
/// `DatabaseDriver` instead via a `PartiQLDialect`.
public protocol DataSourceDriver: Sendable {
    static var id: DriverID { get }
    static var displayName: String { get }
    static var kind: DataSourceKind { get }
    static var capabilities: DataSourceCapabilities { get }

    init()
    func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection
}

/// One physical connection — actor, same reasoning as `DriverConnection`
/// (one connection = one sequential command queue).
public protocol DataSourceConnection: Actor {
    nonisolated var id: UUID { get }

    func listCollections() async throws -> [CollectionRef]

    /// Creates a collection, point set or index explicitly. A schema
    /// change, confirmed on production like `write`; the caller holds the
    /// approval. `options` lets each driver
    /// interpret its own config shape rather than forcing one generic schema
    /// across document/vector stores:
    /// - `MongoConnection`: runs the explicit `create` admin command via
    ///   `runCommand` on the connection's working database (`ref.database` is
    ///   ignored — Mongo has exactly one working database per connection, see
    ///   `MongoConnection.database`). `options` is ignored for v1; an empty
    ///   `.object([])` is the expected caller value.
    /// - `QdrantConnection`: `options` MUST be `.object` with an integer
    ///   `"vectorSize"` field (throws `DataSourceError.queryFailed` if
    ///   missing/non-positive) and an optional `"distance"` string field
    ///   (`"Cosine"`/`"Euclid"`/`"Dot"`, defaults to `"Cosine"` if absent) —
    ///   sent as `PUT /collections/{ref.name}` with
    ///   `{"vectors": {"size": N, "distance": D}}`. Qdrant has no
    ///   implicit-creation-on-insert the way Mongo does, so this is the only
    ///   way to get a Qdrant collection into existence through BerryDB.
    /// - `ElasticsearchConnection`: `PUT /{ref.name}` with an empty body —
    ///   `options` is ignored for v1 (same as Mongo); ES's dynamic mapping
    ///   infers field types from the first document indexed, so no upfront
    /// mapping is required to get a usable index.
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws

    /// The settings and the indexes of a collection, as the driver's own
    /// `create` and `complete` read them; nil when it cannot copy them.
    func definition(of collection: String) async throws -> BerryDocument?

    /// Creates a collection without documents from its definition. A schema
    /// change like `createCollection`.
    /// - Returns: what the server refused; the collection is there without it.
    func create(_ collection: String, from definition: BerryDocument) async throws -> [RefusedSetting]

    /// Adds what has to wait for the documents, as a unique index that is
    /// built faster at once, or a rule that older documents break.
    func complete(_ collection: String, from definition: BerryDocument) async throws -> [RefusedSetting]

    /// What a copy made from the definition and the documents of a collection
    /// lacks, with the reason.
    func gaps(of collection: String, definition: BerryDocument) async throws -> [RefusedSetting]

    /// Drops `collection` and gives its name to `other` in one step. Only
    /// MongoDB can.
    func replace(_ collection: String, with other: String) async throws

    /// ALWAYS returns a stream, batched 500–1000 items — the
    /// non-SQL analogue of `DriverConnection.execute`. `nonisolated` because
    /// it only creates and returns the stream; the real work runs in a Task
    /// on the actor.
    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error>

    /// Insert, update, delete or a schema operation. Nothing is confirmed
    /// here: the caller holds an approval of the write gate that covers
    /// `change`.
    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult

    /// `nonisolated` because it must be callable WHILE the actor is busy
    /// running a query (same reasoning as `DriverConnection.cancelCurrentQuery`).
    nonisolated func cancelCurrentQuery()

    nonisolated var introspector: any DataSourceIntrospector { get }
    func ping() async -> Bool
    /// As the server names its version, e.g. "8.0.12"; nil when it does not.
    func serverVersion() async throws -> String?
    func close() async

    // MARK: User management
    //
    // Default-unsupported via the extension below, same "nil/throw when
    // unsupported" spirit as SQLDialect's primitives — only
    // MongoConnection overrides these. A driver whose
    // DataSourceCapabilities.userManagement is false (Qdrant) never has them
    // called (the UI gates on that flag), so the throwing default is
    // reachable only as a defensive backstop, not a real code path.

    /// Where the accounts are kept when that is not the working database.
    nonisolated var accountScope: DataSourceAccountScope? { get }
    /// Lists this connection's users and their roles.
    func listUsers() async throws -> [DataSourceUserInfo]
    /// Creates a new user with an initial set of roles (curated built-in
    /// roles, e.g. Mongo's `read`/`readWrite`/`dbAdmin` — no custom-role
    /// definitions in v1).
    func createUser(username: String, password: String, roles: [String]) async throws
    /// Drops a user. Can fail server-side (e.g. insufficient privilege); that
    /// error is surfaced as-is, same as `SQLDialect.dropUserSQL`'s contract.
    func dropUser(username: String) async throws
    /// Gives a user another password. When the connection signs in as that
    /// user, what it opens from then on uses the new one.
    func changePassword(of username: String, to password: String) async throws
    /// Whether the connection signs in as this one of the listed users.
    nonisolated func signsIn(as username: String) -> Bool
    /// The password of its user was changed on another connection: what this
    /// one opens from then on uses `password`.
    nonisolated func useFromNowOn(password: String)
}

extension DataSourceConnection {
    public nonisolated var accountScope: DataSourceAccountScope? { nil }

    public func serverVersion() async throws -> String? { nil }

    public func definition(of collection: String) async throws -> BerryDocument? { nil }

    public func create(_ collection: String, from definition: BerryDocument) async throws -> [RefusedSetting] {
        throw DataSourceError.unsupported("Creating a collection from its definition")
    }

    public func complete(_ collection: String, from definition: BerryDocument) async throws -> [RefusedSetting] { [] }

    public func gaps(of collection: String, definition: BerryDocument) async throws -> [RefusedSetting] { [] }

    public func replace(_ collection: String, with other: String) async throws {
        throw DataSourceError.unsupported("Replacing a collection in one step")
    }

    public func listUsers() async throws -> [DataSourceUserInfo] {
        throw DataSourceError.unsupported("User management")
    }

    public func createUser(username: String, password: String, roles: [String]) async throws {
        throw DataSourceError.unsupported("User management")
    }

    public func dropUser(username: String) async throws {
        throw DataSourceError.unsupported("User management")
    }

    public func changePassword(of username: String, to password: String) async throws {
        throw DataSourceError.unsupported("User management")
    }

    public nonisolated func signsIn(as username: String) -> Bool { false }

    public nonisolated func useFromNowOn(password: String) {}
}

/// Introspection for schema-less stores — deliberately narrower than
/// `Introspector` (BerryDriverKit): there is no DDL to read, only sample-based
/// inference.
public protocol DataSourceIntrospector: Sendable {
    func collections() async throws -> [CollectionRef]

    /// Best-effort field/type map inferred from up to `sampleSize` recent
    /// documents. NOT a real schema — callers must present it as inferred,
 /// never as authoritative DDL.
    func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String]
}
