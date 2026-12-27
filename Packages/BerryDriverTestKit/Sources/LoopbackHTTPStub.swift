import Foundation

/// An HTTP server on 127.0.0.1 that keeps its connections open and lets the
/// test decide, request by request, whether to answer or to drop the
/// connection. A stubbed URLProtocol cannot stand in for it: which connection
/// URLSession picks, and what it sends again by itself, only shows on a socket.
public final class LoopbackHTTPStub: @unchecked Sendable {
    public struct Request: Sendable {
        /// The request line and the headers.
        public let head: String
        public let body: Data
        /// Which connection it came on, counted from 1.
        public let connection: Int
        /// Its place among the requests of that connection, counted from 1.
        public let turn: Int
        /// How many requests with the same line came before it, on any
        /// connection: URLSession does not always use an open one again.
        public let earlier: Int

        public var line: String { head.components(separatedBy: "\r\n")[0] }
    }

    public enum Reply: Sendable {
        case answer(String, status: Int = 200, headers: [String: String] = [:])
        /// Closes the connection without an answer.
        case close
        /// Leaves the request without an answer until the client gives up.
        case hold
    }

    public let port: Int
    private let listening: any DispatchSourceRead
    private let closed = DispatchGroup()
    private let reply: @Sendable (Request) -> Reply
    private let lock = NSLock()
    /// All protected by `lock`.
    private var received: [Request] = []
    private var connections = 0
    private var givenUp = 0

    /// Every request read so far, answered or not.
    public var requests: [Request] { lock.withLock { received } }

    /// How many requests the client gave up while they were held.
    public var abandoned: Int { lock.withLock { givenUp } }

    public func requests(to path: String) -> [Request] {
        requests.filter { $0.line.contains(path) }
    }

    /// Answers the first request of each connection with `json` and drops the
    /// connection when the next one arrives on it, which is what a client
    /// sees when an idle connection is closed just as it sends.
    /// The second request then ends on connection 2, where URLSession can
    /// also send it at once when it has not put the first back in its pool.
    public static func droppingReusedConnections(answering json: String) throws -> LoopbackHTTPStub {
        try LoopbackHTTPStub { $0.turn == 1 ? .answer(json) : .close }
    }

    public init(reply: @escaping @Sendable (Request) -> Reply) throws {
        self.reply = reply
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        // The accepted socket inherits SO_NOSIGPIPE from the listener, even
        // when the client has already reset the connection (observed on
        // macOS 27.3), so the response to a client that gave up fails with
        // EPIPE instead of raising SIGPIPE in the test process.
        var on: Int32 = 1
        guard setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            close(listener)
            throw POSIXError(.EINVAL)
        }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                bind(listener, pointer, length) == 0
                    && listen(listener, 16) == 0
                    && getsockname(listener, pointer, &length) == 0
            }
        }
        guard bound else {
            close(listener)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        guard fcntl(listener, F_SETFL, O_NONBLOCK) == 0 else {
            close(listener)
            throw POSIXError(.EINVAL)
        }
        port = Int(UInt16(bigEndian: address.sin_port))
        listening = DispatchSource.makeReadSource(
            fileDescriptor: listener, queue: DispatchQueue(label: "loopback-http-stub.accept")
        )
        listening.setEventHandler { [self] in
            let socket = accept(listener, nil, nil)
            guard socket >= 0 else { return }
            // The accepted socket inherits O_NONBLOCK as well, and is read
            // with blocking calls.
            _ = fcntl(socket, F_SETFL, 0)
            let number = lock.withLock { connections += 1; return connections }
            Thread.detachNewThread { [self] in
                serve(socket, connection: number)
                close(socket)
            }
        }
        // The cancel handler runs after the last event handler. Closed while
        // the server could still accept, the descriptor went to the next
        // server of another test, and this one answered its first request.
        closed.enter()
        listening.setCancelHandler { [closed] in
            close(listener)
            closed.leave()
        }
        listening.resume()
    }

    /// Returns once the port is closed.
    public func stop() {
        listening.cancel()
        closed.wait()
    }

    /// Returns once `count` requests to `path` have been read.
    public func waitForRequests(_ count: Int, to path: String) async throws {
        try await within { [self] in
            while requests(to: path).count < count { try await Task.sleep(nanoseconds: 10_000_000) }
        }
    }

    private func serve(_ socket: Int32, connection: Int) {
        let separator = Data("\r\n\r\n".utf8)
        var unread = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        func readMore() -> Bool {
            let count = read(socket, &buffer, buffer.count)
            guard count > 0 else { return false }
            unread.append(buffer, count: count)
            return true
        }
        for turn in 1... {
            while unread.range(of: separator) == nil { guard readMore() else { return } }
            let end = unread.range(of: separator)!
            let head = String(decoding: unread[..<end.lowerBound], as: UTF8.self)
            // Reads the body before answering: closing with unread bytes can
            // reset the connection and lose the response.
            let length = head.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
            while unread.count - end.upperBound < length { guard readMore() else { return } }
            let body = Data(unread[end.upperBound..<(end.upperBound + length)])
            unread = Data(unread[(end.upperBound + length)...])
            let line = head.components(separatedBy: "\r\n")[0]
            let request = lock.withLock {
                let earlier = received.count { $0.line == line }
                received.append(Request(head: head, body: body, connection: connection, turn: turn, earlier: earlier))
                return received[received.count - 1]
            }
            switch reply(request) {
            case .answer(let json, let status, let headers):
                let others = headers.map { "\($0.key): \($0.value)\r\n" }.joined()
                let response = "HTTP/1.1 \(status) Stub\r\nContent-Type: application/json\r\n\(others)"
                    + "Content-Length: \(json.utf8.count)\r\n\r\n\(json)"
                _ = response.withCString { write(socket, $0, strlen($0)) }
            case .close:
                return
            case .hold:
                while readMore() {}
                lock.withLock { givenUp += 1 }
                return
            }
        }
    }
}
