import BerryDriverKit
import BerryKeyValueKit
import NIOCore
import NIOPosix
import Testing

@testable import BerryDriverRedis

/// The client signs on with HELLO (valkey-swift 1.4.0). A server that refuses
/// it is not connected to, and the person learns the reason.
@Suite("Redis servers that refuse to sign on")
struct RedisRefusedSignOnTests {
    /// Answers whatever it is sent with one error.
    private final class Refusal: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        let message: String

        init(message: String) { self.message = message }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let reply = context.channel.allocator.buffer(string: "-\(message)\r\n")
            context.writeAndFlush(wrapOutboundOut(reply), promise: nil)
        }
    }

    @available(macOS 15, *)
    private func connect(toServerThatSays message: String) async throws {
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(Refusal(message: message)) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(server.localAddress?.port)
        do {
            let connection = try await RedisConnection(config: ConnectionConfig(
                driver: .redis, name: "refusing", host: "127.0.0.1", port: port, password: "s3cret", tlsMode: .disable
            ), connectTimeout: .seconds(240))
            await connection.close()
        } catch {
            try await server.close()
            throw error
        }
        try await server.close()
    }

    /// Saving a string relies on SET with KEEPTTL, which came with HELLO in
    /// Redis 6.0. A server that does not know the one is never asked for the
    /// other.
    @Test(.timeLimit(.minutes(5)))
    func aServerWithoutHelloIsTooOld() async throws {
        guard #available(macOS 15, *) else { return }
        await #expect(throws: RedisConnection.ServerTooOld.self) {
            try await connect(toServerThatSays: "ERR unknown command `HELLO`, with args beginning with: `3`, `AUTH`, `default`, `s3cret`, ")
        }
    }

    @Test(.timeLimit(.minutes(5)))
    func aWrongPasswordIsSaid() async throws {
        guard #available(macOS 15, *) else { return }
        let message = "WRONGPASS invalid username-password pair or user is disabled."
        await #expect(throws: KeyValueServerError(message: message)) {
            try await connect(toServerThatSays: message)
        }
    }
}
