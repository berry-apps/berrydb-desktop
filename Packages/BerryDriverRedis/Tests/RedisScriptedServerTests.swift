import BerryDriverKit
import BerryKeyValueKit
import Foundation
import NIOCore
import NIOPosix
import Synchronization
import Testing

@testable import BerryDriverRedis

/// A server in this process that answers as a busy one, or as a replica. The
/// value of every key is the name of the database it was read from.
@available(macOS 15, *)
private final class ScriptedServer: Sendable {
    struct State {
        /// As while a script is over its time: SELECT is not answered.
        var isBusy = false
        /// Where a replica sends its clients; nil for a primary.
        var primary: Int?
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

        init(_ server: ScriptedServer) {
            self.server = server
            generation = server.state.withLock { $0.generation }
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
                case "CLIENT": return "+OK"
                case "PING": return "+PONG"
                case "SELECT":
                    state.selects += 1
                    guard !state.isBusy else { return "-" + ScriptedServer.busy }
                    database = Int(command.last ?? "") ?? 0
                    return "+OK"
                default: break
                }
                if let primary = state.primary { return "-REDIRECT 127.0.0.1:\(primary)" }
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
    private func connect(to port: Int) async throws -> RedisConnection {
        try await RedisConnection(config: ConnectionConfig(
            driver: .redis, name: "scripted", host: "127.0.0.1", port: port, database: "3", tlsMode: .disable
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
            await connection.close()
        }
    }
}
