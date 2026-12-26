import BerryDriverKit
import BerryDriverTestKit
import BerryKeyValueKit
import Foundation
import Testing

@testable import BerryDriverRedis

/// Against the server of `BERRYDB_TEST_REDIS`, as `RedisConformanceTests` is.
@Suite("Redis console connection", .enabled(if: RedisTestServer.redis != nil), .serialized)
struct RedisChannelTests {
    @available(macOS 15, *)
    private func withServer(_ test: (RedisConnection) async throws -> Void) async throws {
        let server = RedisTestServer.redis!
        let connection = try await RedisConnection(config: ConnectionConfig(
            driver: .redis, name: "test", host: server.host, port: server.port, tlsMode: .disable
        ))
        do { try await test(connection) } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    @available(macOS 15, *)
    private func send(_ line: String, _ channel: any KeyValueChannel) async throws -> KeyValueReply {
        let command = KeyValueCommand(try KeyValueCommandLine.arguments(of: line))
        return try await channel.send(command.arguments, waits: command.info?.waits ?? false)
    }

    /// Runs `test`, and then `line` whatever came of it, on a connection that
    /// `test` does not use.
    @available(macOS 15, *)
    private func with(_ connection: RedisConnection, undoing line: String, _ test: () async throws -> Void) async throws {
        let own = try await connection.openChannel(database: 0, timeLimit: nil)
        defer { own.close() }
        do { try await test() } catch {
            _ = try? await send(line, own)
            throw error
        }
        guard case .error(let message) = try await send(line, own) else { return }
        Issue.record("\(line): \(message)")
    }

    @Test func aChannelHasItsOwnDatabase() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServer { connection in
            let key = "berry:channel:\(UUID().uuidString)"
            let channel = try await connection.openChannel(database: 4, timeLimit: nil)
            defer { channel.close() }
            #expect(try await send("SET \(key) \"a\\xff b\" EX 300", channel) == .status("OK"))
            #expect(try await send("GET \(key)", channel) == .bytes(KeyValueBytes(Data([0x61, 0xFF, 0x20, 0x62]))))
            #expect(try await connection.get(KeyValueBytes(key)) == .none)
            #expect(try await send("SELECT 0", channel) == .status("OK"))
            #expect(try await send("GET \(key)", channel) == .null)
            #expect(try await send("SELECT 4", channel) == .status("OK"))
            #expect(try await send("DEL \(key)", channel) == .integer(1))
            await #expect(throws: (any Error).self) { _ = try await connection.openChannel(database: 9999, timeLimit: nil) }
        }
    }

