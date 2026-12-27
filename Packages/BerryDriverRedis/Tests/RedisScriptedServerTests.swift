import BerryDriverKit
import BerryKeyValueKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import Synchronization
import Testing

@testable import BerryDriverRedis

/// A server in this process that answers as a busy one, or as a replica, which
/// sends the clients to its primary that ask for that with CLIENT CAPA. The
/// value of every key is the name of the database it was read from.
@available(macOS 15, *)
private final class ScriptedServer: Sendable {
    struct State {
        /// As while a script is over its time: SELECT is not answered.
        var isBusy = false
        /// Where a replica sends its clients; nil for a primary.
        var primary: Int?
        var primaryHost = "127.0.0.1"
        /// Sends every client there, and at every command from PING on.
        var redirectsAlways = false
        var redirectsPing = false
        var connections = 0
        /// Connections that are older than this are closed at their next
        /// command.
        var generation = 0
        var selects = 0
        /// The databases that something was deleted from.
        var deletions: [Int] = []
    }

    static let busy = "BUSY The server is busy running a script."

    let state = Mutex(State())
    private let channel = Mutex<(any Channel)?>(nil)

    func start() async throws -> Int {
        let bound = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(Session(self)) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        channel.withLock { $0 = bound }
        return try #require(bound.localAddress?.port)
    }

    func stop() async throws {
        let bound = channel.withLock { $0 }
        try await bound?.close()
    }

    func closeConnections() { state.withLock { $0.generation += 1 } }

    /// One connection.
    private final class Session: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        private let server: ScriptedServer
        private let generation: Int
        private var received = ByteBuffer()
        private var database = 0
        private var followsRedirects = false

        init(_ server: ScriptedServer) {
            self.server = server
            generation = server.state.withLock { state in
                state.connections += 1
                return state.generation
            }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var part = unwrapInboundIn(data)
            received.writeBuffer(&part)
            guard generation == server.state.withLock({ $0.generation }) else { return context.close(promise: nil) }
            var replies = ""
            while let command = nextCommand() { replies += reply(to: command) + "\r\n" }
            guard !replies.isEmpty else { return }
            context.writeAndFlush(wrapOutboundOut(context.channel.allocator.buffer(string: replies)), promise: nil)
        }

        /// The client sends each command as an array of strings. Nil until
        /// one has come as a whole.
        private func nextCommand() -> [String]? {
            var rest = received
            guard let count = Self.number(behind: "*", in: &rest) else { return nil }
            var words: [String] = []
            for _ in 0..<count {
                guard let length = Self.number(behind: "$", in: &rest), let word = rest.readString(length: length),
                      rest.readSlice(length: 2) != nil else { return nil }
                words.append(word)
            }
            received = rest
            return words
        }

        private static func number(behind mark: String, in buffer: inout ByteBuffer) -> Int? {
            guard let end = buffer.readableBytesView.firstIndex(of: UInt8(ascii: "\n")) else { return nil }
            let line = buffer.readString(length: end + 1 - buffer.readerIndex) ?? ""
            return Int(line.trimmingCharacters(in: .newlines).dropFirst(mark.count))
        }

        private func reply(to command: [String]) -> String {
            let name = command.first?.uppercased() ?? ""
            return server.state.withLock { state -> String in
                switch name {
                case "HELLO": return "%0"
                case "CLIENT":
                    if command.contains("redirect") { followsRedirects = true }
                    return "+OK"
                case "PING":
                    guard state.redirectsPing, let primary = state.primary else { return "+PONG" }
                    return "-REDIRECT \(state.primaryHost):\(primary)"
                case "SELECT":
                    state.selects += 1
                    guard !state.isBusy else { return "-" + ScriptedServer.busy }
                    database = Int(command.last ?? "") ?? 0
                    return "+OK"
                default: break
                }
                if let primary = state.primary {
                    if name == "ROLE" {
                        let host = state.primaryHost
                        return "*5\r\n$5\r\nslave\r\n$\(host.utf8.count)\r\n\(host)\r\n:\(primary)\r\n$9\r\nconnected\r\n:0"
                    }
                    if followsRedirects || state.redirectsAlways { return "-REDIRECT \(state.primaryHost):\(primary)" }
                    if name == "DEL" { return "-READONLY You can't write against a read only replica." }
                }
                switch name {
                case "TYPE": return "+string"
                case "MEMORY": return ":56"
                case "PTTL": return ":-1"
                case "STRLEN": return ":3"
                case "GETRANGE": return "$3\r\ndb\(database)"
                case "DBSIZE": return ":1"
                case "DEL":
                    state.deletions.append(database)
                    return ":1"
                default: return "-ERR unknown command '\(name)'"
                }
            }
        }
    }
}

