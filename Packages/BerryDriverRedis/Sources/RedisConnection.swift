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
    /// For `openChannel`, whose connection is not one of the pool.
    private let channelConfiguration: ValkeyConnectionConfiguration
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
        var channelConfiguration = ValkeyConnectionConfiguration(
            authentication: configuration.authentication.map { .init(username: $0.username, password: $0.password) }
        )
        if let tls = try Self.tlsSettings(for: config) {
            configuration.tls = try .enable(tls.configuration, tlsServerName: tls.serverName)
            channelConfiguration.tls = try .enable(NIOSSLContext(configuration: tls.configuration), tlsServerName: tls.serverName)
        }
        self.channelConfiguration = channelConfiguration

        address = Self.serverAddress(for: config)
        self.configuration = configuration
        (client, runTask) = try await Self.open(address, configuration, single: channelConfiguration)
    }

    /// - Parameter single: `configuration` for a connection beside the pool.
    private static func open(
        _ address: ValkeyServerAddress, _ configuration: ValkeyClientConfiguration, single: ValkeyConnectionConfiguration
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
            try await ping(client, within: connectTimeout, stopping: runTask) { await Self.refusal(at: address, single) }
            // The client sends SELECT itself on every connection it opens and
            // ignores the reply (valkey-swift 1.4.0, ValkeyChannelHandler.swift),
            // so with a number the server refuses it stays on database 0
            // without a word. Asked once more, the server says why.
            // Version 1.7.0 does the same. Remove this once a release fails
            // the connection instead.
            if configuration.databaseNumber != 0 {
                try await client.select(index: configuration.databaseNumber)
            }
        } catch {
            runTask.cancel()
            throw readable(error)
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

    struct ServerTooOld: LocalizedError {
        var errorDescription: String? {
            "The server does not know the command HELLO, which came with Redis 6.0. BerryDB cannot connect to an older one."
        }
    }

    /// Why the server does not let the client sign on, in its own words. Nil
    /// when it does, or does not answer.
    private static func refusal(at address: ValkeyServerAddress, _ configuration: ValkeyConnectionConfiguration) async -> (any Error)? {
        do {
            try await RedisChannel.open(address, configuration, within: connectTimeout).close()
            return nil
        } catch let reason as KeyValueServerError {
            // Servers without HELLO repeat its arguments, and the password is
            // one of them.
            return isUnknownCommand(reason.message) ? ServerTooOld() : reason
        } catch {
            return nil
        }
    }

    /// Stops the client before leaving the task group on a timeout: the group
    /// waits for the ping child, and a lease request that is still queued in
    /// the pool is failed when the client stops.
    ///
    /// The pool tries again when the server refuses to sign it on, as with a
    /// wrong password, and does not say so (valkey-swift 1.4.0, and 1.7.0 in
    /// PoolStateMachine.swift). So a server that has not answered after a
    /// second is asked for its `refusal`. Remove that once a release hands the
    /// server's answer to whoever waits for a connection.
    private static func ping(
        _ client: ValkeyClient, within limit: Duration, stopping runTask: Task<Void, Never>,
        orThrow refusal: @escaping @Sendable () async -> (any Error)?
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { _ = try await client.ping() }
            group.addTask {
                try await Task.sleep(for: .seconds(1))
                if let reason = await refusal() { throw reason }
                try await Task.sleep(for: limit)
            }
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
        let (newClient, newTask) = try await Self.open(address, selected, single: channelConfiguration)
        guard !isClosed, selection == selections else {
            newTask.cancel()
            throw CancellationError()
        }
        runTask.cancel()
        (configuration, client, runTask) = (selected, newClient, newTask)
    }

    /// Caps reads over the collection-shaped types so a full result set is
    /// never buffered: batches of 500-1000. A hash, list, set, sorted set or
    /// stream can hold millions of entries in real Redis usage, so each one
    /// comes in parts of this size, and the reader asks for the next.
    private static let maxCollectionMembers = 1000
    /// A string above this many bytes is not loaded without being asked for,
    /// and shows only its first `shownOfLongString`.
    static let maxStringUnasked = 1 << 20
    static let shownOfLongString = 64 << 10

    /// The replies to `commands`, sent together, in one round trip. The first
    /// error among them is thrown.
    private static func send(_ commands: [[KeyValueBytes]], on client: ValkeyClient) async throws -> [KeyValueReply] {
        let pipeline: [any ValkeyCommand] = commands.map { RedisCommand($0) }
        do {
            return try await client.execute(pipeline).map { KeyValueReply(try $0.get()) }
        } catch {
            throw readable(error)
        }
    }

    private static func send(_ command: [KeyValueBytes], on client: ValkeyClient) async throws -> KeyValueReply {
        do {
            return KeyValueReply(try await client.execute(RedisCommand(command)))
        } catch {
            throw readable(error)
        }
    }

    public func scan(pattern: String, cursor: String?) async throws -> KeyValueScanPage {
        // One client for the whole page: `selectDatabase` can put another in
        // its place meanwhile.
        let client = self.client
        var command: [KeyValueBytes] = ["SCAN", KeyValueBytes(cursor ?? "0"), "COUNT", "1000"]
        if !pattern.isEmpty { command += ["MATCH", KeyValueBytes(pattern)] }
        let reply = try await Self.send(command, on: client).items
        let keys = reply.last?.items.compactMap(\.bytes) ?? []
        let types = try await Self.keyTypes(of: keys, on: client)
        let entries = zip(keys, types).map { KeyValueEntry(key: $0, type: $1) }
        return KeyValueScanPage(entries: entries, nextCursor: Self.nextCursor(in: reply))
    }

    /// One round trip for all of them, not one for each key. SCAN also lists
    /// keys that the login has no right to and keys that move to another node
    /// of a cluster. The server refuses their TYPE, and the others still have
    /// one, so that the scan goes on.
    private static func keyTypes(of keys: [KeyValueBytes], on client: ValkeyClient) async throws -> [KeyValueType] {
        guard !keys.isEmpty else { return [] }
        let pipeline: [any ValkeyCommand] = keys.map { RedisCommand(["TYPE", $0]) }
        var types: [KeyValueType] = []
        for result in await client.execute(pipeline) {
            switch result {
            case .success(let token):
                types.append(keyType(named: KeyValueReply(token).text))
            case .failure(let error):
                let reason = readable(error)
                guard reason is KeyValueServerError else { throw reason }
                types.append(.unknown)
            }
        }
        return types
    }

    /// Nil at the end, which the server says with the cursor 0.
    private static func nextCursor(in reply: [KeyValueReply]) -> String? {
        guard let cursor = reply.first?.text, cursor != "0" else { return nil }
        return cursor
    }

    public func page(_ key: KeyValueBytes, after next: String?) async throws -> KeyValuePage {
        // One client for the type and the value, as in `scan`.
        let client = self.client
        let batch = KeyValueBytes(String(Self.maxCollectionMembers))
        let cursor = KeyValueBytes(next ?? "0")
        let count: KeyValueBytes, read: [KeyValueBytes]
        let type = Self.keyType(named: try await Self.send(["TYPE", key], on: client).text)
        switch type {
        case .none, .unknown:
            return KeyValuePage(value: .none)
        case .other(let name):
            // Only its module can read it, and it still has an expiry.
            guard let left = try await Self.send(["PTTL", key], on: client).integer, left != -2 else { return KeyValuePage(value: .none) }
            return KeyValuePage(value: .other(type: name), timeLeft: left >= 0 ? Double(left) / 1000 : nil)
        case .string:
            count = "STRLEN"
            read = next == nil ? ["GETRANGE", key, "0", KeyValueBytes(String(Self.maxStringUnasked - 1))] : ["GET", key]
        // HSCAN, SSCAN and ZSCAN, not HGETALL, SMEMBERS and ZRANGE 0 -1: see
        // maxCollectionMembers. Their cursors also go on after a change.
        case .hash: (count, read) = ("HLEN", ["HSCAN", key, cursor, "COUNT", batch])
        case .set: (count, read) = ("SCARD", ["SSCAN", key, cursor, "COUNT", batch])
        case .sortedSet: (count, read) = ("ZCARD", ["ZSCAN", key, cursor, "COUNT", batch])
        case .list:
            let start = Int(next ?? "0") ?? 0
            count = "LLEN"
            read = ["LRANGE", key, KeyValueBytes(String(start)), KeyValueBytes(String(start + Self.maxCollectionMembers - 1))]
        case .stream:
            (count, read) = ("XLEN", ["XRANGE", key, KeyValueBytes(next ?? "-"), "+", "COUNT", batch])
        }
        let replies = try await Self.send([["PTTL", key], [count, key], read], on: client)
        // -2 when the key has gone since its type was asked for, -1 without
        // an expiry: https://redis.io/docs/latest/commands/pttl/
        guard let left = replies[0].integer, left != -2 else { return KeyValuePage(value: .none) }
        let total = replies[1].integer, reply = replies[2]
        func page(_ value: KeyValueValue, next: String?) -> KeyValuePage {
            KeyValuePage(value: value, total: total, next: next, timeLeft: left >= 0 ? Double(left) / 1000 : nil)
        }
        let found = reply.items.last?.items ?? []
        switch type {
        case .none, .unknown, .other:
            return KeyValuePage(value: .none)
        case .string:
            guard let bytes = reply.bytes else { return KeyValuePage(value: .none) }
            guard next == nil, let total, total > Self.maxStringUnasked else { return page(.string(bytes), next: nil) }
            let start = KeyValueBytes.withoutCutCharacter(bytes.data.prefix(Self.shownOfLongString))
            return page(.string(KeyValueBytes(Data(start))), next: "whole")
        case .hash:
            return page(.hash(Self.fields(in: found)), next: Self.nextCursor(in: reply.items))
        case .set:
            return page(.set(found.compactMap(\.bytes)), next: Self.nextCursor(in: reply.items))
        case .sortedSet:
            let members = Self.fields(in: found).map {
                SortedSetMember(member: $0.name, score: $0.value.text.flatMap(Double.init) ?? .nan)
            }
            return page(.sortedSet(members), next: Self.nextCursor(in: reply.items))
        case .list:
            let end = (Int(next ?? "0") ?? 0) + reply.items.count
            let hasMore = !reply.items.isEmpty && end < total ?? 0
            return page(.list(reply.items.compactMap(\.bytes)), next: hasMore ? String(end) : nil)
        case .stream:
            let entries = reply.items.compactMap { entry -> KeyValueStreamEntry? in
                guard let id = entry.items.first?.text else { return nil }
                return KeyValueStreamEntry(id: id, fields: Self.fields(in: entry.items.last?.items ?? []))
            }
            let isFull = entries.count == Self.maxCollectionMembers
            return page(.stream(entries), next: isFull ? entries.last.flatMap { Self.streamID(after: $0.id) } : nil)
        }
    }

    /// Names and values in turn, as the older protocol lists them.
    private static func fields(in items: [KeyValueReply]) -> [KeyValueField] {
        stride(from: 0, to: items.count - 1, by: 2).compactMap { index in
            guard let name = items[index].bytes, let value = items[index + 1].bytes else { return nil }
            return KeyValueField(name: name, value: value)
        }
    }

    /// The smallest ID behind `id`. Servers before 6.2 do not know the form
    /// `(id` for an open start: https://redis.io/docs/latest/commands/xrange/
    private static func streamID(after id: String) -> String? {
        let parts = id.split(separator: "-")
        guard parts.count == 2, let sequence = UInt64(parts[1]), sequence < .max else { return nil }
        return "\(parts[0])-\(sequence + 1)"
    }

    public func ttl(_ key: KeyValueBytes) async throws -> TimeInterval? {
        // -1 without an expiry, -2 without the key. Both mean "no TTL" here:
        // that a key is gone is what `page` says.
        guard let left = try await Self.send(["PTTL", key], on: client).integer, left >= 0 else { return nil }
        return Double(left) / 1000
    }

    public func memoryUsage(of keys: [KeyValueBytes]) async throws -> [Int?] {
        try await Self.send(keys.map { ["MEMORY", "USAGE", $0] }, on: client).map(\.integer)
    }

    public func write(_ change: KeyValueChangeSet) async throws {
        let client = self.client
        switch change {
        case .create(let key, let value, let ttl):
            let expiry: [KeyValueBytes] = ttl.map { ["EX", Self.number(Int($0))] } ?? []
            // SET with NX answers nil when it did nothing.
            guard try await Self.send(["SET", key, value, "NX"] + expiry, on: client) != .null else {
                throw KeyValueWriteError.keyExists(key)
            }
        case .stringReplace(let key, let value, let expected):
            // KEEPTTL is as old as the HELLO that valkey-swift signs on with,
            // both of 6.0, so no server that is connected lacks it:
            // https://redis.io/docs/latest/commands/set/
            try await replace(in: key, reading: ["GET", key], on: client) { $0.bytes == expected } with: { _ in
                [["SET", key, value, "XX", "KEEPTTL"]]
            }
        case .delete(let key):
            _ = try await Self.send(["DEL", key], on: client)
        case .expire(let key, let ttl):
            try await changeExpiry(["EXPIRE", key, Self.number(Int(ttl))], on: client)
        case .expireAt(let key, let date):
            try await changeExpiry(["EXPIREAT", key, Self.number(Int(date.timeIntervalSince1970))], on: client)
        case .persist(let key):
            // 0 also answers for a key that has no expiry, which is what was
            // asked for.
            guard try await Self.send(["PERSIST", key], on: client).integer == 0 else { return }
            guard try await Self.send(["EXISTS", key], on: client).integer == 1 else { throw KeyValueWriteError.keyMissing }
        case .hashFieldSet(let key, let field, let value):
            guard try await add(["HSETNX", key, field, value], to: key, on: client)?.integer == 1 else {
                throw KeyValueWriteError.memberExists(field)
            }
        case .hashFieldReplace(let key, let field, let value, let expected):
            try await replace(in: key, reading: ["HGET", key, field], on: client) { $0.bytes == expected } with: { connection in
                let set: [KeyValueBytes] = ["HSET", key, field, value]
                guard let time = try await Self.expiry(ofField: field, in: key, on: connection) else { return [set] }
                return [set, ["HPEXPIREAT", key, time, "FIELDS", "1", field]]
            }
        case .hashFieldDelete(let key, let field):
            _ = try await Self.send(["HDEL", key, field], on: client)
        case .listPush(let key, let value, let end):
            let command: KeyValueBytes = end == .head ? "LPUSHX" : "RPUSHX"
            guard try await Self.send([command, key, value], on: client).integer != 0 else { throw KeyValueWriteError.keyMissing }
        case .listRemove(let key, let index, let value):
            try await removeListElement(at: Self.number(index), holding: value, from: key, on: client)
        case .setAdd(let key, let member):
            _ = try await add(["SADD", key, member], to: key, on: client)
        case .setRemove(let key, let member):
            _ = try await Self.send(["SREM", key, member], on: client)
        case .sortedSetAdd(let key, let member, let score):
            guard try await add(["ZADD", key, "NX", Self.number(score), member], to: key, on: client)?.integer == 1 else {
                throw KeyValueWriteError.memberExists(member)
            }
        case .sortedSetScore(let key, let member, let score, let expected):
            try await replace(in: key, reading: ["ZSCORE", key, member], on: client) { $0.number == expected } with: { _ in
                [["ZADD", key, "XX", Self.number(score), member]]
            }
        case .sortedSetRemove(let key, let member):
            _ = try await Self.send(["ZREM", key, member], on: client)
        case .streamAdd(let key, let field, let value):
            try await append(field, value, toStream: key, on: client)
        }
    }

    /// Adds to a collection with `command`, which would make one that has
    /// expired or was deleted meanwhile again, without the expiry it had. So
    /// it runs only while the key is there. LPUSHX, RPUSHX and NOMKSTREAM say
    /// the same in one command, which matters for lists and streams: others
    /// write to them all the time.
    private func add(_ command: [KeyValueBytes], to key: KeyValueBytes, on client: ValkeyClient) async throws -> KeyValueReply? {
        do {
            let replies = try await replace(in: key, reading: ["EXISTS", key], on: client) { $0.integer == 1 } with: { _ in [command] }
            return replies.first
        } catch KeyValueWriteError.valueChanged(let now) where now?.text != "1" {
            throw KeyValueWriteError.keyMissing
        }
    }

    private func append(
        _ field: KeyValueBytes, _ value: KeyValueBytes, toStream key: KeyValueBytes, on client: ValkeyClient
    ) async throws {
        do {
            let reply = try await Self.send(["XADD", key, "NOMKSTREAM", "*", field, value], on: client)
            guard reply != .null else { throw KeyValueWriteError.keyMissing }
        } catch let refusal as KeyValueServerError where refusal.message.contains("Invalid stream ID") {
            // Servers before 6.2 take the option for an ID (`t_stream.c` of
            // Redis 6.0.0, read and not tried).
            _ = try await add(["XADD", key, "*", field, value], to: key, on: client)
        }
    }

    private static func number(_ value: Int) -> KeyValueBytes { KeyValueBytes(String(value)) }
    private static func number(_ value: Double) -> KeyValueBytes { KeyValueBytes(String(value)) }

    private func changeExpiry(_ command: [KeyValueBytes], on client: ValkeyClient) async throws {
        guard try await Self.send(command, on: client).integer == 1 else { throw KeyValueWriteError.keyMissing }
    }

    /// When a field of a hash expires, in milliseconds since 1970. HSET would
    /// take that from it (seen on Valkey 9.2.2). Nil without an expiry, and on
    /// a server that knows none for fields. Any other refusal, as for a login
    /// without the right to ask, stops the write: the expiry can be there.
    private static func expiry(
        ofField field: KeyValueBytes, in key: KeyValueBytes, on connection: ValkeyConnection
    ) async throws -> KeyValueBytes? {
        let command = RedisCommand(["HPEXPIRETIME", key, "FIELDS", "1", field])
        let reply: KeyValueReply
        do {
            reply = KeyValueReply(try await connection.execute(command))
        } catch where isUnknownCommand(error.message) {
            return nil
        }
        guard let time = reply.items.first?.integer, time > 0 else { return nil }
        return KeyValueBytes(String(time))
    }

    static func isUnknownCommand(_ message: String?) -> Bool { message?.hasPrefix("ERR unknown command") == true }

    /// Runs `commands` as one transaction, and only while `reading` still
    /// answers what `isExpected` accepts. WATCH makes the server drop the
    /// transaction when the key changed after it was read
    /// (https://redis.io/docs/latest/develop/using-commands/transactions/).
    /// It watches the whole key, so another field of the hash or the expiry
    /// can be what changed, and then it is read again.
    ///
    /// - Returns: what the server answered to each of `commands`.
    @discardableResult
    private func replace(
        in key: KeyValueBytes, reading: [KeyValueBytes], on client: ValkeyClient,
        while isExpected: @Sendable (KeyValueReply) -> Bool,
        with commands: @Sendable (ValkeyConnection) async throws -> [[KeyValueBytes]]
    ) async throws -> [KeyValueReply] {
        do {
            return try await client.withConnection { connection -> [KeyValueReply] in
                var last: KeyValueBytes?
                for _ in 0..<20 {
                    _ = try await connection.execute(RedisCommand(["WATCH", key]))
                    let changes: [any ValkeyCommand]
                    do {
                        let now = try await Self.reply(to: reading, on: connection)
                        last = now.bytes
                        guard isExpected(now) else { throw KeyValueWriteError.valueChanged(now: now.bytes) }
                        changes = try await commands(connection).map { RedisCommand($0) }
                    } catch {
                        // The connection goes back to the pool.
                        _ = try? await connection.execute(RedisCommand(["UNWATCH"]))
                        throw error
                    }
                    if let replies = try await Self.run(changes, on: connection) { return replies }
                }
                throw KeyValueWriteError.valueChanged(now: last)
            }
        } catch {
            throw readable(error)
        }
    }

    /// A key that holds another type by now has changed.
    private static func reply(to command: [KeyValueBytes], on connection: ValkeyConnection) async throws -> KeyValueReply {
        do {
            return KeyValueReply(try await connection.execute(RedisCommand(command)))
        } catch where error.message?.hasPrefix("WRONGTYPE") == true {
            return .null
        }
    }

    /// Nil when a watched key changed and nothing was done.
    private static func run(_ commands: [any ValkeyCommand], on connection: ValkeyConnection) async throws -> [KeyValueReply]? {
        do {
            var replies: [KeyValueReply] = []
            for result in try await connection.transaction(commands) { replies.append(KeyValueReply(try result.get())) }
            return replies
        } catch ValkeyTransactionError.transactionAborted {
            return nil
        } catch ValkeyTransactionError.transactionErrors(let queued, let failure) {
            // The refused command says more than EXEC, which only answers
            // that an earlier one failed.
            for case .failure(let refused) in queued { throw refused }
            throw failure
        }
    }

    /// No command removes the element at an index, LREM takes a value, and
    /// equal elements are common. So the element is first set to a mark no
    /// other element has and the mark is then removed, in one transaction.
    private func removeListElement(
        at index: KeyValueBytes, holding value: KeyValueBytes, from key: KeyValueBytes, on client: ValkeyClient
    ) async throws {
        let mark = KeyValueBytes("berrydb-removed-\(UUID().uuidString)")
        do {
            try await replace(in: key, reading: ["LINDEX", key, index], on: client) { $0.bytes == value } with: { _ in
                [["LSET", key, index, mark], ["LREM", key, "1", mark]]
            }
        } catch KeyValueWriteError.valueChanged {
            throw KeyValueWriteError.listChanged
        }
    }

    public func openChannel(database: Int, timeLimit: Duration?) async throws -> any KeyValueChannel {
        var configuration = channelConfiguration
        // The client has no way to say that there is no limit.
        let limit = timeLimit ?? .seconds(86_400)
        (configuration.commandTimeout, configuration.blockingCommandTimeout) = (limit, limit)
        configuration.databaseNumber = database
        return try await RedisChannel.open(address, configuration, within: Self.connectTimeout)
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

    /// Modules name their types themselves, such as `ReJSON-RL`:
    /// https://valkey.io/commands/type/
    static func keyType(named name: String?) -> KeyValueType {
        switch name {
        case "string": return .string
        case "hash": return .hash
        case "list": return .list
        case "set": return .set
        case "zset": return .sortedSet
        case "stream": return .stream
        case "none", nil: return .none
        case let name?: return .other(name)
        }
    }
}
