import BerryDriverKit
import BerryKeyValueKit
import Foundation
import Logging
import NIOSSL
import Valkey

@available(macOS 15, *)
public actor RedisConnection: KeyValueConnection {
    public nonisolated let id = UUID()
    private let address: ValkeyServerAddress
    private var configuration: ValkeyClientConfiguration
    private var client: ValkeyClient
    private var runTask: Task<Void, Never>
    private var isClosed = false
    /// Counts the calls of `selectDatabase`, so that the last one wins.
    private var selections = 0

    public init(config: ConnectionConfig) async throws {
        var configuration = ValkeyClientConfiguration()
        if let password = config.password, !password.isEmpty {
            configuration.authentication = .init(
                username: config.username?.isEmpty == false ? config.username! : "default",
                password: password
            )
        }
        if let database = config.database, let index = Int(database) {
            configuration.databaseNumber = index
        }
        if let tls = try Self.tlsSettings(for: config) {
            configuration.tls = try .enable(tls.configuration, tlsServerName: tls.serverName)
        }

        address = Self.serverAddress(for: config)
        self.configuration = configuration
        (client, runTask) = try await Self.open(address, configuration)
    }

    private static func open(
        _ address: ValkeyServerAddress, _ configuration: ValkeyClientConfiguration
    ) async throws -> (ValkeyClient, Task<Void, Never>) {
        let client = ValkeyClient(address, configuration: configuration, logger: Logger(label: "berrydb.redis"))
        let runTask = Task { await client.run() }
        // The pool retries a failed connection in the background, so on its
        // own this ping fails only once the pool's circuit breaker trips:
        // 60 seconds after the first failure by default in valkey-swift
        // 1.4.0, about 70 seconds in practice. Bounding the first ping
        // reports an unreachable server within `connectTimeout` instead,
        // without shortening the breaker that an open session relies on to
        // ride out a brief outage.
        do {
            try await ping(client, within: connectTimeout, stopping: runTask)
            // The client sends SELECT itself on every connection it opens and
            // ignores the reply (valkey-swift 1.4.0, ValkeyChannelHandler.swift),
            // so with a number the server refuses it stays on database 0
            // without a word. Asked once more, the server says why.
            if configuration.databaseNumber != 0 {
                try await client.select(index: configuration.databaseNumber)
            }
        } catch {
            runTask.cancel()
            throw error
        }
        return (client, runTask)
    }

    /// Through an SSH tunnel the tunnel's Unix domain socket, not its TCP
    /// port: `ConnectionConfig.tunnelSocketPath` says why.
    static func serverAddress(for config: ConnectionConfig) -> ValkeyServerAddress {
        if let socketPath = config.tunnelSocketPath { return .unixDomainSocket(path: socketPath) }
        return .hostname(config.host ?? "127.0.0.1", port: config.port ?? 6379)
    }

    /// TLS is on or off, not a spectrum: the Redis protocol has no
    /// Postgres-style "try TLS, fall back to plaintext on the same
    /// connection" step, so every mode but `.disable` enables TLS with full
    /// verification, against the system roots or, in a verifying mode, the
    /// profile's CA file. Client certificates are not wired in. The server
    /// name is the profile's host, also through an SSH tunnel where the
    /// client dials the tunnel's socket; valkey-swift 1.4.0 passes it to
    /// `NIOSSLClientHandler` for SNI and the certificate check
    /// (ValkeyConnection.swift). Since the name is always checked, an IP
    /// host through a tunnel fails here instead of in the background
    /// retries of the connection pool, which would surface only as a
    /// timeout.
    static func tlsSettings(for config: ConnectionConfig) throws -> (configuration: TLSConfiguration, serverName: String?)? {
        guard config.tlsMode != .disable else { return nil }
        var tls = TLSConfiguration.makeClientConfiguration()
        if config.tlsMode.verifiesCertificate, let caCertPath = config.caCertPath {
            tls.trustRoots = .file(caCertPath)
        }
        return (tls, try config.sniServerName(checksHostName: true))
    }

    /// Matches the default per-attempt connect timeout of SwiftNIO's
    /// `ClientBootstrap`, which valkey-swift uses for socket connections, so
    /// one slow attempt still fits.
    static let connectTimeout: Duration = .seconds(10)

    private struct ConnectTimeout: LocalizedError {
        let limit: Duration
        var errorDescription: String? {
            "No response from the Redis server within \(limit.components.seconds) seconds."
        }
    }

    /// Stops the client before leaving the task group on a timeout: the group
    /// waits for the ping child, and a lease request that is still queued in
    /// the pool is failed when the client stops.
    private static func ping(
        _ client: ValkeyClient, within limit: Duration, stopping runTask: Task<Void, Never>
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { _ = try await client.ping() }
            group.addTask {
                try await Task.sleep(for: limit)
                throw ConnectTimeout(limit: limit)
            }
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                runTask.cancel()
                group.cancelAll()
                throw error
            }
        }
    }

    /// SELECT counts for the connection it is sent on
    /// (https://valkey.io/commands/select/), and the client keeps several of
    /// them. So a new client takes over, which opens each of its connections
    /// on the database.
    public func selectDatabase(_ index: Int) async throws {
        selections += 1
        let selection = selections
        var selected = configuration
        selected.databaseNumber = index
        let (newClient, newTask) = try await Self.open(address, selected)
        guard !isClosed, selection == selections else {
            newTask.cancel()
            throw CancellationError()
        }
        runTask.cancel()
        (configuration, client, runTask) = (selected, newClient, newTask)
    }

    /// Caps reads over the collection-shaped types so a full result set is
    /// never buffered: batches of 500-1000. Applies to `get()`'s
    /// hash/list/set/sortedSet/stream reads AND to `scan()`'s own page size.
    /// A key with more members than this shows only the first batch, and
    /// `KeyValueValue` has no truncation indicator yet. That is still better
    /// than pulling an unbounded collection (a hash/list/set/zset/stream can
    /// hold millions of entries in real Redis usage) into memory in one shot.
    private static let maxCollectionMembers = 1000

    public func scan(pattern: String, cursor: String?) async throws -> KeyValueScanPage {
        let cursorInt = cursor.flatMap { Int($0) } ?? 0
        // One client for the whole page: `selectDatabase` can put another in
        // its place meanwhile. It is captured by the tasks below, not the
        // actor, so that their waits overlap.
        let client = self.client
        let response = try await client.scan(
            cursor: cursorInt,
            pattern: pattern.isEmpty ? nil : pattern,
            count: 200
        )
        let keys = try response.keys.map { try $0.decode(as: String.self) }
        // Concurrent, not sequential: this used to be 1 TYPE round trip per
        // key, awaited one at a time — up to 200 serialized network round
        // trips for a single page.
        let entries = try await withThrowingTaskGroup(of: (Int, KeyValueEntry).self) { group in
            for (index, key) in keys.enumerated() {
                group.addTask {
                    let bulk = try await client.type(ValkeyKey(key))
                    let type = Self.mapRedisTypeName(bulk.map { String(decoding: $0, as: UTF8.self) })
                    return (index, KeyValueEntry(key: key, type: type))
                }
            }
            var ordered = [KeyValueEntry?](repeating: nil, count: keys.count)
            for try await (index, entry) in group {
                ordered[index] = entry
            }
            return ordered.compactMap { $0 }
        }
        let nextCursor = response.cursor == 0 ? nil : String(response.cursor)
        return KeyValueScanPage(entries: entries, nextCursor: nextCursor)
    }

    public func get(_ key: String) async throws -> KeyValueValue {
        // One client for the type and the value, as in `scan`.
        let client = self.client
        switch try await Self.keyType(key, on: client) {
        case .none:
            return .none
        case .string:
            guard let bulk = try await client.get(ValkeyKey(key)) else { return .none }
            return .string(String(decoding: bulk, as: UTF8.self))
        case .hash:
            // HSCAN, not HGETALL (see maxCollectionMembers) — bounded to
            // one page instead of the whole hash.
            let response = try await client.hscan(ValkeyKey(key), cursor: 0, count: Self.maxCollectionMembers)
            return .hash(try response.members.withValues().map {
                KeyValueField(name: String(decoding: $0.field, as: UTF8.self), value: String(decoding: $0.value, as: UTF8.self))
            })
        case .list:
            // Bounded range, not `0 -1` — a list can hold millions of
            // entries (e.g. an event log).
            let array = try await client.lrange(ValkeyKey(key), start: 0, stop: Self.maxCollectionMembers - 1)
            return .list(try array.decode(as: [String].self))
        case .set:
            // SSCAN, not SMEMBERS — same reasoning as hash.
            let response = try await client.sscan(ValkeyKey(key), cursor: 0, count: Self.maxCollectionMembers)
            return .set(try response.elements.decode(as: [String].self))
        case .sortedSet:
            // ZSCAN, not `ZRANGE 0 -1` — same reasoning as hash. Also
            // sidesteps the RESP3 nested-pair decode entirely: ZSCAN's reply
            // shape is the flat cursor-family shape regardless of protocol
            // version, unlike ZRANGE WITHSCORES.
            let response = try await client.zscan(ValkeyKey(key), cursor: 0, count: Self.maxCollectionMembers)
            let members = try response.members.withScores().map {
                SortedSetMember(member: String(decoding: $0.value, as: UTF8.self), score: $0.score)
            }
            return .sortedSet(members)
        case .stream:
            // Bounded count, not `count: nil` — a stream used as an
            // event log can hold far more than fits in memory at once.
            let messages = try await client.xrange(
                ValkeyKey(key), start: "-", end: "+", count: Self.maxCollectionMembers
            )
            let entries = messages.map { message in
                KeyValueStreamEntry(
                    id: message.id,
                    fields: message.fields.map {
                        KeyValueField(name: $0.key, value: String(decoding: $0.value, as: UTF8.self))
                    }
                )
            }
            return .stream(entries)
        }
    }

    public func ttl(_ key: String) async throws -> TimeInterval? {
        let seconds = try await client.ttl(ValkeyKey(key))
        // Redis: -1 = no TTL set, -2 = key doesn't exist. Both mean "no TTL"
        // from this app's point of view — the browser shows the key's
        // existence via get()/scan(), not ttl().
        return seconds >= 0 ? TimeInterval(seconds) : nil
    }

    public func write(_ change: KeyValueChangeSet) async throws {
        switch change {
        case .create(let key, let value, let ttl):
            let expiration: SET<String>.Expiration? = ttl.map { .seconds(Int($0)) }
            let reply = try await client.set(ValkeyKey(key), value: value, condition: .nx, expiration: expiration)
            // SET with NX answers nil when it did nothing.
            guard reply != nil else { throw KeyValueWriteError.keyExists(key) }
        case .delete(let key):
            _ = try await client.del(keys: [ValkeyKey(key)])
        case .expire(let key, let ttl):
            _ = try await client.expire(ValkeyKey(key), seconds: Int(ttl))
        case .hashFieldSet(let key, let field, let value):
            _ = try await client.hset(ValkeyKey(key), data: [.init(field: field, value: value)])
        case .hashFieldDelete(let key, let field):
            _ = try await client.hdel(ValkeyKey(key), fields: [field])
        case .listPush(let key, let value, let end):
            switch end {
            case .head: _ = try await client.lpush(ValkeyKey(key), elements: [value])
            case .tail: _ = try await client.rpush(ValkeyKey(key), elements: [value])
            }
        case .listRemove(let key, let index, let value):
            try await removeListElement(at: index, holding: value, from: ValkeyKey(key))
        case .setAdd(let key, let member):
            _ = try await client.sadd(ValkeyKey(key), members: [member])
        case .setRemove(let key, let member):
            _ = try await client.srem(ValkeyKey(key), members: [member])
        case .sortedSetAdd(let key, let member, let score):
            _ = try await client.zadd(ValkeyKey(key), data: [.init(score: score, member: member)])
        case .sortedSetRemove(let key, let member):
            _ = try await client.zrem(ValkeyKey(key), members: [member])
        case .streamAdd(let key, let field, let value):
            _ = try await client.xadd(ValkeyKey(key), idSelector: .autoId, data: [.init(field: field, value: value)])
        }
    }

    /// No command removes the element at an index, LREM takes a value, and
    /// equal elements are common. So the element is first set to a mark no
    /// other element has and the mark is then removed, in one transaction.
    /// WATCH makes the server drop that transaction when the list changed
    /// after the element was compared
    /// (https://redis.io/docs/latest/develop/using-commands/transactions/).
    private func removeListElement(at index: Int, holding value: String, from key: ValkeyKey) async throws {
        let mark = "berrydb-removed-\(UUID().uuidString)"
        try await client.withConnection { connection in
            try await connection.watch(keys: [key])
            do {
                let element = try await connection.lindex(key, index: index)
                guard element.map({ String(decoding: $0, as: UTF8.self) }) == value else {
                    throw KeyValueWriteError.listChanged
                }
            } catch {
                // The connection goes back to the pool.
                try? await connection.unwatch()
                throw error
            }
            do {
                let (marked, removed) = try await connection.transaction(
                    LSET(key, index: index, element: mark), LREM(key, count: 1, element: mark)
                )
                _ = try marked.get()
                _ = try removed.get()
            } catch ValkeyTransactionError.transactionAborted {
                throw KeyValueWriteError.listChanged
            } catch ValkeyTransactionError.transactionErrors(let queued, let failure) {
                // The refused command says more than EXEC, which only answers
                // that an earlier one failed.
                for case .failure(let refused) in queued { throw refused }
                throw failure
            }
        }
    }

    public nonisolated func cancelCurrentQuery() {
        // No in-flight query state to cancel — every KeyValueConnection
        // method is a single, already-fast RESP round trip (capabilities
 // table does not claim cancelQuery).
    }

    public func ping() async -> Bool {
        (try? await client.ping()) != nil
    }

    public func close() async {
        isClosed = true
        runTask.cancel()
    }

    private static func keyType(_ key: String, on client: ValkeyClient) async throws -> KeyValueType {
        let bulk = try await client.type(ValkeyKey(key))
        return mapRedisTypeName(bulk.map { String(decoding: $0, as: UTF8.self) })
    }

    /// Shared by `keyType(_:on:)` (used by `get()`) and `scan()`'s
    /// concurrent `TYPE` dispatch (plain child tasks, not actor-isolated) — pure
    /// so both can call it without an actor hop.
    private static func mapRedisTypeName(_ name: String?) -> KeyValueType {
        switch name {
        case "string": return .string
        case "hash": return .hash
        case "list": return .list
        case "set": return .set
        case "zset": return .sortedSet
        case "stream": return .stream
        default: return .none
        }
    }
}