/// What the servers of `RedisPoolTests` show as well, here at every build.
@Suite("Redis connections of a scripted server")
struct RedisScriptedServerTests {
    @available(macOS 15, *)
    private func connect(to port: Int, throughSSHTunnel: Bool = false) async throws -> RedisConnection {
        try await RedisConnection(config: ConnectionConfig(
            driver: .redis, name: "scripted", host: "127.0.0.1", port: port, database: "3", tlsMode: .disable,
            throughSSHTunnel: throughSSHTunnel
        ), connectTimeout: .seconds(240))
    }

    @available(macOS 15, *)
    private func withServers(_ count: Int, _ test: ([ScriptedServer], [Int]) async throws -> Void) async throws {
        var servers: [ScriptedServer] = [], ports: [Int] = []
        for _ in 0..<count {
            let server = ScriptedServer()
            ports.append(try await server.start())
            servers.append(server)
        }
        var failure: (any Error)?
        do { try await test(servers, ports) } catch { failure = error }
        for server in servers { try await server.stop() }
        if let failure { throw failure }
    }

    /// The client drops the refusal, and the connection stays on database 0.
    @Test(.timeLimit(.minutes(5)))
    func aConnectionWhoseDatabaseWasRefusedIsNotUsed() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServers(1) { servers, ports in
            let server = servers[0]
            let connection = try await connect(to: ports[0])
            #expect(try await connection.get("k") == .string("db3"))

            server.state.withLock { $0.isBusy = true }
            server.closeConnections()
            let refusal = KeyValueServerError(message: ScriptedServer.busy)
            var reasons: [KeyValueServerError] = []
            for _ in 0..<50 where reasons.count < 4 {
                // The first ones can meet the connection that is closed.
                do {
                    let value = try await connection.get("k")
                    Issue.record("read \(value)")
                } catch let reason as KeyValueServerError {
                    reasons.append(reason)
                } catch KeyValueConnectionError.lost {}
            }
            #expect(reasons.count == 4)
            #expect(reasons.allSatisfy { $0 == refusal })
            await #expect(throws: refusal) { try await connection.write(.delete(key: "k")) }
            #expect(server.state.withLock { $0.deletions } == [])

            // The same connection, once the server chooses the database.
            server.state.withLock { $0.isBusy = false }
            #expect(try await connection.get("k") == .string("db3"))
            try await connection.write(.delete(key: "k"))
            #expect(server.state.withLock { $0.deletions } == [3])
            await connection.close()
        }
    }

    /// One for the client and one that is waited for, however much is read.
    @Test(.timeLimit(.minutes(5)))
    func aConnectionIsAskedOnceForItsDatabase() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServers(1) { servers, ports in
            let connection = try await connect(to: ports[0])
            for _ in 0..<10 { #expect(try await connection.get("k") == .string("db3")) }
            #expect(servers[0].state.withLock { $0.selects } == 2)
            await connection.close()
        }
    }

    @Test(.timeLimit(.minutes(5)))
    func aReplicaLeadsToItsPrimary() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServers(2) { servers, ports in
            servers[0].state.withLock { $0.primary = ports[1] }
            let connection = try await connect(to: ports[0])
            #expect(try await connection.get("k") == .string("db3"))
            try await connection.write(.delete(key: "k"))
            #expect(servers[0].state.withLock { $0.deletions } == [])
            #expect(servers[1].state.withLock { $0.deletions } == [3])

            // The console is on the server that the keys are shown from.
            let console = try await connection.openChannel(database: 5, timeLimit: nil)
            #expect(try await console.send(["DEL", "k"], waits: false) == .integer(1))
            console.close()
            #expect(servers[1].state.withLock { $0.deletions } == [3, 5])
            await connection.close()
        }
    }

    @Test(.timeLimit(.minutes(5)))
    func aReplicaServesWhileItsPrimaryCannotBeReached() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServers(2) { servers, ports in
            let gone = ScriptedServer()
            let port = try await gone.start()
            try await gone.stop()
            servers[0].state.withLock { $0.primary = port }
            let connection = try await connect(to: ports[0])
            try await expectReplicaServes(
                connection, primary: "127.0.0.1:\(port)", throughTunnel: false, replica: servers[0], other: servers[1])
        }
    }

    /// Reads and a write against a replica that is not left for `other`, the
    /// primary it names.
    @available(macOS 15, *)
    private func expectReplicaServes(
        _ connection: RedisConnection, primary: String, throughTunnel: Bool, replica: ScriptedServer, other: ScriptedServer
    ) async throws {
        #expect(try await connection.get("k") == .string("db3"))
        let text = ReplicaText.takesNoWrites(primary: primary, throughTunnel: throughTunnel)
        #expect(text.contains(primary))
        await #expect(throws: KeyValueServerError(message: text)) { try await connection.write(.delete(key: "k")) }
        #expect(try await connection.get("k") == .string("db3"))
        let console = try await connection.openChannel(database: 3, timeLimit: nil)
        #expect(try await console.send(["STRLEN", "k"], waits: false) == .integer(3))
        #expect(try await console.send(["DEL", "k"], waits: false) == .error(text))
        console.close()
        #expect(replica.state.withLock { $0.deletions } == [])
        #expect(other.state.withLock { $0.connections } == 0)
        await connection.close()
    }

    @Test(.timeLimit(.minutes(5)))
    func throughATunnelAReplicaIsNotLeft() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServers(2) { servers, ports in
            servers[0].state.withLock { $0.primary = ports[1] }
            let connection = try await connect(to: ports[0], throughSSHTunnel: true)
            try await expectReplicaServes(
                connection, primary: "127.0.0.1:\(ports[1])", throughTunnel: true, replica: servers[0], other: servers[1])
        }
    }

    /// `127.1` is another way to write 127.0.0.1, so the other server would
    /// be reached.
    @Test(.timeLimit(.minutes(5)))
    func withoutTLSAReplicaIsNotLeftForAnotherHost() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServers(2) { servers, ports in
            servers[0].state.withLock { state in
                state.primary = ports[1]
                state.primaryHost = "127.1"
            }
            let connection = try await connect(to: ports[0])
            try await expectReplicaServes(
                connection, primary: "127.1:\(ports[1])", throughTunnel: false, replica: servers[0], other: servers[1])
        }
    }

    /// The client did not say that it follows, and is sent away all the same.
    @Test(.timeLimit(.minutes(5)))
    func throughATunnelNoAnswerLeadsElsewhere() async throws {
        guard #available(macOS 15, *) else { return }
        try await withServers(2) { servers, ports in
            servers[0].state.withLock { state in
                state.primary = ports[1]
                state.redirectsAlways = true
            }
            let connection = try await connect(to: ports[0], throughSSHTunnel: true)
            let text = ReplicaText.takesNoWrites(primary: "127.0.0.1:\(ports[1])", throughTunnel: true)
            await #expect(throws: KeyValueServerError(message: text)) { try await connection.get("k") }
            servers[0].state.withLock { $0.redirectsPing = true }
            #expect(await connection.ping())
            await connection.close()
            await #expect(throws: KeyValueServerError.self) { try await connect(to: ports[0], throughSSHTunnel: true) }
            #expect(servers[1].state.withLock { $0.connections } == 0)
        }
    }
}

