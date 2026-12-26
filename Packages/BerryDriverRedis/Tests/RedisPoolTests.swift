import BerryDriverKit
import BerryDriverTestKit
import BerryKeyValueKit
import Foundation
import Testing

@testable import BerryDriverRedis

/// Against the server of `BERRYDB_TEST_REDIS_BUSY`, which no other suite
/// uses. The same key holds "zero" in database 0 and "three" in database 3,
/// and the connection under test is on database 3.
@Suite("Redis connections on their database", .enabled(if: RedisTestServer.redisBusy != nil), .serialized)
struct RedisPoolTests {
    @available(macOS 15, *)
    private struct Servers {
        let key: KeyValueBytes
        let tested: RedisConnection
        /// On database 0, beside the pool of `tested`.
        let control: any KeyValueChannel
    }

    @available(macOS 15, *)
    private func connect(user: String? = nil, database: Int) async throws -> RedisConnection {
        let server = RedisTestServer.redisBusy!
        return try await RedisConnection(config: ConnectionConfig(
            driver: .redis, name: "test", host: server.host, port: server.port, username: user,
            // Any will do for a user without one.
            password: user == nil ? nil : "none", database: String(database), tlsMode: .disable
        ))
    }

    @available(macOS 15, *)
    @discardableResult
    private func send(_ line: String, _ channel: any KeyValueChannel) async throws -> KeyValueReply {
        try await channel.send(try KeyValueCommandLine.arguments(of: line), waits: false)
    }

    @available(macOS 15, *)
    private func withServers(user: String? = nil, _ test: (Servers) async throws -> Void) async throws {
        let owner = try await connect(database: 0)
        let control = try await owner.openChannel(database: 0, timeLimit: .seconds(30))
        let key = "berry:pool:\(UUID().uuidString)"
        for line in ["SELECT 3", "SET \(key) three EX 600", "SELECT 0", "SET \(key) zero EX 600"] {
            #expect(try await send(line, control) == .status("OK"))
        }
        if let user { #expect(try await send("ACL SETUSER \(user) on nopass ~* +@all", control) == .status("OK")) }
        var failure: (any Error)?
        do {
            let tested = try await connect(user: user, database: 3)
            do { try await test(Servers(key: KeyValueBytes(key), tested: tested, control: control)) } catch { failure = error }
            await tested.close()
        } catch {
            failure = error
        }
        // Answers an error when no script runs any more.
        _ = try? await send("SCRIPT KILL", control)
        if let user { _ = try? await send("ACL DELUSER \(user)", control) }
        control.close()
        await owner.close()
        if let failure { throw failure }
    }

    /// The key there has its value and its ten minutes.
    @available(macOS 15, *)
    private func expectDatabase0Untouched(_ servers: Servers) async throws {
        #expect(try await send("GET \(servers.key.display)", servers.control) == .bytes("zero"))
        let left = try await send("PTTL \(servers.key.display)", servers.control).integer
        #expect(left ?? 0 > 300_000)
    }

    /// HELLO is answered while a script runs over its time, SELECT is not, so
    /// a connection that is opened then stays on database 0.
    @Test(.timeLimit(.minutes(2)))
    func aConnectionOpenedWhileAScriptRunsIsNotUsedOnDatabase0() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServers { servers in
            let tested = servers.tested, key = servers.key, control = servers.control
            let script = try await tested.openChannel(database: 0, timeLimit: .seconds(60))
            defer { script.close() }
            // The pool has to open a new connection for what comes next.
            let killed = try await send("CLIENT KILL DB 3", control).integer
            #expect(killed ?? 0 > 0)
            let running = Task { try await send(#"EVAL "while true do end" 0"#, script) }
            var isBusy = false
            for _ in 0..<1000 where !isBusy {
                if case .error(let message) = try await send("PING", control) { isBusy = message.hasPrefix("BUSY") }
                if !isBusy { try await Task.sleep(for: .milliseconds(10)) }
            }
            #expect(isBusy)
            // Several, because the first can meet a connection that the
            // server has just closed.
            let reads = Task {
                var answers: [KeyValueValue] = []
                for _ in 0..<5 {
                    if let value = try? await tested.get(key) { answers.append(value) }
                }
                return answers
            }
            // Time for a connection to be opened. Less of it can only hide a
            // fault, not make one up.
            try await Task.sleep(for: .seconds(1))
            #expect(try await send("SCRIPT KILL", control) == .status("OK"))
            _ = try? await running.value
            #expect(await reads.value.allSatisfy { $0 == .string("three") })

            for _ in 0..<5 { #expect(try await tested.get(key) == .string("three")) }
            #expect(try await tested.scan(pattern: key.display, cursor: nil).entries.map(\.key) == [key])
            try await tested.write(.expire(key: key, ttl: 300))
            try await tested.write(.stringReplace(key: key, value: "new", expected: "three"))
            try await tested.write(.delete(key: key))
            #expect(try await tested.get(key) == .none)
            try await expectDatabase0Untouched(servers)
        }
    }

    /// Nothing is read or written, and the server's reason is what the person
    /// reads.
    @Test(.timeLimit(.minutes(1)))
    func aLoginThatLosesItsRightToTheDatabaseIsToldSo() async throws {
        guard #available(macOS 15, *) else { return }
        let user = "berry-pool-\(UUID().uuidString.prefix(8))"
        try await withServers(user: user) { servers in
            let tested = servers.tested, key = servers.key, control = servers.control
            #expect(try await tested.get(key) == .string("three"))
            #expect(try await send("ACL SETUSER \(user) -select", control) == .status("OK"))
            let killed = try await send("CLIENT KILL USER \(user)", control).integer
            #expect(killed ?? 0 > 0)
            let actions: [@Sendable () async throws -> Void] = [
                { _ = try await tested.get(key) },
                { _ = try await tested.ttl(key) },
                { _ = try await tested.scan(pattern: "*", cursor: nil) },
                { _ = try await tested.memoryUsage(of: [key]) },
                { try await tested.write(.stringReplace(key: key, value: "new", expected: "zero")) },
                { try await tested.write(.expire(key: key, ttl: 5)) },
                { try await tested.write(.delete(key: key)) },
            ]
            for (index, action) in actions.enumerated() {
                var reason: String?
                // One that meets a connection the server has just closed says
                // only that it is lost.
                for _ in 0..<20 where reason == nil {
                    do {
                        try await action()
                        Issue.record("action \(index) ran")
                        break
                    } catch let refusal as KeyValueServerError {
                        reason = refusal.message
                    } catch KeyValueConnectionError.lost {
                        continue
                    }
                }
                #expect(reason?.hasPrefix("NOPERM") == true, "action \(index)")
            }
            try await expectDatabase0Untouched(servers)

            #expect(try await send("ACL SETUSER \(user) +select", control) == .status("OK"))
            #expect(try await tested.get(key) == .string("three"))
        }
    }
}
