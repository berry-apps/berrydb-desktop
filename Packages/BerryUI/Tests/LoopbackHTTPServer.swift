import Foundation
import Network

/// HTTP server on 127.0.0.1 and a free port. It records the request line of
/// every request and answers each with a small HTML page, so a test can tell
/// whether a web view reached the network at all, and a navigation to it
/// really replaces the page instead of failing to connect. Declared
/// `@unchecked Sendable` because whether `NWListener` is `Sendable` depends
/// on the SDK; every stored property is immutable and the log locks itself.
final class LoopbackHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let log: RequestLog
    let port: UInt16

    /// Request lines received so far, such as `GET /image HTTP/1.1`.
    var requests: [String] { log.lines }

    func url(_ path: String) -> String { "http://127.0.0.1:\(port)\(path)" }

    private init(listener: NWListener, log: RequestLog, port: UInt16) {
        self.listener = listener
        self.log = log
        self.port = port
    }

    /// Written from the listener's queue and read from the test.
    private final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var lines: [String] { lock.withLock { stored } }
        func append(_ line: String) { lock.withLock { stored.append(line) } }
    }

    static func start() async throws -> LoopbackHTTPServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let ready = AsyncStream<Bool>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.continuation.yield(true)
            case .failed, .cancelled: ready.continuation.yield(false)
            default: break
            }
        }
        let log = RequestLog()
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let requestLine = data
                    .flatMap { String(data: $0, encoding: .utf8) }?
                    .components(separatedBy: "\r\n").first ?? ""
                log.append(requestLine)
                let body = "<!DOCTYPE html><html><body>loopback page</body></html>"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n"
                    + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        listener.start(queue: .global())
        guard await ready.stream.first(where: { _ in true }) == true, let port = listener.port?.rawValue else {
            listener.cancel()
            throw URLError(.cannotConnectToHost)
        }
        return LoopbackHTTPServer(listener: listener, log: log, port: port)
    }

    func stop() { listener.cancel() }
}