@Suite("The primary a Redis replica names")
struct RedisPrimaryTests {
    @Test(arguments: [
        ("REDIRECT 10.0.0.5:6379", "10.0.0.5", 6379), ("REDIRECT db.example:7000", "db.example", 7000),
        ("REDIRECT fe80::1:6380", "fe80::1", 6380),
    ])
    func anAddressIsReadUpToItsLastColon(message: String, host: String, port: Int) throws {
        let primary = try #require(RedisPrimary(redirect: message))
        #expect(primary.host == host)
        #expect(primary.port == port)
    }

    @Test(arguments: ["REDIRECT ", "REDIRECT :6379", "REDIRECT host", "REDIRECT host:0", "REDIRECT host:x", "READONLY host:1"])
    func anythingElseNamesNone(message: String) {
        #expect(RedisPrimary(redirect: message) == nil)
    }

    @Test func aReplicaTellsItsRole() throws {
        let role = KeyValueReply.list([.bytes("slave"), .bytes("10.0.0.5"), .integer(6379), .bytes("connected"), .integer(0)])
        #expect(try #require(RedisPrimary(role: role)).host == "10.0.0.5")
        #expect(RedisPrimary(role: .list([.bytes("master"), .integer(0), .list([])])) == nil)
        #expect(RedisPrimary(role: .error("NOPERM")) == nil)
    }

