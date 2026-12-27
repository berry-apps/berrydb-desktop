import BerryDriverKit
import BerryKeyValueKit
import Foundation
import NIOSSL
import Valkey

@available(macOS 15, *)
public actor RedisConnection: KeyValueConnection {
    public nonisolated let id = UUID()
    private let address: ValkeyServerAddress
    /// For `openChannel`, whose connection is not one of the pool.
    private let channelConfiguration: ValkeyConnectionConfiguration
    private var configuration: ValkeyClientConfiguration
    /// Every action on keys goes through `run`.
    private var pool: RedisPool
    /// The pool before the last move to a primary, for what still runs on it.
    private var earlierPool: RedisPool?
    private let following: RedisPrimary.Following
    private let isTunneled: Bool
    /// Where `pool` is, which is the primary after a move there.
    private var poolAddress: ValkeyServerAddress
    private var isClosed = false
    private let connectTimeout: Duration
    /// Counts the calls of `selectDatabase`, so that the last one wins.
    private var selections = 0

    public init(config: ConnectionConfig) async throws {
        try await self.init(config: config, connectTimeout: Self.connectTimeout)
    }

    /// `connectTimeout` is a parameter so a test can give a loaded machine
    /// more time.
    init(config: ConnectionConfig, connectTimeout: Duration) async throws {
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
        let tls = try Self.tlsSettings(for: config)
        let following = RedisPrimary.Following(config, tls: tls)
        self.following = following
        isTunneled = config.throughSSHTunnel
        // Without it a replica answers reads itself.
        configuration.enableClientCapaRedirect = following != .never
        // A channel stays on its server, so a replica answers its reads.
        channelConfiguration.enableClientCapaRedirect = false
        if let tls {
            configuration.tls = try .enable(tls.configuration, tlsServerName: tls.serverName)
            channelConfiguration.tls = try .enable(NIOSSLContext(configuration: tls.configuration), tlsServerName: tls.serverName)
        }
        self.channelConfiguration = channelConfiguration

        let address = Self.serverAddress(for: config)
        (self.address, poolAddress) = (address, address)
        self.configuration = configuration
        self.connectTimeout = connectTimeout
        pool = try await RedisPool.open(
            address, configuration, single: channelConfiguration, handshake: RedisHandshake(config: config), within: connectTimeout)
    }

    /// Through an SSH tunnel with TLS the tunnel's Unix domain socket, not
    /// its TCP port: `ConnectionConfig.tunnelSocketPath` says why.
    ///
    /// Without TLS there is no certificate to check, and the TCP port is
    /// dialed. A Unix socket connects at once, so SwiftNIO writes the
    /// client's first command while the channel is still becoming active. If
    /// the tunnel has closed the connection by then, that write closes the
    /// channel, and valkey-swift stops the process because it notes the
    /// connection as open only after the write (`setConnected` in
    /// ValkeyChannelHandler.swift, seen with 1.4.0 and 1.7.0). Over TCP the
    /// write waits until the channel is active, and with TLS until the
    /// handshake is done. Dial the socket for both once a release fixes
    /// https://github.com/valkey-io/valkey-swift/issues/430.
    static func serverAddress(for config: ConnectionConfig) -> ValkeyServerAddress {
        if config.dialsTunnelSocket, let socketPath = config.tunnelSocketPath { return .unixDomainSocket(path: socketPath) }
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
        if let known = try knownServerTLS(for: config) { return known }
        var tls = TLSConfiguration.makeClientConfiguration()
        if config.tlsMode.verifiesCertificate, let caCertPath = config.caCertPath {
            tls.trustRoots = .file(caCertPath)
        }
        if config.takesAnyCertificate {
            tls.certificateVerification = .none
            return (tls, try config.sniServerName(checksHostName: false))
        }
        return (tls, try config.sniServerName(checksHostName: true))
    }

    /// What holds the sign-in to the remembered certificates; nil without one.
    static func knownServerTLS(for config: ConnectionConfig) throws -> (configuration: TLSConfiguration, serverName: String?)? {
        guard !config.trustedCertificates.isEmpty else { return nil }
        guard let check = config.trustedCertificates.libraryCheck else {
            throw DriverError.connectionFailed(ServerQuestion.certificateNotUsable)
        }
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.certificateVerification = check.name == nil ? .noHostnameVerification : .fullVerification
        let roots = try check.roots.map { try NIOSSLCertificate(bytes: Array($0), format: .der) }
        if !check.addsSystemRoots {
            tls.trustRoots = .certificates(roots)
        } else if !roots.isEmpty {
            tls.additionalTrustRoots = [.certificates(roots)]
        }
        // SwiftNIO SSL takes no address as the name and then checks the one
        // it is connected to.
        let name = try check.name ?? config.sniServerName(checksHostName: false)
        return (tls, name.flatMap { ConnectionConfig.isIPAddress($0) ? nil : $0 })
    }

    /// Matches the default per-attempt connect timeout of SwiftNIO's
    /// `ClientBootstrap`, which valkey-swift uses for socket connections, so
    /// one slow attempt still fits.
    static let connectTimeout: Duration = .seconds(10)

    struct ServerTooOld: LocalizedError {
        var errorDescription: String? {
            "The server does not know the command HELLO, which came with Redis 6.0. BerryDB cannot connect to an older one."
        }
    }

    /// SELECT counts for the connection it is sent on
    /// (https://valkey.io/commands/select/), and the client keeps several of
    /// them. So a new pool takes over, whose connections are all on the
    /// database.
    public func selectDatabase(_ index: Int) async throws {
        selections += 1
        let selection = selections
        var selected = configuration
        selected.databaseNumber = index
        let newPool = try await RedisPool.open(address, selected, single: channelConfiguration, within: connectTimeout)
        guard !isClosed, selection == selections else {
            newPool.stop()
            throw CancellationError()
        }
        pool.stop()
        earlierPool?.stop()
        (configuration, pool, earlierPool, poolAddress) = (selected, newPool, nil, address)
    }

    /// Runs `action` on a connection of the pool. A replica refuses its first
    /// read or write with REDIRECT and the address of the primary
    /// (`processCommand` in `server.c` of Valkey 9.0.0, read and not tried),
    /// and it runs again: on the primary where `following` allows that and it
    /// can be reached, and on the replica otherwise, which then answers reads.
    private func run<Value: Sendable>(_ action: @Sendable (RedisPool.Lease) async throws -> Value) async throws -> Value {
        let used = pool
        do {
            do {
                return try await used.run(action)
            } catch let redirect as KeyValueServerError where redirect.message.hasPrefix(RedisPrimary.redirectMark) {
                let next = try await movedPool(after: redirect, from: used)
                return try await next.run(action)
            }
        } catch let refusal as KeyValueServerError {
            guard RedisPrimary.isReplicaRefusal(refusal.message) else { throw refusal }
            let role = try? await pool.run({ try await $0.send(["ROLE"]) })
            throw KeyValueServerError(
                message: RedisPrimary.text(for: refusal.message, role: role, throughTunnel: isTunneled))
        }
    }

    private func movedPool(after redirect: KeyValueServerError, from used: RedisPool) async throws -> RedisPool {
        // Another action has moved already, or another database was chosen.
        guard pool === used else { return pool }
        var next = configuration
        // One that names a primary without being asked to.
        guard next.enableClientCapaRedirect else { throw redirect }
        if let primary = RedisPrimary(redirect: redirect.message), following.leads(to: primary) {
            let target = ValkeyServerAddress.hostname(primary.host, port: primary.port)
            do {
                let there = try await RedisPool.open(target, next, single: channelConfiguration, within: connectTimeout)
                return try take(there, at: target, next, insteadOf: used)
            } catch {
                // The name can be one of another network, and the primary can
                // be down. The replica still has the data to read.
                guard !Task.isCancelled, !isClosed else { throw error }
                guard pool === used else { return pool }
            }
        }
        next.enableClientCapaRedirect = false
        let here = try await RedisPool.open(address, next, single: channelConfiguration, within: connectTimeout)
        return try take(here, at: address, next, insteadOf: used)
    }

    /// Makes `newPool` the one in use, unless another took over meanwhile.
    private func take(
        _ newPool: RedisPool, at target: ValkeyServerAddress, _ next: ValkeyClientConfiguration, insteadOf used: RedisPool
    ) throws -> RedisPool {
        guard !isClosed, pool === used else {
            newPool.stop()
            guard !isClosed else { throw CancellationError() }
            return pool
        }
        earlierPool?.stop()
        (configuration, pool, earlierPool, poolAddress) = (next, newPool, used, target)
        return newPool
    }

    /// Caps reads over the collection-shaped types so a full result set is
    /// never buffered: batches of 500-1000. A hash, list, set, sorted set or
    /// stream can hold millions of entries in real Redis usage, so each one
    /// comes in parts of this size, and the reader asks for the next.
    static let maxCollectionMembers = 1000
    /// What the members of one part may take together, as far as the server
    /// can estimate it: a thousand can be a thousand files.
    static let maxCollectionBytes = 8 << 20
    /// A string above this many bytes is not loaded without being asked for,
    /// and shows only its first `shownOfLongString`.
    static let maxStringUnasked = 1 << 20
    static let shownOfLongString = 64 << 10

    public func scan(pattern: String, cursor: String?) async throws -> KeyValueScanPage {
        try await run { try await Self.scan(pattern: pattern, cursor: cursor, on: $0) }
    }

    private static func scan(pattern: String, cursor: String?, on connection: RedisPool.Lease) async throws -> KeyValueScanPage {
        var command: [KeyValueBytes] = ["SCAN", KeyValueBytes(cursor ?? "0"), "COUNT", "1000"]
        if !pattern.isEmpty { command += ["MATCH", KeyValueBytes(pattern)] }
        let reply = try await connection.send(command).items
        let keys = reply.last?.items.compactMap(\.bytes) ?? []
        let types = try await Self.keyTypes(of: keys, on: connection)
        let entries = zip(keys, types).map { KeyValueEntry(key: $0, type: $1) }
        return KeyValueScanPage(entries: entries, nextCursor: Self.nextCursor(in: reply))
    }

    /// One round trip for all of them, not one for each key. SCAN also lists
    /// keys that the login has no right to and keys that move to another node
    /// of a cluster. The server refuses their TYPE, and the others still have
    /// one, so that the scan goes on.
    private static func keyTypes(of keys: [KeyValueBytes], on connection: RedisPool.Lease) async throws -> [KeyValueType] {
        guard !keys.isEmpty else { return [] }
        var types: [KeyValueType] = []
        for result in await connection.results(of: keys.map { ["TYPE", $0] }) {
            switch result {
            case .success(let reply):
                types.append(keyType(named: reply.text))
            case .failure(let reason):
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
        try await run { try await Self.page(key, after: next, on: $0) }
    }

    private static func page(_ key: KeyValueBytes, after next: String?, on connection: RedisPool.Lease) async throws -> KeyValuePage {
        let about = await connection.results(of: [["TYPE", key], ["MEMORY", "USAGE", key]])
        let type = Self.keyType(named: try about[0].get().text)
        // A login can lack the right to ask for the size.
        let size = (try? about[1].get())?.integer
        let limit = try await Self.membersAtOnce(of: key, type, taking: size, on: connection)
        let batch = KeyValueBytes(String(limit))
        let cursor = KeyValueBytes(next ?? "0")
        let count: KeyValueBytes, read: [KeyValueBytes]
        switch type {
        case .none, .unknown:
            return KeyValuePage(value: .none)
        case .other(let name):
            // Only its module can read it, and it still has an expiry.
            guard let left = try await connection.send(["PTTL", key]).integer, left != -2 else { return KeyValuePage(value: .none) }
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
            read = ["LRANGE", key, KeyValueBytes(String(start)), KeyValueBytes(String(start + limit - 1))]
        case .stream:
            (count, read) = ("XLEN", ["XRANGE", key, KeyValueBytes(next ?? "-"), "+", "COUNT", batch])
        }
        let replies = try await connection.send([["PTTL", key], [count, key], read])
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
            let isFull = entries.count == limit
            return page(.stream(entries), next: isFull ? entries.last.flatMap { Self.streamID(after: $0.id) } : nil)
        }
    }

    /// How many members a part has. Only a value that is large is counted
    /// first, which takes one more round trip.
    private static func membersAtOnce(
        of key: KeyValueBytes, _ type: KeyValueType, taking size: Int?, on connection: RedisPool.Lease
    ) async throws -> Int {
        guard let size, size > maxCollectionBytes else { return maxCollectionMembers }
        let count: KeyValueBytes
        switch type {
        case .hash: count = "HLEN"
        case .set: count = "SCARD"
        case .sortedSet: count = "ZCARD"
        case .list: count = "LLEN"
        case .stream: count = "XLEN"
        case .string, .none, .unknown, .other: return maxCollectionMembers
        }
        guard let total = try await connection.send([count, key]).integer, total > 0 else { return maxCollectionMembers }
        return membersAtOnce(size: size, total: total)
    }

    static func membersAtOnce(size: Int, total: Int) -> Int {
        let fitting = Double(maxCollectionBytes) / Double(size) * Double(total)
        return max(Int(min(fitting, Double(maxCollectionMembers))), 1)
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
        let reply = try await run { try await $0.send(["PTTL", key]) }
        guard let left = reply.integer, left >= 0 else { return nil }
        return Double(left) / 1000
    }

    public func memoryUsage(of keys: [KeyValueBytes]) async throws -> [Int?] {
        let commands: [[KeyValueBytes]] = keys.map { ["MEMORY", "USAGE", $0] }
        return try await run { try await $0.send(commands).map(\.integer) }
    }

    /// A connection that ends before the answer is reported as such, since
    /// the server may have carried the write out.
    public func write(_ change: KeyValueChangeSet) async throws {
        try await run { try await Self.write(change, on: $0) }
    }

    private static func write(_ change: KeyValueChangeSet, on connection: RedisPool.Lease) async throws {
        switch change {
        case .create(let key, let value, let ttl):
            let expiry: [KeyValueBytes] = ttl.map { ["EX", Self.number(Int($0))] } ?? []
            // SET with NX answers nil when it did nothing.
            guard try await connection.send(["SET", key, value, "NX"] + expiry) != .null else {
                throw KeyValueWriteError.keyExists(key)
            }
        case .stringReplace(let key, let value, let expected):
            // KEEPTTL is as old as the HELLO that valkey-swift signs on with,
            // both of 6.0, so no server that is connected lacks it:
            // https://redis.io/docs/latest/commands/set/
            try await replace(in: key, reading: ["GET", key], on: connection) { $0.bytes == expected } with: { _ in
                [["SET", key, value, "XX", "KEEPTTL"]]
            }
        case .delete(let key):
            _ = try await connection.send(["DEL", key])
        case .expire(let key, let ttl):
            try await changeExpiry(["EXPIRE", key, Self.number(Int(ttl))], on: connection)
        case .expireAt(let key, let date):
            try await changeExpiry(["EXPIREAT", key, Self.number(Int(date.timeIntervalSince1970))], on: connection)
        case .persist(let key):
            // 0 also answers for a key that has no expiry, which is what was
            // asked for.
            guard try await connection.send(["PERSIST", key]).integer == 0 else { return }
            guard try await connection.send(["EXISTS", key]).integer == 1 else { throw KeyValueWriteError.keyMissing }
        case .hashFieldSet(let key, let field, let value):
            guard try await add(["HSETNX", key, field, value], to: key, on: connection)?.integer == 1 else {
                throw KeyValueWriteError.memberExists(field)
            }
        case .hashFieldReplace(let key, let field, let value, let expected):
            try await replace(in: key, reading: ["HGET", key, field], on: connection) { $0.bytes == expected } with: { connection in
                let set: [KeyValueBytes] = ["HSET", key, field, value]
                guard let time = try await Self.expiry(ofField: field, in: key, on: connection) else { return [set] }
                return [set, ["HPEXPIREAT", key, time, "FIELDS", "1", field]]
            }
        case .hashFieldDelete(let key, let field):
            _ = try await connection.send(["HDEL", key, field])
        case .listPush(let key, let value, let end):
            let command: KeyValueBytes = end == .head ? "LPUSHX" : "RPUSHX"
            guard try await connection.send([command, key, value]).integer != 0 else { throw KeyValueWriteError.keyMissing }
        case .listRemove(let key, let index, let value):
            try await removeListElement(at: Self.number(index), holding: value, from: key, on: connection)
        case .setAdd(let key, let member):
            _ = try await add(["SADD", key, member], to: key, on: connection)
        case .setRemove(let key, let member):
            _ = try await connection.send(["SREM", key, member])
        case .sortedSetAdd(let key, let member, let score):
            guard try await add(["ZADD", key, "NX", Self.number(score), member], to: key, on: connection)?.integer == 1 else {
                throw KeyValueWriteError.memberExists(member)
            }
        case .sortedSetScore(let key, let member, let score, let expected):
            try await replace(in: key, reading: ["ZSCORE", key, member], on: connection) { $0.number == expected } with: { _ in
                [["ZADD", key, "XX", Self.number(score), member]]
            }
        case .sortedSetRemove(let key, let member):
            _ = try await connection.send(["ZREM", key, member])
        case .streamAdd(let key, let field, let value):
            try await append(field, value, toStream: key, on: connection)
        }
    }

    /// Adds to a collection with `command`, which would make one that has
    /// expired or was deleted meanwhile again, without the expiry it had. So
    /// it runs only while the key is there. LPUSHX, RPUSHX and NOMKSTREAM say
    /// the same in one command, which matters for lists and streams: others
    /// write to them all the time.
    private static func add(_ command: [KeyValueBytes], to key: KeyValueBytes, on connection: RedisPool.Lease) async throws -> KeyValueReply? {
        do {
            let replies = try await replace(in: key, reading: ["EXISTS", key], on: connection) { $0.integer == 1 } with: { _ in [command] }
            return replies.first
        } catch KeyValueWriteError.valueChanged(let now) where now?.text != "1" {
            throw KeyValueWriteError.keyMissing
        }
    }

    private static func append(
        _ field: KeyValueBytes, _ value: KeyValueBytes, toStream key: KeyValueBytes, on connection: RedisPool.Lease
    ) async throws {
        do {
            let reply = try await connection.send(["XADD", key, "NOMKSTREAM", "*", field, value])
            guard reply != .null else { throw KeyValueWriteError.keyMissing }
        } catch let refusal as KeyValueServerError where refusal.message.contains("Invalid stream ID") {
            // Servers before 6.2 take the option for an ID (`t_stream.c` of
            // Redis 6.0.0, read and not tried).
            _ = try await add(["XADD", key, "*", field, value], to: key, on: connection)
        }
    }

    private static func number(_ value: Int) -> KeyValueBytes { KeyValueBytes(String(value)) }
    private static func number(_ value: Double) -> KeyValueBytes { KeyValueBytes(String(value)) }

    private static func changeExpiry(_ command: [KeyValueBytes], on connection: RedisPool.Lease) async throws {
        guard try await connection.send(command).integer == 1 else { throw KeyValueWriteError.keyMissing }
    }

    /// When a field of a hash expires, in milliseconds since 1970. HSET would
    /// take that from it (seen on Valkey 9.2.2). Nil without an expiry, and on
    /// a server that knows none for fields. Any other refusal, as for a login
    /// without the right to ask, stops the write: the expiry can be there.
    private static func expiry(
        ofField field: KeyValueBytes, in key: KeyValueBytes, on connection: RedisPool.Lease
    ) async throws -> KeyValueBytes? {
        let reply: KeyValueReply
        do {
            reply = try await connection.send(["HPEXPIRETIME", key, "FIELDS", "1", field])
        } catch let refusal as KeyValueServerError where isUnknownCommand(refusal.message) {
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
    private static func replace(
        in key: KeyValueBytes, reading: [KeyValueBytes], on connection: RedisPool.Lease,
        while isExpected: @Sendable (KeyValueReply) -> Bool,
        with commands: @Sendable (RedisPool.Lease) async throws -> [[KeyValueBytes]]
    ) async throws -> [KeyValueReply] {
        var last: KeyValueBytes?
        for _ in 0..<20 {
            _ = try await connection.send(["WATCH", key])
            let changes: [[KeyValueBytes]]
            do {
                let now = try await Self.reply(to: reading, on: connection)
                last = now.bytes
                guard isExpected(now) else { throw KeyValueWriteError.valueChanged(now: now.bytes) }
                changes = try await commands(connection)
            } catch {
                // The connection goes back to the pool.
                _ = try? await connection.send(["UNWATCH"])
                throw error
            }
            if let replies = try await connection.transaction(changes) { return replies }
        }
        throw KeyValueWriteError.valueChanged(now: last)
    }

    /// A key that holds another type by now has changed.
    private static func reply(to command: [KeyValueBytes], on connection: RedisPool.Lease) async throws -> KeyValueReply {
        do {
            return try await connection.send(command)
        } catch let refusal as KeyValueServerError where refusal.message.hasPrefix("WRONGTYPE") {
            return .null
        }
    }

    /// No command removes the element at an index, LREM takes a value, and
    /// equal elements are common. So the element is first set to a mark no
    /// other element has and the mark is then removed, in one transaction.
    private static func removeListElement(
        at index: KeyValueBytes, holding value: KeyValueBytes, from key: KeyValueBytes, on connection: RedisPool.Lease
    ) async throws {
        let mark = KeyValueBytes("berrydb-removed-\(UUID().uuidString)")
        do {
            try await replace(in: key, reading: ["LINDEX", key, index], on: connection) { $0.bytes == value } with: { _ in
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
        // On the server that the keys are shown from.
        return try await RedisChannel.open(
            poolAddress, configuration, within: connectTimeout, throughTunnel: isTunneled)
    }

    public nonisolated func cancelCurrentQuery() {
        // No in-flight query state to cancel — every KeyValueConnection
        // method is a single, already-fast RESP round trip (capabilities
 // table does not claim cancelQuery).
    }

    public func ping() async -> Bool {
        await pool.isReachable()
    }

    public func close() async {
        isClosed = true
        pool.stop()
        earlierPool?.stop()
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
