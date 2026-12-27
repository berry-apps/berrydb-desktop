import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import Testing

@testable import BerryDriverPostgres

/// A connection with `ConnectionConfig.longestMessage`. Runs without a
/// server: `LongRowServer` announces a row and sends only its beginning, so a
/// driver that waits for the whole of it gets no answer.
@Suite("PostgreSQL messages longer than the connection takes")
struct PostgresMessageLimitTests {
    /// Reads end anywhere, also inside a header.
    @Test(arguments: [1, 2, 3, 4, 5, 6, 7, 64, 1_000])
    func aLongMessageIsSeenHoweverItsHeaderIsCut(readLength: Int) {
        func isSeen(_ messages: [UInt8]) -> Bool {
            var headers = PostgresMessageHeaders()
            return stride(from: 0, to: messages.count, by: readLength).contains { start in
                messages[start..<min(start + readLength, messages.count)].withUnsafeBytes {
                    headers.beginsMessage(longerThan: 1_000, in: $0)
                }
            }
        }
        // The bytes of a payload are all 0xFF, so that one taken for a header
        // reads as a long message.
        let before = [0, 1, 5, 996].flatMap { message("D", Array(repeating: 0xFF, count: $0)) }

        #expect(!isSeen(before))
        #expect(isSeen(before + message("D", [], announcing: 1_001)))
        #expect(isSeen(message("D", [], announcing: .max)))
    }

    /// Without TLS, with a server that has none, and behind TLS that
    /// PostgresNIO opens.
    @Test(arguments: [(TLSMode.disable, false), (TLSMode.prefer, false), (TLSMode.require, true)])
    func aLongRowEndsTheStatementAndTheConnection(mode: TLSMode, hasTLS: Bool) async throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let server = try await LongRowServer.start(identity: hasTLS ? ca.issue("server", subjectAltName: "IP:127.0.0.1") : nil)
        defer { server.close(promise: nil) }
        var config = ConnectionConfig(
            driver: .postgres, name: "pg", host: "127.0.0.1", port: try #require(server.localAddress?.port),
            username: "berry", password: "secret", database: "berry", tlsMode: mode
        )
        config.longestMessage = 4 << 20
        let settled = config
        let connection = try await within { try await PostgresDriverConnection(config: settled) }

        let error = await #expect(throws: DriverError.self) {
            try await within { for try await _ in connection.execute("SELECT long_value") {} }
        }
        #expect(error?.errorDescription == DriverError.rowTooLong(limit: 4 << 20).errorDescription)
        await #expect(throws: DriverError.self) {
            try await within { for try await _ in connection.execute("SELECT long_value") {} }
        }
        await connection.close()
    }
}

/// A message of the protocol, whose length can be another than it has.
private func message(_ kind: Unicode.Scalar, _ payload: [UInt8], announcing length: UInt32? = nil) -> [UInt8] {
    [UInt8(ascii: kind)] + bytes(length ?? UInt32(payload.count + 4)) + payload
}

private func bytes(_ number: UInt32) -> [UInt8] {
    withUnsafeBytes(of: number.bigEndian) { Array($0) }
}

/// Lets everyone in, refuses every statement but one with `long_value`, and
/// answers that one with the beginning of a row of 1 GiB.
private final class LongRowServer: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let tls: NIOSSLContext?
    private var isSignedIn = false

    private init(tls: NIOSSLContext?) { self.tls = tls }

    static func start(identity: (certPath: String, keyPath: String)?) async throws -> any Channel {
        let tls = try identity.map { identity in
            try NIOSSLContext(configuration: .makeServerConfiguration(
                certificateChain: try NIOSSLCertificate.fromPEMFile(identity.certPath).map { .certificate($0) },
                privateKey: .privateKey(try NIOSSLPrivateKey(file: identity.keyPath, format: .pem))
            ))
        }
        return try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(LongRowServer(tls: tls))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let request = unwrapInboundIn(data)
        if !isSignedIn, request.readableBytes == 8 {
            // The request for TLS.
            send(Array((tls == nil ? "N" : "S").utf8), context)
            if let tls {
                do {
                    try context.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls), position: .before(self))
                } catch {
                    context.close(promise: nil)
                }
            }
        } else if !isSignedIn {
            isSignedIn = true
            send(message("R", bytes(0)) + message("K", bytes(1) + bytes(2)) + ready, context)
        } else if String(buffer: request).contains("long_value") {
            // One column `v` of the type text, and its row.
            let column: [[UInt8]] = [
                [0, 1], Array("v\0".utf8), bytes(0), [0, 0], bytes(25), [0xFF, 0xFF], bytes(.max), [0, 1],
            ]
            let answer: [[UInt8]] = [
                message("1", []), message("t", [0, 0]), message("T", Array(column.joined())), message("2", []),
                message("D", [0, 1], announcing: 1 << 30),
            ]
            send(Array(answer.joined()), context)
        } else if String(buffer: request).contains("SELECT") {
            send(message("E", Array("SERROR\0C42601\0Mrefused\0\0".utf8)) + ready, context)
        }
    }

    private var ready: [UInt8] { message("Z", Array("I".utf8)) }

    private func send(_ bytes: [UInt8], _ context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(context.channel.allocator.buffer(bytes: bytes)), promise: nil)
    }
}