    private func following(
        _ host: String, _ mode: TLSMode, ca: String? = nil, throughSSHTunnel: Bool = false, serverName: String?
    ) -> RedisPrimary.Following {
        let config = ConnectionConfig(
            driver: .redis, name: "test", host: host, tlsMode: mode, caCertPath: ca, throughSSHTunnel: throughSSHTunnel)
        var tls: (configuration: TLSConfiguration, serverName: String?)?
        if mode != .disable { tls = (configuration: TLSConfiguration.makeClientConfiguration(), serverName: serverName) }
        return RedisPrimary.Following(config, tls: tls)
    }

    @Test func aConnectionFollowsOnlyWhereItsPasswordIsSafe() throws {
        let other = try #require(RedisPrimary(redirect: "REDIRECT 10.0.0.5:6379"))
        let same = try #require(RedisPrimary(redirect: "REDIRECT DB.example:6380"))
        let local = try #require(RedisPrimary(redirect: "REDIRECT 127.0.0.1:6380"))

        let plain = following("db.example", .disable, serverName: nil)
        #expect(!plain.leads(to: other))
        #expect(plain.leads(to: same))
        #expect(!plain.leads(to: local))
        #expect(following("localhost", .disable, serverName: nil).leads(to: local))

        #expect(following("db.example", .require, serverName: "db.example").leads(to: other))
        // The certificate of an IP address is compared with the one dialed.
        #expect(!following("10.0.0.4", .require, serverName: nil).leads(to: other))
        #expect(following("10.0.0.4", .verifyFull, ca: "/tmp/ca.pem", serverName: nil).leads(to: other))

        // With any certificate the password goes to the same host alone.
        let config = ConnectionConfig(driver: .redis, name: "test", host: "db.example").recognised(as: .encryptedOnly(subject: nil))
        let unchecked = RedisPrimary.Following(config, tls: (configuration: TLSConfiguration.makeClientConfiguration(), serverName: "db.example"))
        #expect(unchecked.leads(to: same) && !unchecked.leads(to: other))

        for mode in [TLSMode.disable, .require, .verifyFull] {
            let tunneled = following("db.example", mode, throughSSHTunnel: true, serverName: "db.example")
            #expect(tunneled == .never)
            #expect(!tunneled.leads(to: same))
        }

        // The app reaches this server through a socket, which the driver does
        // not have for another one.
        #expect(following("db.example", .verifyFull, ca: "/tmp/ca.pem", serverName: "db.example") == .never)
        let named = ConnectionConfig(
            driver: .redis, name: "test", host: "db.example", tlsMode: .verifyFull, caCertPath: "/tmp/ca.pem")
        let tls = (configuration: TLSConfiguration.makeClientConfiguration(), serverName: Optional("db.example"))
        #expect(RedisPrimary.Following(named.dialing(socketPath: "/tmp/s"), tls: tls) == .never)
    }
}
