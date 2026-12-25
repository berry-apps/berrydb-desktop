import BerryDriverKit
import NIOCore
import NIOPosix
import Testing

@testable import BerryDriverRedis

/// Saving a string relies on SET with KEEPTTL, which came with HELLO in
/// Redis 6.0. valkey-swift 1.4.0 signs on with HELLO, so a server that does
/// not know the one is never asked for the other.
@Suite("Redis before 6.0")
struct RedisOldServerTests {
    /// Answers whatever it is sent as a server without HELLO answers that.
    private final class Refusal: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let reply = context.channel.allocator.buffer(string: "-ERR unknown command `HELLO`, with args beginning with: `3`, \r\n")
            context.writeAndFlush(wrapOutboundOut(reply), promise: nil)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aServerWithoutHelloIsNotConnectedTo() async throws {
        guard #available(macOS 15, *) else { return }
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(Refusal()) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(server.localAddress?.port)
        await #expect(throws: (any Error).self) {
            let connection = try await RedisConnection(config: ConnectionConfig(
                driver: .redis, name: "old", host: "127.0.0.1", port: port, tlsMode: .disable
            ))
            await connection.close()
        }
        try await server.close()
    }
}
