import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

/// A server without TLS on 127.0.0.1. It sends `greeting` to each client,
/// answers the first bytes of each, or closes where the answer is nil, and
/// keeps what the clients sent.
public final class PlainStubServer: Sendable {
    public let port: Int
    private let channel: Channel
    private let box = NIOLockedValueBox<[UInt8]>([])

    /// Everything all clients sent, in order.
    public var received: [UInt8] { box.withLockedValue { $0 } }

    public convenience init(greeting: String = "", answer: String?) async throws {
        try await self.init(greeting: greeting) { _ in answer.map { Array($0.utf8) } }
    }

    /// Like a MongoDB server without TLS: it closes at the start of a TLS
    /// handshake, and answers `hello`, here with the header of an OP_MSG.
    public static func mongoDB() async throws -> PlainStubServer {
        try await PlainStubServer(greeting: "") { first in
            first.first == 0x16 ? nil : [16, 0, 0, 0, 3, 0, 0, 0, 1, 0, 0, 0, 0xDD, 7, 0, 0]
        }
    }

    public init(greeting: String, answering answer: @escaping @Sendable ([UInt8]) -> [UInt8]?) async throws {
        let box = box
        channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(Answerer(greeting: greeting, answer: answer) { bytes in
                        box.withLockedValue { $0 += bytes }
                    })
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        port = channel.localAddress?.port ?? 0
    }

    public func stop() { channel.close(promise: nil) }

    private final class Answerer: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        private let greeting: String
        private let answer: @Sendable ([UInt8]) -> [UInt8]?
        private let note: @Sendable ([UInt8]) -> Void
        private var hasAnswered = false

        init(
            greeting: String, answer: @escaping @Sendable ([UInt8]) -> [UInt8]?, note: @escaping @Sendable ([UInt8]) -> Void
        ) {
            (self.greeting, self.answer, self.note) = (greeting, answer, note)
        }

        func channelActive(context: ChannelHandlerContext) {
            if !greeting.isEmpty { send(Array(greeting.utf8), context) }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let bytes = Array(unwrapInboundIn(data).readableBytesView)
            note(bytes)
            guard !hasAnswered else { return }
            hasAnswered = true
            guard let answer = answer(bytes) else { return context.close(promise: nil) }
            send(answer, context)
        }

        private func send(_ bytes: [UInt8], _ context: ChannelHandlerContext) {
            context.writeAndFlush(wrapOutboundOut(context.channel.allocator.buffer(bytes: bytes)), promise: nil)
        }
    }
}
