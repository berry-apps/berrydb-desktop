import Foundation
import Logging
import MCP

/// Applies `HostCompatibleStdioTransport.sanitizeIncomingMessage` to every
/// message `base` receives and passes everything else through, so a host
/// reaching the server over a transport other than standard input and
/// output, such as the app's relay socket, gets the same compatibility
/// rules.
///
/// Sends go straight to `base`; a base that may interleave concurrent
/// writes must order them itself.
public actor HostCompatibleTransport<Base: Transport>: Transport {
    private let base: Base
    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var receiveTask: Task<Void, Never>?

    // Transport requires a nonisolated logger, and the base's own logger is
    // isolated to the base; this no-op instance is used only for conformance.
    public nonisolated let logger = Logger(label: "berrydb.mcp.transport", factory: { _ in SwiftLogNoOpLogHandler() })

    public init(base: Base) {
        self.base = base
        var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
        self.stream = AsyncThrowingStream { continuation = $0 }
        self.continuation = continuation
    }

    public func connect() async throws {
        try await base.connect()
        let base = self.base
        let continuation = self.continuation
        receiveTask = Task {
            do {
                for try await message in await base.receive() {
                    continuation.yield(sanitize(message))
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    public func disconnect() async {
        receiveTask?.cancel()
        receiveTask = nil
        continuation.finish()
        await base.disconnect()
    }

    public func send(_ data: Data) async throws {
        try await base.send(data)
    }

    public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        stream
    }

    private nonisolated func sanitize(_ message: Data) -> Data {
        HostCompatibleStdioTransport.sanitizeIncomingMessage(message)
    }
}
