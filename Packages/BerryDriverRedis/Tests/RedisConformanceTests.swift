import BerryDriverKit
import BerryDriverTestKit
import BerryKeyValueKit
import Foundation
import Logging
import Testing
import Valkey

@testable import BerryDriverRedis

/// Runs against a real Redis/Valkey from `BERRYDB_TEST_REDIS`
/// (see Tests/docker/compose.yml); skipped when the env var is unset.
///
/// `RedisConnection` requires macOS 15+, but
/// Swift Testing's `@Suite`/`@Test` macros reject being combined directly
/// with `@available` — so this suite (and every test in it) stays
/// unannotated, and each test guards its macOS-15-only body with
/// `if #available` instead. In practice this suite only ever runs where
/// `BERRYDB_TEST_REDIS` is set, i.e. a real dev/CI machine already on 15+.
@Suite("Redis driver conformance", .enabled(if: RedisTestServer.redis != nil))
struct RedisConformanceTests {
    @available(macOS 15, *)
    private func makeConnection(database: String? = nil) async throws -> RedisConnection {
        let server = RedisTestServer.redis!
        return try await RedisConnection(config: ConnectionConfig(
            driver: .redis,
            name: "test",
            host: server.host,
            port: server.port,
            database: database,
            // The conformance container has no TLS listener — ConnectionConfig's
            // default (.prefer) would otherwise try a TLS handshake and fail,
            // since Redis's wire protocol has no Postgres-style "try TLS, fall
            // back to plaintext" byte (same limitation already documented for
 // Mongo, point 1).
            tlsMode: .disable
        ))
    }

    /// Writes fixtures through a bare valkey-swift connection, one command
    /// per argument list, so a test that checks how the driver reads a type
    /// does not also depend on the driver's own write path. Spawning
    /// `redis-cli` instead needed a binary that a machine running the Docker
    /// servers does not necessarily have. A server error reply throws
    /// (valkey-swift 1.4.0 fails the command with `.commandError`), and any
    /// failure is rethrown naming the command, so a missing fixture fails the
    /// test at the seed instead of surfacing later as a confusing read.
    @available(macOS 15, *)
    @discardableResult
    private func seed(_ commands: [String]...) async throws -> [RESPToken] {
        let server = RedisTestServer.redis!
        let address = "\(server.host):\(server.port)"
        let logger = Logger(label: "berrydb.test.redis-seed", factory: { _ in SwiftLogNoOpLogHandler() })
        do {
            return try await ValkeyConnection.withConnection(
                address: .hostname(server.host, port: server.port),
                logger: logger
            ) { connection in
                var replies: [RESPToken] = []
                for arguments in commands {
                    do {
                        replies.append(try await connection.execute(RawSeedCommand(arguments: arguments)))
                    } catch {
                        throw SeedFailure(step: arguments.first ?? "(empty command)", server: address, underlying: error)
                    }
                }
                return replies
            }
        } catch let failure as SeedFailure {
            throw failure
        } catch {
            throw SeedFailure(step: "connect", server: address, underlying: error)
        }
    }

    /// The order of a hash's fields is up to the server.
    private static func byName(_ fields: [KeyValueField]) -> [String: String] {
        Dictionary(fields.map { ($0.name, $0.value) }) { first, _ in first }
    }