    @Test func repliesKeepTheirShape() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServer { connection in
            let channel = try await connection.openChannel(database: 0, timeLimit: nil)
            defer { channel.close() }
            #expect(try await send("EVAL \"return {1, 'a', {}, false, {'b'}}\" 0", channel)
                == .list([.integer(1), .bytes("a"), .list([]), .null, .list([.bytes("b")])]))
            guard case .error(let message) = try await send("FROB s3cret", channel) else {
                Issue.record("an unknown command ran"); return
            }
            #expect(message.contains("with args beginning with"))
            guard case .map = try await send("CONFIG GET maxmemory", channel) else {
                Issue.record("expected a map"); return
            }
            // A text with its format in front of it.
            #expect(try await send("INFO server", channel).text?.hasPrefix("# Server") == true)
            #expect(try await send("CLIENT LIST", channel).text?.hasPrefix("id=") == true)
            #expect(try await send("MULTI", channel) == .status("OK"))
            #expect(try await send("INCR berry:channel:none", channel) == .status("QUEUED"))
            #expect(try await send("DISCARD", channel) == .status("OK"))
            #expect(try await send("PING", channel) == .status("PONG"))
        }
    }

    /// The other connections go on, and so does the one opened next.
    @Test(.timeLimit(.minutes(1)))
    func closingEndsACommandThatWaits() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServer { connection in
            let queue = "berry:channel:queue:\(UUID().uuidString)"
            let channel = try await connection.openChannel(database: 0, timeLimit: nil)
            guard case .integer(let id) = try await send("CLIENT ID", channel) else {
                Issue.record("no client ID"); return
            }
            let waiting = Task { try await send("BLPOP \(queue) 0", channel) }
            let other = try await connection.openChannel(database: 0, timeLimit: nil)
            defer { other.close() }
            var isBlocked = false
            for _ in 0..<1000 where !isBlocked {
                isBlocked = try await send("CLIENT LIST ID \(id)", other).text?.contains("cmd=blpop") == true
                if !isBlocked { try await Task.sleep(for: .milliseconds(10)) }
            }
            #expect(isBlocked)
            #expect(await connection.ping())
            channel.close()
            await #expect(throws: KeyValueConnectionError.lost) { _ = try await waiting.value }
            #expect(try await send("PING", other) == .status("PONG"))
        }
    }

    @Test func aTimeLimitEndsTheWait() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServer { connection in
            // The limit also counts for signing in, which takes its time on a
            // busy machine.
            let channel = try await connection.openChannel(database: 0, timeLimit: .seconds(5))
            defer { channel.close() }
            // The server never answers this one.
            await #expect(throws: KeyValueConnectionError.noAnswer) {
                _ = try await send("BLPOP berry:channel:none:\(UUID().uuidString) 0", channel)
            }
        }
    }

    @Test func aConnectionTheServerClosesIsLost() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServer { connection in
            let channel = try await connection.openChannel(database: 0, timeLimit: nil), other = try await connection.openChannel(database: 0, timeLimit: nil)
            defer { other.close() }
            guard case .integer(let id) = try await send("CLIENT ID", channel) else {
                Issue.record("no client ID"); return
            }
            #expect(try await send("CLIENT KILL ID \(id)", other) == .integer(1))
            await #expect(throws: KeyValueConnectionError.lost) { _ = try await send("PING", channel) }
        }
    }

    /// The server knows which of its commands write. None of them may pass
    /// for a read here.
    @Test func noWriteOfTheServerPassesForARead() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServer { connection in
            let channel = try await connection.openChannel(database: 0, timeLimit: nil)
            defer { channel.close() }
            var checked = 0
            func check(_ command: KeyValueReply) {
                let parts = command.items
                guard parts.count > 9, let name = parts[0].text else { return }
                parts[9].items.forEach(check)
                let flags = Set(parts[2].items.compactMap(\.text)), categories = Set(parts[6].items.compactMap(\.text))
                let words = name.split(separator: "|").map { KeyValueBytes(String($0)) }
                guard KeyValueCommandInfo.info(for: words) != nil else { return }
                checked += 1
                // SORT and its like write only with an option, which
                // KeyValueCommandTests checks.
                guard flags.contains("write"), !["sort", "getex", "georadius", "georadiusbymember"].contains(name) else { return }
                #expect(KeyValueCommand(words + ["x", "x"]).operation.effect != .read, "\(name) \(categories)")
            }
            try await send("COMMAND", channel).items.forEach(check)
            #expect(checked > 200)
        }
    }

    /// The commands the Server view reads, as this server answers them, also
    /// to a login that may do little.
    @Test func theServerViewIsAnswered() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServer { connection in
            let channel = try await connection.openChannel(database: 0, timeLimit: nil)
            defer { channel.close() }
            let info = try #require(try await send("INFO", channel).text)
            for name in ["run_id:", "uptime_in_seconds:", "used_memory:", "maxmemory:", "total_commands_processed:", "keyspace_hits:", "role:"] {
                #expect(info.contains("\r\n" + name), "\(name)")
            }
            #expect(try await send("CLIENT LIST", channel).text?.contains(" tot-mem=") == true)
            let threshold = try await send("CONFIG GET slowlog-log-slower-than", channel).items.last?.text ?? "10000"
            try await with(connection, undoing: "CONFIG SET slowlog-log-slower-than \(threshold)") {
                _ = try await send("CONFIG SET slowlog-log-slower-than 0", channel)
                _ = try await send("GET berry:channel:slow", channel)
            }
            let slow = try await send("SLOWLOG GET 256", channel).items
            let names = slow.compactMap { $0.items.count >= 6 ? $0.items[3].items.compactMap(\.text).joined(separator: " ") : nil }
            #expect(names.contains("GET berry:channel:slow"))

            let user = "berry-channel-\(UUID().uuidString.prefix(8))"
            try await with(connection, undoing: "ACL DELUSER \(user)") {
                #expect(try await send("ACL SETUSER \(user) on nopass ~* +ping +hello +auth +select", channel) == .status("OK"))
                #expect(try await send("AUTH \(user) x", channel) == .status("OK"))
                for line in ["INFO", "CLIENT LIST", "SLOWLOG GET 1", "CONFIG GET maxmemory"] {
                    guard case .error(let message) = try await send(line, channel) else {
                        Issue.record("\(line) was answered"); continue
                    }
                    #expect(message.hasPrefix("NOPERM"))
                }
            }
        }
    }
}