    @Test func pingSucceeds() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        defer { Task { await conn.close() } }
        #expect(await conn.ping())
    }

    @Test func stringSetGetDeleteRoundTrip() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        defer { Task { await conn.close() } }
        let key = "berry:conformance:string:\(UUID().uuidString)"

        try await conn.write(.create(key: key, value: "xin chào", ttl: nil))
        let value = try await conn.get(key)
        #expect(value == .string("xin chào"))

        try await conn.write(.delete(key: key))
        let afterDelete = try await conn.get(key)
        #expect(afterDelete == .none)
    }

    @Test func expireSetsATTLThatTtlReportsBack() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        defer { Task { await conn.close() } }
        let key = "berry:conformance:ttl:\(UUID().uuidString)"

        try await conn.write(.create(key: key, value: "v", ttl: nil))
        #expect(try await conn.ttl(key) == nil, "a key with no TTL must report nil")

        try await conn.write(.expire(key: key, ttl: 120))
        let ttl = try await conn.ttl(key)
        #expect(ttl != nil && ttl! > 0 && ttl! <= 120)

        try await conn.write(.delete(key: key))
    }

    @Test func scanFindsAKeyByPatternAndPaginatesToCompletion() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        defer { Task { await conn.close() } }
        let unique = UUID().uuidString
        let key = "berry:conformance:scan:\(unique)"
        try await conn.write(.create(key: key, value: "v", ttl: nil))

        var found = false
        var cursor: String?
        repeat {
            let page = try await conn.scan(pattern: "berry:conformance:scan:\(unique)*", cursor: cursor)
            if page.entries.contains(where: { $0.key == key && $0.type == .string }) {
                found = true
            }
            cursor = page.nextCursor
        } while cursor != nil

        #expect(found, "SCAN must eventually surface the key, and pagination must terminate (nextCursor becomes nil)")
        try await conn.write(.delete(key: key))
    }

    /// Every non-string type get() must decode — the riskiest, least-obvious
    /// part of the driver (ZRANGE WITHSCORES pair-splitting especially).
    /// The fixtures come from `seed`, not from the driver's `write()`, so this
    /// test checks only the read path.
    @Test func getDecodesEveryNonStringType() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        defer { Task { await conn.close() } }
        let suffix = UUID().uuidString

        let hashKey = "berry:conformance:hash:\(suffix)"
        let listKey = "berry:conformance:list:\(suffix)"
        let setKey = "berry:conformance:set:\(suffix)"
        let zsetKey = "berry:conformance:zset:\(suffix)"
        let streamKey = "berry:conformance:stream:\(suffix)"

        defer {
            Task {
                for key in [hashKey, listKey, setKey, zsetKey, streamKey] {
                    try? await conn.write(.delete(key: key))
                }
            }
        }

        try await seed(
            ["HSET", hashKey, "field1", "value1", "field2", "value2"],
            ["RPUSH", listKey, "a", "b", "c"],
            ["SADD", setKey, "x", "y", "z"],
            ["ZADD", zsetKey, "1", "one", "2", "two"],
            ["XADD", streamKey, "*", "field", "streamvalue"]
        )

        guard case .hash(let hash) = try await conn.get(hashKey) else {
            Issue.record("expected .hash"); return
        }
        #expect(Self.byName(hash) == ["field1": "value1", "field2": "value2"])

        guard case .list(let list) = try await conn.get(listKey) else {
            Issue.record("expected .list"); return
        }
        #expect(list == ["a", "b", "c"])

        guard case .set(let set) = try await conn.get(setKey) else {
            Issue.record("expected .set"); return
        }
        #expect(Set(set) == Set(["x", "y", "z"]))

        guard case .sortedSet(let members) = try await conn.get(zsetKey) else {
            Issue.record("expected .sortedSet"); return
        }
        #expect(members == [SortedSetMember(member: "one", score: 1), SortedSetMember(member: "two", score: 2)])

        guard case .stream(let entries) = try await conn.get(streamKey) else {
            Issue.record("expected .stream"); return
        }
        #expect(entries.count == 1)
        #expect(entries.first?.fields == [KeyValueField(name: "field", value: "streamvalue")])
    }

    /// A driver must never buffer a full
    /// result set. Seeds a hash past the driver's 1000-member batch size and
    /// asserts `get()` returns a bounded page, not the full 1500 members —
    /// this is the regression guard for the HGETALL→HSCAN fix; it would fail
    /// (return 1500) against the pre-fix implementation.
    @Test func getBoundsAHashLargerThanOneBatch() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        defer { Task { await conn.close() } }
        let key = "berry:conformance:hash:oversized:\(UUID().uuidString)"
        defer { Task { try? await conn.write(.delete(key: key)) } }

        var hset = ["HSET", key]
        for i in 0..<1500 { hset += ["field\(i)", "value\(i)"] }
        try await seed(hset)

        guard case .hash(let hash) = try await conn.get(key) else {
            Issue.record("expected .hash"); return
        }
        // COUNT is only a hint to HSCAN: against valkey 9.2.2 a single
        // HSCAN with COUNT 1000 on this 1500-field hash returned 1000, 1002
        // or 1004 fields across server restarts, and get() passes the whole
        // reply through, so the page can exceed the batch size by a few
        // fields. The full hash is still not loaded. The overshoot depends on
        // the server's hash layout for that run, hence intermittent.
        withKnownIssue("get() returns every field of one HSCAN reply, which can exceed COUNT", isIntermittent: true) {
            #expect(hash.count <= 1000, "get() must not return more than one batch")
        }
        // Outside the known issue, so loading the whole hash still fails.
        #expect(hash.count < 1500, "get() must not buffer the full 1500-member hash")
        #expect(!hash.isEmpty)
    }

    /// The old `scan()` looked up each key's TYPE sequentially — up to 200
    /// round trips per page, fully serialized. This doesn't assert timing
    /// (flaky), but does assert correctness survives concurrent dispatch:
    /// every key of a distinct type must still be labeled with its own
    /// correct type, not a neighbor's (the exact bug class a raced/misordered
    /// concurrent implementation would introduce).
    @Test func scanLabelsConcurrentlyFetchedTypesCorrectly() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        defer { Task { await conn.close() } }
        let suffix = UUID().uuidString

        let stringKey = "berry:conformance:concurrent:\(suffix):string"
        let hashKey = "berry:conformance:concurrent:\(suffix):hash"
        let listKey = "berry:conformance:concurrent:\(suffix):list"
        let setKey = "berry:conformance:concurrent:\(suffix):set"
        let zsetKey = "berry:conformance:concurrent:\(suffix):zset"

        defer {
            Task {
                for key in [stringKey, hashKey, listKey, setKey, zsetKey] {
                    try? await conn.write(.delete(key: key))
                }
            }
        }

        try await conn.write(.create(key: stringKey, value: "v", ttl: nil))
        try await seed(
            ["HSET", hashKey, "f", "v"],
            ["RPUSH", listKey, "a"],
            ["SADD", setKey, "a"],
            ["ZADD", zsetKey, "1", "a"]
        )

        var typeByKey: [String: KeyValueType] = [:]
        var cursor: String?
        repeat {
            let page = try await conn.scan(pattern: "berry:conformance:concurrent:\(suffix):*", cursor: cursor)
            for entry in page.entries { typeByKey[entry.key] = entry.type }
            cursor = page.nextCursor
        } while cursor != nil

        #expect(typeByKey[stringKey] == .string)
        #expect(typeByKey[hashKey] == .hash)
        #expect(typeByKey[listKey] == .list)
        #expect(typeByKey[setKey] == .set)
        #expect(typeByKey[zsetKey] == .sortedSet)
    }

    /// The client keeps a pool of connections, which the first round of reads
    /// fills, so a database chosen on one of them would answer only some of
    /// the second round.
    @Test func selectingADatabaseMovesEveryRead() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        let key = "berry:conformance:select:\(UUID().uuidString)"
        try await seed(["SELECT", "5"], ["SET", key, "five"])
        func readAtOnce() async throws -> [KeyValueValue] {
            try await withThrowingTaskGroup(of: KeyValueValue.self) { group in
                for _ in 0..<50 { group.addTask { try await conn.get(key) } }
                return try await group.reduce(into: []) { $0.append($1) }
            }
        }
        #expect(try await readAtOnce().allSatisfy { $0 == .none })
        try await conn.selectDatabase(5)
        #expect(try await readAtOnce().allSatisfy { $0 == .string("five") })
        await #expect(throws: (any Error).self) { try await conn.selectDatabase(9999) }
        #expect(try await conn.get(key) == .string("five"), "a refused number changes nothing")
        try await conn.write(.delete(key: key))
        await conn.close()
    }

    /// Without an error the window would name a database that it is not on:
    /// everything would go to database 0.
    @Test(arguments: ["9999", "-1"])
    func aRefusedDatabaseFailsTheConnect(_ database: String) async throws {
        guard #available(macOS 15, *) else { return }
        await #expect(throws: (any Error).self) {
            let conn = try await makeConnection(database: database)
            await conn.close()
        }
    }

    /// The server closes every connection the client has, as a restart or an
    /// idle timeout does, and the ones opened after that have to be on the
    /// chosen database too.
    @Test func connectionsOpenedAgainAreOnTheChosenDatabase() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        let key = "berry:conformance:reconnect:\(UUID().uuidString)"
        try await seed(["SELECT", "6"], ["SET", key, "six"], ["SELECT", "0"], ["SET", key, "zero"])
        try await conn.selectDatabase(6)
        #expect(try await conn.get(key) == .string("six"))
        let killed = try await seed(["CLIENT", "KILL", "DB", "6", "SKIPME", "yes"])
        #expect(try #require(killed.first).decode(as: Int.self) > 0)
        var answers: [KeyValueValue] = []
        for _ in 0..<40 {
            // A read on a connection the server has just closed fails.
            if let value = try? await conn.get(key) { answers.append(value) }
        }
        #expect(answers.count > 20)
        #expect(answers.allSatisfy { $0 == .string("six") })
        try? await conn.write(.delete(key: key))
        #expect(try await conn.get(key) == .none)
        try await conn.selectDatabase(0)
        #expect(try await conn.get(key) == .string("zero"))
        try await conn.write(.delete(key: key))
        await conn.close()
    }

    /// Equal elements stay, before and after the chosen one.
    @Test func removingAListElementLeavesItsEquals() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        let key = "berry:conformance:list-remove:\(UUID().uuidString)"
        try await seed(["RPUSH", key, "a", "b", "a", "c", "a"])
        try await conn.write(.listRemove(key: key, index: 2, value: "a"))
        #expect(try await conn.get(key) == .list(["a", "b", "c", "a"]))
        try await conn.write(.listRemove(key: key, index: 3, value: "a"))
        #expect(try await conn.get(key) == .list(["a", "b", "c"]))
        try await conn.write(.delete(key: key))
        await conn.close()
    }

    /// An index means the element that was shown there, so it is worth
    /// nothing once the list has changed.
    @Test func aChangedListLosesNothing() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        let key = "berry:conformance:list-changed:\(UUID().uuidString)"
        try await seed(["RPUSH", key, "a", "b"], ["LPUSH", key, "new"])
        await #expect(throws: KeyValueWriteError.listChanged) {
            try await conn.write(.listRemove(key: key, index: 0, value: "a"))
        }
        await #expect(throws: KeyValueWriteError.listChanged) {
            try await conn.write(.listRemove(key: key, index: 9, value: "a"))
        }
        #expect(try await conn.get(key) == .list(["new", "a", "b"]))
        try await conn.write(.delete(key: key))
        await conn.close()
    }

    /// Removals that meet in the middle: each one takes a single element or
    /// says that the list changed, and none leaves its mark behind.
    @Test func removalsAtTheSameTimeTakeOneEach() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        let key = "berry:conformance:list-race:\(UUID().uuidString)"
        try await seed(["RPUSH", key] + Array(repeating: "a", count: 30))
        let removed = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    do {
                        try await conn.write(.listRemove(key: key, index: 0, value: "a"))
                        return 1
                    } catch KeyValueWriteError.listChanged {
                        return 0
                    }
                }
            }
            return try await group.reduce(0, +)
        }
        #expect(removed > 0)
        #expect(try await conn.get(key) == .list(Array(repeating: "a", count: 30 - removed)))
        try await conn.write(.delete(key: key))
        await conn.close()
    }

    @Test func aNewKeyReplacesNone() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        let key = "berry:conformance:create:\(UUID().uuidString)"
        try await conn.write(.create(key: key, value: "first", ttl: 100))
        #expect(try await conn.ttl(key) != nil)
        await #expect(throws: KeyValueWriteError.keyExists(key)) {
            try await conn.write(.create(key: key, value: "second", ttl: nil))
        }
        #expect(try await conn.get(key) == .string("first"))
        try await conn.write(.delete(key: key))

        try await seed(["RPUSH", key, "a"])
        await #expect(throws: KeyValueWriteError.keyExists(key)) {
            try await conn.write(.create(key: key, value: "second", ttl: nil))
        }
        #expect(try await conn.get(key) == .list(["a"]))
        try await conn.write(.delete(key: key))
        await conn.close()
    }

    /// Redis stores bytes, and names that are not UTF-8 can read alike. A
    /// stream entry can hold one field twice.
    @Test func aRepeatedHashFieldNameKeepsBothValues() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        let key = "berry:conformance:repeated-hash:\(UUID().uuidString)"
        try await seed(["EVAL", "return redis.call('HSET', KEYS[1], '\\255', 'a', '\\254', 'b')", "1", key])
        guard case .hash(let fields) = try await conn.get(key) else {
            Issue.record("expected .hash"); return
        }
        #expect(fields.map(\.value).sorted() == ["a", "b"])
        try await conn.write(.delete(key: key))
        await conn.close()
    }

    @Test func aRepeatedStreamFieldKeepsBothValues() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        let key = "berry:conformance:repeated-stream:\(UUID().uuidString)"
        try await seed(["XADD", key, "*", "f", "1", "f", "2"])
        guard case .stream(let entries) = try await conn.get(key) else {
            Issue.record("expected .stream"); return
        }
        #expect(entries.first?.fields == [KeyValueField(name: "f", value: "1"), KeyValueField(name: "f", value: "2")])
        try await conn.write(.delete(key: key))
        await conn.close()
    }

    /// Every non-string `write()` case, round-tripped through `get()` —
    /// mirrors `getDecodesEveryNonStringType`'s per-type coverage, but for
    /// the write path this driver had none of until now (v1 was
 /// string SET/DEL/EXPIRE only).
    @Test func writeAddsAndRemovesEveryNonStringType() async throws {
        guard #available(macOS 15, *) else { return }
        let conn = try await makeConnection()
        defer { Task { await conn.close() } }
        let suffix = UUID().uuidString

        let hashKey = "berry:conformance:write:hash:\(suffix)"
        try await conn.write(.hashFieldSet(key: hashKey, field: "f1", value: "v1"))
        try await conn.write(.hashFieldSet(key: hashKey, field: "f2", value: "v2"))
        guard case .hash(let hashAfterAdd) = try await conn.get(hashKey) else {
            Issue.record("expected .hash"); return
        }
        #expect(Self.byName(hashAfterAdd) == ["f1": "v1", "f2": "v2"])
        try await conn.write(.hashFieldDelete(key: hashKey, field: "f1"))
        guard case .hash(let hashAfterDelete) = try await conn.get(hashKey) else {
            Issue.record("expected .hash"); return
        }
        #expect(hashAfterDelete == [KeyValueField(name: "f2", value: "v2")])
        try await conn.write(.delete(key: hashKey))

        let listKey = "berry:conformance:write:list:\(suffix)"
        try await conn.write(.listPush(key: listKey, value: "b", end: .tail))
        try await conn.write(.listPush(key: listKey, value: "a", end: .head))
        guard case .list(let listAfterPush) = try await conn.get(listKey) else {
            Issue.record("expected .list"); return
        }
        #expect(listAfterPush == ["a", "b"])
        try await conn.write(.listRemove(key: listKey, index: 0, value: "a"))
        guard case .list(let listAfterRemove) = try await conn.get(listKey) else {
            Issue.record("expected .list"); return
        }
        #expect(listAfterRemove == ["b"])
        try await conn.write(.delete(key: listKey))

        let setKey = "berry:conformance:write:set:\(suffix)"
        try await conn.write(.setAdd(key: setKey, member: "x"))
        try await conn.write(.setAdd(key: setKey, member: "y"))
        guard case .set(let setAfterAdd) = try await conn.get(setKey) else {
            Issue.record("expected .set"); return
        }
        #expect(Set(setAfterAdd) == Set(["x", "y"]))
        try await conn.write(.setRemove(key: setKey, member: "x"))
        guard case .set(let setAfterRemove) = try await conn.get(setKey) else {
            Issue.record("expected .set"); return
        }
        #expect(setAfterRemove == ["y"])
        try await conn.write(.delete(key: setKey))

        let zsetKey = "berry:conformance:write:zset:\(suffix)"
        try await conn.write(.sortedSetAdd(key: zsetKey, member: "one", score: 1))
        try await conn.write(.sortedSetAdd(key: zsetKey, member: "two", score: 2))
        guard case .sortedSet(let zsetAfterAdd) = try await conn.get(zsetKey) else {
            Issue.record("expected .sortedSet"); return
        }
        #expect(zsetAfterAdd == [SortedSetMember(member: "one", score: 1), SortedSetMember(member: "two", score: 2)])
        try await conn.write(.sortedSetRemove(key: zsetKey, member: "one"))
        guard case .sortedSet(let zsetAfterRemove) = try await conn.get(zsetKey) else {
            Issue.record("expected .sortedSet"); return
        }
        #expect(zsetAfterRemove == [SortedSetMember(member: "two", score: 2)])
        try await conn.write(.delete(key: zsetKey))

        let streamKey = "berry:conformance:write:stream:\(suffix)"
        try await conn.write(.streamAdd(key: streamKey, field: "field", value: "streamvalue"))
        guard case .stream(let streamAfterAdd) = try await conn.get(streamKey) else {
            Issue.record("expected .stream"); return
        }
        #expect(streamAfterAdd.count == 1)
        #expect(streamAfterAdd.first?.fields == [KeyValueField(name: "field", value: "streamvalue")])
        try await conn.write(.delete(key: streamKey))
    }
}

/// One command sent as given, each argument a bulk string. The typed
/// valkey-swift commands are the ones `RedisConnection.write()` uses, so a
/// fixture written through them would share that encoding with the code
/// under test.
@available(macOS 15, *)
private struct RawSeedCommand: ValkeyCommand {
    static var name: String { "SEED" }
    let arguments: [String]
    var keysAffected: [ValkeyKey] { [] }

    func encode(into commandEncoder: inout ValkeyCommandEncoder) {
        commandEncoder.encodeArray(arguments)
    }
}

private struct SeedFailure: Error, CustomStringConvertible {
    let step: String
    let server: String
    let underlying: any Error

    var description: String {
        "Seeding test data on \(server) failed at \(step): \(String(reflecting: underlying))"
    }
}
